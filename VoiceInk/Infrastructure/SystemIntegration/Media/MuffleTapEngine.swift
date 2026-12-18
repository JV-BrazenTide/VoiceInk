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
    /// A connection's own `prti` didn't read 1, so another app's recording can't be seen. Muffle keeps working.
    case captureUndetectable
}

/// What MuffleAudioController drives; a fake stands in for it in tests.
protocol MuffleEngine: AnyObject {
    /// Called on the main queue with the failing connection's session ID.
    var onFailure: ((UUID, MuffleFailure) -> Void)? { get set }
    /// Called on the main queue once per new connection with VoiceInk's own `prti` (nil: unreadable); 1 is correct.
    var onCaptureSelfCheck: ((UInt32?) -> Void)? { get set }
    /// Connect (tap, aggregate, IO proc) and stay connected passing audio through untouched.
    func connect(sessionID: UUID, tuning: MuffleTuning, reason: String)
    /// Move the muffled target on the live IO proc, updating tuning if needed. Never builds or tears down.
    func setMuffled(_ muffled: Bool, tuning: MuffleTuning)
    /// Disconnect. When `afterGlide` is true and a glide is in progress, glides out to 0 first; otherwise tears down now.
    func disconnect(afterGlide: Bool, reason: String)
    /// Tear down synchronously for app quit.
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

/// Monotonic uptime in nanoseconds (commpage, no locks or ObjC).
private func muffleNowNs() -> UInt64 {
    max(1, clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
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

        if !sawNonZeroAudio.load(ordering: .relaxed) {
            if result.inputSilent {
                silentFrames.wrappingIncrement(by: result.frames, ordering: .relaxed)
            } else {
                silentFrames.store(0, ordering: .relaxed)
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

/// A persistent process tap on the default output's own stream (a stereo mixdown where that can't work), excluding
/// VoiceInk and Logic Pro, muted while read, and one private aggregate device holding the default output and the tap.
/// While Muffle is on, its IO proc stays running and passes audio through untouched at progress 0; dictations and Test
/// only move the muffled target.
final class MuffleTapEngine: MuffleEngine, @unchecked Sendable {
    var onFailure: ((UUID, MuffleFailure) -> Void)?
    var onCaptureSelfCheck: ((UInt32?) -> Void)?

    private static let silenceWatchdogSeconds = 0.4
    private static let rebuildDebounce = 0.1
    private static let monitorPollInterval = 0.1
    private static let glidePollInterval = 0.025

    private let queue = DispatchQueue(label: "com.jvbrazentide.voiceinklocal.muffle", qos: .userInitiated)
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "Muffle")

    // Setup queue only.
    private var stayConnected = false
    private var muffled = false
    private var currentSessionID: UUID?
    private var reconnect = MuffleReconnect()
    private var retryProgress = 0.0
    private var watchingOutputForRetries = false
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
        var disconnectAfterGlide = false
        var disconnectReason = ""
        var disconnectDeadline: TimeInterval?
        var lastRenderCalls: UInt64 = 0
        var lastRenderSeenAt: TimeInterval
        var everRendered = false
        var ioStoppedAbnormally = false
        var ioStalled = false
        var secondLogic = false
        var selfCheckDue: TimeInterval?
        var layout = MuffleTapLayout.monoMixdown
        var tapNote = ""
        var logicObjects = 0
        var knownProcesses: Set<AudioObjectID> = []
        var timer: DispatchSourceTimer?
        var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

        init(ownProcess: AudioObjectID, output: AudioObjectID, tuning: MuffleTuning, now: TimeInterval) {
            self.ownProcess = ownProcess
            self.output = output
            self.tuning = tuning
            self.lastRenderSeenAt = now
        }
    }

    func connect(sessionID: UUID, tuning: MuffleTuning, reason: String) {
        queue.async { [self] in
            let clamped = tuning.clamped
            stayConnected = true
            currentSessionID = sessionID
            self.tuning = clamped
            reconnect.reset()

            if let live, let state = live.state, isHealthy(live, state: state, now: Self.now()) {
                live.disconnectAfterGlide = false
                live.disconnectReason = ""
                live.disconnectDeadline = nil
                rescheduleTimer(for: live, interval: Self.monitorPollInterval)
                if live.tuning != clamped {
                    live.tuning = clamped
                    state.updateTuning(clamped)
                }
                logger.notice(
                    "Muffle connected (0.0 ms, reason: \(reason, privacy: .public), reused live connection)"
                )
                return
            }
            if live != nil {
                stopLive(reason: "replace unhealthy connection")
            }
            // Wake, login or a just-plugged device can land while Core Audio is still setting devices up.
            start(progress: 0, reason: reason, isRebuild: false, startedNs: muffleNowNs())
        }
    }

    func setMuffled(_ targetMuffled: Bool, tuning: MuffleTuning) {
        queue.async { [self] in
            let clamped = tuning.clamped
            muffled = targetMuffled
            self.tuning = clamped
            guard let live, let state = live.state else { return }
            if live.tuning != clamped {
                live.tuning = clamped
                state.updateTuning(clamped)
            }
            state.muffled.store(targetMuffled, ordering: .releasing)
        }
    }

    func disconnect(afterGlide: Bool, reason: String) {
        queue.async { [self] in
            stayConnected = false
            muffled = false
            currentSessionID = nil
            reconnect.stop()
            guard let live else { return }
            let progress = live.state?.progress ?? 0
            if afterGlide, let state = live.state, progress > 0, !live.ioStoppedAbnormally, !live.ioStalled {
                state.muffled.store(false, ordering: .releasing)
                live.disconnectAfterGlide = true
                live.disconnectReason = "\(reason) (after glide)"
                live.disconnectDeadline = MuffleDisconnect.deadline(
                    requestedAt: Self.now(),
                    fadeOutMs: live.tuning.fadeOutMs
                )
                rescheduleTimer(for: live, interval: Self.glidePollInterval)
            } else {
                stopLive(reason: reason)
            }
        }
    }

    func shutDown() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            stayConnected = false
            muffled = false
            currentSessionID = nil
            reconnect.stop()
            stopLive(reason: "quit")
            done.signal()
        }
        // A pending permission question can hold the queue; quit must not wait on it.
        _ = done.wait(timeout: .now() + 1)
    }

    // MARK: - Lifecycle (setup queue)

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func elapsedMs(since startNs: UInt64) -> String {
        let nowNs = muffleNowNs()
        let deltaNs = nowNs >= startNs ? Double(nowNs - startNs) : 0
        return String(format: "%.1f", deltaNs / 1_000_000)
    }

    private func recordRenderActivity(_ live: Live, state: MuffleRenderState, now: TimeInterval) {
        let calls = state.renderCalls.load(ordering: .relaxed)
        if calls != live.lastRenderCalls {
            live.lastRenderCalls = calls
            live.lastRenderSeenAt = now
            live.everRendered = true
        }
    }

    private func isHealthy(_ live: Live, state: MuffleRenderState, now: TimeInterval) -> Bool {
        if live.ioStoppedAbnormally || live.ioStalled { return false }
        recordRenderActivity(live, state: state, now: now)
        if MuffleRebuild.isIOStalled(now: now, lastActivityAt: live.lastRenderSeenAt) { return false }
        if Self.get(live.aggregate, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 1 { return false }
        if live.everRendered && Self.get(live.aggregate, kAudioDevicePropertyDeviceIsRunning, UInt32(0)) != 1 {
            return false
        }
        return true
    }

    private func rescheduleTimer(for live: Live, interval: TimeInterval) {
        live.timer?.schedule(deadline: .now() + interval, repeating: interval)
    }

    private func start(progress: Double, reason: String, isRebuild: Bool, startedNs: UInt64) {
        switch build(progress: progress) {
        case .success(let built):
            let reason = reconnect.attempt > 0 ? "\(reason), retry \(reconnect.attempt)" : reason
            reconnect.stop()
            live = built
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.monitorPollInterval, repeating: Self.monitorPollInterval)
            timer.setEventHandler { [weak self, weak built] in
                guard let self, let built, self.live === built else { return }
                self.tick()
            }
            timer.resume()
            built.timer = timer

            let ms = Self.elapsedMs(since: startedNs)
            let plan = built.state.map { String(describing: $0.plan) } ?? "none"
            if isRebuild {
                logger.notice(
                    "Muffle rebuilt (\(ms, privacy: .public) ms, reason: \(reason, privacy: .public), progress \(String(format: "%.3f", progress), privacy: .public), rate \(built.sampleRate, privacy: .public), tap \(String(describing: built.layout), privacy: .public)\(built.tapNote, privacy: .public), Logic objects \(built.logicObjects, privacy: .public), plan \(plan, privacy: .public), watchdog \(built.watchdogArmed, privacy: .public))"
                )
            } else {
                logger.notice(
                    "Muffle connected (\(ms, privacy: .public) ms, reason: \(reason, privacy: .public), rate \(built.sampleRate, privacy: .public), tap \(String(describing: built.layout), privacy: .public)\(built.tapNote, privacy: .public), Logic objects \(built.logicObjects, privacy: .public), plan \(plan, privacy: .public), watchdog \(built.watchdogArmed, privacy: .public))"
                )
            }
        case .failure(let failure):
            switch reconnect.tryFailed(failure, at: Self.now()) {
            case .fail(let failure):
                fail(failure)
            case .retry(let token, let attempt, let at):
                retryProgress = progress
                watchOutputWhileRetrying()
                let wait = max(0, at - Self.now())
                logger.warning(
                    "Muffle retry \(attempt, privacy: .public)/\(MuffleReconnect.retryOffsets.count, privacy: .public) in \(String(format: "%.2f", wait), privacy: .public) s (reason: \(reason, privacy: .public), failure: \(String(describing: failure), privacy: .public))"
                )
                queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self, self.reconnect.isCurrent(token), self.stayConnected, self.live == nil else { return }
                    self.start(
                        progress: progress, reason: reason, isRebuild: isRebuild, startedNs: muffleNowNs()
                    )
                }
            }
        }
    }

    /// While retrying there is no live connection and so no listeners; a new output change starts the retries over.
    private func watchOutputWhileRetrying() {
        guard !watchingOutputForRetries else { return }
        watchingOutputForRetries = true
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        // Never removed: the engine lives as long as the app, and the handler ignores changes when not retrying.
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { [weak self] _, _ in
            guard let self, self.reconnect.isRetrying else { return }
            let token = self.reconnect.token
            self.queue.asyncAfter(deadline: .now() + Self.rebuildDebounce) { [weak self] in
                guard let self, self.reconnect.isCurrent(token), self.stayConnected, self.live == nil else { return }
                guard self.reconnect.rebuildRequested(at: Self.now()) else {
                    self.fail(.rebuildLimit)
                    return
                }
                self.start(
                    progress: self.retryProgress, reason: "output changed while retrying", isRebuild: true,
                    startedNs: muffleNowNs()
                )
            }
        }
    }

    private func tick() {
        guard let live, let state = live.state else { return }
        let now = Self.now()
        recordRenderActivity(live, state: state, now: now)
        let stalled = MuffleRebuild.isIOStalled(now: now, lastActivityAt: live.lastRenderSeenAt)

        if live.disconnectAfterGlide {
            if MuffleDisconnect.shouldStop(
                progress: state.progress,
                now: now,
                deadline: live.disconnectDeadline,
                ioStalled: stalled
            ) {
                let reason = state.progress > 0 ? "\(live.disconnectReason) (IO stalled/timeout)" : live.disconnectReason
                stopLive(reason: reason)
            }
            return
        }

        if stalled && !live.ioStalled {
            live.ioStalled = true
            logger.warning("Muffle: IO proc stalled; scheduling rebuild")
            scheduleRebuild()
            return
        }

        // Only once the IO proc rendered within this tick, so the tap is being read; a stall rebuilds and checks anew.
        if let due = live.selfCheckDue, now >= due, live.lastRenderSeenAt == now {
            live.selfCheckDue = nil
            let prti = Self.get(live.ownProcess, MuffleCapture.tapInputSelector, UInt32(0))
            let read = prti.map(String.init) ?? "unreadable"
            if prti == 1 {
                logger.notice("Muffle: capture self-check passed (own prti \(read, privacy: .public))")
            } else {
                logger.error("Muffle: capture self-check failed (own prti \(read, privacy: .public)); another app's recording can't be seen")
            }
            DispatchQueue.main.async { [weak self] in self?.onCaptureSelfCheck?(prti) }
        }

        if live.watchdogArmed {
            if state.sawNonZeroAudio.load(ordering: .relaxed) {
                live.watchdogArmed = false
            } else if state.silentFrames.load(ordering: .relaxed) >= Int(Self.silenceWatchdogSeconds * live.sampleRate),
                anotherProcessIsPlaying(live)
            {
                logger.error("Muffle: the tap read only zeros for 400 ms while another app played; treating as no permission")
                fail(.permission)
            }
        }
    }

    private func fail(_ failure: MuffleFailure) {
        let failedSession = currentSessionID
        currentSessionID = nil
        stayConnected = false
        muffled = false
        stopLive(reason: "failure (\(failure))")
        logger.error("Muffle failed: \(String(describing: failure), privacy: .public)")
        guard let failedSession else { return }
        DispatchQueue.main.async { [weak self] in self?.onFailure?(failedSession, failure) }
    }

    private func stopLive(reason: String?) {
        rebuildGeneration += 1
        guard let live else { return }
        self.live = nil
        let startedNs = muffleNowNs()
        destroy(live)
        if let reason {
            let ms = Self.elapsedMs(since: startedNs)
            logger.notice("Muffle disconnected (\(ms, privacy: .public) ms, reason: \(reason, privacy: .public))")
        }
    }

    private func destroy(_ live: Live) {
        live.timer?.cancel()
        for (object, address, block) in live.listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }
        if let proc = live.proc {
            if live.procStarted {
                AudioDeviceStop(live.aggregate, proc)
            }
            AudioDeviceDestroyIOProcID(live.aggregate, proc)
        }
        if live.aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(live.aggregate)
        }
        if live.tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(live.tap)
        }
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
        switch MuffleRebuild.action(hasLive: self.live === live, stayConnected: stayConnected, forcedRebuild: true) {
        case .rebuild:
            guard !live.ioStoppedAbnormally else { return }
            live.ioStoppedAbnormally = true
            logger.warning("Muffle: aggregate IO stopped abnormally; scheduling rebuild")
            scheduleRebuild()
        case .remove:
            stopLive(reason: "abnormal IO stop during fade-out")
        case .none:
            return
        }
    }

    private func scheduleRebuild() {
        rebuildGeneration += 1
        let generation = rebuildGeneration
        queue.asyncAfter(deadline: .now() + Self.rebuildDebounce) { [weak self] in
            guard let self, generation == self.rebuildGeneration, let current = self.live else { return }
            let forcedRebuild = current.ioStoppedAbnormally || current.ioStalled || current.secondLogic
            switch MuffleRebuild.action(
                hasLive: true,
                stayConnected: self.stayConnected,
                forcedRebuild: forcedRebuild,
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
                let reason = current.ioStoppedAbnormally
                    ? "abnormal IO stop during fade-out"
                    : (current.ioStalled ? "IO proc stalled during fade-out"
                        : (current.secondLogic ? "second Logic Pro during fade-out" : "output changed during fade-out"))
                self.stopLive(reason: reason)
                return
            case .rebuild:
                break
            }

            guard self.reconnect.rebuildRequested(at: Self.now()) else {
                self.fail(.rebuildLimit)
                return
            }

            let progress = current.state?.progress ?? 0
            let reason = current.ioStoppedAbnormally
                ? "abnormal IO stop"
                : (current.ioStalled ? "IO proc stalled" : (current.secondLogic ? "second Logic Pro" : "output changed"))
            let startedNs = muffleNowNs()
            self.stopLive(reason: nil)
            self.start(progress: progress, reason: reason, isRebuild: true, startedNs: startedNs)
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

        let stereoPair = Self.preferredStereo(output)
        let streamCount = Self.objects(output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).count
        let deviceChannels = Self.bufferChannels(output, scope: kAudioObjectPropertyScopeOutput)
        let processes = Self.processes()
        live.knownProcesses = Set(processes.map(\.object))
        let logic = MuffleLogic.processObjects(processes)
        live.logicObjects = logic.count
        var description: CATapDescription?
        guard let choice = MuffleTapChoice.make(
            streamCount: streamCount, bufferChannels: deviceChannels, stereoPair: stereoPair,
            retryFollows: { reconnect.willRetry($0) },
            make: { layout in
                let made = Self.tapDescription(layout: layout, deviceUID: outputUID, excluding: [ownProcess] + logic)
                description = made
                return Self.makeTap(made, channels: layout.targets.count)
            }
        ), let description else { return abandon(.setup("no output channels")) }
        let layout = choice.layout
        live.layout = layout
        live.tapNote = choice.note
        let tap: AudioObjectID
        let tapFormat: AudioStreamBasicDescription
        switch choice.tap {
        case .success(let value): (tap, tapFormat) = value
        case .failure(let failure): return abandon(failure)
        }
        live.tap = tap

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
        let tapInputStreams = tapBuffers.map { inputStreams[$0.index] }

        let outputStreams = Self.objects(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let usedStreams = tapInputStreams + outputStreams
        guard usedStreams.allSatisfy({ Self.isFloat32(Self.get($0, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())) })
        else { return abandon(.setup("not a 32-bit float stream")) }

        guard let plan = MufflePlan.make(
            tapBuffers: tapBuffers,
            outputChannels: Self.bufferChannels(aggregate, scope: kAudioObjectPropertyScopeOutput),
            targets: layout.targets
        ) else { return abandon(.setup("the tap's channels don't fit the output")) }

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
            processor: MuffleProcessor(
                tuning: tuning,
                sampleRate: rate,
                progress: progress,
                muffled: muffled,
                channels: plan.routes.count
            ),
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
        live.selfCheckDue = live.lastRenderSeenAt + MuffleCapture.selfCheckDelay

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
        listen(live, system, kAudioHardwarePropertyProcessObjectList) { [weak self, weak live] in
            guard let self, let live else { return }
            self.handleProcessListChange(live)
        }
        listen(live, aggregate, kAudioDevicePropertyDeviceIsAlive) { [weak self] in
            guard Self.get(aggregate, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 1 else { return }
            self?.scheduleRebuild()
        }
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

    private func anotherProcessIsPlaying(_ live: Live) -> Bool {
        let processes = Self.processes().map { process in
            var process = process
            process.isRunningOutput = Self.get(process.object, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1
            if process.isRunningOutput {
                process.outputDevices = Self.objects(process.object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            }
            return process
        }
        return MuffleWatchdog.anotherProcessIsPlaying(processes, own: live.ownProcess, tappedDevice: live.output)
    }

    /// Acts only when a new process object carries Logic's bundle ID; any other app starting or stopping is ignored.
    private func handleProcessListChange(_ live: Live) {
        let objects = Self.objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        let known = live.knownProcesses
        live.knownProcesses = Set(objects)
        guard !live.secondLogic,
            objects.contains(where: { !known.contains($0) && Self.string($0, kAudioProcessPropertyBundleID) == MuffleLogic.bundleID })
        else { return }
        let current = Self.processes(objects).map { process in
            var process = process
            if process.isLogic, let pid = Self.get(process.object, kAudioProcessPropertyPID, pid_t(0)), pid > 0 {
                process.isLogicApp = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == MuffleLogic.bundleID
            }
            return process
        }
        let fresh = current.filter { $0.isLogic && !known.contains($0.object) }
            .map { "\($0.object)\($0.isLogicApp ? " (app)" : " (not the app)")" }.joined(separator: ", ")
        guard MuffleLogic.needsRebuild(known: known, current: current) else {
            logger.notice("Muffle: Logic Pro process object \(fresh, privacy: .public) appeared; no rebuild")
            return
        }
        live.secondLogic = true
        logger.notice("Muffle: a second Logic Pro started while another runs; rebuilding to leave it out")
        scheduleRebuild()
    }

    /// What Muffle taps: the output's own stream (or a mixdown), excluding the given process objects, and on macOS 26
    /// Logic by bundle ID, so Core Audio leaves Logic out when it launches later or relaunches. No tap is created here.
    static func tapDescription(layout: MuffleTapLayout, deviceUID: String, excluding processes: [AudioObjectID]) -> CATapDescription {
        let description = switch layout {
        case .stream(let index, _, _): CATapDescription(excludingProcesses: processes, deviceUID: deviceUID, stream: UInt(index))
        case .stereoMixdown: CATapDescription(stereoGlobalTapButExcludeProcesses: processes)
        case .monoMixdown: CATapDescription(monoGlobalTapButExcludeProcesses: processes)
        }
        description.name = "VoiceInk Muffle"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        if #available(macOS 26, *) {
            description.bundleIDs = [MuffleLogic.bundleID]
            description.isProcessRestoreEnabled = true
        }
        return description
    }

    /// A tap whose format can't be read or whose channel count isn't the expected one is destroyed.
    private static func makeTap(
        _ description: CATapDescription, channels: Int
    ) -> Result<(AudioObjectID, AudioStreamBasicDescription), MuffleFailure> {
        var tap = AudioObjectID(kAudioObjectUnknown)
        let made = AudioHardwareCreateProcessTap(description, &tap)
        guard made == noErr, tap != kAudioObjectUnknown else { return .failure(.setup("tap \(made)")) }
        guard let format = tapFormat(tap) else {
            AudioHardwareDestroyProcessTap(tap)
            return .failure(.setup("tap format unreadable"))
        }
        guard Int(format.mChannelsPerFrame) == channels else {
            AudioHardwareDestroyProcessTap(tap)
            return .failure(.setup("tap has \(format.mChannelsPerFrame) channels, expected \(channels)"))
        }
        return .success((tap, format))
    }

    /// Every process object with its bundle ID.
    private static func processes(_ objects: [AudioObjectID]? = nil) -> [MuffleProcess] {
        (objects ?? Self.objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)).map {
            MuffleProcess(object: $0, bundleID: string($0, kAudioProcessPropertyBundleID))
        }
    }

    // MARK: - Core Audio helpers

    static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T: BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ initial: T
    ) -> T? {
        var address = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func objects(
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

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func ownProcessObject() -> AudioObjectID? {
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
