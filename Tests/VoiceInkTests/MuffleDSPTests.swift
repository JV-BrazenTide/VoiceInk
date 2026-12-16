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

    // MARK: - Channel independence, high-frequency crossfade, live tuning, lifecycle rules

    func testLeftAndRightStayIndependentUnderFullMuffle() {
        let rate = 48_000.0
        let frames = Int(rate)
        let plan = MufflePlan.make(tapBuffers: [(0, 2)], outputChannels: [2], stereoPair: (1, 2))!

        // Left gets 100 Hz, right gets silence: right output must remain bit-exact zero.
        var silentRightIn = [Float](repeating: 0, count: frames * 2)
        for n in 0..<frames {
            silentRightIn[n * 2] = Float(sin(2 * .pi * 100 * Double(n) / rate))
        }
        var proc1 = MuffleProcessor(tuning: .defaults, sampleRate: rate, progress: 1, muffled: true)
        let out1 = TestBuffers([[Float](repeating: 9, count: frames * 2)])
        _ = proc1.render(input: TestBuffers([silentRightIn]), output: out1, plan: plan)
        let rendered1 = out1.values(0)
        var maxAbsRight: Float = 0
        var sumInL = 0.0, sumOutL = 0.0
        for n in 0..<frames {
            maxAbsRight = max(maxAbsRight, abs(rendered1[n * 2 + 1]))
            if n >= frames / 2 {
                let x = Double(silentRightIn[n * 2])
                let y = Double(rendered1[n * 2])
                sumInL += x * x
                sumOutL += y * y
            }
        }
        XCTAssertEqual(maxAbsRight, 0)
        XCTAssertEqual(10 * log10(sumOutL / sumInL), -10, accuracy: 1)

        // Left gets 100 Hz, right gets 4 kHz: each channel must match an isolated processor bit-for-bit.
        var dualIn = [Float](repeating: 0, count: frames * 2)
        for n in 0..<frames {
            dualIn[n * 2] = Float(sin(2 * .pi * 100 * Double(n) / rate))
            dualIn[n * 2 + 1] = Float(sin(2 * .pi * 4_000 * Double(n) / rate))
        }
        var stereo = MuffleProcessor(tuning: .defaults, sampleRate: rate, progress: 1, muffled: true)
        var refLeft = MuffleProcessor(tuning: .defaults, sampleRate: rate, progress: 1, muffled: true)
        var refRight = MuffleProcessor(tuning: .defaults, sampleRate: rate, progress: 1, muffled: true)
        let dualOut = TestBuffers([[Float](repeating: 9, count: frames * 2)])
        _ = stereo.render(input: TestBuffers([dualIn]), output: dualOut, plan: plan)
        let renderedDual = dualOut.values(0)

        var sumInR = 0.0, sumOutR = 0.0
        sumInL = 0
        sumOutL = 0
        for n in 0..<frames {
            let xl = dualIn[n * 2]
            let xr = dualIn[n * 2 + 1]
            let (expectedL, _) = refLeft.next(xl, 0)
            let (_, expectedR) = refRight.next(0, xr)
            XCTAssertEqual(renderedDual[n * 2].bitPattern, expectedL.bitPattern)
            XCTAssertEqual(renderedDual[n * 2 + 1].bitPattern, expectedR.bitPattern)
            if n >= frames / 2 {
                sumInL += Double(xl * xl)
                sumOutL += Double(renderedDual[n * 2] * renderedDual[n * 2])
                sumInR += Double(xr * xr)
                sumOutR += Double(renderedDual[n * 2 + 1] * renderedDual[n * 2 + 1])
            }
        }
        XCTAssertEqual(10 * log10(sumOutL / sumInL), -10, accuracy: 1)
        XCTAssertLessThan(10 * log10(sumOutR / sumInR), -50)
    }

    func testFourKilohertzReversalThroughCrossfadeIsContinuous() {
        let rate = 48_000.0
        let w = 2 * .pi * 4_000 / rate
        let twoCosW = 2 * cos(w)
        var processor = MuffleProcessor(tuning: .defaults, sampleRate: rate, progress: 0, muffled: false)
        var n = 0
        var y1 = 0.0
        var y2 = 0.0
        var largestJump = 0.0

        func tick(measure: Bool) {
            let x = Float(0.5 * sin(w * Double(n)))
            let (y, _) = processor.next(x, x)
            let yd = Double(y)
            if measure {
                // For a continuous 4 kHz sinusoid, y[n] - 2*cos(w)*y[n-1] + y[n-2] == 0; a click spikes by its step height.
                largestJump = max(largestJump, abs(yd - twoCosW * y1 + y2))
            }
            y2 = y1
            y1 = yd
            n += 1
        }

        // Warm the filter at progress 0, just like live playback before a dictation begins.
        for _ in 0..<240 { tick(measure: false) }

        // Glide in past u = 0.08 (p ≈ 0.1818), then reverse all the way back to progress 0.
        processor.muffled = true
        while processor.progress < 0.25 { tick(measure: true) }
        processor.muffled = false
        while processor.progress > 0 { tick(measure: true) }
        for _ in 0..<24 { tick(measure: true) }

        // Glide in to mid-crossfade (p = 0.10, u ≈ 0.024), reverse down, then reverse up past u = 0.08.
        processor.muffled = true
        while processor.progress < 0.10 { tick(measure: true) }
        processor.muffled = false
        while processor.progress > 0.04 { tick(measure: true) }
        processor.muffled = true
        while processor.progress < 0.30 { tick(measure: true) }

        XCTAssertLessThan(largestJump, 0.02)
    }

    func testUpdatingTuningMidFadeOutTakesEffectSmoothly() {
        let rate = 48_000.0
        let initial = MuffleTuning(cutoffHz: 250, dipDB: -20, fadeInMs: 100, fadeOutMs: 100)
        let updated = MuffleTuning(cutoffHz: 1_000, dipDB: 0, fadeInMs: 500, fadeOutMs: 400)
        var processor = MuffleProcessor(tuning: initial, sampleRate: rate, progress: 1, muffled: false)

        var n = 0
        var previousOutput: Float = 0
        var largestJump: Float = 0
        func tick(measure: Bool) {
            let x = Float(0.5 * sin(2 * .pi * 100 * Double(n) / rate))
            let (y, _) = processor.next(x, x)
            if measure { largestJump = max(largestJump, abs(y - previousOutput)) }
            previousOutput = y
            n += 1
        }

        // Fade out to halfway so filter state is warm and progress > 0.
        while processor.progress > 0.5 { tick(measure: false) }
        let reversedFrom = processor.progress

        processor.updateTuning(updated)
        processor.muffled = true
        var stepsToFull = 0
        while processor.progress < 1 {
            tick(measure: true)
            stepsToFull += 1
        }

        let expectedSteps = ((1 - reversedFrom) * 0.500 * rate).rounded(.up)
        XCTAssertEqual(Double(stepsToFull), expectedSteps, accuracy: 2, "uses the new 500 ms fade-in")
        XCTAssertLessThan(largestJump, 0.02, "no audible jump across -20 dB to 0 dB / 250 Hz to 1000 Hz")
        XCTAssertEqual(processor.cutoffAndGain.cutoff, 1_000, accuracy: 1e-6)
        XCTAssertEqual(processor.cutoffAndGain.gain, 1.0, accuracy: 1e-6)

        // At progress 0, tuning updates snap immediately.
        var idle = MuffleProcessor(tuning: initial, sampleRate: rate, progress: 0, muffled: false)
        idle.updateTuning(updated)
        idle.muffled = true
        while idle.progress < 1 { _ = idle.next(0, 0) }
        XCTAssertEqual(idle.cutoffAndGain.cutoff, 1_000, accuracy: 1e-6)
        XCTAssertEqual(idle.cutoffAndGain.gain, 1.0, accuracy: 1e-6)
    }

    func testFadeOutDeadlineAndStallDecisions() {
        let deadline = MuffleFadeOut.deadline(releasedAt: 100.0, fadeOutMs: 450)
        XCTAssertEqual(deadline, 100.95, accuracy: 1e-12)

        XCTAssertFalse(MuffleFadeOut.shouldStop(wanted: true, progress: 0, now: 200, deadline: deadline))
        XCTAssertTrue(MuffleFadeOut.shouldStop(wanted: false, progress: 0, now: 100.1, deadline: deadline))
        XCTAssertFalse(MuffleFadeOut.shouldStop(wanted: false, progress: 0.4, now: 100.94, deadline: deadline))
        XCTAssertTrue(MuffleFadeOut.shouldStop(wanted: false, progress: 0.4, now: 100.95, deadline: deadline))
        XCTAssertTrue(MuffleFadeOut.shouldStop(wanted: false, progress: 0.4, now: 105.0, deadline: deadline))
        XCTAssertFalse(MuffleFadeOut.shouldStop(wanted: false, progress: 0.4, now: 105.0, deadline: nil))

        XCTAssertFalse(MuffleFadeOut.isIOStalled(now: 100.24, lastActivityAt: 100.0))
        XCTAssertTrue(MuffleFadeOut.isIOStalled(now: 100.25, lastActivityAt: 100.0))
    }

    func testOutputSignatureNeedsRebuildOnlyWhenSomethingChanged() {
        let running = MuffleOutputSignature(
            outputDeviceID: 42,
            nominalSampleRate: 48_000,
            outputChannelLayout: [2],
            preferredStereoLeft: 1,
            preferredStereoRight: 2,
            tapChannelCount: 2
        )
        XCTAssertFalse(MuffleOutputSignature.needsRebuild(
            running: running, current: running, outputAlive: true, aggregateAlive: true))
        XCTAssertTrue(MuffleOutputSignature.needsRebuild(
            running: running, current: running, outputAlive: false, aggregateAlive: true))
        XCTAssertTrue(MuffleOutputSignature.needsRebuild(
            running: running, current: running, outputAlive: true, aggregateAlive: false))
        XCTAssertTrue(MuffleOutputSignature.needsRebuild(
            running: running, current: nil, outputAlive: true, aggregateAlive: true))

        var differentDevice = running
        differentDevice.outputDeviceID = 99
        XCTAssertTrue(MuffleOutputSignature.needsRebuild(
            running: running, current: differentDevice, outputAlive: true, aggregateAlive: true))

        var differentRate = running
        differentRate.nominalSampleRate = 44_100
        XCTAssertTrue(MuffleOutputSignature.needsRebuild(
            running: running, current: differentRate, outputAlive: true, aggregateAlive: true))

        var differentLayout = running
        differentLayout.outputChannelLayout = [1, 1]
        XCTAssertTrue(MuffleOutputSignature.needsRebuild(
            running: running, current: differentLayout, outputAlive: true, aggregateAlive: true))

        var differentStereo = running
        differentStereo.preferredStereoLeft = 3
        differentStereo.preferredStereoRight = 4
        XCTAssertTrue(MuffleOutputSignature.needsRebuild(
            running: running, current: differentStereo, outputAlive: true, aggregateAlive: true))

        var differentTap = running
        differentTap.tapChannelCount = 1
        XCTAssertTrue(MuffleOutputSignature.needsRebuild(
            running: running, current: differentTap, outputAlive: true, aggregateAlive: true))
    }

    func testAbnormalIOStopRebuildsWhileWantedAndRemovesAfterRelease() {
        XCTAssertEqual(MuffleRebuild.action(hasLive: true, wanted: true, abnormalStop: true), .rebuild)
        XCTAssertEqual(MuffleRebuild.action(hasLive: true, wanted: false, abnormalStop: true), .remove)
        XCTAssertEqual(MuffleRebuild.action(hasLive: false, wanted: true, abnormalStop: true), .none)
        XCTAssertEqual(MuffleRebuild.action(hasLive: false, wanted: false, abnormalStop: true), .none)
    }

    func testAbnormalIOStopBypassesUnchangedOutputSignatureComparison() {
        let running = MuffleOutputSignature(
            outputDeviceID: 42,
            nominalSampleRate: 48_000,
            outputChannelLayout: [2],
            preferredStereoLeft: 1,
            preferredStereoRight: 2,
            tapChannelCount: 2
        )
        XCTAssertFalse(MuffleOutputSignature.needsRebuild(
            running: running, current: running, outputAlive: true, aggregateAlive: true))

        var compared = false
        let unchangedCheck: () -> Bool = {
            compared = true
            return MuffleOutputSignature.needsRebuild(
                running: running, current: running, outputAlive: true, aggregateAlive: true)
        }

        // Without an abnormal stop, an unchanged signature skips rebuild whether wanted or fading out.
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, wanted: true, abnormalStop: false, signatureNeedsRebuild: unchangedCheck),
            .none
        )
        XCTAssertTrue(compared)
        compared = false
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, wanted: false, abnormalStop: false, signatureNeedsRebuild: unchangedCheck),
            .none
        )
        XCTAssertTrue(compared)

        // With an abnormal stop, the no-change comparison is bypassed: rebuild while wanted, remove after release.
        compared = false
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, wanted: true, abnormalStop: true, signatureNeedsRebuild: unchangedCheck),
            .rebuild
        )
        XCTAssertFalse(compared, "abnormal stop must bypass the no-change comparison")
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, wanted: false, abnormalStop: true, signatureNeedsRebuild: unchangedCheck),
            .remove
        )
        XCTAssertFalse(compared, "abnormal stop after release also bypasses the no-change comparison")

        // When the signature actually changed, normal rebuild/remove still applies.
        var changed = running
        changed.outputDeviceID = 99
        let changedCheck: () -> Bool = {
            MuffleOutputSignature.needsRebuild(
                running: running, current: changed, outputAlive: true, aggregateAlive: true)
        }
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, wanted: true, abnormalStop: false, signatureNeedsRebuild: changedCheck),
            .rebuild
        )
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, wanted: false, abnormalStop: false, signatureNeedsRebuild: changedCheck),
            .remove
        )
    }

    // MARK: - Diagnostic probes (P1216-6)

    func testProbeANoCrossfadeWetValueAndProcessorOutput() {
        XCTAssertEqual(MuffleCurve.wet(eased: 0, noCrossfade: false), 0)
        XCTAssertEqual(MuffleCurve.wet(eased: 0.04, noCrossfade: false), 0.5, accuracy: 1e-12)
        XCTAssertEqual(MuffleCurve.wet(eased: 0.08, noCrossfade: false), 1)

        XCTAssertEqual(MuffleCurve.wet(eased: 0, noCrossfade: true), 0)
        XCTAssertEqual(MuffleCurve.wet(eased: 1e-6, noCrossfade: true), 1)
        XCTAssertEqual(MuffleCurve.wet(eased: 0.04, noCrossfade: true), 1)
        XCTAssertEqual(MuffleCurve.wet(eased: 0.08, noCrossfade: true), 1)
        XCTAssertEqual(MuffleCurve.wet(eased: 0.5, noCrossfade: true), 1)

        // At progress 0, Probe A still passes input bit-exact dry.
        let rate = 48_000.0
        var probeA = MuffleProcessor(
            tuning: .defaults, sampleRate: rate, progress: 0, muffled: false,
            probes: MuffleProbes(noCrossfade: true)
        )
        let (dryL, dryR) = probeA.next(0.75, -0.25)
        XCTAssertEqual(dryL.bitPattern, Float(0.75).bitPattern)
        XCTAssertEqual(dryR.bitPattern, Float(-0.25).bitPattern)

        // On the very first sample above progress 0 (far below crossfadeEnd 0.08), Probe A outputs 100% filtered.
        var filterRef = MuffleLowPass()
        let open = MuffleCurve.openCutoff(sampleRate: rate)
        let closed = MuffleCurve.closedCutoff(MuffleTuning.defaults.cutoffHz, sampleRate: rate)
        _ = filterRef.process(0.75, MuffleSVFCoefficients(cutoff: open, sampleRate: rate))

        probeA.muffled = true
        let (outL, _) = probeA.next(-0.5, 0.25)
        let u = MuffleCurve.eased(probeA.progress)
        XCTAssertLessThan(u, MuffleCurve.crossfadeEnd)
        let coeffs = MuffleSVFCoefficients(cutoff: MuffleCurve.cutoff(eased: u, open: open, closed: closed), sampleRate: rate)
        let expectedFiltered = Float(MuffleCurve.gain(eased: u, dipDB: MuffleTuning.defaults.dipDB) * filterRef.process(-0.5, coeffs))
        XCTAssertEqual(outL.bitPattern, expectedFiltered.bitPattern)

        // With both probes off, output is bit-for-bit identical to default MuffleProcessor across fade-in and fade-out.
        var baseline = MuffleProcessor(tuning: .defaults, sampleRate: rate, muffled: true)
        var probesOff = MuffleProcessor(tuning: .defaults, sampleRate: rate, muffled: true, probes: .off)
        var random = SeededRandom(seed: 42)
        for sample in 0..<24_000 {
            if sample == 16_000 {
                baseline.muffled = false
                probesOff.muffled = false
            }
            let l = random.nextSample()
            let r = random.nextSample()
            let a = baseline.next(l, r)
            let b = probesOff.next(l, r)
            XCTAssertEqual(a.0.bitPattern, b.0.bitPattern)
            XCTAssertEqual(a.1.bitPattern, b.1.bitPattern)
        }
    }

    func testProbeBHandoverRampMathAndProcessorGating() {
        var disabled = MuffleHandoverRamp.disabled
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertEqual(disabled.gain, 1)
        XCTAssertTrue(disabled.isAtFull)
        XCTAssertFalse(disabled.isAtSilence)
        disabled.target = .silent
        XCTAssertEqual(disabled.step(), 1)

        for rate in [44_100.0, 48_000.0] {
            var ramp = MuffleHandoverRamp(enabled: true, sampleRate: rate)
            XCTAssertTrue(ramp.isEnabled)
            XCTAssertEqual(ramp.gain, 0)
            XCTAssertFalse(ramp.isAtFull)
            XCTAssertTrue(ramp.isAtSilence)

            var previous = 0.0
            var steps = 0
            while !ramp.isAtFull {
                let g = ramp.step()
                XCTAssertGreaterThan(g, previous)
                XCTAssertLessThanOrEqual(g, 1)
                previous = g
                steps += 1
            }
            XCTAssertEqual(Double(steps), (MuffleHandoverRamp.durationSeconds * rate).rounded(), accuracy: 1, "fade in at \(rate)")
            XCTAssertEqual(ramp.step(), 1, "holds at 1")

            ramp.target = .silent
            steps = 0
            while !ramp.isAtSilence {
                let g = ramp.step()
                XCTAssertLessThan(g, previous)
                XCTAssertGreaterThanOrEqual(g, 0)
                previous = g
                steps += 1
            }
            XCTAssertEqual(Double(steps), (MuffleHandoverRamp.durationSeconds * rate).rounded(), accuracy: 1, "fade out at \(rate)")
            XCTAssertEqual(ramp.step(), 0, "holds at 0")
        }

        // Mid-ramp reversal from half gain smoothly ramps back to silence.
        var reverseRamp = MuffleHandoverRamp(enabled: true, sampleRate: 48_000)
        for _ in 0..<360 { _ = reverseRamp.step() }
        XCTAssertEqual(reverseRamp.gain, 0.5, accuracy: 1e-9)
        reverseRamp.target = .silent
        var reverseSteps = 0
        while !reverseRamp.isAtSilence {
            _ = reverseRamp.step()
            reverseSteps += 1
        }
        XCTAssertEqual(reverseSteps, 360)

        // End-to-end in MuffleProcessor: starts from near silence, reaches full after 15 ms, and fades dry signal at progress 0 to exact zero.
        let rate = 48_000.0
        var processor = MuffleProcessor(
            tuning: .defaults, sampleRate: rate, progress: 0, muffled: false,
            probes: MuffleProbes(overlapHandover: true)
        )
        let first = processor.next(1.0, -1.0)
        XCTAssertEqual(Double(first.0), 1.0 / 720.0, accuracy: 1e-5)
        XCTAssertEqual(Double(first.1), -1.0 / 720.0, accuracy: 1e-5)
        for _ in 1..<720 { _ = processor.next(1.0, -1.0) }
        XCTAssertEqual(processor.handoverGain, 1.0, accuracy: 1e-12)
        let full = processor.next(0.5, -0.25)
        XCTAssertEqual(full.0, 0.5, accuracy: 1e-6)
        XCTAssertEqual(full.1, -0.25, accuracy: 1e-6)

        // At progress == 0 (end of muffle fade-out), switching handoverTarget to .silent must still fade output to 0.
        XCTAssertEqual(processor.progress, 0)
        processor.handoverTarget = .silent
        var last = (Float(1), Float(1))
        for _ in 0..<720 { last = processor.next(0.5, -0.25) }
        XCTAssertEqual(processor.handoverGain, 0)
        XCTAssertEqual(last.0, 0)
        XCTAssertEqual(last.1, 0)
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
