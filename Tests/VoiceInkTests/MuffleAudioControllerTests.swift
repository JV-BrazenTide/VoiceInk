import Combine
import XCTest
@testable import VoiceInk

@MainActor
final class MuffleAudioControllerTests: XCTestCase {
    private static let suiteName = "MuffleAudioControllerTests"

    private final class FakeEngine: MuffleEngine {
        enum Event: Equatable {
            case connect(reason: String)
            case setMuffled(Bool)
            case disconnect(afterGlide: Bool, reason: String)
            case shutDown
        }

        var onFailure: ((UUID, MuffleFailure) -> Void)?
        var onCaptureSelfCheck: ((UInt32?) -> Void)?
        var events: [Event] = []
        var connectionSessions: [UUID] = []
        var tunings: [MuffleTuning] = []

        func connect(sessionID: UUID, tuning: MuffleTuning, reason: String) {
            events.append(.connect(reason: reason))
            connectionSessions.append(sessionID)
            tunings.append(tuning)
        }

        func setMuffled(_ muffled: Bool, tuning: MuffleTuning) {
            events.append(.setMuffled(muffled))
            tunings.append(tuning)
        }

        func disconnect(afterGlide: Bool, reason: String) {
            events.append(.disconnect(afterGlide: afterGlide, reason: reason))
        }

        func shutDown() {
            events.append(.shutDown)
        }
    }

    private final class FakeCapture: MuffleCaptureWatching {
        /// Who a read finds recording right now.
        var capturer: String?
        var starts = 0
        var stops = 0
        /// Kept after stop, so a late change from a stopped run can be sent.
        private var onChange: ((String?) -> Void)?

        func start(onChange: @escaping (String?) -> Void) -> String? {
            starts += 1
            self.onChange = onChange
            return capturer
        }

        func stop() {
            stops += 1
        }

        func send(_ capturer: String?) {
            self.capturer = capturer
            onChange?(capturer)
        }
    }

    private struct Rig {
        let controller: MuffleAudioController
        let engine: FakeEngine
        let capture: FakeCapture
        let mute: CurrentValueSubject<Bool, Never>
        let pause: CurrentValueSubject<Bool, Never>
        let willSleep: PassthroughSubject<Void, Never>
        let didWake: PassthroughSubject<Void, Never>
        let notices: () -> [MuffleFailure]
    }

    override func tearDown() {
        UserDefaults(suiteName: Self.suiteName)?.removePersistentDomain(forName: Self.suiteName)
        super.tearDown()
    }

    /// A fixed suite, cleared before and after: a random name leaves a stray plist each run (P1108-9).
    private func freshDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: Self.suiteName)!
        defaults.removePersistentDomain(forName: Self.suiteName)
        return defaults
    }

    private func rig(
        defaults: UserDefaults? = nil, enabled: Bool = true, mute: Bool = false, pause: Bool = false, delay: Double = 0,
        capturing: String? = nil
    ) -> Rig {
        let defaults = defaults ?? freshDefaults()
        if enabled { defaults.set(true, forKey: MuffleAudioController.enabledKey) }
        let engine = FakeEngine()
        let capture = FakeCapture()
        capture.capturer = capturing
        let muteSubject = CurrentValueSubject<Bool, Never>(mute)
        let pauseSubject = CurrentValueSubject<Bool, Never>(pause)
        let sleepSubject = PassthroughSubject<Void, Never>()
        let wakeSubject = PassthroughSubject<Void, Never>()
        var notices: [MuffleFailure] = []
        let controller = MuffleAudioController(
            engine: engine,
            capture: capture,
            defaults: defaults,
            siblings: [
                .init(isOn: muteSubject.eraseToAnyPublisher(), turnOff: { muteSubject.send(false) }),
                .init(isOn: pauseSubject.eraseToAnyPublisher(), turnOff: { pauseSubject.send(false) }),
            ],
            resumeDelay: { delay },
            notify: { notices.append($0) },
            willSleep: sleepSubject.eraseToAnyPublisher(),
            didWake: wakeSubject.eraseToAnyPublisher()
        )
        return Rig(
            controller: controller,
            engine: engine,
            capture: capture,
            mute: muteSubject,
            pause: pauseSubject,
            willSleep: sleepSubject,
            didWake: wakeSubject,
            notices: { notices }
        )
    }

    func testNothingHappensWhileMuffleIsOff() {
        let r = rig(enabled: false)
        r.controller.startMuffle(sessionID: UUID())
        r.controller.preview()
        r.willSleep.send()
        r.didWake.send()
        XCTAssertEqual(r.engine.events, [])
    }

    func testMuffleOnConnectsAndOffDisconnects() {
        let r = rig(enabled: false)
        XCTAssertEqual(r.engine.events, [])

        r.controller.isMuffleEnabled = true
        XCTAssertEqual(r.engine.events, [.connect(reason: "enabled")])
        XCTAssertEqual(r.engine.connectionSessions.count, 1)

        r.controller.isMuffleEnabled = false
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "enabled"),
            .disconnect(afterGlide: true, reason: "disabled"),
        ])
    }

    func testLaunchWithMuffleOnConnects() {
        let r = rig(enabled: true)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch")])
        XCTAssertEqual(r.engine.connectionSessions.count, 1)
    }

    func testDictationAndTestOnlyMoveMuffledTargetWhileConnected() async throws {
        let defaults = freshDefaults()
        MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 100, fadeOutMs: 100).save(to: defaults)
        let r = rig(defaults: defaults, enabled: true)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch")])

        let a = UUID(), b = UUID()
        r.controller.startMuffle(sessionID: a)
        r.controller.stopMuffle(sessionID: a)
        r.controller.startMuffle(sessionID: b)
        r.controller.stopMuffle(sessionID: b)

        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .setMuffled(false),
            .setMuffled(true),
            .setMuffled(false),
        ])

        r.controller.preview()
        XCTAssertTrue(r.controller.isPreviewing)
        try await Task.sleep(nanoseconds: 1_250_000_000)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .setMuffled(false),
            .setMuffled(true),
            .setMuffled(false),
            .setMuffled(true),
            .setMuffled(false),
        ])
        XCTAssertEqual(r.engine.connectionSessions.count, 1, "never reconnected or disconnected while connected")
    }

    func testDictationWhileDisconnectedTriesToConnectOnce() {
        let r = rig(enabled: true)
        let launchSession = r.engine.connectionSessions[0]
        r.engine.onFailure?(launchSession, .rebuildLimit)
        XCTAssertEqual(r.notices(), [.rebuildLimit])
        XCTAssertTrue(r.controller.isMuffleEnabled, "failure leaves Muffle enabled so next use can retry")

        // First dictation after failure tries to connect once, then muffles.
        let a = UUID()
        r.controller.startMuffle(sessionID: a)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .connect(reason: "dictation"),
            .setMuffled(true),
        ])
        XCTAssertEqual(r.engine.connectionSessions.count, 2)
        XCTAssertEqual(r.engine.connectionSessions[1], a)

        // Stopping and starting another dictation reuses the live connection without reconnecting.
        r.controller.stopMuffle(sessionID: a)
        let b = UUID()
        r.controller.startMuffle(sessionID: b)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .connect(reason: "dictation"),
            .setMuffled(true),
            .setMuffled(false),
            .setMuffled(true),
        ])
        XCTAssertEqual(r.engine.connectionSessions.count, 2)

        // If a connection fails again, a Test also tries to connect once.
        r.engine.onFailure?(a, .permission)
        XCTAssertEqual(r.notices(), [.rebuildLimit, .permission])
        r.controller.preview()
        XCTAssertEqual(r.engine.connectionSessions.count, 3)
        XCTAssertEqual(r.engine.events.suffix(2), [
            .connect(reason: "test"),
            .setMuffled(true),
        ])
    }

    func testTurningMuffleOffDuringAGlideDisconnectsAfterTheGlide() {
        let r = rig(enabled: true)
        r.controller.startMuffle(sessionID: UUID())
        r.controller.isMuffleEnabled = false
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .setMuffled(false),
            .disconnect(afterGlide: true, reason: "disabled"),
        ])
    }

    func testSleepDisconnectsAndWakeReconnects() {
        let r = rig(enabled: true)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch")])

        r.controller.startMuffle(sessionID: UUID())
        r.willSleep.send()
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .disconnect(afterGlide: false, reason: "sleep"),
        ])

        r.didWake.send()
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .disconnect(afterGlide: false, reason: "sleep"),
            .connect(reason: "wake"),
        ])
        XCTAssertEqual(r.engine.connectionSessions.count, 2)

        // Turning Muffle off before sleep means wake must not reconnect.
        r.controller.isMuffleEnabled = false
        r.willSleep.send()
        r.didWake.send()
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .disconnect(afterGlide: false, reason: "sleep"),
            .connect(reason: "wake"),
            .disconnect(afterGlide: true, reason: "disabled"),
        ])
        XCTAssertEqual(r.engine.connectionSessions.count, 2)
    }

    func testMenuItemAndSettingsToggleShareOneValueAndExclusivity() {
        let r = rig(enabled: false, mute: true, pause: true)
        let menuItem = MuffleMenuBarItem(muffle: r.controller)
        let settingsRows = MuffleAudioSettingsRows(muffle: r.controller)

        XCTAssertFalse(menuItem.isMuffleEnabledBinding.wrappedValue)
        XCTAssertFalse(settingsRows.isMuffleEnabledBinding.wrappedValue)

        // Turning on via the menu bar item updates Settings, turns Mute and Pause off, and connects.
        menuItem.isMuffleEnabledBinding.wrappedValue = true
        XCTAssertTrue(r.controller.isMuffleEnabled)
        XCTAssertTrue(menuItem.isMuffleEnabledBinding.wrappedValue)
        XCTAssertTrue(settingsRows.isMuffleEnabledBinding.wrappedValue)
        XCTAssertFalse(r.mute.value)
        XCTAssertFalse(r.pause.value)
        XCTAssertEqual(r.engine.events, [.connect(reason: "enabled")])

        // Turning off via Settings updates the menu bar item and disconnects.
        settingsRows.isMuffleEnabledBinding.wrappedValue = false
        XCTAssertFalse(r.controller.isMuffleEnabled)
        XCTAssertFalse(menuItem.isMuffleEnabledBinding.wrappedValue)
        XCTAssertFalse(settingsRows.isMuffleEnabledBinding.wrappedValue)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "enabled"),
            .disconnect(afterGlide: true, reason: "disabled"),
        ])

        // Turning on via Settings, then enabling Mute turns both toggles off and disconnects.
        settingsRows.isMuffleEnabledBinding.wrappedValue = true
        XCTAssertTrue(menuItem.isMuffleEnabledBinding.wrappedValue)
        r.mute.send(true)
        XCTAssertFalse(r.controller.isMuffleEnabled)
        XCTAssertFalse(menuItem.isMuffleEnabledBinding.wrappedValue)
        XCTAssertFalse(settingsRows.isMuffleEnabledBinding.wrappedValue)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "enabled"),
            .disconnect(afterGlide: true, reason: "disabled"),
            .connect(reason: "enabled"),
            .disconnect(afterGlide: true, reason: "disabled"),
        ])

        // Default initializers both bind to MuffleAudioController.shared.
        XCTAssertTrue(MuffleMenuBarItem().muffle === MuffleAudioController.shared)
        XCTAssertTrue(MuffleAudioSettingsRows().muffle === MuffleAudioController.shared)
    }

    func testAStopForAnOlderSessionIsIgnored() {
        let r = rig()
        let a = UUID(), b = UUID()
        r.controller.startMuffle(sessionID: a)
        r.controller.startMuffle(sessionID: b)
        r.controller.stopMuffle(sessionID: a)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true), .setMuffled(true)])
        r.controller.stopMuffle(sessionID: nil)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true), .setMuffled(true)])
        r.controller.stopMuffle(sessionID: b)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .setMuffled(true),
            .setMuffled(false),
        ])
    }

    func testADelayedReleaseNeverEndsTheNextDictation() async throws {
        let r = rig(delay: 0.05)
        let a = UUID(), b = UUID()
        r.controller.startMuffle(sessionID: a)
        r.controller.stopMuffle(sessionID: a)
        r.controller.startMuffle(sessionID: b)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true), .setMuffled(true)])

        r.controller.stopMuffle(sessionID: b)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true), .setMuffled(true)], "waits out the 50 ms resume delay")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .setMuffled(true),
            .setMuffled(false),
        ])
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

    func testOnePermissionMessagePerConnectionSession() {
        let r = rig()
        let launchSession = r.engine.connectionSessions[0]
        r.engine.onFailure?(launchSession, .permission)
        r.engine.onFailure?(launchSession, .permission)
        XCTAssertEqual(r.notices(), [.permission])

        let a = UUID()
        r.controller.startMuffle(sessionID: a)
        r.engine.onFailure?(a, .permission)
        r.engine.onFailure?(a, .permission)
        XCTAssertEqual(r.notices(), [.permission, .permission])

        let countBeforeStop = r.engine.events.count
        r.controller.stopMuffle(sessionID: a)
        XCTAssertEqual(r.engine.events.count, countBeforeStop, "the engine already tore down")
    }

    func testStaleFailureFromEarlierConnectionIsIgnored() {
        let r = rig(enabled: true)
        let firstConnection = r.engine.connectionSessions[0]

        // Toggle off and back on to establish a newer connection.
        r.controller.isMuffleEnabled = false
        r.controller.isMuffleEnabled = true
        XCTAssertEqual(r.engine.connectionSessions.count, 2)

        let b = UUID()
        r.controller.startMuffle(sessionID: b)
        r.engine.onFailure?(firstConnection, .permission)
        XCTAssertEqual(r.notices(), [], "no message shows for the newer connection")

        r.controller.stopMuffle(sessionID: b)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .disconnect(afterGlide: true, reason: "disabled"),
            .connect(reason: "enabled"),
            .setMuffled(true),
            .setMuffled(false),
        ], "B's stop still unmuffles on the live connection")
    }

    func testSliderValuesPersistReachTheEngineAndResetRestoresDefaults() {
        let defaults = freshDefaults()
        let r = rig(defaults: defaults)
        XCTAssertEqual(r.controller.tuning, MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 300, fadeOutMs: 300))
        XCTAssertEqual(r.controller.tuning, .defaults)

        let tuned = MuffleTuning(cutoffHz: 600, dipDB: -15, fadeInMs: 200, fadeOutMs: 800)
        r.controller.tuning = tuned
        r.controller.startMuffle(sessionID: UUID())
        XCTAssertEqual(r.engine.tunings.last, tuned)

        XCTAssertEqual(rig(defaults: defaults).controller.tuning, tuned, "read back from preferences")

        r.controller.resetTuning()
        XCTAssertEqual(r.controller.tuning, MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 300, fadeOutMs: 300))
        XCTAssertEqual(rig(defaults: defaults).controller.tuning, .defaults)
    }

    func testPreviewGlidesInHoldsAndGlidesOut() async throws {
        let defaults = freshDefaults()
        MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 100, fadeOutMs: 100).save(to: defaults)
        let r = rig(defaults: defaults)
        r.controller.preview()
        XCTAssertTrue(r.controller.isPreviewing)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true)])
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true)], "still holding at 0.9 s")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true), .setMuffled(false)], "unmuffled after 0.1 s in plus 1 s hold")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(r.controller.isPreviewing)
    }

    func testADictationDuringPreviewIsNotEndedByIt() async throws {
        let defaults = freshDefaults()
        MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 100, fadeOutMs: 100).save(to: defaults)
        let r = rig(defaults: defaults)
        r.controller.preview()
        XCTAssertTrue(r.controller.isPreviewing)
        r.controller.startMuffle(sessionID: UUID())
        XCTAssertFalse(r.controller.isPreviewing)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true), .setMuffled(true)])
    }

    func testPreviewFailureClearsIsPreviewingAndCancelsPreview() async throws {
        let defaults = freshDefaults()
        MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 100, fadeOutMs: 100).save(to: defaults)
        let r = rig(defaults: defaults)
        r.controller.preview()
        XCTAssertTrue(r.controller.isPreviewing)
        r.engine.onFailure?(r.engine.connectionSessions[0], .permission)
        XCTAssertFalse(r.controller.isPreviewing)
        XCTAssertEqual(r.notices(), [.permission])
        // Starting a dictation right after a failed preview reconnects once and must not be disrupted by the cancelled preview task.
        r.controller.startMuffle(sessionID: UUID())
        try await Task.sleep(nanoseconds: 1_250_000_000)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .connect(reason: "dictation"),
            .setMuffled(true),
        ])
    }

    func testTurningMuffleOffCancelsPreviewAndClearsIsPreviewing() async throws {
        let defaults = freshDefaults()
        MuffleTuning(cutoffHz: 350, dipDB: -10, fadeInMs: 100, fadeOutMs: 100).save(to: defaults)
        let r = rig(defaults: defaults)
        r.controller.preview()
        XCTAssertTrue(r.controller.isPreviewing)
        r.controller.isMuffleEnabled = false
        XCTAssertFalse(r.controller.isPreviewing)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .setMuffled(false),
            .disconnect(afterGlide: true, reason: "disabled"),
        ])
        // Re-enabling and starting a dictation must not be ended by the cancelled preview task.
        r.controller.isMuffleEnabled = true
        r.controller.startMuffle(sessionID: UUID())
        try await Task.sleep(nanoseconds: 1_250_000_000)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"),
            .setMuffled(true),
            .setMuffled(false),
            .disconnect(afterGlide: true, reason: "disabled"),
            .connect(reason: "enabled"),
            .setMuffled(true),
        ])
    }

    // MARK: - Another app recording the Mac's sound

    private static let sck = "ScreenCaptureKit (replayd)"
    private static let dropSCK = FakeEngine.Event.disconnect(
        afterGlide: false, reason: "another app is recording system audio (ScreenCaptureKit (replayd))")

    func testCaptureDropsWithoutGlideAndLeavesTheSettingOn() {
        let r = rig()
        XCTAssertEqual(r.capture.starts, 1)
        r.controller.startMuffle(sessionID: UUID())
        r.capture.send(Self.sck)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), .setMuffled(true), Self.dropSCK])
        XCTAssertTrue(r.controller.isPausedForCapture)
        XCTAssertTrue(r.controller.isMuffleEnabled)
        XCTAssertTrue(UserDefaults(suiteName: Self.suiteName)!.bool(forKey: MuffleAudioController.enabledKey))

        r.capture.send(nil)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"), .setMuffled(true), Self.dropSCK, .connect(reason: "recording ended"),
        ])
        XCTAssertFalse(r.controller.isPausedForCapture)
        XCTAssertEqual(r.notices(), [])
    }

    func testDuringCaptureDictationTestAndWakeDontConnect() {
        let r = rig()
        r.capture.send(Self.sck)
        let a = UUID()
        r.controller.startMuffle(sessionID: a)
        r.controller.stopMuffle(sessionID: a)
        r.controller.preview()
        XCTAssertFalse(r.controller.isPreviewing)
        r.willSleep.send()
        r.didWake.send()
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), Self.dropSCK])

        // A failed connection's retry-on-next-use doesn't connect during capture either.
        r.capture.send(nil)
        r.engine.onFailure?(r.engine.connectionSessions[1], .rebuildLimit)
        r.capture.send(Self.sck)
        r.controller.startMuffle(sessionID: UUID())
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"), Self.dropSCK, .connect(reason: "recording ended"),
        ])
    }

    func testMuffleTurnedOnOrLaunchedDuringCaptureWaitsAndOffStopsWatching() {
        let launched = rig(capturing: Self.sck)
        XCTAssertEqual(launched.engine.events, [])
        XCTAssertTrue(launched.controller.isPausedForCapture)

        let r = rig(enabled: false, capturing: Self.sck)
        XCTAssertEqual(r.capture.starts, 0, "nothing is watched while Muffle is off")
        r.controller.isMuffleEnabled = true
        XCTAssertEqual(r.capture.starts, 1)
        XCTAssertTrue(r.controller.isPausedForCapture)
        XCTAssertEqual(r.engine.events, [])

        r.capture.send(nil)
        XCTAssertEqual(r.engine.events, [.connect(reason: "recording ended")])

        r.controller.isMuffleEnabled = false
        XCTAssertEqual(r.capture.stops, 1)
        XCTAssertFalse(r.controller.isPausedForCapture)
        // A change from the stopped run is ignored.
        r.capture.send(Self.sck)
        r.capture.send(nil)
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "recording ended"), .disconnect(afterGlide: true, reason: "disabled"),
        ])
    }

    func testTurningMuffleOffWhilePausedClearsThePause() {
        let r = rig()
        r.capture.send(Self.sck)
        r.controller.isMuffleEnabled = false
        XCTAssertFalse(r.controller.isPausedForCapture)
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch"), Self.dropSCK], "already disconnected")
        r.capture.capturer = nil
        r.controller.isMuffleEnabled = true
        XCTAssertEqual(r.engine.events.last, .connect(reason: "enabled"))
    }

    /// CleanShot X on 2026-12-17: 0.8 s on, 0.3 s off, 11.1 s on, polled every 100 ms.
    func testCleanShotSequenceDropsOnceAndReconnectsTwoSecondsAfterTheEnd() {
        let r = rig()
        var watch = MuffleCaptureWatch()
        var resumedAt: Double?
        let replayd = MuffleCapturer(object: 184, name: Self.sck)
        for tick in -5...160 {
            let t = Double(tick) / 10
            let on = (0..<0.8).contains(t) || (1.1..<12.2).contains(t)
            switch watch.poll(at: t, own: 202, read: { _ in on ? [replayd] : [] }) {
            case .drop(let name)?: r.capture.send(name)
            case .resume?: resumedAt = t; r.capture.send(nil)
            case nil: break
            }
        }
        XCTAssertEqual(r.engine.events, [
            .connect(reason: "launch"), Self.dropSCK, .connect(reason: "recording ended"),
        ])
        let last = 12.1
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(resumedAt), last + 2 - 1e-9)
        XCTAssertLessThanOrEqual(try XCTUnwrap(resumedAt), last + 2 + 0.1 + 1e-9)
    }

    func testSelfCheckShowsTheMessageUnlessOwnPrtiReadsOne() {
        let r = rig()
        r.engine.onCaptureSelfCheck?(1)
        XCTAssertEqual(r.notices(), [])
        r.engine.onCaptureSelfCheck?(0)
        XCTAssertEqual(r.notices(), [.captureUndetectable])
        r.engine.onCaptureSelfCheck?(nil)
        XCTAssertEqual(r.notices(), [.captureUndetectable], "once while Muffle stays on")
        XCTAssertEqual(r.engine.events, [.connect(reason: "launch")], "Muffle keeps working")

        r.controller.isMuffleEnabled = false
        r.controller.isMuffleEnabled = true
        r.engine.onCaptureSelfCheck?(nil)
        XCTAssertEqual(r.notices(), [.captureUndetectable, .captureUndetectable], "missing selector")

        let other = rig()
        other.engine.onCaptureSelfCheck?(nil)
        XCTAssertEqual(other.notices(), [.captureUndetectable])
    }
}
