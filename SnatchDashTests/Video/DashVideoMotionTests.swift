import Testing

@testable import SnatchDash

struct DashVideoMotionTests {
    @Test(arguments: [-100, 0, 10_000])
    func firstTransitionDoesNotDependOnClockOrigin(origin: Int) {
        var motion = DashVideoMotion()
        #expect(motion.profile == .idle)
        #expect(motion.update(speed: 0.91, now: .seconds(origin)) == .moving)
        #expect(motion.profile.fps == 4)
        #expect(motion.profile.bitrate == 200_000)
        #expect(motion.profile.interval == .milliseconds(250))
    }

    @Test(arguments: [0.5, 0.7, 0.9])
    func hysteresisIncludesBothExactBoundaries(speed: Double) {
        var idle = DashVideoMotion()
        #expect(idle.update(speed: speed, now: .zero) == .idle)
        var moving = DashVideoMotion()
        #expect(moving.update(speed: 1, now: .zero) == .moving)
        #expect(moving.update(speed: speed, now: .seconds(10)) == .moving)
    }

    @Test func reverseTransitionsRequireTwoSecondsSinceActualSwitch() {
        var motion = DashVideoMotion()
        #expect(motion.update(speed: 1, now: .seconds(100)) == .moving)
        #expect(motion.update(speed: 0, now: .milliseconds(101_999)) == .moving)
        #expect(motion.update(speed: 0, now: .seconds(102)) == .idle)
        #expect(motion.profile.fps == 2)
        #expect(motion.profile.bitrate == 100_000)
        #expect(motion.profile.interval == .milliseconds(500))
        #expect(motion.update(speed: 2, now: .milliseconds(103_999)) == .idle)
        #expect(motion.update(speed: 2, now: .seconds(104)) == .moving)
    }

    @Test func unavailableSpeedDoesNotSwitchProfiles() {
        var motion = DashVideoMotion()
        #expect(motion.update(speed: .nan, now: .zero) == .idle)
        #expect(motion.update(speed: 1, now: .zero) == .moving)
        #expect(motion.update(speed: .nan, now: .seconds(3)) == .moving)
    }
}
