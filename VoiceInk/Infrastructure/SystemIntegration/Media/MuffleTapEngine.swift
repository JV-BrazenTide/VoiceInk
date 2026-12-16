import AppKit
import Atomics
import CoreAudio
import Foundation
import os

enum MuffleFailure: Error, Equatable {
    case permission
    case multiOutput
    case ownProcessUnknown
    case rebuildLimit
    case setup(String)
}

/// What MuffleAudioController drives; a fake stands in for it in tests.
protocol MuffleEngine: AnyObject {
    /// Called on the main queue with the engagement's session ID.
    var onFailure: ((UUID, MuffleFailure) -> Void)? { get set }
    /// Glide in, building the tap if none is running, or reversing a fade-out on the running one.
    func engage(sessionID: UUID, tuning: MuffleTuning)
    /// Glide out, then remove the tap.
    func release()
    /// Remove the tap now, without a fade.
    func shutDown()
}

/// System Audio Recording permission, read through the private TCC call, never linked.
enum MufflePermission {
    enum Status { case granted, denied, unknown }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32

    private static let preflightFunction: Preflight? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
            let symbol = dlsym(handle, "TCCAccessPreflight")
        else { return nil }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()

    /// Never prompts. `unknown`: not yet asked, or the private call is gone.
    static func preflight() -> Status {
        switch preflightFunction?("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: .granted
        case 1: .denied
        default: .unknown
        }
    }

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
}

/// Shared between the setup queue and the real-time IO proc.
private final class MuffleRenderState: @unchecked Sendable {
    var processor: MuffleProcessor
    let plan: MufflePlan
    let muffled: ManagedAtomic<Bool>
    let progressBits: ManagedAtomic<UInt64>
    let silentFrames = ManagedAtomic<Int>(0)
    let sawNonZeroAudio = ManagedAtomic<Bool>(false)
    let renderCalls = ManagedAtomic<UInt64>(0)
    private let pendingTuningAddress = ManagedAtomic<UInt>(0)
    // Setup queue only; freed in deinit strictly after AudioDeviceStop and AudioDeviceDestroyIOProcID.
    private var allocatedTunings: [UnsafeMutablePointer<MuffleTuning>] = []

    init(processor: MuffleProcessor, plan: MufflePlan) {
        self.processor = processor
        self.plan = plan
        muffled = ManagedAtomic(processor.muffled)
        progressBits = ManagedAtomic(processor.progress.bitPattern)
    }

    deinit {
        for pointer in allocatedTunings {
            pointer.deinitialize(count: 1)
            pointer.deallocate()
        }
    }

    var progress: Double { Double(bitPattern: progressBits.load(ordering: .relaxed)) }

    /// Setup queue only: hands a new tuning to the IO proc without locks or audio-thread allocations.
    func updateTuning(_ tuning: MuffleTuning) {
        let pointer = UnsafeMutablePointer<MuffleTuning>.allocate(capacity: 1)
        pointer.initialize(to: tuning.clamped)
        allocatedTunings.append(pointer)
        pendingTuningAddress.store(UInt(bitPattern: pointer), ordering: .releasing)
    }

    func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        renderCalls.wrappingIncrement(ordering: .relaxed)
        let wantMuffled = muffled.load(ordering: .acquiring)
        let bits = pendingTuningAddress.exchange(0, ordering: .acquiring)
        if bits != 0, let pointer = UnsafePointer<MuffleTuning>(bitPattern: bits) {
            processor.updateTuning(pointer.pointee)
        }
        processor.muffled = wantMuffled
        let result = processor.render(
            input: MuffleAudioBuffers(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))),
            output: MuffleAudioBuffers(UnsafeMutableAudioBufferListPointer(output)),
            plan: plan
        )
        progressBits.store(processor.progress.bitPattern, ordering: .relaxed)
        if result.inputSilent {
            silentFrames.wrappingIncrement(by: result.frames, ordering: .relaxed)
        } else {
            silentFrames.store(0, ordering: .relaxed)
            if !sawNonZeroAudio.load(ordering: .relaxed) {
                sawNonZeroAudio.store(true, ordering: .relaxed)
            }
        }
    }
}

private struct MuffleAudioBuffers: MuffleBufferList {
    let list: UnsafeMutableAudioBufferListPointer
    init(_ list: UnsafeMutableAudioBufferListPointer) { self.list = list }
    var count: Int { list.count }
    func data(_ index: Int) -> UnsafeMutablePointer<Float>? { list[index].mData?.assumingMemoryBound(to: Float.self) }
    func sampleCount(_ index: Int) -> Int { Int(list[index].mDataByteSize) / MemoryLayout<Float>.size }
}

/// A global stereo process tap excluding VoiceInk, muted while read, and one private aggregate device holding the
/// default output and the tap. Its IO proc reads the tap and writes the muffled copy straight to the output.
final class MuffleTapEngine: MuffleEngine, @unchecked Sendable {
    var onFailure: ((UUID, MuffleFailure) -> Void)?

    private static let silenceWatchdogSeconds = 0.4
    private static let rebuildDebounce = 0.1
    private static let maxRebuilds = 3

    private let queue = DispatchQueue(label: "com.jvbrazentide.voiceinklocal.muffle", qos: .userInitiated)
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "Muffle")
    private var sleepObserver: NSObjectProtocol?

    // Setup queue only.
    private var wanted = false
    private var currentSessionID: UUID?
    private var rebuilds = 0
    private var rebuildGeneration = 0
    private var tuning = MuffleTuning.defaults
    private var live: Live?

    private final class Live {
        let ownProcess: AudioObjectID
        let output: AudioObjectID
        var tap = AudioObjectID(kAudioObjectUnknown)
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        var proc: AudioDeviceIOProcID?
        var procStarted = false
        var state: MuffleRenderState?
        var sampleRate = 48_000.0
        var signature = MuffleOutputSignature(
            outputDeviceID: 0,
            nominalSampleRate: 0,
            outputChannelLayout: [],
            preferredStereoLeft: nil,
            preferredStereoRight: nil,
            tapChannelCount: 0
        )
        var tuning: MuffleTuning
        var watchdogArmed = true
        var fadeOutDeadline: TimeInterval?
        var lastRenderCalls: UInt64 = 0
        var lastRenderSeenAt: TimeInterval
        var everRendered = false
        var ioStoppedAbnormally = false
        var timer: DispatchSourceTimer?
        var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

        init(ownProcess: AudioObjectID, output: AudioObjectID, tuning: MuffleTuning, now: TimeInterval) {
            self.ownProcess = ownProcess
            self.output = output
            self.tuning = tuning
            self.lastRenderSeenAt = now
        }
    }

    init() {
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleWillSleep()
        }
    }

    deinit {
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
    }

    func engage(sessionID: UUID, tuning: MuffleTuning) {
        queue.async { [self] in
            let clamped = tuning.clamped
            wanted = true
            rebuilds = 0
            currentSessionID = sessionID
            self.tuning = clamped
            if let live, let state = live.state, isReusable(live, state: state, now: Self.now()) {
                live.fadeOutDeadline = nil
                if live.tuning != clamped {
                    live.tuning = clamped
                    state.updateTuning(clamped)
                }
                state.muffled.store(true, ordering: .releasing)
            } else {
                stopLive()
                start(progress: 0)
            }
        }
    }

    func release() {
        queue.async { [self] in
            wanted = false
            guard let live else { return }
            if live.fadeOutDeadline == nil {
                live.fadeOutDeadline = MuffleFadeOut.deadline(releasedAt: Self.now(), fadeOutMs: live.tuning.fadeOutMs)
            }
            live.state?.muffled.store(false, ordering: .releasing)
        }
    }

    func shutDown() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            wanted = false
            currentSessionID = nil
            stopLive()
            done.signal()
        }
        // A pending permission question can hold the queue; quit must not wait on it.
        _ = done.wait(timeout: .now() + 1)
    }

    // MARK: - Lifecycle (setup queue)

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func handleWillSleep() {
        queue.async { [self] in
            wanted = false
            stopLive()
        }
    }

    private func recordRenderActivity(_ live: Live, state: MuffleRenderState, now: TimeInterval) {
        let calls = state.renderCalls.load(ordering: .relaxed)
        if calls != live.lastRenderCalls {
            live.lastRenderCalls = calls
            live.lastRenderSeenAt = now
            live.everRendered = true
        }
    }

    private func isReusable(_ live: Live, state: MuffleRenderState, now: TimeInterval) -> Bool {
        if live.ioStoppedAbnormally { return false }
        recordRenderActivity(live, state: state, now: now)
        if let deadline = live.fadeOutDeadline, now >= deadline { return false }
        if MuffleFadeOut.isIOStalled(now: now, lastActivityAt: live.lastRenderSeenAt) { return false }
        if Self.get(live.aggregate, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 1 { return false }
        if live.everRendered && Self.get(live.aggregate, kAudioDevicePropertyDeviceIsRunning, UInt32(0)) != 1 {
            return false
        }
        return true
    }

    private func start(progress: Double) {
        switch build(progress: progress) {
        case .success(let built):
            live = built
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.025, repeating: 0.025)
            timer.setEventHandler { [weak self, weak built] in
                guard let self, let built, self.live === built else { return }
                self.tick()
            }
            timer.resume()
            built.timer = timer
        case .failure(let failure):
            fail(failure)
        }
    }

    private func tick() {
        guard let live, let state = live.state else { return }
        let now = Self.now()
        recordRenderActivity(live, state: state, now: now)
        if MuffleFadeOut.shouldStop(wanted: wanted, progress: state.progress, now: now, deadline: live.fadeOutDeadline) {
            if state.progress > 0 {
                logger.warning("Muffle: fade-out deadline reached with progress \(state.progress, privacy: .public); removing tap")
            }
            stopLive()
            return
        }
        if live.watchdogArmed {
            if state.sawNonZeroAudio.load(ordering: .relaxed) {
                live.watchdogArmed = false
            } else if state.silentFrames.load(ordering: .relaxed) >= Int(Self.silenceWatchdogSeconds * live.sampleRate),
                anotherProcessIsPlaying(excluding: live.ownProcess)
            {
                logger.error("Muffle: the tap read only zeros for 400 ms while another app played; treating as no permission")
                fail(.permission)
            }
        }
    }

    private func fail(_ failure: MuffleFailure) {
        let failedSession = currentSessionID
        currentSessionID = nil
        wanted = false
        stopLive()
        logger.error("Muffle failed: \(String(describing: failure), privacy: .public)")
        guard let failedSession else { return }
        DispatchQueue.main.async { [weak self] in self?.onFailure?(failedSession, failure) }
    }

    private func stopLive() {
        rebuildGeneration += 1
        guard let live else { return }
        self.live = nil
        destroy(live)
    }

    private func destroy(_ live: Live) {
        live.timer?.cancel()
        for (object, address, block) in live.listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }
        if let proc = live.proc {
            if live.procStarted { AudioDeviceStop(live.aggregate, proc) }
            AudioDeviceDestroyIOProcID(live.aggregate, proc)
        }
        if live.aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(live.aggregate) }
        if live.tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(live.tap) }
    }

    private func currentSignature(for live: Live) -> MuffleOutputSignature? {
        guard let output = Self.defaultOutputDevice(),
            let rate = Self.get(output, kAudioDevicePropertyNominalSampleRate, Float64(0)), rate > 0,
            let tapFormat = Self.get(live.tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
            tapFormat.mChannelsPerFrame > 0
        else { return nil }
        let stereo = Self.preferredStereo(output)
        return MuffleOutputSignature(
            outputDeviceID: output,
            nominalSampleRate: rate,
            outputChannelLayout: Self.bufferChannels(output, scope: kAudioObjectPropertyScopeOutput),
            preferredStereoLeft: stereo?.0,
            preferredStereoRight: stereo?.1,
            tapChannelCount: Int(tapFormat.mChannelsPerFrame)
        )
    }

    private func handleAbnormalIOStop(for live: Live) {
        switch MuffleRebuild.action(hasLive: self.live === live, wanted: wanted, abnormalStop: true) {
        case .rebuild:
            live.ioStoppedAbnormally = true
            logger.warning("Muffle: aggregate IO stopped abnormally; scheduling rebuild")
            scheduleRebuild()
        case .remove:
            logger.warning("Muffle: aggregate IO stopped abnormally during fade-out; removing tap")
            stopLive()
        case .none:
            return
        }
    }

    private func scheduleRebuild() {
        rebuildGeneration += 1
        let generation = rebuildGeneration
        queue.asyncAfter(deadline: .now() + Self.rebuildDebounce) { [weak self] in
            guard let self, generation == self.rebuildGeneration, let current = self.live else { return }
            switch MuffleRebuild.action(
                hasLive: true,
                wanted: self.wanted,
                abnormalStop: current.ioStoppedAbnormally,
                signatureNeedsRebuild: {
                    let outputAlive = Self.get(current.output, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) == 1
                    let aggregateAlive = Self.get(current.aggregate, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) == 1
                    return MuffleOutputSignature.needsRebuild(
                        running: current.signature,
                        current: self.currentSignature(for: current),
                        outputAlive: outputAlive,
                        aggregateAlive: aggregateAlive
                    )
                }
            ) {
            case .none:
                self.logger.notice("Muffle: skipping rebuild; output configuration unchanged")
                return
            case .remove:
                let reason = current.ioStoppedAbnormally ? "aggregate IO stopped abnormally" : "output changed"
                self.logger.notice("Muffle: \(reason, privacy: .public) during fade-out; removing tap")
                self.stopLive()
                return
            case .rebuild:
                break
            }
            let progress = current.state?.progress ?? 0
            let reason = current.ioStoppedAbnormally ? "after abnormal IO stop" : "on the new output"
            self.stopLive()
            guard self.rebuilds < Self.maxRebuilds else {
                self.fail(.rebuildLimit)
                return
            }
            self.rebuilds += 1
            self.logger.notice("Muffle: rebuilding \(reason, privacy: .public) at progress \(progress, privacy: .public)")
            self.start(progress: progress)
        }
    }

    // MARK: - Building

    private func build(progress: Double) -> Result<Live, MuffleFailure> {
        if MufflePermission.preflight() == .denied { return .failure(.permission) }
        // An empty exclusion list would tap VoiceInk's own output and feed it back.
        guard let ownProcess = Self.ownProcessObject() else { return .failure(.ownProcessUnknown) }
        guard let output = Self.defaultOutputDevice() else { return .failure(.setup("no output device")) }
        if Self.get(output, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeAggregate {
            return .failure(.multiOutput)
        }
        guard let outputUID = Self.string(output, kAudioDevicePropertyDeviceUID) else {
            return .failure(.setup("the output device has no UID"))
        }

        let live = Live(ownProcess: ownProcess, output: output, tuning: tuning, now: Self.now())
        func abandon(_ failure: MuffleFailure) -> Result<Live, MuffleFailure> {
            destroy(live)
            return .failure(failure)
        }

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        description.name = "VoiceInk Muffle"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        let tapMade = AudioHardwareCreateProcessTap(description, &tap)
        guard tapMade == noErr, tap != kAudioObjectUnknown else { return abandon(.setup("tap \(tapMade)")) }
        live.tap = tap
        guard let tapFormat = Self.tapFormat(tap) else { return abandon(.setup("tap format unreadable")) }

        // The tap is added after creation so its streams can be told from the output device's own inputs by ID.
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VoiceInk Muffle",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        let aggregateMade = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate)
        guard aggregateMade == noErr, aggregate != kAudioObjectUnknown else {
            return abandon(.setup("aggregate \(aggregateMade)"))
        }
        live.aggregate = aggregate

        let deviceInputs = Set(Self.objects(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput))
        var tapList = [description.uuid.uuidString] as CFArray
        var tapListAddress = Self.address(kAudioAggregateDevicePropertyTapList)
        let tapAdded = withUnsafeMutablePointer(to: &tapList) {
            AudioObjectSetPropertyData(aggregate, &tapListAddress, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
        }
        guard tapAdded == noErr else { return abandon(.setup("adding the tap \(tapAdded)")) }
        for subTap in Self.objects(aggregate, kAudioAggregateDevicePropertySubTapList) {
            var drift: UInt32 = 1
            var driftAddress = Self.address(kAudioSubTapPropertyDriftCompensation)
            AudioObjectSetPropertyData(subTap, &driftAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &drift)
        }

        let inputStreams = Self.objects(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        let inputChannels = Self.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeInput)
        guard inputStreams.count == inputChannels.count else { return abandon(.setup("input streams don't match")) }
        let tapBuffers = inputStreams.indices.filter { !deviceInputs.contains(inputStreams[$0]) }
            .map { (index: $0, channels: inputChannels[$0]) }
        guard tapBuffers.reduce(0, { $0 + $1.channels }) == Int(tapFormat.mChannelsPerFrame) else {
            return abandon(.setup("the tap's streams weren't found"))
        }

        let outputStreams = Self.objects(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let usedStreams = tapBuffers.map { inputStreams[$0.index] } + outputStreams
        guard usedStreams.allSatisfy({ Self.isFloat32(Self.get($0, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())) })
        else { return abandon(.setup("not a 32-bit float stream")) }

        let stereoPair = Self.preferredStereo(output)
        guard let plan = MufflePlan.make(
            tapBuffers: tapBuffers,
            outputChannels: Self.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeOutput),
            stereoPair: stereoPair
        ) else { return abandon(.setup("no output channels")) }

        guard let rate = Self.get(aggregate, kAudioDevicePropertyNominalSampleRate, Float64(0)), rate > 0 else {
            return abandon(.setup("sample rate unreadable"))
        }
        live.sampleRate = rate
        let outputRate = Self.get(output, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? rate
        live.signature = MuffleOutputSignature(
            outputDeviceID: output,
            nominalSampleRate: outputRate,
            outputChannelLayout: Self.bufferChannels(output, scope: kAudioObjectPropertyScopeOutput),
            preferredStereoLeft: stereoPair?.0,
            preferredStereoRight: stereoPair?.1,
            tapChannelCount: Int(tapFormat.mChannelsPerFrame)
        )
        let state = MuffleRenderState(
            processor: MuffleProcessor(tuning: tuning, sampleRate: rate, progress: progress, muffled: wanted),
            plan: plan
        )
        live.state = state

        var proc: AudioDeviceIOProcID?
        // Waits here while the System Audio Recording question is undecided; nothing reads the tap meanwhile.
        let procMade = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, output, _ in
            state.render(input, output)
        }
        guard procMade == noErr, let proc else { return abandon(.setup("IO proc \(procMade)")) }
        live.proc = proc
        if MufflePermission.preflight() == .denied { return abandon(.permission) }
        Self.useOnly(Set(tapBuffers.map(\.index)), of: inputStreams.count, proc: proc, device: aggregate)

        listen(live, aggregate, kAudioDevicePropertyIOStoppedAbnormally) { [weak self, weak live] in
            guard let self, let live else { return }
            self.handleAbnormalIOStop(for: live)
        }

        let started = AudioDeviceStart(aggregate, proc)
        guard started == noErr else { return abandon(.setup("start \(started)")) }
        live.procStarted = true
        live.lastRenderSeenAt = Self.now()

        // The question, if asked, is answered by now.
        switch MufflePermission.preflight() {
        case .denied: return abandon(.permission)
        case .granted: live.watchdogArmed = false
        case .unknown: live.watchdogArmed = true
        }

        let system = AudioObjectID(kAudioObjectSystemObject)
        listen(live, system, kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in self?.scheduleRebuild() }
        listen(live, output, kAudioDevicePropertyDeviceIsAlive) { [weak self] in
            guard Self.get(output, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 1 else { return }
            self?.scheduleRebuild()
        }
        listen(live, output, kAudioDevicePropertyNominalSampleRate) { [weak self] in self?.scheduleRebuild() }
        listen(live, output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput) { [weak self] in
            self?.scheduleRebuild()
        }
        listen(live, output, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput) { [weak self] in
            self?.scheduleRebuild()
        }
        listen(live, tap, kAudioTapPropertyFormat) { [weak self] in self?.scheduleRebuild() }
        listen(live, aggregate, kAudioDevicePropertyDeviceIsAlive) { [weak self] in
            guard Self.get(aggregate, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 1 else { return }
            self?.scheduleRebuild()
        }
        logger.notice(
            "Muffle started: rate \(rate, privacy: .public), plan \(String(describing: plan), privacy: .public), watchdog \(live.watchdogArmed, privacy: .public)"
        )
        return .success(live)
    }

    private func listen(
        _ live: Live, _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        handler: @escaping () -> Void
    ) {
        var address = Self.address(selector, scope: scope)
        let block: AudioObjectPropertyListenerBlock = { [weak self, weak live] _, _ in
            guard let self, let live, self.live === live else { return }
            handler()
        }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
            live.listeners.append((object, address, block))
        }
    }

    private func anotherProcessIsPlaying(excluding own: AudioObjectID) -> Bool {
        Self.objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).contains {
            $0 != own && Self.get($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1
        }
    }

    // MARK: - Core Audio helpers

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func get<T: BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ initial: T
    ) -> T? {
        var address = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func objects(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var address = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func ownProcessObject() -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputDevice() -> AudioObjectID? {
        get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(kAudioObjectUnknown))
            .flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    /// Core Audio can report the tap as a bad object for a moment after creating it.
    private static func tapFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription? {
        for attempt in 0..<5 {
            if let format = get(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()), format.mChannelsPerFrame > 0 {
                return format
            }
            if attempt < 4 { usleep(10_000) }
        }
        return nil
    }

    private static func isFloat32(_ format: AudioStreamBasicDescription?) -> Bool {
        guard let format else { return false }
        return format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mBitsPerChannel == 32
    }

    /// Each IO proc buffer's channel count, in IO proc order.
    private static func bufferChannels(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        var address = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return [] }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map { Int($0.mNumberChannels) }
    }

    private static func preferredStereo(_ device: AudioObjectID) -> (Int, Int)? {
        var address = address(kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioObjectPropertyScopeOutput)
        var channels: (UInt32, UInt32) = (0, 0)
        var size = UInt32(MemoryLayout<(UInt32, UInt32)>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &channels) == noErr else { return nil }
        return (Int(channels.0), Int(channels.1))
    }

    /// Turns off every input stream but the tap's, so the output device's own microphone never runs for Muffle.
    private static func useOnly(_ enabled: Set<Int>, of streamCount: Int, proc: AudioDeviceIOProcID, device: AudioObjectID) {
        guard streamCount > 0 else { return }
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 12
        let size = offset + streamCount * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(streamCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for index in 0..<streamCount {
            raw.storeBytes(of: enabled.contains(index) ? 1 : 0, toByteOffset: offset + index * 4, as: UInt32.self)
        }
        var address = address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput)
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(size), raw)
        if status != noErr {
            Logger(subsystem: "com.prakashjoshipax.voiceink", category: "Muffle")
                .warning("Muffle: input stream usage not set (\(status, privacy: .public))")
        }
    }
}
