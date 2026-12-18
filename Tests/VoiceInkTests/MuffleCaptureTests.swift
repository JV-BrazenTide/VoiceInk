import XCTest
@testable import VoiceInk

final class MuffleCaptureTests: XCTestCase {
    private let own: UInt32 = 202
    private let replayd = MuffleCapturer(object: 184, name: "ScreenCaptureKit (replayd)")

    func testVoiceInksOwnObjectNeverCounts() {
        var watch = MuffleCaptureWatch()
        let mine = MuffleCapturer(object: own, name: "com.jvbrazentide.VoiceInkLocal")
        for tick in 0...50 {
            XCTAssertNil(watch.poll(at: Double(tick) / 10, own: own, read: { _ in [mine] }))
        }
        XCTAssertNil(watch.capturer)

        XCTAssertEqual(watch.poll(at: 5.1, own: own, read: { _ in [mine, self.replayd] }), .drop("ScreenCaptureKit (replayd)"))
    }

    func testReplaydIsReadEveryPollAndEverythingElseEverySecond() {
        var watch = MuffleCaptureWatch()
        var fullAt: [Int] = []
        for tick in 0...30 {
            _ = watch.poll(at: Double(tick) / 10, own: own, read: { full in
                if full { fullAt.append(tick) }
                return []
            })
        }
        XCTAssertEqual(fullAt, [0, 10, 20, 30])

        // A process-list change reads everything at once, and the next full read is a second after that.
        fullAt = []
        _ = watch.poll(at: 3.15, own: own, forceFull: true, read: { full in
            if full { fullAt.append(315) }
            return []
        })
        _ = watch.poll(at: 4.0, own: own, read: { full in
            if full { fullAt.append(400) }
            return []
        })
        XCTAssertEqual(fullAt, [315])
    }

    func testReconnectsOnlyAfterTwoSecondsOff() {
        var watch = MuffleCaptureWatch()
        let recorder = MuffleCapturer(object: 300, name: "com.example.recorder")
        XCTAssertEqual(watch.poll(at: 0, own: own, read: { _ in [recorder] }), .drop("com.example.recorder"))
        XCTAssertNil(watch.poll(at: 0.1, own: own, read: { _ in [recorder] }), "one drop per capture")

        // Off for 1.9 s, then on again: still down.
        for tick in 2...20 {
            XCTAssertNil(watch.poll(at: Double(tick) / 10, own: own, read: { _ in [] }))
        }
        XCTAssertNil(watch.poll(at: 2.1, own: own, read: { _ in [recorder] }))
        XCTAssertEqual(watch.capturer, "com.example.recorder")

        // Off for 2 s: up.
        for tick in 22...40 {
            XCTAssertNil(watch.poll(at: Double(tick) / 10, own: own, read: { _ in [] }))
        }
        XCTAssertEqual(watch.poll(at: 4.11, own: own, read: { _ in [] }), .resume)
        XCTAssertNil(watch.capturer)
        XCTAssertNil(watch.poll(at: 4.2, own: own, read: { _ in [] }))
    }

    func testEveryCapturerIsNamed() {
        var watch = MuffleCaptureWatch()
        let obs = MuffleCapturer(object: 310, name: "com.obsproject.obs-studio")
        XCTAssertEqual(
            watch.poll(at: 0, own: own, read: { _ in [obs, self.replayd] }),
            .drop("com.obsproject.obs-studio, ScreenCaptureKit (replayd)")
        )
    }
}
