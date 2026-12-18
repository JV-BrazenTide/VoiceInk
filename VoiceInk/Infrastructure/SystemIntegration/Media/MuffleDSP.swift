import Foundation

// Muffle's sound: one progress value from 0 (clear) to 1 (muffled) drives a 24 dB/octave low-pass and a volume dip.
// No Core Audio here; MuffleTapEngine feeds it the IO proc's buffers through MuffleBufferList.

struct MuffleTuning: Equatable {
    var cutoffHz: Double
    var dipDB: Double
    var fadeInMs: Double
    var fadeOutMs: Double

    static let defaults = MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 300, fadeOutMs: 300)
    static let cutoffRange: ClosedRange<Double> = 250...1000
    static let dipRange: ClosedRange<Double> = -20...0
    static let fadeRange: ClosedRange<Double> = 100...1000
    static let openCutoffHz = 18_000.0

    var clamped: MuffleTuning {
        func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
            value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : range.lowerBound
        }
        return MuffleTuning(
            cutoffHz: clamp(cutoffHz, Self.cutoffRange),
            dipDB: clamp(dipDB, Self.dipRange),
            fadeInMs: clamp(fadeInMs, Self.fadeRange),
            fadeOutMs: clamp(fadeOutMs, Self.fadeRange)
        )
    }
}

/// Linear progress, stepped once per sample toward the target, so a reversal starts from wherever it is.
struct MuffleEnvelope {
    private(set) var progress: Double
    var muffled: Bool
    private var inStep: Double
    private var outStep: Double

    init(tuning: MuffleTuning, sampleRate: Double, progress: Double = 0, muffled: Bool = false) {
        let tuning = tuning.clamped
        self.progress = min(max(progress, 0), 1)
        self.muffled = muffled
        inStep = 1 / max(tuning.fadeInMs / 1000 * sampleRate, 1)
        outStep = 1 / max(tuning.fadeOutMs / 1000 * sampleRate, 1)
    }

    mutating func updateDurations(tuning: MuffleTuning, sampleRate: Double) {
        let tuning = tuning.clamped
        inStep = 1 / max(tuning.fadeInMs / 1000 * sampleRate, 1)
        outStep = 1 / max(tuning.fadeOutMs / 1000 * sampleRate, 1)
    }

    mutating func step() -> Double {
        if muffled {
            if progress < 1 { progress = min(1, progress + inStep) }
        } else if progress > 0 {
            progress = max(0, progress - outStep)
        }
        return progress
    }
}

enum MuffleCurve {
    /// Below this eased value the filtered signal is crossfaded in from the dry one, where the cutoff is still above 13 kHz.
    static let crossfadeEnd = 0.08

    /// Cosine ease: zero slope at both ends.
    static func eased(_ progress: Double) -> Double { 0.5 - 0.5 * cos(.pi * progress) }

    static func openCutoff(sampleRate: Double) -> Double { min(MuffleTuning.openCutoffHz, 0.45 * sampleRate) }

    static func closedCutoff(_ hz: Double, sampleRate: Double) -> Double {
        min(hz, 0.40 * sampleRate, openCutoff(sampleRate: sampleRate))
    }

    /// Log-frequency glide: equal octaves per step.
    static func cutoff(eased u: Double, open: Double, closed: Double) -> Double { open * pow(closed / open, u) }

    static func gain(eased u: Double, dipDB: Double) -> Double { pow(10, dipDB * u / 20) }

    static func wet(eased u: Double) -> Double { min(1, u / crossfadeEnd) }
}

/// Topology-preserving-transform state-variable low-pass (Simper), stable under per-sample cutoff changes.
struct MuffleSVFCoefficients {
    let a1: Double
    let a2: Double
    let a3: Double

    init(cutoff: Double, sampleRate: Double) {
        let g = tan(.pi * cutoff / sampleRate)
        let k = 2.0.squareRoot()  // 1/Q with Q = 0.7071
        a1 = 1 / (1 + g * (g + k))
        a2 = g * a1
        a3 = g * a2
    }
}

struct MuffleSVF {
    private var ic1 = 0.0
    private var ic2 = 0.0

    mutating func process(_ x: Double, _ c: MuffleSVFCoefficients) -> Double {
        let v3 = x - ic2
        let v1 = c.a1 * ic1 + c.a2 * v3
        let v2 = ic2 + c.a2 * ic1 + c.a3 * v3
        ic1 = 2 * v1 - ic1
        ic2 = 2 * v2 - ic2
        return v2
    }
}

/// Two cascaded stages: 24 dB per octave.
struct MuffleLowPass {
    private var first = MuffleSVF()
    private var second = MuffleSVF()

    mutating func process(_ x: Double, _ c: MuffleSVFCoefficients) -> Double {
        second.process(first.process(x, c), c)
    }
}

/// One channel's place in a buffer list: which buffer, which interleaved channel, and that buffer's channel count.
struct MuffleSlot: Equatable {
    var buffer: Int
    var channel: Int
    var stride: Int
}

/// Which tap Muffle makes on the default output.
enum MuffleTapLayout: Equatable {
    /// The output's own stream `index`, its channels written back to device channels `firstChannel...` (1-based), at unity.
    case stream(index: Int, firstChannel: Int, channels: Int)
    /// Fallback: a stereo mixdown written to the device's stereo pair. Core Audio scales it by 2 ÷ device channels.
    case stereoMixdown(left: Int, right: Int)
    /// Fallback for a mono output.
    case monoMixdown

    /// `streamCount`: the device's output streams. `bufferChannels`: its IO buffers' channel counts.
    /// `stereoPair`: its 1-based preferred channels. `byStream` false: the stream tap failed, so pick the mixdown.
    static func choose(
        streamCount: Int, bufferChannels: [Int], stereoPair: (Int, Int)?, byStream: Bool = true
    ) -> MuffleTapLayout? {
        let total = bufferChannels.reduce(0, +)
        guard total > 0 else { return nil }
        var pair = (1, 2)
        if let stereoPair, stereoPair.0 != stereoPair.1, (1...total).contains(stereoPair.0), (1...total).contains(stereoPair.1) {
            pair = stereoPair
        }
        // A non-interleaved stream has one buffer per channel, so buffers no longer name streams.
        if byStream, streamCount == bufferChannels.count {
            var first = 1
            for (index, channels) in bufferChannels.enumerated() {
                let range = first..<(first + channels)
                if total == 1 || (range.contains(pair.0) && range.contains(pair.1)) {
                    return .stream(index: index, firstChannel: first, channels: channels)
                }
                first += channels
            }
        }
        return total == 1 ? .monoMixdown : .stereoMixdown(left: pair.0, right: pair.1)
    }

    /// The 1-based device channel each tap channel is written to, in tap order.
    var targets: [Int] {
        switch self {
        case .stream(_, let first, let channels): Array(first..<(first + channels))
        case .stereoMixdown(let left, let right): [left, right]
        case .monoMixdown: [1]
        }
    }
}

/// Picks an output's tap layout and makes the tap, falling back from a failed stream tap to the mixdown.
enum MuffleTapChoice {
    /// `retryFollows`: whether a failure of this try will be retried. `note` is appended to the tap's log line.
    /// Nil when the output has no channels.
    static func make<Tap>(
        streamCount: Int,
        bufferChannels: [Int],
        stereoPair: (Int, Int)?,
        retryFollows: (MuffleFailure) -> Bool,
        make: (MuffleTapLayout) -> Result<Tap, MuffleFailure>
    ) -> (layout: MuffleTapLayout, tap: Result<Tap, MuffleFailure>, note: String)? {
        guard let layout = MuffleTapLayout.choose(streamCount: streamCount, bufferChannels: bufferChannels, stereoPair: stereoPair)
        else { return nil }
        guard case .stream = layout else {
            let note = " (no single output stream to tap: streams \(streamCount), buffers \(bufferChannels), pair \(String(describing: stereoPair)))"
            return (layout, make(layout), note)
        }
        let made = make(layout)
        // A doomed mixdown would cost another 1 s Core Audio wait, and a mixdown that works is 6 dB quieter on > 2 channels.
        guard case .failure(let failure) = made, !retryFollows(failure),
            let mixdown = MuffleTapLayout.choose(
                streamCount: streamCount, bufferChannels: bufferChannels, stereoPair: stereoPair, byStream: false)
        else { return (layout, made, "") }
        return (mixdown, make(mixdown), " (the stream tap failed: \(failure))")
    }
}

/// Where each tap channel is read and which output channel it is written to, one filter per route.
struct MufflePlan: Equatable, CustomStringConvertible {
    struct Route: Equatable {
        var input: MuffleSlot
        var output: MuffleSlot
    }

    var routes: [Route]

    /// `tapBuffers`: the input buffers that belong to the tap, by index, with their channel counts.
    /// `outputChannels`: every output buffer's channel count. `targets`: `MuffleTapLayout.targets`.
    static func make(tapBuffers: [(index: Int, channels: Int)], outputChannels: [Int], targets: [Int]) -> MufflePlan? {
        func slots(_ buffers: [(index: Int, channels: Int)]) -> [MuffleSlot] {
            buffers.flatMap { buffer in
                (0..<max(buffer.channels, 0)).map { MuffleSlot(buffer: buffer.index, channel: $0, stride: buffer.channels) }
            }
        }
        let inputs = slots(tapBuffers)
        let outputs = slots(outputChannels.enumerated().map { (index: $0.offset, channels: $0.element) })
        guard !inputs.isEmpty, inputs.count == targets.count, targets.allSatisfy({ (1...max(outputs.count, 1)).contains($0) }),
            !outputs.isEmpty, Set(targets).count == targets.count
        else { return nil }
        return MufflePlan(routes: zip(inputs, targets).map { Route(input: $0, output: outputs[$1 - 1]) })
    }

    var description: String {
        routes.map { "\($0.input.buffer).\($0.input.channel)/\($0.input.stride)>\($0.output.buffer).\($0.output.channel)/\($0.output.stride)" }
            .joined(separator: " ")
    }
}

/// A buffer list of 32-bit float samples, as an IO proc's AudioBufferList or a test's arrays.
protocol MuffleBufferList {
    var count: Int { get }
    func data(_ index: Int) -> UnsafeMutablePointer<Float>?
    /// Floats in the buffer, every interleaved channel counted.
    func sampleCount(_ index: Int) -> Int
}

struct MuffleProcessor {
    static let tuningRampSeconds = 0.02

    private var envelope: MuffleEnvelope
    private let sampleRate: Double
    private let open: Double
    private var closed: Double
    private var dipDB: Double
    private var targetClosed: Double
    private var targetDipDB: Double
    private var closedStepRatio = 1.0
    private var dipDBStep = 0.0
    private var tuningRampRemaining = 0
    /// One per tap channel, allocated here so the IO proc never allocates.
    private var filters: [MuffleLowPass]
    private var cachedProgress = -1.0
    private var coefficients: MuffleSVFCoefficients
    private var gain = 1.0
    private var wet = 0.0
    private var bypass = true

    init(
        tuning: MuffleTuning,
        sampleRate: Double,
        progress: Double = 0,
        muffled: Bool = false,
        channels: Int = 2
    ) {
        let tuning = tuning.clamped
        filters = Array(repeating: MuffleLowPass(), count: max(channels, 2))
        envelope = MuffleEnvelope(tuning: tuning, sampleRate: sampleRate, progress: progress, muffled: muffled)
        self.sampleRate = sampleRate
        open = MuffleCurve.openCutoff(sampleRate: sampleRate)
        closed = MuffleCurve.closedCutoff(tuning.cutoffHz, sampleRate: sampleRate)
        dipDB = tuning.dipDB
        targetClosed = closed
        targetDipDB = dipDB
        coefficients = MuffleSVFCoefficients(cutoff: open, sampleRate: sampleRate)
    }

    var progress: Double { envelope.progress }

    var muffled: Bool {
        get { envelope.muffled }
        set { envelope.muffled = newValue }
    }

    /// Updates tuning on a running processor without resetting filter state; ramps cutoff and dip over 20 ms
    /// when progress > 0 so changing sliders during a fade-out has no audible jump.
    mutating func updateTuning(_ newTuning: MuffleTuning) {
        let clamped = newTuning.clamped
        envelope.updateDurations(tuning: clamped, sampleRate: sampleRate)
        let newClosed = MuffleCurve.closedCutoff(clamped.cutoffHz, sampleRate: sampleRate)
        let newDipDB = clamped.dipDB
        targetClosed = newClosed
        targetDipDB = newDipDB
        if envelope.progress == 0 || (newClosed == closed && newDipDB == dipDB) {
            closed = newClosed
            dipDB = newDipDB
            tuningRampRemaining = 0
            cachedProgress = -1
        } else {
            let steps = max(1, Int((Self.tuningRampSeconds * sampleRate).rounded()))
            closedStepRatio = pow(newClosed / closed, 1.0 / Double(steps))
            dipDBStep = (newDipDB - dipDB) / Double(steps)
            tuningRampRemaining = steps
        }
    }

    /// The current cutoff and gain, for tests.
    var cutoffAndGain: (cutoff: Double, gain: Double) {
        let u = MuffleCurve.eased(envelope.progress)
        return (MuffleCurve.cutoff(eased: u, open: open, closed: closed), MuffleCurve.gain(eased: u, dipDB: dipDB))
    }

    /// Steps the shared glide one sample; then `process` each channel of that frame.
    mutating func advance() {
        let p = envelope.step()
        var tuningStepped = false
        if tuningRampRemaining > 0 {
            if p == 0 {
                closed = targetClosed
                dipDB = targetDipDB
                tuningRampRemaining = 0
            } else {
                tuningRampRemaining -= 1
                if tuningRampRemaining == 0 {
                    closed = targetClosed
                    dipDB = targetDipDB
                } else {
                    closed *= closedStepRatio
                    dipDB += dipDBStep
                }
            }
            tuningStepped = true
        }
        if p != cachedProgress || tuningStepped {
            cachedProgress = p
            let u = MuffleCurve.eased(p)
            coefficients = MuffleSVFCoefficients(
                cutoff: MuffleCurve.cutoff(eased: u, open: open, closed: closed), sampleRate: sampleRate)
            gain = MuffleCurve.gain(eased: u, dipDB: dipDB)
            wet = MuffleCurve.wet(eased: u)
        }
        bypass = p == 0
    }

    mutating func process(_ x: Float, channel: Int) -> Float {
        // The filters run even when bypassed, so their state is warm when the fade starts.
        let filtered = filters[channel].process(Double(x), coefficients)
        if bypass { return x }
        return Float(gain * (Double(x) * (1 - wet) + filtered * wet))
    }

    mutating func next(_ l: Float, _ r: Float) -> (Float, Float) {
        advance()
        return (process(l, channel: 0), process(r, channel: 1))
    }

    /// Zeroes every output buffer, then writes each processed tap channel into its route's output slot.
    /// Returns the frames written and whether every input sample was zero. Allocates nothing.
    mutating func render<I: MuffleBufferList, O: MuffleBufferList>(
        input: I, output: O, plan: MufflePlan
    ) -> (frames: Int, inputSilent: Bool) {
        for index in 0..<output.count {
            output.data(index)?.update(repeating: 0, count: output.sampleCount(index))
        }
        let routes = min(plan.routes.count, filters.count)
        guard routes > 0 else { return (0, true) }
        var frames = Int.max
        for route in plan.routes.prefix(routes) {
            guard route.output.buffer < output.count, output.data(route.output.buffer) != nil else { return (0, true) }
            frames = min(frames, output.sampleCount(route.output.buffer) / route.output.stride)
        }

        var silent = true
        for frame in 0..<frames {
            advance()
            for channel in 0..<routes {
                let route = plan.routes[channel]
                var x: Float = 0
                if route.input.buffer < input.count, let source = input.data(route.input.buffer),
                    frame < input.sampleCount(route.input.buffer) / route.input.stride
                {
                    x = source[frame * route.input.stride + route.input.channel]
                }
                if x != 0 { silent = false }
                output.data(route.output.buffer)![frame * route.output.stride + route.output.channel] = process(x, channel: channel)
            }
        }
        return (frames, silent)
    }
}

// MARK: - Engine lifecycle rules (no Core Audio)

/// Glide-completion teardown rules when Muffle is turned off during a fade.
enum MuffleDisconnect {
    static let marginSeconds = 0.5

    static func deadline(requestedAt: TimeInterval, fadeOutMs: Double) -> TimeInterval {
        requestedAt + max(0, fadeOutMs) / 1000 + marginSeconds
    }

    static func shouldStop(progress: Double, now: TimeInterval, deadline: TimeInterval?, ioStalled: Bool) -> Bool {
        if progress <= 0 || ioStalled { return true }
        if let deadline, now >= deadline { return true }
        return false
    }
}

/// Action for a live connection when its IO stops/stalls or its output changes.
enum MuffleRebuildAction: Equatable {
    case none
    case remove
    case rebuild
}

/// Decides whether an abnormal IO stop, stalled IO proc, or debounced output change rebuilds, removes, or skips.
enum MuffleRebuild {
    static let ioStallSeconds = 0.5

    static func isIOStalled(now: TimeInterval, lastActivityAt: TimeInterval) -> Bool {
        now - lastActivityAt >= ioStallSeconds
    }

    static func action(
        hasLive: Bool,
        stayConnected: Bool,
        forcedRebuild: Bool,
        signatureNeedsRebuild: () -> Bool = { false }
    ) -> MuffleRebuildAction {
        guard hasLive, forcedRebuild || signatureNeedsRebuild() else { return .none }
        return stayConnected ? .rebuild : .remove
    }
}

/// Sliding-window rebuild cap: allows at most `limit` rebuilds within `windowSeconds`.
struct MuffleRebuildWindow: Equatable {
    static let defaultLimit = 3
    static let defaultWindowSeconds: TimeInterval = 60

    let limit: Int
    let windowSeconds: TimeInterval
    private(set) var timestamps: [TimeInterval] = []

    init(limit: Int = defaultLimit, windowSeconds: TimeInterval = defaultWindowSeconds) {
        self.limit = limit
        self.windowSeconds = windowSeconds
    }

    /// Prunes rebuilds at or older than `now - windowSeconds`, then records `now` if under `limit`.
    mutating func recordRebuild(at now: TimeInterval) -> Bool {
        let cutoff = now - windowSeconds
        timestamps.removeAll { $0 <= cutoff }
        guard timestamps.count < limit else { return false }
        timestamps.append(now)
        return true
    }

    mutating func reset() {
        timestamps.removeAll()
    }
}

/// Rebuild cap plus retries of a connect or rebuild that fails while Core Audio is still setting up a device.
/// Retries don't count toward the cap.
struct MuffleReconnect {
    /// Seconds from the first failed try to each retry.
    static let retryOffsets: [TimeInterval] = [0.3, 0.8, 2.0]

    enum Decision: Equatable {
        case retry(token: Int, attempt: Int, at: TimeInterval)
        case fail(MuffleFailure)
    }

    private(set) var window = MuffleRebuildWindow()
    private(set) var token = 0
    private var firstFailureAt: TimeInterval?
    private(set) var attempt = 0

    static func isRetryable(_ failure: MuffleFailure) -> Bool {
        switch failure {
        case .setup, .ownProcessUnknown: true
        case .permission, .multiOutput, .rebuildLimit, .captureUndetectable: false
        }
    }

    var isRetrying: Bool { firstFailureAt != nil }

    /// A scheduled retry still runs only if nothing stopped or restarted the retries since.
    func isCurrent(_ token: Int) -> Bool { isRetrying && token == self.token }

    /// A device change, abnormal IO stop or stall: drops retries in progress; false past the cap.
    mutating func rebuildRequested(at now: TimeInterval) -> Bool {
        stop()
        return window.recordRebuild(at: now)
    }

    /// Whether `tryFailed` would retry this failure now: before the third retry has failed.
    func willRetry(_ failure: MuffleFailure) -> Bool {
        Self.isRetryable(failure) && attempt < Self.retryOffsets.count
    }

    /// A try failed: any connect, rebuild or retry.
    mutating func tryFailed(_ failure: MuffleFailure, at now: TimeInterval) -> Decision {
        guard willRetry(failure) else {
            stop()
            return .fail(failure)
        }
        let start = firstFailureAt ?? now
        firstFailureAt = start
        attempt += 1
        return .retry(token: token, attempt: attempt, at: start + Self.retryOffsets[attempt - 1])
    }

    /// A try succeeded, or Muffle was turned off, slept or quit: pending retries no longer run.
    mutating func stop() {
        token += 1
        firstFailureAt = nil
        attempt = 0
    }

    /// A new connect: a fresh rebuild budget and no retries.
    mutating func reset() {
        stop()
        window.reset()
    }
}

/// Snapshot of the output properties a running tap depends on, used to skip no-op rebuilds.
struct MuffleOutputSignature: Equatable {
    var outputDeviceID: UInt32
    var nominalSampleRate: Double
    var outputChannelLayout: [Int]
    var preferredStereoLeft: Int?
    var preferredStereoRight: Int?
    var tapChannelCount: Int

    static func needsRebuild(
        running: MuffleOutputSignature,
        current: MuffleOutputSignature?,
        outputAlive: Bool,
        aggregateAlive: Bool
    ) -> Bool {
        guard outputAlive, aggregateAlive, let current else { return true }
        return running != current
    }
}

/// One Core Audio process object, as far as Muffle's exclusion and watchdog rules need it.
struct MuffleProcess: Equatable {
    var object: UInt32
    var bundleID: String?
    /// Its PID is a running Logic app, not Apple's plug-in host that shares Logic's bundle ID.
    var isLogicApp = false
    var isRunningOutput = false
    var outputDevices: [UInt32] = []

    var isLogic: Bool { bundleID == MuffleLogic.bundleID }
}

/// Logic Pro plays straight to its output, never through Muffle.
enum MuffleLogic {
    static let bundleID = "com.apple.logic10"

    /// Every process object carrying Logic's bundle ID: Logic itself and its plug-in host.
    static func processObjects(_ processes: [MuffleProcess]) -> [UInt32] {
        processes.filter(\.isLogic).map(\.object)
    }

    /// Core Audio's restore list holds a bundle ID once, so a Logic app that starts while another runs isn't left out.
    static func needsRebuild(known: Set<UInt32>, current: [MuffleProcess]) -> Bool {
        let apps = current.filter { $0.isLogic && $0.isLogicApp }
        return apps.count >= 2 && apps.contains { !known.contains($0.object) }
    }
}

enum MuffleWatchdog {
    /// Only another app playing into the tapped device proves the tap should hear sound; Logic is never tapped.
    static func anotherProcessIsPlaying(_ processes: [MuffleProcess], own: UInt32, tappedDevice: UInt32) -> Bool {
        processes.contains {
            $0.object != own && !$0.isLogic && $0.isRunningOutput && $0.outputDevices.contains(tappedDevice)
        }
    }
}
