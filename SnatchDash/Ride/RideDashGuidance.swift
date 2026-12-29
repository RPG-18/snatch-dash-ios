import Foundation

extension RideRoute.Maneuver {
    private static let glyphs: [RideRoute.Turn: UInt8] = [
        .straight: 0x09, .waypoint: 0x09, .finish: 0, .arrive: 0,
        .slightLeft: 0x18, .slightRight: 0x19, .left: 0x14, .right: 0x15, .hardLeft: 0x16, .hardRight: 0x17,
        .forkLeft: 0x06, .forkRight: 0x05, .uturnLeft: 0x3D, .uturnRight: 0x1A,
        .boardFerry: 0x3E, .leaveFerry: 0x3E, .exitLeft: 0x08, .exitRight: 0x07,
    ]

    var dashGlyph: UInt8 {
        guard turn == .enterRoundabout || turn == .leaveRoundabout else { return Self.glyphs[turn] ?? 0x09 }
        guard let clockwise else { return 0x09 }
        let base: UInt8 = clockwise ? 0x0A : 0x31
        switch roundaboutExit {
        case let exit? where (1...9).contains(exit): return base + UInt8(exit)
        case let exit? where (10...19).contains(exit): return (clockwise ? 0x46 : 0x50) + UInt8(exit - 10)
        default: return base
        }
    }
}

extension K1GGuidanceSnapshot {
    init(
        maneuver: RideRoute.Maneuver, destinationTitle: String, metersToManeuver: Double, metersRemaining: Double,
        secondsRemaining: Double, now: Date, calendar: Calendar = .current, lifetime: DashCodecGeneration
    ) {
        let code = maneuver.dashGlyph
        let primary = Self.dashDistance(metersToManeuver)
        let total = Self.dashDistance(metersRemaining)
        let hour = calendar.dateComponents([.hour, .minute], from: now.addingTimeInterval(secondsRemaining.rounded()))
        let eta = String(format: "%02d%02d", hour.hour ?? 0, hour.minute ?? 0)
        let street = maneuver.roadName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = street.isEmpty ? destinationTitle : maneuver.roadName ?? destinationTitle
        let navigation = K1GNavigationSnapshot(
            maneuver: code, primaryDistance: primary.value, primaryUnit: primary.unit,
            totalDistance: total.value, totalUnit: total.unit)
        self.init(title: title, etaHHMM: eta, navigation: navigation, lifetime: lifetime)
    }

    private static func dashDistance(_ meters: Double) -> (value: UInt16, unit: UInt8) {
        if meters < 1000 { return (UInt16(meters), 0x30) }
        return (UInt16(min(meters / 100, Double(UInt16.max))), 0x10)
    }
}
