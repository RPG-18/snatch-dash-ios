import AVFoundation
import Foundation
import Testing
import ThorMapKit

@testable import SnatchDash

@MainActor
@Suite struct RideSpeechTests {
    @Test(arguments: [false, true])
    func foregroundRecoveryDropsStaleSpeechWithoutUnpausingAnOrdinaryInterruption(_ lateSuspension: Bool) {
        let cue = RideVoiceCue(context: .arrival(UUID()), content: .arrived)
        let playback = SpeechProbe()
        let speech = RideSpeechSession(playback: playback, isCurrent: { $0 == cue })
        speech.setForeground(true)
        speech.handleInterruption(.began, options: [], wasSuspended: false)
        speech.receive(.announce(cue))
        speech.setForeground(true)
        #expect(playback.events == [.stopped])

        speech.setForeground(false)
        speech.setForeground(true)
        if lateSuspension { speech.handleInterruption(.began, options: [], wasSuspended: true) }
        speech.handleInterruption(.ended, options: .shouldResume, wasSuspended: false)
        #expect(playback.events == [.stopped])
        speech.receive(.announce(cue))
        #expect(playback.events == [.stopped, .played(.arrived)])
    }

    @Test(arguments: [false, true], [false, true])
    func newCueAfterForegroundWaitsForSystemPermission(_ shouldResume: Bool, _ cancelled: Bool) {
        let cue = RideVoiceCue(context: .arrival(UUID()), content: .arrived)
        let playback = SpeechProbe()
        let speech = RideSpeechSession(playback: playback, isCurrent: { $0 == cue })
        speech.setForeground(true)
        speech.handleInterruption(.began, options: [], wasSuspended: false)
        speech.setForeground(false)
        speech.setForeground(true)
        speech.receive(.announce(cue))
        #expect(playback.events == [.stopped])
        if cancelled { speech.receive(.clear) }
        let options: AVAudioSession.InterruptionOptions = shouldResume ? .shouldResume : []
        speech.handleInterruption(.ended, options: options, wasSuspended: false)
        speech.handleInterruption(.ended, options: options, wasSuspended: false)
        if cancelled {
            #expect(playback.events == [.stopped, .stopped])
        } else {
            #expect(playback.events == (shouldResume ? [.stopped, .played(.arrived)] : [.stopped]))
        }
    }

    @Test func foregroundRecoversFromSuspensionWithoutSystemEnd() {
        let cue = RideVoiceCue(context: .arrival(UUID()), content: .arrived)
        let playback = SpeechProbe()
        let speech = RideSpeechSession(playback: playback, isCurrent: { $0 == cue })
        speech.handleInterruption(.began, options: [], wasSuspended: true)
        speech.receive(.announce(cue))
        speech.setForeground(true)
        #expect(playback.events == [.stopped])
        speech.receive(.announce(cue))
        #expect(playback.events == [.stopped, .played(.arrived)])
    }

    @Test func interruptionNeverReplaysTheOldRouteAfterReplacementOrCancellation() async throws {
        let engine = try ThorMapEngine()
        let start = GeoPoint(latitude: 0, longitude: 0)
        let before = try await engine.makeRoute([start, .init(latitude: 0, longitude: 1)]).version
        let after = try await engine.makeRoute([start, .init(latitude: 1, longitude: 0)]).version
        let first = RideVoiceCue(context: .maneuver(before, 0), content: .turn(.advance300, .left, roundaboutExit: nil))
        let replacement = RideVoiceCue(context: .maneuver(after, 0), content: .turn(.now, .right, roundaboutExit: nil))
        let playback = SpeechProbe()
        var context: RideVoiceCue.Context? = first.context
        let player = RideSpeechPlayer(playback: playback, isCurrent: { $0.context == context })

        player.receive(.announce(first))
        player.beginInterruption()
        player.receive(.announce(first))
        context = replacement.context
        player.endInterruption(shouldResume: true)
        #expect(playback.events == [.played(first.content), .stopped])

        player.beginInterruption()
        player.receive(.announce(replacement))
        context = nil
        player.receive(.clear)
        player.endInterruption(shouldResume: true)
        #expect(playback.events == [.played(first.content), .stopped, .stopped, .stopped])

        player.beginInterruption()
        context = replacement.context
        player.receive(.announce(replacement))
        player.endInterruption(shouldResume: true)
        #expect(playback.events.suffix(2) == [.stopped, .played(replacement.content)])
    }

    @Test func resumingWithoutSystemPermissionDiscardsPendingCue() {
        let cue = RideVoiceCue(context: .arrival(UUID()), content: .arrived)
        let playback = SpeechProbe()
        let player = RideSpeechPlayer(playback: playback, isCurrent: { $0 == cue })
        player.beginInterruption()
        player.receive(.announce(cue))
        player.endInterruption(shouldResume: false)
        player.endInterruption(shouldResume: true)
        #expect(playback.events == [.stopped])
    }
}

@MainActor
private final class SpeechProbe: RideSpeechPlayback {
    enum Event: Equatable { case played(RideVoiceCue.Content), stopped }
    private(set) var events: [Event] = []

    func play(_ content: RideVoiceCue.Content) { events.append(.played(content)) }
    func stop() { events.append(.stopped) }
}
