import Foundation
import UIKit
import os

@MainActor
final class MapBackgroundEvents: NSObject, UIApplicationDelegate {
    private static let log = Logger(subsystem: "SnatchDash", category: "OfflineMaps")
    private static let deliveries = MapBackgroundDeliveries()

    static let manager = MapPackManager(
        root: MapPackStore.application.root, maps: MapPackStore.application.maps,
        transfer: MapTransfer(stagingDirectory: MapPackStore.application.staging, batches: deliveries.batches),
        finishBackground: { barrier in await deliveries.finish(barrier) }
    )

    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard MapTransfer.ownsSession(identifier: identifier) else {
            completionHandler()
            return
        }
        guard let id = Self.deliveries.register(identifier, completion: completionHandler) else { return }
        Task {
            do {
                try await Self.manager.start()
            } catch {
                Self.log.error("Offline maps recovery: \(error, privacy: .public)")
                Self.deliveries.fail(identifier, id: id)
            }
        }
    }

    static func start() async {
        do {
            try await manager.start()
        } catch {
            log.error("Offline maps recovery: \(error, privacy: .public)")
        }
    }

    #if DEBUG
        private static var acceptanceRequested = false

        static func requestAcceptanceDownload() async {
            let arguments = ProcessInfo.processInfo.arguments
            guard !acceptanceRequested, let flag = arguments.firstIndex(of: "--offline-map-install"),
                let code = arguments.dropFirst(flag + 1).first
            else { return }
            acceptanceRequested = true
            do {
                let allowsCellular = arguments.contains("--offline-map-allow-cellular")
                let operation = try await manager.install(code, allowsCellular: allowsCellular)
                log.notice("Offline map acceptance operation: \(operation.uuidString, privacy: .public)")
            } catch {
                log.error("Offline map acceptance request: \(error, privacy: .public)")
            }
        }
    #endif

}

struct MapBackgroundBarrier: Hashable, Sendable {
    let identifier: String
    let batch: UUID
}

/// Correlates registrations with the delegate callback before its event enters the stream.
final class MapBackgroundBatches: Sendable {
    private enum State {
        case open(UUID), early(UUID), ready(UUID)
    }

    private let states = OSAllocatedUnfairLock(initialState: [String: State]())

    func register(_ identifier: String) -> MapBackgroundBarrier? {
        states.withLock { states in
            let batch: UUID
            switch states[identifier] {
            case .open(let current):
                batch = current
            case .early(let early):
                states[identifier] = nil
                batch = early
            case .ready:
                states[identifier] = nil
                return nil
            case nil:
                batch = UUID()
                states[identifier] = .open(batch)
            }
            return MapBackgroundBarrier(identifier: identifier, batch: batch)
        }
    }

    func emit(_ identifier: String) -> MapBackgroundBarrier {
        states.withLock { states in
            let batch: UUID
            switch states[identifier] {
            case .open(let current):
                states[identifier] = nil
                batch = current
            case .early(let early), .ready(let early):
                batch = early
            case nil:
                batch = UUID()
                states[identifier] = .early(batch)
            }
            return MapBackgroundBarrier(identifier: identifier, batch: batch)
        }
    }

    func processed(_ barrier: MapBackgroundBarrier) {
        states.withLock { states in
            if case .early(barrier.batch) = states[barrier.identifier] {
                states[barrier.identifier] = .ready(barrier.batch)
            }
        }
    }
}

@MainActor
final class MapBackgroundDeliveries {
    let batches = MapBackgroundBatches()
    private var pending: [String: [(id: UUID, batch: UUID, completion: () -> Void)]] = [:]

    func register(_ identifier: String, completion: @escaping () -> Void) -> UUID? {
        guard let barrier = batches.register(identifier) else {
            completion()
            return nil
        }
        let id = UUID()
        pending[identifier, default: []].append((id, barrier.batch, completion))
        return id
    }

    func fail(_ identifier: String, id: UUID) {
        guard let index = pending[identifier]?.firstIndex(where: { $0.id == id }),
            let handler = pending[identifier]?.remove(at: index)
        else { return }
        if pending[identifier]?.isEmpty == true { pending[identifier] = nil }
        handler.completion()
    }

    func finish(_ barrier: MapBackgroundBarrier) {
        batches.processed(barrier)
        var completions: [() -> Void] = []
        pending[barrier.identifier]?.removeAll { handler in
            guard handler.batch == barrier.batch else { return false }
            completions.append(handler.completion)
            return true
        }
        if pending[barrier.identifier]?.isEmpty == true { pending[barrier.identifier] = nil }
        for completion in completions { completion() }
    }
}
