import AVFoundation
import Foundation
import os

@MainActor
protocol RideSpeechPlayback: AnyObject {
    @discardableResult func play(_ content: RideVoiceCue.Content) -> Bool
    func stop()
}

@MainActor
final class RideSpeechPlayer {
    private let playback: any RideSpeechPlayback
    private let isCurrent: @MainActor (RideVoiceCue) -> Bool
    private var interrupted = false
    private var pending: RideVoiceCue?

    init(playback: any RideSpeechPlayback, isCurrent: @escaping @MainActor (RideVoiceCue) -> Bool) {
        self.playback = playback
        self.isCurrent = isCurrent
    }

    @discardableResult
    func receive(_ event: RideVoiceEvent, tryReactivation: Bool = false) -> Bool {
        switch event {
        case .clear:
            pending = nil
            playback.stop()
        case .announce(let cue):
            guard isCurrent(cue) else { return false }
            if interrupted {
                pending = cue
                if tryReactivation, playback.play(cue.content) {
                    interrupted = false
                    pending = nil
                    return true
                }
            } else {
                playback.play(cue.content)
            }
        }
        return false
    }

    func beginInterruption() {
        guard !interrupted else { return }
        interrupted = true
        pending = nil
        playback.stop()
    }

    func discardPending() { pending = nil }

    func endInterruption(shouldResume: Bool) {
        guard interrupted else { return }
        interrupted = false
        let cue = pending
        pending = nil
        if shouldResume, let cue, isCurrent(cue) { playback.play(cue.content) }
    }
}

@MainActor
final class RideSpeechSession {
    private let player: RideSpeechPlayer
    private var observer: (any NSObjectProtocol)?
    private var foreground = false
    private var ordinaryInterruption = false
    private var canReactivate = false

    init(playback: (any RideSpeechPlayback)?, isCurrent: @escaping @MainActor (RideVoiceCue) -> Bool) {
        player = RideSpeechPlayer(playback: playback ?? SystemRideSpeech(), isCurrent: isCurrent)
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                let type = AVAudioSession.InterruptionType(rawValue: raw)
            else { return }
            let flag = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            // Accept the legacy suspension marker without referencing the deprecated SDK constant.
            let suspended = notification.userInfo?["AVAudioSessionInterruptionWasSuspendedKey"] as? Bool == true
            MainActor.assumeIsolated {
                self?.handleInterruption(type, options: .init(rawValue: flag), wasSuspended: suspended)
            }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func setForeground(_ active: Bool) {
        guard active != foreground else { return }
        foreground = active
        guard active else { return }
        if ordinaryInterruption {
            player.discardPending()
            canReactivate = true
        } else {
            player.endInterruption(shouldResume: false)
        }
    }

    func handleInterruption(
        _ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions, wasSuspended: Bool
    ) {
        switch type {
        case .began:
            if wasSuspended {
                if !foreground { player.beginInterruption() }
            } else {
                ordinaryInterruption = true
                canReactivate = false
                player.beginInterruption()
            }
        case .ended:
            ordinaryInterruption = false
            canReactivate = false
            player.endInterruption(shouldResume: options.contains(.shouldResume))
        @unknown default: break
        }
    }

    func receive(_ event: RideVoiceEvent) {
        if player.receive(event, tryReactivation: foreground && ordinaryInterruption && canReactivate) {
            ordinaryInterruption = false
            canReactivate = false
        }
    }
}

final class RideSpeechCompletionGate: Sendable {
    private let current = OSAllocatedUnfairLock<(id: ObjectIdentifier, token: UUID)?>(initialState: nil)

    func begin(_ id: ObjectIdentifier) {
        let token = UUID()
        current.withLock { $0 = (id, token) }
    }

    func token(for id: ObjectIdentifier) -> UUID? {
        current.withLock { $0?.id == id ? $0?.token : nil }
    }

    func finish(_ token: UUID) -> Bool {
        current.withLock {
            guard $0?.token == token else { return false }
            $0 = nil
            return true
        }
    }

    func cancel() -> Bool {
        current.withLock {
            guard $0 != nil else { return false }
            $0 = nil
            return true
        }
    }
}

@MainActor
private final class SystemRideSpeech: NSObject, RideSpeechPlayback, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private nonisolated let completions = RideSpeechCompletionGate()
    private var active = false
    private static let log = Logger(subsystem: "io.github.rpg18.snatchdash", category: "ride-speech")

    override init() {
        super.init()
        synthesizer.usesApplicationAudioSession = true
        synthesizer.delegate = self
    }

    func play(_ content: RideVoiceCue.Content) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
            active = true
        } catch {
            Self.log.error("Could not activate navigation speech")
            return false
        }
        if completions.cancel() { synthesizer.stopSpeaking(at: .immediate) }
        let language = Locale.preferredLanguages.first ?? "en"
        let russian = Locale(identifier: language).language.languageCode?.identifier == "ru"
        let announcement = AVSpeechUtterance(string: RideVoicePhrase.text(for: content, russian: russian))
        announcement.voice = AVSpeechSynthesisVoice(language: russian ? "ru-RU" : "en-US")
        completions.begin(ObjectIdentifier(announcement))
        synthesizer.speak(announcement)
        return true
    }

    func stop() {
        if completions.cancel() { synthesizer.stopSpeaking(at: .immediate) }
        deactivate()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        complete(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        complete(ObjectIdentifier(utterance))
    }

    private nonisolated func complete(_ identifier: ObjectIdentifier) {
        // Resolve the playback before the delegate returns and the utterance address can be reused.
        guard let token = completions.token(for: identifier) else { return }
        Task { @MainActor [weak self] in
            guard let self, self.completions.finish(token) else { return }
            self.deactivate()
        }
    }

    private func deactivate() {
        guard active else { return }
        active = false
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            Self.log.error("Could not release navigation speech audio session")
        }
    }
}
