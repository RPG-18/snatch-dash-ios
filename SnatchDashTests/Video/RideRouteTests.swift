import Testing
import ThorMapKit

@testable import SnatchDash

@Suite struct RideRouteTests {
    @Test(arguments: [true, false])
    func roundaboutUsesTheSameArcForEntryAndExit(_ clockwise: Bool) throws {
        let side = clockwise ? -0.001 : 0.001
        let points = [
            GeoPoint(latitude: -side, longitude: 0),
            GeoPoint(latitude: 0, longitude: 0),
            GeoPoint(latitude: 0, longitude: 0.001),
            GeoPoint(latitude: side, longitude: 0.002),
            GeoPoint(latitude: 2 * side, longitude: 0.003),
        ]
        let exit = RideRoute.Section(
            segment: 3, fraction: 0, endSegment: 3, turn: .leaveRoundabout, roadName: nil, roundaboutExit: 1)
        let initial = RideRoute.Section(
            segment: 0, fraction: 0, endSegment: 1, turn: .straight, roadName: nil, roundaboutExit: nil)
        let noArc = RideRoute.Section(
            segment: 3, fraction: 1, endSegment: 3, turn: .enterRoundabout, roadName: nil, roundaboutExit: 1)
        let glyph: UInt8 = clockwise ? 0x0B : 0x32
        for (segment, fraction) in [(0, 1.0), (1, 0.0)] {
            let entry = RideRoute.Section(
                segment: segment, fraction: fraction, endSegment: 2, turn: .enterRoundabout, roadName: nil,
                roundaboutExit: nil)
            let route = try #require(
                RideRoute(
                    geometry: points, sections: [initial, entry, exit, noArc], traffic: [], providerMeters: 500,
                    secondsWithTraffic: 150))
            #expect(route.maneuvers.prefix(2).map(\.clockwise) == [clockwise, clockwise])
            #expect(route.maneuvers.prefix(2).map(\.roundaboutExit) == [1, 1])
            let cue = RideVoiceCue.Content.turn(
                .now, .enterRoundabout, roundaboutExit: route.maneuvers[0].roundaboutExit)
            let russianPhrase = "Сейчас, въезжайте на круг, затем съезжайте на съезде номер 1"
            #expect(RideVoicePhrase.text(for: cue, russian: true) == russianPhrase)
            #expect(RideVoicePhrase.text(for: cue, russian: false) == "Now, enter the roundabout and take exit 1")
            #expect(route.maneuvers.prefix(2).map(\.dashGlyph) == [glyph, glyph])
            #expect(route.maneuvers[0].coordinate == points[1])
            #expect(route.maneuvers[0].metersAlongRoute == route.cumulativeMeters[1])
            #expect(route.maneuvers[2].clockwise == nil)
        }
    }

    @Test(arguments: [nil, 0, -1] as [Int?])
    func roundaboutEntryWithoutPositiveExitUsesGenericPhrase(exit: Int?) {
        let cue = RideVoiceCue.Content.turn(.now, .enterRoundabout, roundaboutExit: exit)
        #expect(RideVoicePhrase.text(for: cue, russian: true) == "Сейчас, въезжайте на круг")
        #expect(RideVoicePhrase.text(for: cue, russian: false) == "Now, enter the roundabout")
    }

    @Test func preservesGeometryAndTrafficAndUsesSectionFractionsForTurns() throws {
        let geometry = [
            GeoPoint(latitude: 0, longitude: 0), GeoPoint(latitude: 0, longitude: 0.001),
            GeoPoint(latitude: 0.002, longitude: 0.001),
        ]
        let sections: [RideRoute.Section] = [
            .init(segment: 0, fraction: 0, endSegment: 1, turn: .left, roadName: "Initial", roundaboutExit: nil),
            .init(segment: 1, fraction: 0.25, endSegment: 1, turn: .right, roadName: "Turn", roundaboutExit: nil),
            .init(segment: 2, fraction: 0, endSegment: 2, turn: .waypoint, roadName: nil, roundaboutExit: nil),
        ]
        let route = try #require(
            RideRoute(
                geometry: geometry, sections: sections, traffic: [.hard, .free],
                providerMeters: 403, secondsWithTraffic: 150))

        #expect(route.geometry == geometry)
        #expect(route.traffic == [.hard, .free])
        #expect(route.providerMeters == 403)
        #expect(route.secondsWithTraffic == 150)
        #expect(route.maneuvers.map(\.turn) == [.right, .arrive])
        let turn = try #require(route.maneuvers.first)
        #expect(turn.roadName == "Turn")
        #expect(turn.coordinate == GeoPoint(latitude: 0.0005, longitude: 0.001))
        #expect(abs(turn.metersAlongRoute - 166.79239) < 0.01)
        let arrival = try #require(route.maneuvers.last)
        #expect(arrival.coordinate == geometry.last)
        #expect(arrival.metersAlongRoute == route.cumulativeMeters.last)
        #expect(arrival.metersAlongRoute != route.providerMeters)
    }
}
