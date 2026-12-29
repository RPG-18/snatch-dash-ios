import Foundation
import Testing

@testable import SnatchDash

@Suite struct RideDashGuidanceTests {
    @Test func guidanceUsesAndroidUnitThresholdsAndLocalETA() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let beforeMidnight = Date(timeIntervalSince1970: 86_399)
        let maneuver = RideRoute.Maneuver(
            turn: .right, roadName: " \t ", coordinate: .init(latitude: 0, longitude: 0), metersAlongRoute: 0,
            clockwise: nil, roundaboutExit: nil)
        let packet = K1GGuidanceSnapshot(
            maneuver: maneuver, destinationTitle: "Harbor", metersToManeuver: 999.9, metersRemaining: 1099.9,
            secondsRemaining: 61, now: beforeMidnight, calendar: calendar, lifetime: DashCodecGeneration())
        let active = packet.navigation
        #expect(packet.title == "Harbor")
        #expect(packet.etaHHMM == "0001")
        #expect(active.primaryDistance == 999)
        #expect(active.primaryUnit == 0x30)
        #expect(active.totalDistance == 10)
        #expect(active.totalUnit == 0x10)
        #expect(active.maneuver == 0x15)
    }

    @Test(arguments: [
        (true as Bool?, 1 as Int?, UInt8(0x0B)), (true, 10, 0x46), (true, 19, 0x4F), (true, 20, 0x0A),
        (false, 0, 0x31), (false, 10, 0x50), (false, 19, 0x59), (nil, 2, 0x09),
    ])
    func roundaboutUsesTheAndroidGlyphRanges(_ row: (Bool?, Int?, UInt8)) {
        let (clockwise, exit, expected) = row
        let maneuver = RideRoute.Maneuver(
            turn: .leaveRoundabout, roadName: nil, coordinate: .init(latitude: 0, longitude: 0), metersAlongRoute: 0,
            clockwise: clockwise, roundaboutExit: exit)
        #expect(maneuver.dashGlyph == expected)
    }
}
