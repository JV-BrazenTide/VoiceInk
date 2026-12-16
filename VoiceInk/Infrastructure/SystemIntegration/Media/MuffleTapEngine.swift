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

/// Monotonic uptime in nanoseconds (commpage, no locks or ObjC); safe on the real-time IO thread.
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
    let handoverFadeOut = ManagedAtomic<Bool>(false)
    let handoverGainBits: ManagedAtomic<UInt64>

    // IO-proc timestamps (CLOCK_UPTIME_RAW ns; 0 = not yet recorded or already flushed).
    let firstIOCallNs = ManagedAtomic<UInt64>(0)
    let firstIOCallFrames = ManagedAtomic<Int>(0)
    let firstIOCallSilent = ManagedAtomic<Bool>(true)
    let firstNonZeroAudioNs = ManagedAtomic<UInt64>(0)
    let silentCallsBeforeAudio = ManagedAtomic<Int>(0)
    let progressAboveZeroNs = ManagedAtomic<UInt64>(0)
    let progressReachedOneNs = ManagedAtomic<UInt64>(0)
    let progressReachedZeroNs = ManagedAtomic<UInt64>(0)
    let handoverFadeInDoneNs = ManagedAtomic<UInt64>(0)
    let handoverFadeOutDoneNs = ManagedAtomic<UInt64>(0)

    // IO thread only (Core Audio never re-enters an IO proc concurrently).
    private var recordedFirstIO = false
    private var recordedFirstNonZero = false
    private var silentCallsCount = 0
    private var recordedAboveZero = false
    private var recordedHandoverFadeInDone = false
    private var recordedHandoverFadeOutDone = false

    private let pendingTuningAddress = ManagedAtomic<UInt>(0)
    // Setup queue only; freed in deinit strictly after AudioDeviceStop and AudioDeviceDestroyIOProcID.
    private var allocatedTunings: [UnsafeMutablePointer<MuffleTuning>] = []

    init(processor: MuffleProcessor, plan: MufflePlan) {
        self.processor = processor
        self.plan = plan
        muffled = ManagedAtomic(processor.muffled)
        progressBits = ManagedAtomic(processor.progress.bitPattern)
        handoverGainBits = ManagedAtomic(processor.handoverGain.bitPattern)
    }

    deinit {
        for pointer in allocatedTunings {
            pointer.deinitialize(count: 1)
            pointer.deallocate()
        }
    }

    var progress: Double { Double(bitPattern: progressBits.load(ordering: .relaxed)) }
    var handoverGain: Double { Double(bitPattern: handoverGainBits.load(ordering: .relaxed)) }

    /// Setup queue only: hands a new tuning to the IO proc without locks or audio-thread allocations.
    func updateTuning(_ tuning: MuffleTuning) {
        let pointer = UnsafeMutablePointer<MuffleTuning>.allocate(capacity: 1)
        pointer.initialize(to: tuning.clamped)
        allocatedTunings.append(pointer)
        pendingTuningAddress.store(UInt(bitPattern: pointer), ordering: .releasing)
    }

    func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        let nowNs = muffleNowNs()
        renderCalls.wrappingIncrement(ordering: .relaxed)
        let wantMuffled = muffled.load(ordering: .acquiring)
        if handoverFadeOut.load(ordering: .acquiring) {
            processor.handoverTarget = .silent
        }
        let bits = pendingTuningAddress.exchange(0, ordering: .acquiring)
        if bits != 0, let pointer = UnsafePointer<MuffleTuning>(bitPattern: bits) {
            processor.updateTuning(pointer.pointee)
        }
        let prevProgress = processor.progress
        let prevHandoverGain = processor.handoverGain
        processor.muffled = wantMuffled
        let result = processor.render(
            input: MuffleAudioBuffers(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))),
            output: MuffleAudioBuffers(UnsafeMutableAudioBufferListPointer(output)),
            plan: plan
        )
        let newProgress = processor.progress
        let newHandoverGain = processor.handoverGain
        progressBits.store(newProgress.bitPattern, ordering: .relaxed)
        handoverGainBits.store(newHandoverGain.bitPattern, ordering: .relaxed)

        if !recordedFirstIO {
            recordedFirstIO = true
            firstIOCallFrames.store(result.frames, ordering: .relaxed)
            firstIOCallSilent.store(result.inputSilent, ordering: .relaxed)
            firstIOCallNs.store(nowNs, ordering: .releasing)
        }
        if result.inputSilent {
            silentFrames.wrappingIncrement(by: result.frames, ordering: .relaxed)
            if !recordedFirstNonZero {
                silentCallsCount += 1
            }
        } else {
            silentFrames.store(0, ordering: .relaxed)
            if !sawNonZeroAudio.load(ordering: .relaxed) {
                sawNonZeroAudio.store(true, ordering: .relaxed)
            }
            if !recordedFirstNonZero {
                recordedFirstNonZero = true
                if silentCallsCount > 0 {
                    silentCallsBeforeAudio.store(silentCallsCount, ordering: .relaxed)
                    firstNonZeroAudioNs.store(nowNs, ordering: .releasing)
                }
            }
        }

        if (!recordedAboveZero && newProgress > 0) || (prevProgress == 0 && newProgress > 0) {
            recordedAboveZero = true
            progressAboveZeroNs.store(nowNs, ordering: .releasing)
        }
        if prevProgress < 1 && newProgress >= 1 {
            progressReachedOneNs.store(nowNs, ordering: .releasing)
        }
        if prevProgress > 0 && newProgress == 0 {
            progressReachedZeroNs.store(nowNs, ordering: .releasing)
        }
        if !recordedHandoverFadeInDone && prevHandoverGain < 1 && newHandoverGain >= 1 {
            recordedHandoverFadeInDone = true
            handoverFadeInDoneNs.store(nowNs, ordering: .releasing)
        }
        if processor.handoverTarget == .silent && !recordedHandoverFadeOutDone && newHandoverGain <= 0 {
            recordedHandoverFadeOutDone = true
            handoverFadeOutDoneNs.store(nowNs, ordering: .releasing)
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
    private static let probeBHandoverEndDeadlineSeconds = 0.25

    private let queue = DispatchQueue(label: "com.jvbrazentide.voiceinklocal.muffle", qos: .userInitiated)
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "Muffle")
    private var sleepObserver: NSObjectProtocol?

    // Setup queue only.
    private var wanted = false
    private var currentSessionID: UUID?
    private var rebuilds = 0
    private var rebuildGeneration = 0
    private var tuning = MuffleTuning.defaults
    private var probes = MuffleProbes.off
    private var live: Live?

    private final class Live {
        enum HandoverPhase {
            case none
            case rampingIn
            case muted
            case rampingOut
        }

        let ownProcess: AudioObjectID
        let output: AudioObjectID
        var tap = AudioObjectID(kAudioObjectUnknown)
        var tapDescription: CATapDescription?
        var tapInputStreams: [AudioObjectID] = []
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
        let probes: MuffleProbes
        var originNs: UInt64
        var handoverPhase: HandoverPhase
        var handoverEndDeadline: TimeInterval?
        var watchdogArmed = true
        var fadeOutDeadline: TimeInterval?
        var lastRenderCalls: UInt64 = 0
        var lastRenderSeenAt: TimeInterval
        var everRendered = false
        var ioStoppedAbnormally = false
        var timer: DispatchSourceTimer?
        var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

        init(
            ownProcess: AudioObjectID,
            output: AudioObjectID,
            tuning: MuffleTuning,
            probes: MuffleProbes,
            originNs: UInt64,
            now: TimeInterval
        ) {
            self.ownProcess = ownProcess
            self.output = output
            self.tuning = tuning
            self.probes = probes
            self.originNs = originNs
            self.handoverPhase = probes.overlapHandover ? .rampingIn : .none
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
            let originNs = muffleNowNs()
            let clamped = tuning.clamped
            let currentProbes = MuffleProbes(defaults: .standard)
            wanted = true
            rebuilds = 0
            currentSessionID = sessionID
            self.tuning = clamped
            self.probes = currentProbes
            if let live, let state = live.state,
                live.probes == currentProbes,
                isReusable(live, state: state, now: Self.now())
            {
                flushRenderTimingLogs(live, state: state)
                live.originNs = originNs
                live.fadeOutDeadline = nil
                if live.tuning != clamped {
                    live.tuning = clamped
                    state.updateTuning(clamped)
                }
                state.muffled.store(true, ordering: .releasing)
                logTiming(
                    "reused live tap (progress \(String(format: "%.3f", state.progress)), probes: noCrossfade=\(currentProbes.noCrossfade), overlapHandover=\(currentProbes.overlapHandover))",
                    at: originNs,
                    originNs: originNs
                )
                logLatencyInfo(for: live)
            } else {
                stopLive()
                start(progress: 0, originNs: originNs)
            }
        }
    }

    func release() {
        queue.async { [self] in
            wanted = false
            guard let live else { return }
            if let state = live.state {
                flushRenderTimingLogs(live, state: state)
            }
            logTiming("release", originNs: live.originNs)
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

    private static func elapsedMs(_ timestampNs: UInt64, since originNs: UInt64) -> String {
        let deltaNs = timestampNs >= originNs
            ? Double(timestampNs - originNs)
            : -Double(originNs - timestampNs)
        return String(format: "%.1f", deltaNs / 1_000_000)
    }

    private func logTiming(_ event: String, at timestampNs: UInt64 = muffleNowNs(), originNs: UInt64) {
        let ms = Self.elapsedMs(timestampNs, since: originNs)
        logger.notice("Muffle timing: +\(ms, privacy: .public) ms \(event, privacy: .public)")
    }

    private func flushRenderTimingLogs(_ live: Live, state: MuffleRenderState) {
        var events: [(UInt64, Int, String)] = []
        let firstIO = state.firstIOCallNs.exchange(0, ordering: .acquiring)
        if firstIO != 0 {
            let frames = state.firstIOCallFrames.load(ordering: .relaxed)
            let silent = state.firstIOCallSilent.load(ordering: .relaxed)
            events.append((firstIO, 0, "first IO proc call (frames \(frames), inputSilent \(silent))"))
        }
        let firstNonZero = state.firstNonZeroAudioNs.exchange(0, ordering: .acquiring)
        if firstNonZero != 0 {
            let silentCalls = state.silentCallsBeforeAudio.load(ordering: .relaxed)
            events.append((firstNonZero, 1, "first non-zero audio (after \(silentCalls) silent calls)"))
        }
        let aboveZero = state.progressAboveZeroNs.exchange(0, ordering: .acquiring)
        if aboveZero != 0 {
            events.append((aboveZero, 2, "progress first above 0"))
        }
        let handoverInDone = state.handoverFadeInDoneNs.exchange(0, ordering: .acquiring)
        if handoverInDone != 0 {
            events.append((handoverInDone, 3, "probeB fade-in ramp done"))
        }
        let reachedOne = state.progressReachedOneNs.exchange(0, ordering: .acquiring)
        if reachedOne != 0 {
            events.append((reachedOne, 4, "progress reaches 1"))
        }
        let reachedZero = state.progressReachedZeroNs.exchange(0, ordering: .acquiring)
        if reachedZero != 0 {
            events.append((reachedZero, 5, "progress reaches 0"))
        }
        let handoverOutDone = state.handoverFadeOutDoneNs.exchange(0, ordering: .acquiring)
        if handoverOutDone != 0 {
            events.append((handoverOutDone, 6, "probeB fade-out ramp done"))
        }
        events.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        for (timestampNs, _, message) in events {
            logTiming(message, at: timestampNs, originNs: live.originNs)
        }
    }

    private func logLatencyInfo(for live: Live) {
        func fmt(_ value: UInt32?) -> String { value.map(String.init) ?? "none" }
        func fmtStreams(_ streams: [AudioObjectID]) -> String {
            let values = streams.compactMap { Self.get($0, kAudioStreamPropertyLatency, UInt32(0)) }
            guard !values.isEmpty else { return "none" }
            return values.map(String.init).joined(separator: ",")
        }
        func bufferFrameSize(_ device: AudioObjectID) -> UInt32? {
            Self.get(device, kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeGlobal, UInt32(0))
                ?? Self.get(device, kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeOutput, UInt32(0))
        }

        let outLat = Self.get(live.output, kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput, UInt32(0))
        let outStreams = Self.objects(live.output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let outSafety = Self.get(live.output, kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput, UInt32(0))
        let outBuf = bufferFrameSize(live.output)

        let aggInLat = Self.get(live.aggregate, kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeInput, UInt32(0))
        let aggOutLat = Self.get(live.aggregate, kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput, UInt32(0))
        let aggOutStreams = Self.objects(live.aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let aggInSafety = Self.get(live.aggregate, kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeInput, UInt32(0))
        let aggOutSafety = Self.get(live.aggregate, kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput, UInt32(0))
        let aggBuf = bufferFrameSize(live.aggregate)

        let tapLat = Self.get(live.tap, kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeGlobal, UInt32(0))
        let subTapExtraLatencies = Self.objects(live.aggregate, kAudioAggregateDevicePropertySubTapList)
            .compactMap { Self.get($0, kAudioSubTapPropertyExtraLatency, Float64(0)) }
        let subTapExtraLat = subTapExtraLatencies.isEmpty
            ? "none"
            : subTapExtraLatencies.map { String(format: "%.1f", $0) }.joined(separator: ",")

        logger.notice(
            "Muffle latency: output(lat \(fmt(outLat), privacy: .public), streamLat \(fmtStreams(outStreams), privacy: .public), safety \(fmt(outSafety), privacy: .public), buf \(fmt(outBuf), privacy: .public)) aggregate(inLat \(fmt(aggInLat), privacy: .public), outLat \(fmt(aggOutLat), privacy: .public), outStreamLat \(fmtStreams(aggOutStreams), privacy: .public), inSafety \(fmt(aggInSafety), privacy: .public), outSafety \(fmt(aggOutSafety), privacy: .public), buf \(fmt(aggBuf), privacy: .public)) tap(lat \(fmt(tapLat), privacy: .public), streamLat \(fmtStreams(live.tapInputStreams), privacy: .public), subTapExtraLat \(subTapExtraLat, privacy: .public)) rate \(live.sampleRate, privacy: .public)"
        )
    }

    private func isReusable(_ live: Live, state: MuffleRenderState, now: TimeInterval) -> Bool {
        if live.ioStoppedAbnormally { return false }
        if live.handoverPhase == .rampingOut { return false }
        recordRenderActivity(live, state: state, now: now)
        if let deadline = live.fadeOutDeadline, now >= deadline { return false }
        if MuffleFadeOut.isIOStalled(now: now, lastActivityAt: live.lastRenderSeenAt) { return false }
        if Self.get(live.aggregate, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 1 { return false }
        if live.everRendered && Self.get(live.aggregate, kAudioDevicePropertyDeviceIsRunning, UInt32(0)) != 1 {
            return false
        }
        return true
    }

    private func start(progress: Double, originNs: UInt64) {
        switch build(progress: progress, originNs: originNs) {
        case .success(let built):
            live = built
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let interval = built.probes.overlapHandover ? 0.005 : 0.025
            timer.schedule(deadline: .now() + interval, repeating: interval)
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
        flushRenderTimingLogs(live, state: state)
        let now = Self.now()
        recordRenderActivity(live, state: state, now: now)

        switch live.handoverPhase {
        case .none:
            if MuffleFadeOut.shouldStop(wanted: wanted, progress: state.progress, now: now, deadline: live.fadeOutDeadline) {
                if state.progress > 0 {
                    logger.warning("Muffle: fade-out deadline reached with progress \(state.progress, privacy: .public); removing tap")
                }
                stopLive()
                return
            }
        case .rampingIn:
            if wanted, state.handoverGain >= 1 {
                if let description = live.tapDescription {
                    let status = Self.setTapMuteBehavior(live.tap, description: description, muteBehavior: .mutedWhenTapped)
                    logTiming("probeB tap muted (status \(status))", originNs: live.originNs)
                }
                live.handoverPhase = .muted
            } else if MuffleFadeOut.shouldStop(wanted: wanted, progress: state.progress, now: now, deadline: live.fadeOutDeadline) {
                if state.progress > 0 {
                    logger.warning("Muffle: fade-out deadline reached with progress \(state.progress, privacy: .public); removing tap")
                    stopLive()
                    return
                }
                live.handoverPhase = .rampingOut
                live.handoverEndDeadline = now + Self.probeBHandoverEndDeadlineSeconds
                state.handoverFadeOut.store(true, ordering: .releasing)
                logTiming("probeB end fade-out started (tap already unmuted)", originNs: live.originNs)
                return
            }
        case .muted:
            if MuffleFadeOut.shouldStop(wanted: wanted, progress: state.progress, now: now, deadline: live.fadeOutDeadline) {
                if state.progress > 0 {
                    logger.warning("Muffle: fade-out deadline reached with progress \(state.progress, privacy: .public); removing tap")
                    stopLive()
                    return
                }
                if let description = live.tapDescription {
                    let status = Self.setTapMuteBehavior(live.tap, description: description, muteBehavior: .unmuted)
                    logTiming("probeB tap unmuted (status \(status))", originNs: live.originNs)
                }
                live.handoverPhase = .rampingOut
                live.handoverEndDeadline = now + Self.probeBHandoverEndDeadlineSeconds
                state.handoverFadeOut.store(true, ordering: .releasing)
                return
            }
        case .rampingOut:
            let deadlineHit = live.handoverEndDeadline.map { now >= $0 } ?? false
            if state.handoverGain <= 0 || deadlineHit {
                if state.handoverGain > 0 {
                    logger.warning("Muffle: probeB handover fade-out deadline reached with gain \(state.handoverGain, privacy: .public); removing tap")
                }
                stopLive()
                return
            }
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
        if let state = live.state {
            flushRenderTimingLogs(live, state: state)
        }
        logTiming("teardown start", originNs: live.originNs)
        live.timer?.cancel()
        for (object, address, block) in live.listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }
        if let proc = live.proc {
            if live.procStarted {
                AudioDeviceStop(live.aggregate, proc)
                logTiming("AudioDeviceStop returned", originNs: live.originNs)
            }
            AudioDeviceDestroyIOProcID(live.aggregate, proc)
            logTiming("IO proc destroyed", originNs: live.originNs)
        }
        if live.aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(live.aggregate)
            logTiming("aggregate destroyed", originNs: live.originNs)
        }
        if live.tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(live.tap)
            logTiming("tap destroyed", originNs: live.originNs)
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
            let originNs = current.originNs
            let reason = current.ioStoppedAbnormally ? "after abnormal IO stop" : "on the new output"
            self.stopLive()
            guard self.rebuilds < Self.maxRebuilds else {
                self.fail(.rebuildLimit)
                return
            }
            self.rebuilds += 1
            self.logger.notice("Muffle: rebuilding \(reason, privacy: .public) at progress \(progress, privacy: .public)")
            self.start(progress: progress, originNs: originNs)
        }
    }

    // MARK: - Building

    private func build(progress: Double, originNs: UInt64) -> Result<Live, MuffleFailure> {
        logTiming(
            "build start (probes: noCrossfade=\(probes.noCrossfade), overlapHandover=\(probes.overlapHandover))",
            originNs: originNs
        )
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

        let live = Live(
            ownProcess: ownProcess,
            output: output,
            tuning: tuning,
            probes: probes,
            originNs: originNs,
            now: Self.now()
        )
        func abandon(_ failure: MuffleFailure) -> Result<Live, MuffleFailure> {
            destroy(live)
            return .failure(failure)
        }

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        description.name = "VoiceInk Muffle"
        description.isPrivate = true
        description.muteBehavior = probes.overlapHandover ? .unmuted : .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        let tapMade = AudioHardwareCreateProcessTap(description, &tap)
        guard tapMade == noErr, tap != kAudioObjectUnknown else { return abandon(.setup("tap \(tapMade)")) }
        live.tap = tap
        live.tapDescription = description
        logTiming("tap created", originNs: originNs)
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
        logTiming("aggregate created", originNs: originNs)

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
        live.tapInputStreams = tapBuffers.map { inputStreams[$0.index] }

        let outputStreams = Self.objects(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let usedStreams = live.tapInputStreams + outputStreams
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
            processor: MuffleProcessor(
                tuning: tuning,
                sampleRate: rate,
                progress: progress,
                muffled: wanted,
                probes: probes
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
        logTiming("AudioDeviceStart returned", originNs: originNs)
        logLatencyInfo(for: live)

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

    /// Updates a live tap's mute behavior via `kAudioTapPropertyDescription` (CoreAudio/AudioHardware.h).
    private static func setTapMuteBehavior(
        _ tap: AudioObjectID, description: CATapDescription, muteBehavior: CATapMuteBehavior
    ) -> OSStatus {
        description.muteBehavior = muteBehavior
        var address = address(kAudioTapPropertyDescription)
        var unmanaged = Unmanaged.passUnretained(description)
        return withExtendedLifetime(description) {
            withUnsafeMutablePointer(to: &unmanaged) {
                AudioObjectSetPropertyData(
                    tap, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), $0
                )
            }
        }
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
