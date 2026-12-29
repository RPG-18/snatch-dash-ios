import Foundation
import ThorMapKit

struct RideVoiceCue: Equatable, Sendable {
    enum Phase: Int, Sendable { case advance300, advance150, now }
    enum Context: Equatable, Sendable { case maneuver(RouteVersion, Int), arrival(UUID) }
    enum Content: Equatable, Sendable { case turn(Phase, RideRoute.Turn, roundaboutExit: Int?), arrived }

    let context: Context
    let content: Content
}

enum RideVoiceEvent: Equatable, Sendable {
    case clear
    case announce(RideVoiceCue)
}

struct RideVoiceCues {
    private var context: RideVoiceCue.Context?
    private var mostUrgent: RideVoiceCue.Phase?

    static func phase(for distance: Double) -> RideVoiceCue.Phase? {
        guard distance >= 0 else { return nil }
        switch distance {
        case ...60: return .now
        case ...150: return .advance150
        case ...300: return .advance300
        default: return nil
        }
    }

    mutating func next(
        version: RouteVersion, index: Int, turn: RideRoute.Turn, roundaboutExit: Int?, distance: Double
    ) -> RideVoiceCue? {
        let current = RideVoiceCue.Context.maneuver(version, index)
        if current != context {
            context = current
            mostUrgent = nil
        }
        guard turn != .finish, turn != .arrive, let phase = Self.phase(for: distance) else { return nil }
        if let mostUrgent, phase.rawValue <= mostUrgent.rawValue { return nil }
        mostUrgent = phase
        return RideVoiceCue(context: current, content: .turn(phase, turn, roundaboutExit: roundaboutExit))
    }

    mutating func reset() {
        context = nil
        mostUrgent = nil
    }
}
