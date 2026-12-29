import Foundation
import ThorMapKit

struct RideRoute: Sendable {
    enum Turn: String, Sendable {
        case straight, slightLeft, slightRight, left, right, hardLeft, hardRight, forkLeft, forkRight
        case uturnLeft, uturnRight, enterRoundabout, leaveRoundabout, boardFerry, leaveFerry
        case exitLeft, exitRight, finish, waypoint, arrive
    }

    enum Traffic: String, Sendable {
        case unknown, blocked, free, light, hard, veryHard

        var mapColor: SegmentColor {
            switch self {
            case .unknown: .rgb(144, 144, 144)
            case .blocked: .rgb(0, 0, 0)
            case .free: .rgb(0, 255, 0)
            case .light: .rgb(255, 255, 0)
            case .hard: .rgb(255, 0, 0)
            case .veryHard: .rgb(160, 0, 0)
            }
        }
    }

    struct Section: Sendable {
        let segment: Int
        let fraction: Double
        let endSegment: Int
        let turn: Turn
        let roadName: String?
        let roundaboutExit: Int?
    }

    struct Maneuver: Sendable {
        let turn: Turn
        let roadName: String?
        let coordinate: GeoPoint
        let metersAlongRoute: Double
        var clockwise: Bool?
        var roundaboutExit: Int?
    }

    let geometry: [GeoPoint]
    let traffic: [Traffic]
    let maneuvers: [Maneuver]
    let cumulativeMeters: [Double]
    let providerMeters: Double
    let secondsWithTraffic: Double

    init?(
        geometry: [GeoPoint], sections: some Sequence<Section>, traffic: [Traffic],
        providerMeters: Double, secondsWithTraffic: Double
    ) {
        guard geometry.count >= 2 else { return nil }
        var cumulative = [0.0]
        cumulative.reserveCapacity(geometry.count)
        var total = 0.0
        for index in 1..<geometry.count {
            total += Self.distance(geometry[index - 1], geometry[index])
            cumulative.append(total)
        }
        self.geometry = geometry
        self.traffic = traffic
        self.providerMeters = providerMeters
        self.secondsWithTraffic = secondsWithTraffic
        cumulativeMeters = cumulative
        var maneuvers: [Maneuver] = []
        var entry: (index: Int, segment: Int)?
        var previousSegment = 0
        for (offset, section) in sections.enumerated() {
            let index = section.segment
            guard (0..<(geometry.count - 1)).contains(index), section.fraction.isFinite else { continue }
            let preceding = previousSegment
            previousSegment = index
            if offset == 0 { continue }
            let start = geometry[index]
            let end = geometry[index + 1]
            let fraction = min(1, max(0, section.fraction))
            let roundabout = section.turn == .enterRoundabout || section.turn == .leaveRoundabout
            let coordinate = GeoPoint(
                latitude: start.latitude + (end.latitude - start.latitude) * fraction,
                longitude: start.longitude + (end.longitude - start.longitude) * fraction)
            let direction: Bool?
            switch section.turn {
            case .enterRoundabout:
                let firstArcSegment = fraction == 1 ? index + 1 : index
                entry = (maneuvers.count, firstArcSegment)
                direction = Self.clockwise(geometry, from: firstArcSegment, endSegment: section.endSegment)
            case .leaveRoundabout:
                let last = fraction == 0 ? index - 1 : index
                direction = Self.clockwise(geometry, from: entry?.segment ?? preceding, endSegment: last)
                if let entry {
                    maneuvers[entry.index].clockwise = direction
                    if maneuvers[entry.index].roundaboutExit == nil {
                        maneuvers[entry.index].roundaboutExit = section.roundaboutExit
                    }
                }
                entry = nil
            default:
                direction = nil
            }
            maneuvers.append(
                Maneuver(
                    turn: section.turn, roadName: section.roadName, coordinate: coordinate,
                    metersAlongRoute: cumulative[index] + (cumulative[index + 1] - cumulative[index]) * fraction,
                    clockwise: direction, roundaboutExit: roundabout ? section.roundaboutExit : nil))
        }
        maneuvers.append(
            Maneuver(
                turn: .arrive, roadName: nil, coordinate: geometry[geometry.count - 1], metersAlongRoute: total,
                clockwise: nil, roundaboutExit: nil))
        self.maneuvers = maneuvers
    }

    private static let radians = Double.pi / 180

    static func distance(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        let latitude = sin((b.latitude - a.latitude) * radians / 2)
        let longitude = sin((b.longitude - a.longitude) * radians / 2)
        let arc = latitude * latitude + cos(a.latitude * radians) * cos(b.latitude * radians) * longitude * longitude
        return 12_742_000 * atan2(sqrt(arc), sqrt(max(0, 1 - arc)))
    }

    private static func bearing(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        let start = a.latitude * radians
        let end = b.latitude * radians
        let delta = (b.longitude - a.longitude) * radians
        return atan2(sin(delta) * cos(end), cos(start) * sin(end) - sin(start) * cos(end) * cos(delta))
    }

    private static func clockwise(_ points: [GeoPoint], from start: Int, endSegment: Int) -> Bool? {
        let last = min(endSegment, points.count - 2) + 1
        guard last - start >= 2 else { return nil }
        var previous = bearing(points[start], points[start + 1])
        var sum = 0.0
        for index in (start + 1)..<last {
            let next = bearing(points[index], points[index + 1])
            let delta = next - previous
            sum += atan2(sin(delta), cos(delta))
            previous = next
        }
        return sum == 0 ? nil : sum > 0
    }
}
