import Combine
import XCTest
@testable import VoiceInk

@MainActor
final class MuffleAudioControllerTests: XCTestCase {
    private final class FakeEngine: MuffleEngine {
        var onFailure: ((MuffleFailure) -> Void)?
        var calls: [String] = []
        var tunings: [MuffleTuning] = []
        func engage(tuning: MuffleTuning) {
            calls.append("engage")
            tunings.append(tuning)
        }
        func release() { calls.append("release") }
        func shutDown() { calls.append("shutDown") }
    }

    private struct Rig {
        let controller: MuffleAudioController
        let engine: FakeEngine
        let mute: CurrentValueSubject<Bool, Never>
        let pause: CurrentValueSubject<Bool, Never>
        let notices: () -> [MuffleFailure]
    }

    /// A fixed suite, cleared first: a random name leaves a stray plist each run (P1108-9).
    private func freshDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: "MuffleAudioControllerTests")!
        defaults.removePersistentDomain(forName: "MuffleAudioControllerTests")
        return defaults
    }

    private func rig(
        defaults: UserDefaults? = nil, enabled: Bool = true, mute: Bool = false, pause: Bool = false, delay: Double = 0
    ) -> Rig {
        let defaults = defaults ?? freshDefaults()
        if enabled { defaults.set(true, forKey: MuffleAudioController.enabledKey) }
        let engine = FakeEngine()
        let muteSubject = CurrentValueSubject<Bool, Never>(mute)
        let pauseSubject = CurrentValueSubject<Bool, Never>(pause)
        var notices: [MuffleFailure] = []
        let controller = MuffleAudioController(
            engine: engine,
            defaults: defaults,
            siblings: [
                .init(isOn: muteSubject.eraseToAnyPublisher(), turnOff: { muteSubject.send(false) }),
                .init(isOn: pauseSubject.eraseToAnyPublisher(), turnOff: { pauseSubject.send(false) }),
            ],
            resumeDelay: { delay },
            notify: { notices.append($0) }
        )
        return Rig(controller: controller, engine: engine, mute: muteSubject, pause: pauseSubject, notices: { notices })
    }

    func testNothingHappensWhileMuffleIsOff() {
        let r = rig(enabled: false)
        r.controller.startMuffle(sessionID: UUID())
        r.controller.preview()
        XCTAssertEqual(r.engine.calls, [])
    }

    func testAStopForAnOlderSessionIsIgnored() {
        let r = rig()
        let a = UUID(), b = UUID()
        r.controller.startMuffle(sessionID: a)
        r.controller.startMuffle(sessionID: b)
        r.controller.stopMuffle(sessionID: a)
        XCTAssertEqual(r.engine.calls, ["engage", "engage"])
        r.controller.stopMuffle(sessionID: nil)
        XCTAssertEqual(r.engine.calls, ["engage", "engage"])
        r.controller.stopMuffle(sessionID: b)
        XCTAssertEqual(r.engine.calls, ["engage", "engage", "release"])
    }

    func testADelayedReleaseNeverEndsTheNextDictation() async throws {
        let r = rig(delay: 0.05)
        let a = UUID(), b = UUID()
        r.controller.startMuffle(sessionID: a)
        r.controller.stopMuffle(sessionID: a)
        r.controller.startMuffle(sessionID: b)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(r.engine.calls, ["engage", "engage"])

        r.controller.stopMuffle(sessionID: b)
        XCTAssertEqual(r.engine.calls, ["engage", "engage"], "waits out the 50 ms resume delay")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(r.engine.calls, ["engage", "engage", "release"])
    }

    func testCancelSkipsTheResumeDelay() {
        let r = rig(delay: 5)
        let a = UUID()
        r.controller.startMuffle(sessionID: a)
        r.controller.stopMuffle(sessionID: a, skipResumeDelay: true)
        XCTAssertEqual(r.engine.calls, ["engage", "release"])
    }

    func testMuffleMuteAndPauseAreOneOrTheOther() {
        // Joey's settings: Pause on, Mute off.
        let r = rig(enabled: false, mute: false, pause: true)
        r.controller.isMuffleEnabled = true
        XCTAssertFalse(r.pause.value)
        XCTAssertFalse(r.mute.value)

        r.mute.send(true)
        XCTAssertFalse(r.controller.isMuffleEnabled)

        r.controller.isMuffleEnabled = true
        XCTAssertFalse(r.mute.value)
        r.pause.send(true)
        XCTAssertFalse(r.controller.isMuffleEnabled)
        XCTAssertTrue(r.pause.value)
    }

    func testLaunchNeverFlipsStoredSettings() {
        let r = rig(enabled: true, mute: true, pause: true)
        XCTAssertTrue(r.controller.isMuffleEnabled)
        XCTAssertTrue(r.mute.value)
        XCTAssertTrue(r.pause.value)
    }

    func testOnePermissionMessagePerSession() {
        let r = rig()
        let a = UUID(), b = UUID()
        r.controller.startMuffle(sessionID: a)
        r.engine.onFailure?(.permission)
        r.engine.onFailure?(.permission)
        XCTAssertEqual(r.notices(), [.permission])
        r.controller.stopMuffle(sessionID: a)
        XCTAssertEqual(r.engine.calls, ["engage"], "the engine already tore down")

        r.controller.startMuffle(sessionID: b)
        r.engine.onFailure?(.permission)
        XCTAssertEqual(r.notices(), [.permission, .permission])
    }

    func testTurningMuffleOffMidDictationGlidesOut() {
        let r = rig()
        r.controller.startMuffle(sessionID: UUID())
        r.controller.isMuffleEnabled = false
        XCTAssertEqual(r.engine.calls, ["engage", "release"])
    }

    func testSliderValuesPersistReachTheEngineAndResetRestoresDefaults() {
        let defaults = freshDefaults()
        let r = rig(defaults: defaults)
        XCTAssertEqual(r.controller.tuning, .defaults)
        let tuned = MuffleTuning(cutoffHz: 600, dipDB: -15, fadeInMs: 200, fadeOutMs: 800)
        r.controller.tuning = tuned
        r.controller.startMuffle(sessionID: UUID())
        XCTAssertEqual(r.engine.tunings, [tuned])

        XCTAssertEqual(rig(defaults: defaults).controller.tuning, tuned, "read back from preferences")

        r.controller.resetTuning()
        XCTAssertEqual(r.controller.tuning, MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 320, fadeOutMs: 450))
        XCTAssertEqual(rig(defaults: defaults).controller.tuning, .defaults)
    }

    func testPreviewGlidesInHoldsAndGlidesOut() async throws {
        let defaults = freshDefaults()
        MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 100, fadeOutMs: 100).save(to: defaults)
        let r = rig(defaults: defaults)
        r.controller.preview()
        XCTAssertTrue(r.controller.isPreviewing)
        XCTAssertEqual(r.engine.calls, ["engage"])
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(r.engine.calls, ["engage"], "still holding at 0.9 s")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(r.engine.calls, ["engage", "release"], "released after 0.1 s in plus 1 s hold")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(r.controller.isPreviewing)
    }

    func testADictationDuringPreviewIsNotEndedByIt() async throws {
        let defaults = freshDefaults()
        MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 100, fadeOutMs: 100).save(to: defaults)
        let r = rig(defaults: defaults)
        r.controller.preview()
        r.controller.startMuffle(sessionID: UUID())
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(r.engine.calls, ["engage", "engage"])
    }
}
