import AppKit
import Combine
import Foundation

/// Muffle Audio While Recording. Mute and Pause are watched, not edited: turning Muffle on turns them off, and
/// turning either on turns Muffle off. While Muffle is on, the engine stays connected passing audio through untouched;
/// dictations and Test only move the muffled target.
@MainActor
final class MuffleAudioController: ObservableObject {
    static let shared = MuffleAudioController(
        engine: MuffleTapEngine(),
        capture: MuffleCaptureDetector(),
        defaults: .standard,
        siblings: [
            Sibling(
                isOn: MediaController.shared.$isSystemMuteEnabled.eraseToAnyPublisher(),
                turnOff: { MediaController.shared.isSystemMuteEnabled = false }
            ),
            Sibling(
                isOn: PlaybackController.shared.$isPauseMediaEnabled.eraseToAnyPublisher(),
                turnOff: { PlaybackController.shared.isPauseMediaEnabled = false }
            ),
        ],
        resumeDelay: { MediaController.shared.audioResumptionDelay },
        notify: MuffleAudioController.showNotification,
        connectOnLaunch: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    )

    static let enabledKey = "isMuffleAudioEnabled"
    static let previewHoldSeconds = 1.0

    /// Another While Recording setting.
    struct Sibling {
        let isOn: AnyPublisher<Bool, Never>
        let turnOff: () -> Void
    }

    @Published var isMuffleEnabled: Bool {
        didSet {
            guard isMuffleEnabled != oldValue else { return }
            defaults.set(isMuffleEnabled, forKey: Self.enabledKey)
            if isMuffleEnabled {
                siblings.forEach { $0.turnOff() }
                if !startWatchingCapture(), !isConnected {
                    connect(sessionID: UUID(), reason: "enabled")
                }
            } else {
                stopWatchingCapture()
                notifiedUndetectable = false
                cancelPreview()
                releaseTask?.cancel()
                releaseTask = nil
                let wasMuffled = activeSession != nil
                activeSession = nil
                connectionSessionID = nil
                if isConnected {
                    isConnected = false
                    if wasMuffled {
                        engine.setMuffled(false, tuning: tuning)
                    }
                    engine.disconnect(afterGlide: true, reason: "disabled")
                }
            }
        }
    }

    @Published var tuning: MuffleTuning {
        didSet { tuning.save(to: defaults) }
    }

    @Published private(set) var isPreviewing = false
    /// Muffle is on but disconnected while another app records the Mac's sound.
    @Published private(set) var isPausedForCapture = false

    private let engine: MuffleEngine
    private let capture: MuffleCaptureWatching
    private let defaults: UserDefaults
    private let siblings: [Sibling]
    private let resumeDelay: () -> Double
    private let notify: (MuffleFailure) -> Void
    private var cancellables: Set<AnyCancellable> = []
    private var isConnected = false
    private var connectionSessionID: UUID?
    private var activeSession: UUID?
    private var notifiedSession: UUID?
    private var releaseTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var captureRun: UUID?
    private var notifiedUndetectable = false

    init(
        engine: MuffleEngine,
        capture: MuffleCaptureWatching,
        defaults: UserDefaults,
        siblings: [Sibling],
        resumeDelay: @escaping () -> Double,
        notify: @escaping (MuffleFailure) -> Void,
        willSleep: AnyPublisher<Void, Never>? = nil,
        didWake: AnyPublisher<Void, Never>? = nil,
        connectOnLaunch: Bool = true
    ) {
        self.engine = engine
        self.capture = capture
        self.defaults = defaults
        self.siblings = siblings
        self.resumeDelay = resumeDelay
        self.notify = notify
        isMuffleEnabled = defaults.bool(forKey: Self.enabledKey)
        tuning = MuffleTuning(defaults: defaults)

        engine.onFailure = { [weak self] sessionID, failure in self?.engineFailed(sessionID, failure) }
        engine.onCaptureSelfCheck = { [weak self] prti in self?.captureSelfChecked(prti) }
        for sibling in siblings {
            // dropFirst: launch never flips a stored setting; Recorder skips Mute while Muffle is on.
            sibling.isOn.dropFirst().filter { $0 }.sink { [weak self] _ in self?.isMuffleEnabled = false }
                .store(in: &cancellables)
        }
        (willSleep ?? Self.workspaceNotification(NSWorkspace.willSleepNotification))
            .sink { [weak self] in self?.handleWillSleep() }
            .store(in: &cancellables)
        (didWake ?? Self.workspaceNotification(NSWorkspace.didWakeNotification))
            .sink { [weak self] in self?.handleDidWake() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.handleWillTerminate() }
            .store(in: &cancellables)

        if connectOnLaunch && isMuffleEnabled && !startWatchingCapture() {
            connect(sessionID: UUID(), reason: "launch")
        }
    }

    func startMuffle(sessionID: UUID) {
        guard isMuffleEnabled, !isPausedForCapture else { return }
        engage(sessionID, reason: "dictation")
    }

    func stopMuffle(sessionID: UUID?) {
        guard let sessionID, sessionID == activeSession else { return }
        let delay = resumeDelay()
        releaseTask?.cancel()
        guard delay > 0 else {
            finish(sessionID)
            return
        }
        releaseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.finish(sessionID)
        }
    }

    /// Glide in, hold, glide out over whatever is playing, without dictating.
    func preview() {
        guard isMuffleEnabled, !isPausedForCapture, activeSession == nil, !isPreviewing else { return }
        let sessionID = UUID()
        cancelPreview()
        isPreviewing = true
        engage(sessionID, forPreview: true, reason: "test")
        guard activeSession == sessionID else { return }
        let tuning = tuning
        previewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((tuning.fadeInMs / 1000 + Self.previewHoldSeconds) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.finish(sessionID)
            try? await Task.sleep(nanoseconds: UInt64(tuning.fadeOutMs / 1000 * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.isPreviewing = false
            self?.previewTask = nil
        }
    }

    func resetTuning() {
        tuning = .defaults
    }

    private func connect(sessionID: UUID, reason: String) {
        isConnected = true
        connectionSessionID = sessionID
        engine.connect(sessionID: sessionID, tuning: tuning, reason: reason)
    }

    private func engage(_ sessionID: UUID, forPreview: Bool = false, reason: String) {
        if !forPreview { cancelPreview() }
        releaseTask?.cancel()
        releaseTask = nil
        activeSession = sessionID
        if !isConnected {
            connect(sessionID: sessionID, reason: reason)
            guard isConnected, activeSession == sessionID else { return }
        }
        engine.setMuffled(true, tuning: tuning)
    }

    private func cancelPreview() {
        previewTask?.cancel()
        previewTask = nil
        isPreviewing = false
    }

    private func finish(_ sessionID: UUID) {
        guard activeSession == sessionID else { return }
        activeSession = nil
        guard isConnected else { return }
        engine.setMuffled(false, tuning: tuning)
    }

    private func handleWillSleep() {
        disconnectNow(reason: "sleep")
    }

    private func handleDidWake() {
        guard isMuffleEnabled, !isPausedForCapture, !isConnected else { return }
        connect(sessionID: UUID(), reason: "wake")
    }

    /// No glide: a dictation's muffle ends at once.
    private func disconnectNow(reason: String) {
        cancelPreview()
        releaseTask?.cancel()
        releaseTask = nil
        activeSession = nil
        connectionSessionID = nil
        guard isConnected else { return }
        isConnected = false
        engine.disconnect(afterGlide: false, reason: reason)
    }

    /// True when another app is recording, so the caller must not connect.
    private func startWatchingCapture() -> Bool {
        let run = UUID()
        captureRun = run
        let capturer = capture.start { [weak self] capturer in
            guard let self, self.captureRun == run else { return }
            self.captureChanged(capturer)
        }
        isPausedForCapture = capturer != nil
        return isPausedForCapture
    }

    private func stopWatchingCapture() {
        guard captureRun != nil else { return }
        captureRun = nil
        capture.stop()
        isPausedForCapture = false
    }

    private func captureChanged(_ capturer: String?) {
        if let capturer {
            guard !isPausedForCapture else { return }
            isPausedForCapture = true
            disconnectNow(reason: "another app is recording system audio (\(capturer))")
        } else {
            guard isPausedForCapture else { return }
            isPausedForCapture = false
            guard isMuffleEnabled, !isConnected else { return }
            connect(sessionID: UUID(), reason: "recording ended")
        }
    }

    private func captureSelfChecked(_ prti: UInt32?) {
        guard prti != 1, isMuffleEnabled, !notifiedUndetectable else { return }
        notifiedUndetectable = true
        notify(.captureUndetectable)
    }

    private func handleWillTerminate() {
        stopWatchingCapture()
        cancelPreview()
        releaseTask?.cancel()
        releaseTask = nil
        activeSession = nil
        connectionSessionID = nil
        isConnected = false
        engine.shutDown()
    }

    private func engineFailed(_ sessionID: UUID, _ failure: MuffleFailure) {
        guard sessionID == connectionSessionID else { return }
        isConnected = false
        connectionSessionID = nil
        releaseTask?.cancel()
        releaseTask = nil
        activeSession = nil
        cancelPreview()
        guard notifiedSession != sessionID else { return }
        notifiedSession = sessionID
        notify(failure)
    }

    private static func workspaceNotification(_ name: Notification.Name) -> AnyPublisher<Void, Never> {
        NSWorkspace.shared.notificationCenter.publisher(for: name)
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private static func showNotification(_ failure: MuffleFailure) {
        let title: String
        switch failure {
        case .permission: title = String(localized: "Muffle needs System Audio Recording permission")
        case .multiOutput: title = String(localized: "Muffle can't play through a Multi-Output Device")
        case .ownProcessUnknown: title = String(localized: "Muffle couldn't start: VoiceInk isn't known to Core Audio yet")
        case .rebuildLimit: title = String(localized: "Muffle stopped: the output device kept changing")
        case .setup(let detail): title = String(format: String(localized: "Muffle couldn't start (%@)"), detail)
        case .captureUndetectable: title = String(localized: "Muffle can't tell when another app records sound")
        }
        NotificationManager.shared.showNotification(
            title: title,
            type: .warning,
            duration: 6,
            actionButton: failure == .permission
                ? (String(localized: "Open Settings"), { NSWorkspace.shared.open(MufflePermission.settingsURL) })
                : nil
        )
    }
}

extension MuffleTuning {
    private enum Keys {
        static let cutoff = "muffleCutoffHz"
        static let dip = "muffleDipDB"
        static let fadeIn = "muffleFadeInMs"
        static let fadeOut = "muffleFadeOutMs"
    }

    init(defaults: UserDefaults) {
        func value(_ key: String, _ fallback: Double) -> Double { defaults.object(forKey: key) as? Double ?? fallback }
        let base = MuffleTuning.defaults
        self = MuffleTuning(
            cutoffHz: value(Keys.cutoff, base.cutoffHz),
            dipDB: value(Keys.dip, base.dipDB),
            fadeInMs: value(Keys.fadeIn, base.fadeInMs),
            fadeOutMs: value(Keys.fadeOut, base.fadeOutMs)
        ).clamped
    }

    func save(to defaults: UserDefaults) {
        defaults.set(cutoffHz, forKey: Keys.cutoff)
        defaults.set(dipDB, forKey: Keys.dip)
        defaults.set(fadeInMs, forKey: Keys.fadeIn)
        defaults.set(fadeOutMs, forKey: Keys.fadeOut)
    }
}
