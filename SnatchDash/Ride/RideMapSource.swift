import CoreVideo
import CryptoKit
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
    private let camera: MapCamera
    private let renderer: MapRenderer
    private let diagnostics: RideMapDiagnostics
    private let pressure: RideMapPressure
    private let pressureMonitor: RideMapPressureMonitor
    private let epoch = OSAllocatedUnfairLock<StreamEpoch?>(initialState: nil)
    private let output = OSAllocatedUnfairLock(initialState: Output())

    private init(
        store: MapStore, camera: MapCamera, renderer: MapRenderer, rejectedArchives: Bool,
        diagnostics: RideMapDiagnostics
    ) {
        self.store = store
        self.camera = camera
        self.renderer = renderer
        self.rejectedArchives = rejectedArchives
        self.diagnostics = diagnostics
        pressure = RideMapPressure { thermal, memory in try renderer.setPressure(thermal: thermal, memory: memory) }
        pressureMonitor = RideMapPressureMonitor(pressure: pressure)
    }

    @concurrent static func open(
        directory: URL, engine: ThorMapEngine? = nil, diagnostics: RideMapDiagnostics = .journal
    ) async throws -> RideMapSource {
        let engine = try engine ?? ThorMapEngine()
        let store = try await engine.makeMapStore()
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let entries = try files.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension.lowercased() == "pmtiles" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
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
                regions.append(try MapRegion(file: file, code: file.lastPathComponent, sha256: digest(of: file)))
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
        try Task.checkCancellation()
        let camera = try store.makeCamera(mode: .northUp)
        let renderer = try await engine.makeRenderer(store: store)
        return RideMapSource(
            store: store, camera: camera, renderer: renderer, rejectedArchives: rejected, diagnostics: diagnostics)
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

    private static func digest(of file: URL) throws -> Data {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var sha = SHA256()
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            sha.update(data: chunk)
        }
        return Data(sha.finalize())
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
