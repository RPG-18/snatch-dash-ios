import Testing
import ThorMapKit

@testable import SnatchDash

@Suite struct RideRouteTests {
    @Test(arguments: [true, false])
    func roundaboutUsesTheSameArcForEntryAndExit(_ clockwise: Bool) throws {
        let side = clockwise ? -0.001 : 0.001
        let points = [
            GeoPoint(latitude: 0, longitude: -0.001),
            GeoPoint(latitude: 0, longitude: 0),
            GeoPoint(latitude: 0, longitude: 0.001),
            GeoPoint(latitude: side, longitude: 0.001),
            GeoPoint(latitude: side, longitude: 0.002),
            GeoPoint(latitude: 2 * side, longitude: 0.002),
        ]
        let entry = RideRoute.Section(
            segment: 1, fraction: 0, endSegment: 3, turn: .enterRoundabout, roadName: nil, roundaboutExit: 1)
        let exit = RideRoute.Section(
            segment: 3, fraction: 0, endSegment: 4, turn: .leaveRoundabout, roadName: nil, roundaboutExit: 1)
        let initial = RideRoute.Section(
            segment: 0, fraction: 0, endSegment: 1, turn: .straight, roadName: nil, roundaboutExit: nil)
        let route = try #require(
            RideRoute(
                geometry: points, sections: [initial, entry, exit], traffic: [], providerMeters: 500,
                secondsWithTraffic: 150))
        #expect(route.maneuvers.prefix(2).map(\.clockwise) == [clockwise, clockwise])
        #expect(route.maneuvers.prefix(2).map(\.roundaboutExit) == [1, 1])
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
