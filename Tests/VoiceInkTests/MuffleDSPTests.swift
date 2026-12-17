import XCTest
@testable import VoiceInk

final class MuffleDSPTests: XCTestCase {
    // MARK: - Envelope and curve

    func testFadesTakeTheirDurationsAndStayInBounds() {
        XCTAssertEqual(MuffleTuning.defaults, MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 300, fadeOutMs: 300))
        for (rate, expectedIn, expectedOut) in [(44_100.0, 13_230.0, 13_230.0), (48_000.0, 14_400.0, 14_400.0)] {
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
            XCTAssertEqual(Double(steps), expectedIn, accuracy: 1, "fade in at \(rate)")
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
            XCTAssertEqual(Double(steps), expectedOut, accuracy: 1, "fade out at \(rate)")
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
        let inStep = 1 / (0.300 * rate)
        let outStep = 1 / (0.300 * rate)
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
        XCTAssertEqual(processor.progress - low, 1 / (0.300 * 48_000), accuracy: 1e-12)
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

    func testDisconnectAfterGlideAndIOStallDecisions() {
        let deadline = MuffleDisconnect.deadline(requestedAt: 100.0, fadeOutMs: 450)
        XCTAssertEqual(deadline, 100.95, accuracy: 1e-12)

        XCTAssertTrue(MuffleDisconnect.shouldStop(progress: 0, now: 100.0, deadline: deadline, ioStalled: false))
        XCTAssertFalse(MuffleDisconnect.shouldStop(progress: 0.4, now: 100.94, deadline: deadline, ioStalled: false))
        XCTAssertTrue(MuffleDisconnect.shouldStop(progress: 0.4, now: 100.95, deadline: deadline, ioStalled: false))
        XCTAssertTrue(MuffleDisconnect.shouldStop(progress: 0.4, now: 105.0, deadline: deadline, ioStalled: false))
        XCTAssertTrue(MuffleDisconnect.shouldStop(progress: 0.4, now: 100.1, deadline: deadline, ioStalled: true))
        XCTAssertFalse(MuffleDisconnect.shouldStop(progress: 0.4, now: 105.0, deadline: nil, ioStalled: false))

        XCTAssertEqual(MuffleRebuild.ioStallSeconds, 0.5)
        XCTAssertFalse(MuffleRebuild.isIOStalled(now: 100.49, lastActivityAt: 100.0))
        XCTAssertTrue(MuffleRebuild.isIOStalled(now: 100.50, lastActivityAt: 100.0))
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

    func testForcedRebuildRebuildsWhileStayConnectedAndRemovesWhenDisconnecting() {
        XCTAssertEqual(MuffleRebuild.action(hasLive: true, stayConnected: true, forcedRebuild: true), .rebuild)
        XCTAssertEqual(MuffleRebuild.action(hasLive: true, stayConnected: false, forcedRebuild: true), .remove)
        XCTAssertEqual(MuffleRebuild.action(hasLive: false, stayConnected: true, forcedRebuild: true), .none)
        XCTAssertEqual(MuffleRebuild.action(hasLive: false, stayConnected: false, forcedRebuild: true), .none)
    }

    func testForcedRebuildBypassesUnchangedOutputSignatureComparison() {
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

        // Without an abnormal stop or IO stall, an unchanged signature skips rebuild.
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, stayConnected: true, forcedRebuild: false, signatureNeedsRebuild: unchangedCheck),
            .none
        )
        XCTAssertTrue(compared)
        compared = false
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, stayConnected: false, forcedRebuild: false, signatureNeedsRebuild: unchangedCheck),
            .none
        )
        XCTAssertTrue(compared)

        // With an abnormal stop or IO stall, the no-change comparison is bypassed.
        compared = false
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, stayConnected: true, forcedRebuild: true, signatureNeedsRebuild: unchangedCheck),
            .rebuild
        )
        XCTAssertFalse(compared, "forced rebuild must bypass the no-change comparison")
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, stayConnected: false, forcedRebuild: true, signatureNeedsRebuild: unchangedCheck),
            .remove
        )
        XCTAssertFalse(compared, "forced rebuild while disconnecting also bypasses the no-change comparison")

        // When the signature actually changed, rebuild while connected and remove while disconnecting.
        var changed = running
        changed.outputDeviceID = 99
        let changedCheck: () -> Bool = {
            MuffleOutputSignature.needsRebuild(
                running: running, current: changed, outputAlive: true, aggregateAlive: true)
        }
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, stayConnected: true, forcedRebuild: false, signatureNeedsRebuild: changedCheck),
            .rebuild
        )
        XCTAssertEqual(
            MuffleRebuild.action(hasLive: true, stayConnected: false, forcedRebuild: false, signatureNeedsRebuild: changedCheck),
            .remove
        )
    }

    func testRebuildCapAllowsThreeWithinSixtySecondsAndResets() {
        var window = MuffleRebuildWindow()
        XCTAssertEqual(window.limit, 3)
        XCTAssertEqual(window.windowSeconds, 60)

        XCTAssertTrue(window.recordRebuild(at: 10.0))
        XCTAssertTrue(window.recordRebuild(at: 25.0))
        XCTAssertTrue(window.recordRebuild(at: 40.0))
        XCTAssertEqual(window.timestamps, [10.0, 25.0, 40.0])

        // 4th rebuild within 60 seconds of the 1st (at t = 69.9, cutoff = 9.9) is rejected.
        XCTAssertFalse(window.recordRebuild(at: 69.9))
        XCTAssertEqual(window.timestamps, [10.0, 25.0, 40.0])

        // Exactly 60 seconds after the 1st rebuild (t = 70.0), the 1st expires and a new rebuild is allowed.
        XCTAssertTrue(window.recordRebuild(at: 70.0))
        XCTAssertEqual(window.timestamps, [25.0, 40.0, 70.0])

        // Another rebuild before t = 85.0 is rejected, and at t = 85.0 is allowed again.
        XCTAssertFalse(window.recordRebuild(at: 84.9))
        XCTAssertTrue(window.recordRebuild(at: 85.0))
        XCTAssertEqual(window.timestamps, [40.0, 70.0, 85.0])

        // Reset (e.g., on the next dictation, Test, or Muffle toggle) restores the full 3-rebuild budget.
        window.reset()
        XCTAssertEqual(window.timestamps, [])
        XCTAssertTrue(window.recordRebuild(at: 85.1))
        XCTAssertTrue(window.recordRebuild(at: 85.2))
        XCTAssertTrue(window.recordRebuild(at: 85.3))
        XCTAssertFalse(window.recordRebuild(at: 85.4))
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

    // MARK: - Reconnect retries

    func testOnlySetupAndUnknownProcessFailuresRetryAndOnlyFromARebuildOrWake() {
        XCTAssertTrue(MuffleReconnect.isRetryable(.setup("tap 0")))
        XCTAssertTrue(MuffleReconnect.isRetryable(.ownProcessUnknown))
        XCTAssertFalse(MuffleReconnect.isRetryable(.permission))
        XCTAssertFalse(MuffleReconnect.isRetryable(.multiOutput))
        XCTAssertFalse(MuffleReconnect.isRetryable(.rebuildLimit))

        var reconnect = MuffleReconnect()
        XCTAssertEqual(reconnect.tryFailed(.permission, retriable: true, at: 5), .fail(.permission))
        XCTAssertEqual(reconnect.tryFailed(.multiOutput, retriable: true, at: 5), .fail(.multiOutput))
        XCTAssertEqual(reconnect.tryFailed(.setup("tap 0"), retriable: false, at: 5), .fail(.setup("tap 0")), "launch or toggle")
        XCTAssertFalse(reconnect.isRetrying)

        guard case .retry = reconnect.tryFailed(.setup("tap 0"), retriable: true, at: 5) else { return XCTFail() }
        XCTAssertEqual(reconnect.tryFailed(.permission, retriable: true, at: 5.4), .fail(.permission), "permission mid-retry shows at once")
        XCTAssertFalse(reconnect.isRetrying)
    }

    func testRetriesRunAtTheirOffsetsFromTheFirstFailureThenGiveUp() {
        XCTAssertEqual(MuffleReconnect.retryOffsets, [0.3, 0.8, 2.0])
        var reconnect = MuffleReconnect()
        let token = reconnect.token
        XCTAssertEqual(reconnect.tryFailed(.setup("tap 0"), retriable: true, at: 10), .retry(token: token, attempt: 1, at: 10.3))
        XCTAssertEqual(reconnect.tryFailed(.setup("tap 0"), retriable: true, at: 10.45), .retry(token: token, attempt: 2, at: 10.8))
        XCTAssertEqual(reconnect.tryFailed(.ownProcessUnknown, retriable: true, at: 10.95), .retry(token: token, attempt: 3, at: 12.0))
        XCTAssertTrue(reconnect.isCurrent(token))
        XCTAssertEqual(reconnect.tryFailed(.setup("tap 0"), retriable: true, at: 12.15), .fail(.setup("tap 0")))
        XCTAssertFalse(reconnect.isRetrying)
        XCTAssertFalse(reconnect.isCurrent(token))
        XCTAssertEqual(reconnect.attempt, 0)
    }

    func testRetriesDontCountTowardTheRebuildCap() {
        var reconnect = MuffleReconnect()
        XCTAssertTrue(reconnect.rebuildRequested(at: 0))
        for t in [0.2, 0.5, 1.0] {
            guard case .retry = reconnect.tryFailed(.setup("tap 0"), retriable: true, at: t) else { return XCTFail() }
        }
        XCTAssertEqual(reconnect.window.timestamps, [0], "one device change is one rebuild")
        XCTAssertTrue(reconnect.rebuildRequested(at: 3))
        XCTAssertTrue(reconnect.rebuildRequested(at: 4))
        XCTAssertFalse(reconnect.rebuildRequested(at: 5), "a fourth device change within 60 s still hits the cap")
    }

    func testANewDeviceChangeDuringRetriesStartsThemOver() {
        var reconnect = MuffleReconnect()
        XCTAssertTrue(reconnect.rebuildRequested(at: 0))
        _ = reconnect.tryFailed(.setup("tap 0"), retriable: true, at: 0.1)
        guard case .retry(let oldToken, 2, _) = reconnect.tryFailed(.setup("tap 0"), retriable: true, at: 0.5) else {
            return XCTFail()
        }

        XCTAssertTrue(reconnect.rebuildRequested(at: 1.0))
        XCTAssertFalse(reconnect.isCurrent(oldToken), "the old schedule's pending try no longer runs")
        XCTAssertEqual(
            reconnect.tryFailed(.setup("tap 0"), retriable: true, at: 1.2),
            .retry(token: reconnect.token, attempt: 1, at: 1.5),
            "the schedule restarts from the newest failure"
        )
    }

    func testTurningOffQuittingSleepingOrReconnectingStopsRetries() {
        // Off and sleep reach the engine as disconnect, quit as shutDown; both call stop(). A new connect calls reset().
        for stopRetries in [{ (r: inout MuffleReconnect) in r.stop() }, { (r: inout MuffleReconnect) in r.reset() }] {
            var reconnect = MuffleReconnect()
            XCTAssertTrue(reconnect.rebuildRequested(at: 0))
            guard case .retry(let token, _, _) = reconnect.tryFailed(.setup("tap 0"), retriable: true, at: 0.1) else {
                return XCTFail()
            }
            stopRetries(&reconnect)
            XCTAssertFalse(reconnect.isRetrying)
            XCTAssertFalse(reconnect.isCurrent(token))
        }
        var reconnect = MuffleReconnect()
        XCTAssertTrue(reconnect.rebuildRequested(at: 0))
        reconnect.reset()
        XCTAssertEqual(reconnect.window.timestamps, [], "a new connect gets a fresh rebuild budget")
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
