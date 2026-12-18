import CoreAudio
import Foundation
import os

/// Another app recording the Mac's sound would record Muffle's copy too, so Muffle drops its connection meanwhile.
/// Read from the private per-process `prti` property, which reads 1 while that process reads a process tap. For
/// ScreenCaptureKit audio (CleanShot X, OBS) the process reading the tap is `com.apple.replayd`, not the app.
enum MuffleCapture {
    /// Private 'prti': undocumented, seen on macOS 26.7.1 (P1217-10). Listeners on it never fire for ScreenCaptureKit.
    static let tapInputSelector: AudioObjectPropertySelector = 0x7072_7469
    static let replaydBundleID = "com.apple.replayd"
    /// replayd is read every poll, every other process object every full read (each read is about 0.4 ms of coreaudiod).
    static let pollInterval: TimeInterval = 0.1
    static let fullReadInterval: TimeInterval = 1
    /// CleanShot X touched capture for 0.8 s, paused 0.3 s, then recorded; this keeps Muffle down across that gap.
    static let resumeAfter: TimeInterval = 2
    /// When a connection reads its own `prti`: its IO proc has been reading the tap for far longer than the 13 to 46 ms
    /// P1217-10 measured before `prti` turns on.
    static let selfCheckDelay: TimeInterval = 1
}

/// A process object reading a process tap.
struct MuffleCapturer: Equatable {
    var object: UInt32
    var name: String
}

/// Whether Muffle should be down for another app's recording: down at the first capture seen, up again only after
/// none has been seen for `resumeAfter`. No Core Audio.
struct MuffleCaptureWatch {
    enum Change: Equatable {
        case drop(String)
        case resume
    }

    /// Who is recording while Muffle is down; nil while it may connect.
    private(set) var capturer: String?
    private var lastSeenAt = -Double.infinity
    private var lastFullReadAt: TimeInterval?

    /// `read(full)`: the process objects reading a process tap. A full read checks every object, otherwise only replayd
    /// plus what the last full read found. VoiceInk's own object never counts.
    mutating func poll(
        at now: TimeInterval, own: UInt32?, forceFull: Bool = false, read: (_ full: Bool) -> [MuffleCapturer]
    ) -> Change? {
        let full = forceFull
            || lastFullReadAt.map { now - $0 >= MuffleCapture.fullReadInterval - MuffleCapture.pollInterval / 2 } ?? true
        if full { lastFullReadAt = now }
        let capturers = read(full).filter { $0.object != own }
        if !capturers.isEmpty {
            lastSeenAt = now
            guard capturer == nil else { return nil }
            let names = capturers.map(\.name).joined(separator: ", ")
            capturer = names
            return .drop(names)
        }
        guard capturer != nil, now - lastSeenAt >= MuffleCapture.resumeAfter else { return nil }
        capturer = nil
        return .resume
    }
}

/// What MuffleAudioController watches; a fake stands in for it in tests.
protocol MuffleCaptureWatching: AnyObject {
    /// Reads at once and returns who is recording (nil: nobody), then calls `onChange` on the main queue at each change
    /// until `stop`: who is recording when Muffle should drop, nil once nothing has recorded for `resumeAfter`.
    func start(onChange: @escaping (String?) -> Void) -> String?
    func stop()
}

/// Polls `prti` on its own queue while Muffle is on. A process-list change only adds an early full read.
final class MuffleCaptureDetector: MuffleCaptureWatching, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.jvbrazentide.voiceinklocal.muffle.capture", qos: .utility)
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "Muffle")
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    // Queue only.
    private var watch = MuffleCaptureWatch()
    private var timer: DispatchSourceTimer?
    private var onChange: ((String?) -> Void)?
    private var listListener: AudioObjectPropertyListenerBlock?
    private var own: AudioObjectID?
    private var bundleIDs: [AudioObjectID: String] = [:]
    private var replayd: AudioObjectID?
    private var others: [MuffleCapturer] = []

    func start(onChange: @escaping (String?) -> Void) -> String? {
        queue.sync {
            stopPolling()
            watch = MuffleCaptureWatch()
            bundleIDs = [:]
            replayd = nil
            others = []
            self.onChange = onChange
            _ = poll(forceFull: true)

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + MuffleCapture.pollInterval, repeating: MuffleCapture.pollInterval,
                leeway: .milliseconds(10))
            timer.setEventHandler { [weak self] in self?.tick(forceFull: false) }
            timer.resume()
            self.timer = timer

            var address = MuffleTapEngine.address(kAudioHardwarePropertyProcessObjectList)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.tick(forceFull: true) }
            if AudioObjectAddPropertyListenerBlock(Self.system, &address, queue, block) == noErr {
                listListener = block
            }
            return watch.capturer
        }
    }

    func stop() {
        queue.sync { stopPolling() }
    }

    private func stopPolling() {
        timer?.cancel()
        timer = nil
        onChange = nil
        if let block = listListener {
            var address = MuffleTapEngine.address(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(Self.system, &address, queue, block)
            listListener = nil
        }
    }

    private func tick(forceFull: Bool) {
        guard timer != nil, poll(forceFull: forceFull) != nil, let onChange else { return }
        let capturer = watch.capturer
        DispatchQueue.main.async { onChange(capturer) }
    }

    private func poll(forceFull: Bool) -> MuffleCaptureWatch.Change? {
        if own == nil { own = MuffleTapEngine.ownProcessObject() }
        let change = watch.poll(at: ProcessInfo.processInfo.systemUptime, own: own, forceFull: forceFull) {
            self.read(full: $0)
        }
        switch change {
        case .drop(let names):
            logger.notice("Muffle: another app is recording system audio (\(names, privacy: .public)); dropping the connection")
        case .resume:
            logger.notice("Muffle: nothing has recorded system audio for 2 s; reconnecting")
        case nil:
            break
        }
        return change
    }

    private func read(full: Bool) -> [MuffleCapturer] {
        if full {
            let objects = MuffleTapEngine.objects(Self.system, kAudioHardwarePropertyProcessObjectList)
            // VoiceInk's own object is always listed, so an empty list is a failed read and must not read as quiet.
            guard !objects.isEmpty else {
                replayd = nil
                others = []
                return [MuffleCapturer(object: 0, name: "unknown: the process list couldn't be read")]
            }
            let listed = Set(objects)
            bundleIDs = bundleIDs.filter { listed.contains($0.key) }
            for object in objects where bundleIDs[object] == nil {
                bundleIDs[object] = MuffleTapEngine.string(object, kAudioProcessPropertyBundleID) ?? ""
            }
            replayd = objects.first { bundleIDs[$0] == MuffleCapture.replaydBundleID }
            others = objects.filter { $0 != replayd }.compactMap(capturing)
        }
        return others + (replayd.flatMap(capturing).map { [$0] } ?? [])
    }

    /// An unreadable object counts as recording unless it has left (or the selector itself is gone, which the self-check
    /// after each connect shows).
    private func capturing(_ object: AudioObjectID) -> MuffleCapturer? {
        var address = MuffleTapEngine.address(MuffleCapture.tapInputSelector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        if status == noErr {
            return value == 0 ? nil : MuffleCapturer(object: object, name: name(object))
        }
        let listed = MuffleTapEngine.objects(Self.system, kAudioHardwarePropertyProcessObjectList)
        if status == OSStatus(kAudioHardwareUnknownPropertyError) || (!listed.isEmpty && !listed.contains(object)) {
            return nil
        }
        return MuffleCapturer(object: object, name: "\(name(object)) (prti unreadable: \(status))")
    }

    private func name(_ object: AudioObjectID) -> String {
        switch bundleIDs[object] ?? "" {
        case MuffleCapture.replaydBundleID: "ScreenCaptureKit (replayd)"
        case "": "pid \(MuffleTapEngine.get(object, kAudioProcessPropertyPID, pid_t(0)) ?? 0)"
        case let bundleID: bundleID
        }
    }
}
