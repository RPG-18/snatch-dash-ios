import CoreVideo
import Foundation
import ThorMapKit
import os

/// The map store is pinned to the ride; a renderer epoch is pinned only to a video stream.
final class RideMapSource: Sendable {
    private struct Output: Sendable {
        var profile = DashVideoProfile.idle
        var selected = false
        var discontinuity = false
        var scene: DashCodecGeneration?
    }

    let rejectedArchives: Bool
    private let store: MapStore
    private let lease: MapAccess.Lease
    private let camera: MapCamera
    private let renderer: MapRenderer
    private let diagnostics: RideMapDiagnostics
    private let pressure: RideMapPressure
    private let pressureMonitor: RideMapPressureMonitor
    private let epoch = OSAllocatedUnfairLock<StreamEpoch?>(initialState: nil)
    private let output = OSAllocatedUnfairLock(initialState: Output())

    private init(
        store: MapStore, lease: MapAccess.Lease, camera: MapCamera, renderer: MapRenderer,
        rejectedArchives: Bool, diagnostics: RideMapDiagnostics
    ) {
        self.store = store
        self.lease = lease
        self.camera = camera
        self.renderer = renderer
        self.rejectedArchives = rejectedArchives
        self.diagnostics = diagnostics
        pressure = RideMapPressure { thermal, memory in
            try withExtendedLifetime(lease) { try renderer.setPressure(thermal: thermal, memory: memory) }
        }
        pressureMonitor = RideMapPressureMonitor(pressure: pressure)
    }

    deinit {
        // A stream stop during Wi-Fi recovery keeps the store open.
        Self.closeArchives(in: store, renderer: renderer, lease: lease)
    }

    private static func closeArchives(in store: MapStore, renderer: MapRenderer?, lease: MapAccess.Lease) {
        // Renderer destruction is deferred by ThorMapKit. Drain any worker
        // reads and unpublish the archive generation while the lease is alive.
        Task {
            defer { withExtendedLifetime(lease) {} }
            do {
                if let renderer {
                    try renderer.stop()
                    try await renderer.waitUntilStopped()
                }
                _ = try await store.replaceRegions([])
            } catch {
                Logger(subsystem: "io.github.rpg18.snatchdash", category: "ride-map")
                    .error("Could not close ride map readers: \(error)")
            }
        }
    }

    @concurrent static func open(
        directory: URL, engine: ThorMapEngine? = nil, diagnostics: RideMapDiagnostics = .journal,
        access: MapAccess = .shared, packStore: MapPackStore = .application
    ) async throws -> RideMapSource {
        let lease = try await access.acquireReader()
        defer { withExtendedLifetime(lease) {} }
        return try await open(
            directory: directory, engine: engine, diagnostics: diagnostics, lease: lease, packStore: packStore)
    }

    private static func open(
        directory: URL, engine: ThorMapEngine?, diagnostics: RideMapDiagnostics, lease: MapAccess.Lease,
        packStore: MapPackStore
    ) async throws -> RideMapSource {
        try Task.checkCancellation()
        let engine = try engine ?? ThorMapEngine()
        let store = try await engine.makeMapStore()
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let entries = try files.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension.lowercased() == "pmtiles" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let records = packStore.rideRecords(in: directory)
        var regions: [MapRegion] = []
        var rejected = false
        for file in entries {
            try Task.checkCancellation()
            do {
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else {
                    rejected = true
                    continue
                }
                let name = file.lastPathComponent
                let digest = try MapPackStore.rideDigest(for: file, record: records[name])
                regions.append(try MapRegion(file: file, code: name, sha256: digest))
            } catch is CocoaError {
                rejected = true
            }
        }
        while !regions.isEmpty {
            try Task.checkCancellation()
            do {
                _ = try await store.replaceRegions(regions)
                break
            } catch let error as RegionReplacementError {
                guard rejectRegions(&regions, cause: error.cause, failedIndex: error.failedIndex) else { throw error }
                rejected = true
            }
        }
        let camera: MapCamera
        let renderer: MapRenderer
        do {
            try Task.checkCancellation()
            camera = try store.makeCamera(mode: .northUp)
            renderer = try await engine.makeRenderer(store: store)
        } catch {
            if !regions.isEmpty { closeArchives(in: store, renderer: nil, lease: lease) }
            throw error
        }
        let source = RideMapSource(
            store: store, lease: lease, camera: camera, renderer: renderer,
            rejectedArchives: rejected, diagnostics: diagnostics)
        try Task.checkCancellation()
        return source
    }

    static func rejectRegions(_ regions: inout [MapRegion], cause: ThorMapError, failedIndex: Int?) -> Bool {
        switch cause {
        case .limit, .io, .corrupt, .unsupported:
            if let failedIndex {
                guard regions.indices.contains(failedIndex) else { return false }
                regions.remove(at: failedIndex)
            } else {
                guard cause == .limit else { return false }
                regions.removeAll()
            }
            return true
        default:
            return false
        }
    }

    func source(for ride: RideFrameSource) -> DashFrameSource {
        let base = ride.source
        return DashFrameSource(
            id: base.id, speed: base.speed, codecRecoveryAllowed: base.codecRecoveryAllowed,
            schedule: .init(
                start: start,
                prepare: { timing, deadline, profile in
                    try await self.prepare(ride: ride, timing: timing, deadline: deadline, profile: profile)
                },
                beginTick: beginTick, finishTick: finishTick, stop: stop,
                skipTicks: { profile, count in
                    self.diagnostics.record(.skipped(.missedWake, count: count), profile: profile)
                }),
            sceneGeneration: { ride.navigation.sceneGeneration() }, draw: draw)
    }

    private func start() throws {
        // Keep the published region generation alive until the last stream has stopped.
        try epoch.withLock {
            try pressure.flush()
            $0 = try renderer.start()
        }
        output.withLock { $0 = Output() }
    }

    private func prepare(
        ride: RideFrameSource, timing: DashTiming, deadline: Duration, profile: DashVideoProfile
    ) async throws {
        guard let epoch = epoch.withLock({ $0 }) else { return }
        let lead = try renderer.recommendedLead(epoch: epoch, period: profile.interval, margin: .milliseconds(10)).lead
        let delay = deadline - timing.now() - lead
        if delay > .zero { try await timing.sleep(delay) }
        try Task.checkCancellation()
        let scene = try await ride.navigation.mapScene()
        try Task.checkCancellation()
        guard scene.generation.isValid else { return }
        let currentScene = output.withLock { $0.scene }
        if currentScene !== scene.generation {
            if currentScene != nil { try renderer.invalidateGuidance(epoch: epoch) }
            output.withLock {
                $0.scene = scene.generation
                $0.discontinuity = $0.discontinuity || currentScene != nil
            }
        }
        let nextTickIn = deadline - timing.now()
        guard nextTickIn > .zero, scene.generation.isValid else { return }
        _ = try renderer.submit(
            MapSnapshot(timestamp: scene.timestamp, camera: camera, rider: scene.rider, navigation: scene.navigation),
            epoch: epoch, nextTickIn: nextTickIn)
        diagnostics.record(.prepared, profile: profile)
    }

    private func beginTick(_ profile: DashVideoProfile, missed: Bool) {
        output.withLock {
            $0.profile = profile
            $0.selected = false
            $0.discontinuity = $0.discontinuity || missed
        }
    }

    private func finishTick() {
        let missing = output.withLock { state -> DashVideoProfile? in
            guard !state.selected else { return nil }
            state.discontinuity = true
            return state.profile
        }
        if let missing { diagnostics.record(.skipped(.noBuffer, count: 1), profile: missing) }
    }

    private func draw(_ buffer: CVPixelBuffer, _ pts: Duration) throws -> Bool {
        let (profile, scene) = output.withLock { ($0.profile, $0.scene) }
        guard scene?.isValid != false else {
            output.withLock { $0.selected = true }
            diagnostics.record(.skipped(.revoked, count: 1), profile: profile)
            return false
        }
        let outcome: RideMapDiagnostics.Outcome =
            switch try select(into: buffer) {
            case .frame(let frame):
                .selected(age: frame.age, repeated: frame.repeated, pts: pts, profile: profile)
            case .skipped(let skip):
                .skipped(.init(skip.reason), count: 1)
            }
        guard scene?.isValid != false else {
            diagnostics.record(.skipped(.revoked, count: 1), profile: profile)
            return false
        }
        diagnostics.record(outcome, profile: profile)
        if case .frame = outcome { return true }
        return false
    }

    func select(into buffer: CVPixelBuffer) throws -> FrameResult {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw ThorMapError.invalidTarget }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let tick = output.withLock {
            let tick = VideoTick(moving: $0.profile == .moving, discontinuity: $0.discontinuity)
            $0.selected = true
            $0.discontinuity = false
            return tick
        }
        return try renderer.draw(into: buffer, tick: tick)
    }

    private func stop() async throws {
        let active = epoch.withLock { epoch in
            let active = epoch != nil
            epoch = nil
            return active
        }
        guard active else { return }
        try renderer.stop()
        try await renderer.waitUntilStopped()
    }
}
