import Foundation
import ThorMapKit
import os

final class RideMapPressure: Sendable {
    enum Signal { case thermal(Bool), memory(Bool) }

    private struct Flags: Equatable, Sendable {
        var thermal = false
        var memory = false
    }

    private struct State: Sendable {
        var desired = Flags()
        var applied = Flags()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let apply: @Sendable (Bool, Bool) throws -> Void

    init(apply: @escaping @Sendable (Bool, Bool) throws -> Void) {
        self.apply = apply
    }

    func update(_ signal: Signal) throws {
        try state.withLock {
            switch signal {
            case .thermal(let active): $0.desired.thermal = active
            case .memory(let active): $0.desired.memory = active
            }
            do {
                try applyPending(&$0)
            } catch ThorMapError.busy {
                // A stopping renderer cannot accept pressure changes until the next start.
            }
        }
    }

    func flush() throws {
        try state.withLock { try applyPending(&$0) }
    }

    private func applyPending(_ state: inout State) throws {
        guard state.desired != state.applied else { return }
        try apply(state.desired.thermal, state.desired.memory)
        state.applied = state.desired
    }
}

/// The immutable observer token is only used to unregister on deinit.
final class RideMapPressureMonitor: @unchecked Sendable {
    private let memory: any DispatchSourceMemoryPressure
    private let thermal: any NSObjectProtocol

    init(pressure: RideMapPressure) {
        let refreshThermal: @Sendable () -> Void = {
            // ProcessInfo.thermalState is safe to query from the posting thread.
            Self.update(pressure, .thermal(ProcessInfo.processInfo.thermalState == .critical))
        }
        thermal = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { _ in refreshThermal() }
        refreshThermal()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical])
        source.setEventHandler { [weak source] in
            guard let source else { return }
            Self.update(pressure, .memory(!source.data.intersection([.warning, .critical]).isEmpty))
        }
        memory = source
        source.activate()
    }

    deinit {
        memory.cancel()
        NotificationCenter.default.removeObserver(thermal)
    }

    private static func update(_ pressure: RideMapPressure, _ signal: RideMapPressure.Signal) {
        do {
            try pressure.update(signal)
        } catch {
            Logger(subsystem: "io.github.rpg18.snatchdash", category: "ride-map").error("Pressure update failed")
        }
    }
}
