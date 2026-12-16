import XCTest
@testable import VoiceInk

final class MuffleDSPTests: XCTestCase {
    // MARK: - Envelope and curve

    func testFadesTakeTheirDurationsAndStayInBounds() {
        for rate in [44_100.0, 48_000.0] {
            var envelope = MuffleEnvelope(tuning: .defaults, sampleRate: rate, muffled: true)
            var previous = 0.0
            var steps = 0
            while envelope.progress < 1 {
                let p = envelope.step()
                XCTAssertGreaterThan(p, previous)
                XCTAssertLessThanOrEqual(p, 1)
                previous = p
                steps += 1
            }
            XCTAssertEqual(Double(steps), (0.320 * rate).rounded(), accuracy: 1, "fade in at \(rate)")
            XCTAssertEqual(envelope.step(), 1, "holds at 1")

            envelope.muffled = false
            steps = 0
            while envelope.progress > 0 {
                let p = envelope.step()
                XCTAssertLessThan(p, previous)
                XCTAssertGreaterThanOrEqual(p, 0)
                previous = p
                steps += 1
            }
            XCTAssertEqual(Double(steps), (0.450 * rate).rounded(), accuracy: 1, "fade out at \(rate)")
            XCTAssertEqual(envelope.step(), 0, "holds at 0")
        }
    }

    func testCurveMidpointAndFlatEnds() {
        XCTAssertEqual(MuffleCurve.eased(0), 0)
        XCTAssertEqual(MuffleCurve.eased(1), 1, accuracy: 1e-12)
        XCTAssertEqual(MuffleCurve.eased(0.5), 0.5, accuracy: 1e-12)
        XCTAssertLessThan(MuffleCurve.eased(0.01), 0.00025)
        XCTAssertLessThan(1 - MuffleCurve.eased(0.99), 0.00025)

        XCTAssertEqual(MuffleCurve.cutoff(eased: 0.5, open: 18_000, closed: 350), (18_000.0 * 350).squareRoot(), accuracy: 0.01)
        XCTAssertEqual(MuffleCurve.cutoff(eased: 0.5, open: 18_000, closed: 350), 2509.98, accuracy: 0.01)
        XCTAssertEqual(20 * log10(MuffleCurve.gain(eased: 0.5, dipDB: -10)), -5, accuracy: 1e-9)
        XCTAssertEqual(MuffleCurve.wet(eased: 0.04), 0.5, accuracy: 1e-12)
        XCTAssertEqual(MuffleCurve.wet(eased: 0.5), 1)

        XCTAssertEqual(MuffleCurve.openCutoff(sampleRate: 48_000), 18_000)
        XCTAssertEqual(MuffleCurve.openCutoff(sampleRate: 16_000), 7_200)
        XCTAssertEqual(MuffleCurve.closedCutoff(1_000, sampleRate: 2_000), 800)
    }

    func testProgressZeroIsBitExact() {
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: 48_000)
        var random = SeededRandom(seed: 7)
        let input = (0..<9_600).map { _ in random.nextSample() }
        let (outputs, _) = run(&processor, interleavedStereo: input)
        XCTAssertEqual(outputs.map(\.bitPattern), input.map(\.bitPattern))
        XCTAssertEqual(processor.progress, 0)
    }

    // MARK: - Reversals

    func testMidFadeReversalsAreContinuous() {
        let rate = 48_000.0
        let inStep = 1 / (0.320 * rate)
        let outStep = 1 / (0.450 * rate)
        for stopAt in [0.25, 0.50, 0.75] {
            var processor = MuffleProcessor(tuning: .defaults, sampleRate: rate, muffled: true)
            var n = 0
            var previousProgress = 0.0
            var previousOutput: Float = 0
            var largestJump: Float = 0
            func tick() {
                let x = Float(0.5 * sin(2 * .pi * 100 * Double(n) / rate))
                let (y, _) = processor.next(x, x)
                if n > 0 { largestJump = max(largestJump, abs(y - previousOutput)) }
                previousOutput = y
                let p = processor.progress
                XCTAssertLessThanOrEqual(abs(p - previousProgress), max(inStep, outStep) + 1e-12)
                previousProgress = p
                n += 1
            }
            while processor.progress < stopAt { tick() }
            let reversedFrom = processor.progress
            processor.muffled = false
            var samplesBack = 0
            while processor.progress > 0 {
                tick()
                samplesBack += 1
            }
            XCTAssertEqual(Double(samplesBack), (reversedFrom / outStep).rounded(.up), accuracy: 1, "back from \(stopAt)")
            // A 0.5 amplitude 100 Hz sine moves at most 0.0066 a sample; a click would jump far more.
            XCTAssertLessThan(largestJump, 0.02, "stop at \(stopAt)")
        }
    }

    func testRemuffleDuringFadeOutReversesFromWhereItIs() {
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: 48_000, progress: 1, muffled: false)
        while processor.progress > 0.5 { _ = processor.next(0, 0) }
        let low = processor.progress
        processor.muffled = true
        _ = processor.next(0, 0)
        XCTAssertGreaterThan(processor.progress, low)
        XCTAssertEqual(processor.progress - low, 1 / (0.320 * 48_000), accuracy: 1e-12)
    }

    // MARK: - Filter

    func testFullMuffleAt48kPassesBassAndCutsTreble() {
        XCTAssertEqual(level(hz: 100, rate: 48_000, tuning: .defaults), -10, accuracy: 1, "100 Hz")
        XCTAssertLessThan(level(hz: 4_000, rate: 48_000, tuning: .defaults), -50, "4 kHz, more than 40 dB under the dip")
        // Two Q 0.7071 stages are each -3.01 dB at the cutoff.
        XCTAssertEqual(level(hz: 350, rate: 48_000, tuning: .defaults), -16.02, accuracy: 0.3, "350 Hz")
    }

    func testFastSweepsStayFiniteAndBoundedFrom8kTo192k() {
        let fast = MuffleTuning(cutoffHz: 250, dipDB: 0, fadeInMs: 100, fadeOutMs: 100)
        for rate in [8_000.0, 16_000, 24_000, 44_100, 48_000, 96_000, 192_000] {
            var processor = MuffleProcessor(tuning: fast, sampleRate: rate)
            var random = SeededRandom(seed: 11)
            let half = Int(0.12 * rate)
            var peak: Float = 0
            var allFinite = true
            for cycle in 0..<10 {
                processor.muffled = cycle % 2 == 0
                for _ in 0..<half {
                    let (l, r) = processor.next(random.nextSample(), random.nextSample())
                    allFinite = allFinite && l.isFinite && r.isFinite
                    peak = max(peak, abs(l), abs(r))
                }
            }
            XCTAssertTrue(allFinite, "\(rate)")
            XCTAssertLessThan(peak, 4, "\(rate)")
        }
    }

    // MARK: - Tuning

    func testTuningValuesReachEnvelopeAndFilter() {
        let tuning = MuffleTuning(cutoffHz: 700, dipDB: -4, fadeInMs: 500, fadeOutMs: 200)
        var envelope = MuffleEnvelope(tuning: tuning, sampleRate: 48_000, muffled: true)
        var steps = 0
        while envelope.progress < 1 { _ = envelope.step(); steps += 1 }
        XCTAssertEqual(Double(steps), 24_000, accuracy: 1)
        envelope.muffled = false
        steps = 0
        while envelope.progress > 0 { _ = envelope.step(); steps += 1 }
        XCTAssertEqual(Double(steps), 9_600, accuracy: 1)

        let processor = MuffleProcessor(tuning: tuning, sampleRate: 48_000, progress: 1, muffled: true)
        XCTAssertEqual(processor.cutoffAndGain.cutoff, 700, accuracy: 1e-9)
        XCTAssertEqual(processor.cutoffAndGain.gain, pow(10, -4.0 / 20), accuracy: 1e-12)
        XCTAssertEqual(level(hz: 700, rate: 48_000, tuning: tuning), -10.02, accuracy: 0.3)

        let open = MuffleProcessor(tuning: tuning, sampleRate: 48_000)
        XCTAssertEqual(open.cutoffAndGain.cutoff, 18_000, accuracy: 1e-9)
        XCTAssertEqual(open.cutoffAndGain.gain, 1)
    }

    func testTuningIsClampedToTheSliderRanges() {
        let wild = MuffleTuning(cutoffHz: 5_000, dipDB: -40, fadeInMs: 0, fadeOutMs: .nan).clamped
        XCTAssertEqual(wild, MuffleTuning(cutoffHz: 1_000, dipDB: -20, fadeInMs: 100, fadeOutMs: 100))
    }

    // MARK: - Buffer layouts

    func testInterleavedStereoInAndOut() {
        let plan = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [2], stereoPair: (1, 2))!
        let input = TestBuffers([[0.1, 0.2, 0.3, 0.4]])
        let output = TestBuffers([[9, 9, 9, 9]])
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: 48_000)
        let result = processor.render(input: input, output: output, plan: plan)
        XCTAssertEqual(result.frames, 2)
        XCTAssertEqual(output.values(0), [0.1, 0.2, 0.3, 0.4])
    }

    func testNonInterleavedStereoInAndOut() {
        let plan = MufflePlan.make(tapBuffers: [(0, 1), (1, 1)], outputChannels: [1, 1], stereoPair: (1, 2))!
        let input = TestBuffers([[0.1, 0.3], [0.2, 0.4]])
        let output = TestBuffers([[9, 9], [9, 9]])
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: 48_000)
        _ = processor.render(input: input, output: output, plan: plan)
        XCTAssertEqual(output.values(0), [0.1, 0.3])
        XCTAssertEqual(output.values(1), [0.2, 0.4])
    }

    func testMonoOutputGetsTheAverage() {
        let plan = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [1], stereoPair: nil)!
        XCTAssertNil(plan.outputRight)
        let input = TestBuffers([[0.2, 0.4, -0.5, 0.5]])
        let output = TestBuffers([[9, 9]])
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: 48_000)
        _ = processor.render(input: input, output: output, plan: plan)
        XCTAssertEqual(output.values(0)[0], 0.3, accuracy: 1e-7)
        XCTAssertEqual(output.values(0)[1], 0, accuracy: 1e-7)
    }

    func testFourChannelOutputUsesThePreferredPairAndZeroesTheRest() {
        let plan = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [4], stereoPair: (3, 4))!
        let input = TestBuffers([[0.1, 0.2, 0.3, 0.4]])
        let output = TestBuffers([[9, 9, 9, 9, 9, 9, 9, 9]])
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: 48_000)
        _ = processor.render(input: input, output: output, plan: plan)
        XCTAssertEqual(output.values(0), [0, 0, 0.1, 0.2, 0, 0, 0.3, 0.4])

        let split = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [2, 2], stereoPair: (3, 4))!
        XCTAssertEqual(split.outputLeft, MuffleSlot(buffer: 1, channel: 0, stride: 2))
        XCTAssertEqual(split.outputRight, MuffleSlot(buffer: 1, channel: 1, stride: 2))
    }

    func testOnlyTheTapsInputBuffersAreRead() {
        // Buffer 0 is the output device's own microphone; it must never reach the speakers.
        let plan = MufflePlan.make(tapBuffers: [(1, 2)], outputChannels: [2], stereoPair: (1, 2))!
        let input = TestBuffers([[0.9, 0.9], [0.1, 0.2, 0.3, 0.4]])
        let output = TestBuffers([[9, 9, 9, 9]])
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: 48_000)
        _ = processor.render(input: input, output: output, plan: plan)
        XCTAssertEqual(output.values(0), [0.1, 0.2, 0.3, 0.4])
    }

    func testPlanFallbacks() {
        let badPair = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [4], stereoPair: (5, 6))!
        XCTAssertEqual(badPair.outputLeft.channel, 0)
        XCTAssertEqual(badPair.outputRight?.channel, 1)
        let samePair = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [4], stereoPair: (2, 2))!
        XCTAssertEqual(samePair.outputRight?.channel, 1)
        let monoTap = MufflePlan.make(tapBuffers: [(0, 1)], outputChannels: [2], stereoPair: nil)!
        XCTAssertEqual(monoTap.inputLeft, monoTap.inputRight)
        XCTAssertNil(MufflePlan.make(tapBuffers: [], outputChannels: [2], stereoPair: nil))
        XCTAssertNil(MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [], stereoPair: nil))
        XCTAssertNil(MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [0], stereoPair: nil))
    }

    func testShortInputLeavesTheTailSilentAndSilenceIsReported() {
        let plan = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [2], stereoPair: nil)!
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: 48_000)
        let output = TestBuffers([[9, 9, 9, 9, 9, 9]])
        let short = processor.render(input: TestBuffers([[0.1, 0.2]]), output: output, plan: plan)
        XCTAssertEqual(short.frames, 3)
        XCTAssertFalse(short.inputSilent)
        XCTAssertEqual(output.values(0), [0.1, 0.2, 0, 0, 0, 0])

        let silent = processor.render(input: TestBuffers([[0, 0, 0, 0, 0, 0]]), output: output, plan: plan)
        XCTAssertTrue(silent.inputSilent)
        let missing = processor.render(input: TestBuffers([]), output: output, plan: plan)
        XCTAssertTrue(missing.inputSilent)
        XCTAssertEqual(output.values(0), [0, 0, 0, 0, 0, 0])
    }

    // MARK: - Helpers

    private func run(_ processor: inout MuffleProcessor, interleavedStereo input: [Float]) -> ([Float], Bool) {
        let plan = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [2], stereoPair: nil)!
        let inputs = TestBuffers([input])
        let outputs = TestBuffers([[Float](repeating: 0, count: input.count)])
        let result = processor.render(input: inputs, output: outputs, plan: plan)
        return (outputs.values(0), result.inputSilent)
    }

    /// Steady-state level in dB of a unit sine through a fully muffled processor.
    private func level(hz: Double, rate: Double, tuning: MuffleTuning) -> Double {
        var processor = MuffleProcessor(tuning: tuning, sampleRate: rate, progress: 1, muffled: true)
        let count = Int(rate)
        var sumIn = 0.0
        var sumOut = 0.0
        for n in 0..<count {
            let x = Float(sin(2 * .pi * hz * Double(n) / rate))
            let (y, _) = processor.next(x, x)
            if n >= count / 2 {
                sumIn += Double(x * x)
                sumOut += Double(y * y)
            }
        }
        return 10 * log10(sumOut / sumIn)
    }
}

/// Buffers made from arrays, for MuffleProcessor.render.
final class TestBuffers: MuffleBufferList {
    private let pointers: [UnsafeMutablePointer<Float>]
    private let counts: [Int]

    init(_ arrays: [[Float]]) {
        counts = arrays.map(\.count)
        pointers = arrays.map { array in
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: max(array.count, 1))
            pointer.initialize(from: array, count: array.count)
            return pointer
        }
    }

    deinit { pointers.forEach { $0.deallocate() } }

    var count: Int { pointers.count }
    func data(_ index: Int) -> UnsafeMutablePointer<Float>? { pointers[index] }
    func sampleCount(_ index: Int) -> Int { counts[index] }
    func values(_ index: Int) -> [Float] { Array(UnsafeBufferPointer(start: pointers[index], count: counts[index])) }
}

struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    /// Uniform in [-1, 1).
    mutating func nextSample() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(state >> 40) / Float(1 << 23) - 1
    }
}
