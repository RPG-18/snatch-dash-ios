import AVFoundation
import Foundation
import Testing
import ThorMapKit

@testable import SnatchDash

@MainActor
@Suite struct RideSpeechTests {
    @Test func staleCompletionCannotDeactivateReplacementAtSameAddress() throws {
        let gate = RideSpeechCompletionGate()
        let utterance = NSObject()
        let other = NSObject()
        defer { withExtendedLifetime((utterance, other)) {} }
        let id = ObjectIdentifier(utterance)

        gate.begin(id)
        let stale = try #require(gate.token(for: id))
        #expect(gate.cancel())

        gate.begin(id)
        let replacement = try #require(gate.token(for: id))
        #expect(gate.token(for: ObjectIdentifier(other)) == nil)
        #expect(!gate.finish(stale))
        #expect(gate.token(for: id) == replacement)
        #expect(gate.finish(replacement))
        #expect(!gate.finish(replacement))

        gate.begin(id)
        let cancelled = try #require(gate.token(for: id))
        #expect(gate.cancel())
        #expect(gate.token(for: id) == nil)
        #expect(!gate.finish(cancelled))
        #expect(!gate.cancel())
    }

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
        playback.allowsActivation = false
        speech.receive(.announce(cue))
        #expect(playback.attempts == 1)
        #expect(playback.events == [.stopped])
        if cancelled { speech.receive(.clear) }
        let options: AVAudioSession.InterruptionOptions = shouldResume ? .shouldResume : []
        playback.allowsActivation = true
        speech.handleInterruption(.ended, options: options, wasSuspended: false)
        speech.handleInterruption(.ended, options: options, wasSuspended: false)
        if cancelled {
            #expect(playback.events == [.stopped, .stopped])
        } else {
            #expect(playback.events == (shouldResume ? [.stopped, .played(.arrived)] : [.stopped]))
        }
    }

    @Test func freshCueCanReactivateAfterForegroundWithoutSystemEnd() {
        let stale = RideVoiceCue(context: .arrival(UUID()), content: .arrived)
        let fresh = RideVoiceCue(context: .arrival(UUID()), content: .arrived)
        let playback = SpeechProbe()
        var current = stale
        let speech = RideSpeechSession(playback: playback, isCurrent: { $0 == current })
        speech.setForeground(true)
        speech.handleInterruption(.began, options: [], wasSuspended: false)
        speech.receive(.announce(stale))
        speech.setForeground(true)
        speech.setForeground(false)
        speech.receive(.announce(stale))
        speech.setForeground(true)
        speech.handleInterruption(.began, options: [], wasSuspended: true)
        current = fresh
        speech.receive(.announce(stale))
        #expect(playback.attempts == 0)
        #expect(playback.events == [.stopped])

        speech.receive(.announce(fresh))
        speech.handleInterruption(.ended, options: .shouldResume, wasSuspended: false)
        #expect(playback.attempts == 1)
        #expect(playback.events == [.stopped, .played(fresh.content)])
    }

    @Test func anotherFreshCueCanReactivateAfterFailedActivation() async throws {
        let version = try await ThorMapEngine().makeRoute([
            .init(latitude: 0, longitude: 0), .init(latitude: 0, longitude: 1),
        ]).version
        let context = RideVoiceCue.Context.maneuver(version, 0)
        let first = RideVoiceCue(context: context, content: .turn(.advance300, .left, roundaboutExit: nil))
        let next = RideVoiceCue(context: context, content: .turn(.now, .left, roundaboutExit: nil))
        let playback = SpeechProbe()
        var current = first
        let speech = RideSpeechSession(playback: playback, isCurrent: { $0 == current })
        speech.setForeground(true)
        speech.handleInterruption(.began, options: [], wasSuspended: false)
        speech.setForeground(false)
        speech.setForeground(true)
        playback.allowsActivation = false
        speech.receive(.announce(first))
        #expect(playback.events == [.stopped])
        #expect(playback.attempts == 1)

        playback.allowsActivation = true
        current = next
        speech.receive(.announce(next))
        speech.handleInterruption(.ended, options: .shouldResume, wasSuspended: false)
        #expect(playback.attempts == 2)
        #expect(playback.events == [.stopped, .played(next.content)])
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
    private(set) var attempts = 0
    var allowsActivation = true

    func play(_ content: RideVoiceCue.Content) -> Bool {
        attempts += 1
        guard allowsActivation else { return false }
        events.append(.played(content))
        return true
    }
    func stop() { events.append(.stopped) }
}
