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

/// Where the tap's left and right are read and where the device's stereo pair (or single channel) is written.
struct MufflePlan: Equatable {
    var inputLeft: MuffleSlot
    var inputRight: MuffleSlot
    var outputLeft: MuffleSlot
    /// nil: a mono output, written the average of left and right.
    var outputRight: MuffleSlot?

    /// `tapBuffers`: the input buffers that belong to the tap, by index, with their channel counts.
    /// `outputChannels`: every output buffer's channel count. `stereoPair`: the device's 1-based preferred channels.
    static func make(tapBuffers: [(index: Int, channels: Int)], outputChannels: [Int], stereoPair: (Int, Int)?) -> MufflePlan? {
        var tapSlots: [MuffleSlot] = []
        for buffer in tapBuffers where buffer.channels > 0 {
            for channel in 0..<buffer.channels {
                tapSlots.append(MuffleSlot(buffer: buffer.index, channel: channel, stride: buffer.channels))
            }
        }
        guard let inputLeft = tapSlots.first else { return nil }
        let inputRight = tapSlots.count > 1 ? tapSlots[1] : inputLeft

        var outputSlots: [MuffleSlot] = []
        for (index, channels) in outputChannels.enumerated() where channels > 0 {
            for channel in 0..<channels {
                outputSlots.append(MuffleSlot(buffer: index, channel: channel, stride: channels))
            }
        }
        guard !outputSlots.isEmpty else { return nil }
        guard outputSlots.count > 1 else {
            return MufflePlan(inputLeft: inputLeft, inputRight: inputRight, outputLeft: outputSlots[0], outputRight: nil)
        }
        var pair = (1, 2)
        if let stereoPair, stereoPair.0 != stereoPair.1,
            (1...outputSlots.count).contains(stereoPair.0), (1...outputSlots.count).contains(stereoPair.1)
        {
            pair = stereoPair
        }
        return MufflePlan(
            inputLeft: inputLeft,
            inputRight: inputRight,
            outputLeft: outputSlots[pair.0 - 1],
            outputRight: outputSlots[pair.1 - 1]
        )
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
    private var left = MuffleLowPass()
    private var right = MuffleLowPass()
    private var cachedProgress = -1.0
    private var coefficients: MuffleSVFCoefficients
    private var gain = 1.0
    private var wet = 0.0

    init(
        tuning: MuffleTuning,
        sampleRate: Double,
        progress: Double = 0,
        muffled: Bool = false
    ) {
        let tuning = tuning.clamped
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

    mutating func next(_ l: Float, _ r: Float) -> (Float, Float) {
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
        // The filters run even when bypassed, so their state is warm when the fade starts.
        let fl = left.process(Double(l), coefficients)
        let fr = right.process(Double(r), coefficients)
        if p == 0 {
            return (l, r)
        }
        let dry = 1 - wet
        return (
            Float(gain * (Double(l) * dry + fl * wet)),
            Float(gain * (Double(r) * dry + fr * wet))
        )
    }

    /// Zeroes every output buffer, then writes the processed tap into the plan's slots.
    /// Returns the frames written and whether every input sample was zero. Allocates nothing.
    mutating func render<I: MuffleBufferList, O: MuffleBufferList>(
        input: I, output: O, plan: MufflePlan
    ) -> (frames: Int, inputSilent: Bool) {
        for index in 0..<output.count {
            output.data(index)?.update(repeating: 0, count: output.sampleCount(index))
        }
        guard plan.outputLeft.buffer < output.count, let outLeft = output.data(plan.outputLeft.buffer) else {
            return (0, true)
        }
        var frames = output.sampleCount(plan.outputLeft.buffer) / plan.outputLeft.stride
        var outRight: UnsafeMutablePointer<Float>?
        if let slot = plan.outputRight {
            guard slot.buffer < output.count, let pointer = output.data(slot.buffer) else { return (0, true) }
            outRight = pointer
            frames = min(frames, output.sampleCount(slot.buffer) / slot.stride)
        }

        func source(_ slot: MuffleSlot) -> (UnsafeMutablePointer<Float>, Int)? {
            guard slot.buffer < input.count, let pointer = input.data(slot.buffer) else { return nil }
            return (pointer, input.sampleCount(slot.buffer) / slot.stride)
        }
        let inLeft = source(plan.inputLeft)
        let inRight = source(plan.inputRight)

        var silent = true
        for frame in 0..<frames {
            var l: Float = 0
            var r: Float = 0
            if let inLeft, frame < inLeft.1 {
                l = inLeft.0[frame * plan.inputLeft.stride + plan.inputLeft.channel]
            }
            if let inRight, frame < inRight.1 {
                r = inRight.0[frame * plan.inputRight.stride + plan.inputRight.channel]
            }
            if l != 0 || r != 0 { silent = false }
            let (yl, yr) = next(l, r)
            if let outRight, let slot = plan.outputRight {
                outLeft[frame * plan.outputLeft.stride + plan.outputLeft.channel] = yl
                outRight[frame * slot.stride + slot.channel] = yr
            } else {
                outLeft[frame * plan.outputLeft.stride + plan.outputLeft.channel] = 0.5 * (yl + yr)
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

/// Rebuild cap plus retries of a reconnect that fails while Core Audio is still setting up a device. Only a rebuild
/// (device change, abnormal IO stop, stalled IO proc) or a wake reconnect retries; retries don't count toward the cap.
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
        case .permission, .multiOutput, .rebuildLimit: false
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

    /// A try failed. `retriable`: it was a rebuild, a wake reconnect, or a retry of one.
    mutating func tryFailed(_ failure: MuffleFailure, retriable: Bool, at now: TimeInterval) -> Decision {
        guard retriable, Self.isRetryable(failure), attempt < Self.retryOffsets.count else {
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
