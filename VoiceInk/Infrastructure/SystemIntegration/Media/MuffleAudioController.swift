import AppKit
import Combine
import Foundation

/// Muffle Audio While Recording. Mute and Pause are watched, not edited: turning one of the three on turns the
/// other two off.
@MainActor
final class MuffleAudioController: ObservableObject {
    static let shared = MuffleAudioController(
        engine: MuffleTapEngine(),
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
        notify: MuffleAudioController.showNotification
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
            } else if activeSession != nil {
                activeSession = nil
                engine.release()
            }
        }
    }

    @Published var tuning: MuffleTuning {
        didSet { tuning.save(to: defaults) }
    }

    @Published private(set) var isPreviewing = false

    private let engine: MuffleEngine
    private let defaults: UserDefaults
    private let siblings: [Sibling]
    private let resumeDelay: () -> Double
    private let notify: (MuffleFailure) -> Void
    private var cancellables: Set<AnyCancellable> = []
    private var activeSession: UUID?
    private var engagedSession: UUID?
    private var notifiedSession: UUID?
    private var releaseTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?

    init(
        engine: MuffleEngine,
        defaults: UserDefaults,
        siblings: [Sibling],
        resumeDelay: @escaping () -> Double,
        notify: @escaping (MuffleFailure) -> Void
    ) {
        self.engine = engine
        self.defaults = defaults
        self.siblings = siblings
        self.resumeDelay = resumeDelay
        self.notify = notify
        isMuffleEnabled = defaults.bool(forKey: Self.enabledKey)
        tuning = MuffleTuning(defaults: defaults)

        engine.onFailure = { [weak self] failure in self?.engineFailed(failure) }
        for sibling in siblings {
            // dropFirst: launch never flips a stored setting; Recorder skips Mute while Muffle is on.
            sibling.isOn.dropFirst().filter { $0 }.sink { [weak self] _ in self?.isMuffleEnabled = false }
                .store(in: &cancellables)
        }
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.engine.shutDown() }
            .store(in: &cancellables)
    }

    func startMuffle(sessionID: UUID) {
        guard isMuffleEnabled else { return }
        engage(sessionID)
    }

    /// `skipResumeDelay` on cancel: the fade-out still runs.
    func stopMuffle(sessionID: UUID?, skipResumeDelay: Bool = false) {
        guard let sessionID, sessionID == activeSession else { return }
        let delay = skipResumeDelay ? 0 : resumeDelay()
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
        guard isMuffleEnabled, activeSession == nil else { return }
        let sessionID = UUID()
        engage(sessionID)
        isPreviewing = true
        let tuning = tuning
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((tuning.fadeInMs / 1000 + Self.previewHoldSeconds) * 1_000_000_000))
            self?.finish(sessionID)
            try? await Task.sleep(nanoseconds: UInt64(tuning.fadeOutMs / 1000 * 1_000_000_000))
            self?.isPreviewing = false
        }
    }

    func resetTuning() {
        tuning = .defaults
    }

    private func engage(_ sessionID: UUID) {
        releaseTask?.cancel()
        releaseTask = nil
        activeSession = sessionID
        engagedSession = sessionID
        engine.engage(tuning: tuning)
    }

    private func finish(_ sessionID: UUID) {
        guard activeSession == sessionID else { return }
        activeSession = nil
        engine.release()
    }

    private func engineFailed(_ failure: MuffleFailure) {
        activeSession = nil
        guard let session = engagedSession, notifiedSession != session else { return }
        notifiedSession = session
        notify(failure)
    }

    private static func showNotification(_ failure: MuffleFailure) {
        let title: String
        switch failure {
        case .permission: title = String(localized: "Muffle needs System Audio Recording permission")
        case .multiOutput: title = String(localized: "Muffle can't play through a Multi-Output Device")
        case .ownProcessUnknown: title = String(localized: "Muffle couldn't start: VoiceInk isn't known to Core Audio yet")
        case .rebuildLimit: title = String(localized: "Muffle stopped: the output device kept changing")
        case .setup(let detail): title = String(format: String(localized: "Muffle couldn't start (%@)"), detail)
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
