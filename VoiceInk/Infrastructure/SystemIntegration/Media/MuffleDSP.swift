import Foundation

// Muffle's sound: one progress value from 0 (clear) to 1 (muffled) drives a 24 dB/octave low-pass and a volume dip.
// No Core Audio here; MuffleTapEngine feeds it the IO proc's buffers through MuffleBufferList.

struct MuffleTuning: Equatable {
    var cutoffHz: Double
    var dipDB: Double
    var fadeInMs: Double
    var fadeOutMs: Double

    static let defaults = MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 320, fadeOutMs: 450)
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

/// Hidden diagnostic probes, read on every engagement so `defaults write` takes effect without relaunching.
struct MuffleProbes: Equatable {
    static let noCrossfadeKey = "muffleProbeNoCrossfade"
    static let overlapHandoverKey = "muffleProbeOverlapHandover"

    static let off = MuffleProbes()

    var noCrossfade: Bool
    var overlapHandover: Bool

    init(noCrossfade: Bool = false, overlapHandover: Bool = false) {
        self.noCrossfade = noCrossfade
        self.overlapHandover = overlapHandover
    }

    init(defaults: UserDefaults) {
        noCrossfade = defaults.bool(forKey: Self.noCrossfadeKey)
        overlapHandover = defaults.bool(forKey: Self.overlapHandoverKey)
    }
}

/// Short linear output gain ramp used by Probe B (`muffleProbeOverlapHandover`) to overlap start and end handovers.
struct MuffleHandoverRamp: Equatable {
    static let durationSeconds = 0.015

    enum Target: Equatable {
        case full
        case silent
    }

    let isEnabled: Bool
    let totalSteps: Int
    private(set) var stepIndex: Int
    var target: Target

    static let disabled = MuffleHandoverRamp(enabled: false, sampleRate: 48_000)

    init(enabled: Bool, sampleRate: Double, target: Target = .full) {
        isEnabled = enabled
        totalSteps = max(1, Int((Self.durationSeconds * sampleRate).rounded()))
        stepIndex = enabled ? 0 : totalSteps
        self.target = target
    }

    var gain: Double {
        guard isEnabled else { return 1 }
        return Double(stepIndex) / Double(totalSteps)
    }

    var isAtFull: Bool { !isEnabled || stepIndex >= totalSteps }
    var isAtSilence: Bool { isEnabled && stepIndex <= 0 }

    mutating func step() -> Double {
        guard isEnabled else { return 1 }
        switch target {
        case .full:
            if stepIndex < totalSteps { stepIndex += 1 }
        case .silent:
            if stepIndex > 0 { stepIndex -= 1 }
        }
        return Double(stepIndex) / Double(totalSteps)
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

    static func wet(eased u: Double, noCrossfade: Bool = false) -> Double {
        if noCrossfade { return u > 0 ? 1 : 0 }
        return min(1, u / crossfadeEnd)
    }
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
    private let noCrossfade: Bool
    private var handoverRamp: MuffleHandoverRamp

    init(
        tuning: MuffleTuning,
        sampleRate: Double,
        progress: Double = 0,
        muffled: Bool = false,
        probes: MuffleProbes = .off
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
        noCrossfade = probes.noCrossfade
        handoverRamp = MuffleHandoverRamp(enabled: probes.overlapHandover, sampleRate: sampleRate)
    }

    var progress: Double { envelope.progress }

    var muffled: Bool {
        get { envelope.muffled }
        set { envelope.muffled = newValue }
    }

    var handoverGain: Double { handoverRamp.gain }

    var handoverTarget: MuffleHandoverRamp.Target {
        get { handoverRamp.target }
        set { handoverRamp.target = newValue }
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
            wet = (noCrossfade && p > 0) ? 1 : MuffleCurve.wet(eased: u, noCrossfade: noCrossfade)
        }
        // The filters run even when bypassed, so their state is warm when the fade starts.
        let fl = left.process(Double(l), coefficients)
        let fr = right.process(Double(r), coefficients)
        let outL: Float
        let outR: Float
        if p == 0 {
            outL = l
            outR = r
        } else {
            let dry = 1 - wet
            outL = Float(gain * (Double(l) * dry + fl * wet))
            outR = Float(gain * (Double(r) * dry + fr * wet))
        }
        guard handoverRamp.isEnabled else { return (outL, outR) }
        let h = Float(handoverRamp.step())
        return (outL * h, outR * h)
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

/// Fade-out deadline and IO-stall decisions for tearing down a tap when its IO proc stops being called.
enum MuffleFadeOut {
    static let marginSeconds = 0.5
    static let ioStallSeconds = 0.25

    static func deadline(releasedAt: TimeInterval, fadeOutMs: Double) -> TimeInterval {
        releasedAt + max(0, fadeOutMs) / 1000 + marginSeconds
    }

    static func shouldStop(wanted: Bool, progress: Double, now: TimeInterval, deadline: TimeInterval?) -> Bool {
        guard !wanted else { return false }
        if progress <= 0 { return true }
        if let deadline, now >= deadline { return true }
        return false
    }

    static func isIOStalled(now: TimeInterval, lastActivityAt: TimeInterval) -> Bool {
        now - lastActivityAt >= ioStallSeconds
    }
}

/// Action for a live tap when its IO stops abnormally or its output changes.
enum MuffleRebuildAction: Equatable {
    case none
    case remove
    case rebuild
}

/// Decides whether an abnormal IO stop or debounced output change rebuilds, removes the tap, or does nothing.
enum MuffleRebuild {
    static func action(
        hasLive: Bool,
        wanted: Bool,
        abnormalStop: Bool,
        signatureNeedsRebuild: () -> Bool = { false }
    ) -> MuffleRebuildAction {
        guard hasLive, abnormalStop || signatureNeedsRebuild() else { return .none }
        return wanted ? .rebuild : .remove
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
