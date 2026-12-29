import Foundation
import UIKit
import os

@MainActor
final class MapBackgroundEvents: NSObject, UIApplicationDelegate {
    private static let log = Logger(subsystem: "SnatchDash", category: "OfflineMaps")
    private static let deliveries = MapBackgroundDeliveries()

    static let manager = MapPackManager(
        root: MapPackStore.application.root, maps: MapPackStore.application.maps,
        finishBackground: { identifier in await deliveries.finish(identifier) }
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

@MainActor
final class MapBackgroundDeliveries {
    private var pending: [String: [(id: UUID, completion: () -> Void)]] = [:]
    private var earlyBarriers: Set<String> = []

    func register(_ identifier: String, completion: @escaping () -> Void) -> UUID? {
        if earlyBarriers.remove(identifier) != nil {
            completion()
            return nil
        }
        let id = UUID()
        pending[identifier, default: []].append((id, completion))
        return id
    }

    func fail(_ identifier: String, id: UUID) {
        guard let index = pending[identifier]?.firstIndex(where: { $0.id == id }),
            let handler = pending[identifier]?.remove(at: index)
        else { return }
        if pending[identifier]?.isEmpty == true { pending[identifier] = nil }
        handler.completion()
    }

    func finish(_ identifier: String) {
        guard let handlers = pending.removeValue(forKey: identifier) else {
            earlyBarriers.insert(identifier)
            return
        }
        for handler in handlers { handler.completion() }
    }
}
