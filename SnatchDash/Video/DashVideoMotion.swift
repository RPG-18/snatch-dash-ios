/// Pure motion policy: the initial transition is independent of the clock's origin.
struct DashVideoMotion: Sendable {
    private(set) var profile: DashVideoProfile = .idle
    private var lastTransition: Duration?

    @discardableResult
    mutating func update(speed: Double, now: Duration) -> DashVideoProfile {
        let requested: DashVideoProfile
        switch profile {
        case .idle: requested = speed > 0.9 ? .moving : .idle
        case .moving: requested = speed < 0.5 ? .idle : .moving
        }
        guard requested != profile else { return profile }
        if let lastTransition, now - lastTransition < .seconds(2) { return profile }
        profile = requested
        lastTransition = now
        return profile
    }
}
