import Foundation
import Testing

@testable import SnatchDash

struct MapCatalogTests {
    enum Problem: CaseIterable, Sendable { case http, network, malformed, write }

    @Test(arguments: Problem.allCases)
    func failedRefreshKeepsPreviousCatalog(_ problem: Problem) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MapCatalog(root: root, fetch: { try MapTestFiles.response($0, generation: "first") })
        #expect(try await store.cached() == nil)
        _ = try await store.refresh(allowsCellular: false)
        let failure = MapCatalog(root: root) { request in
            switch problem {
            case .http: return try MapTestFiles.response(request, status: 503)
            case .network: throw URLError(.notConnectedToInternet)
            case .malformed:
                let (_, response) = try MapTestFiles.response(request)
                return (Data("{".utf8), response)
            case .write: return try MapTestFiles.response(request, generation: "second")
            }
        } save: { data, url in
            if problem == .write { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        }
        await #expect(throws: (any Error).self) { try await failure.refresh(allowsCellular: false) }
        #expect(try await failure.cached()?.generatedAt == "first")
    }

    @Test func inconsistentSuccessfulResponseDoesNotReplaceCachedCatalog() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = MapCatalog(root: root) { try MapTestFiles.response($0, generation: "first") }
        _ = try await catalog.refresh(allowsCellular: false)
        let bad = MapCatalog(root: root) { request in
            let (_, response) = try MapTestFiles.response(request)
            let data = Data(#"{"version":1,"generated_at":"second","file_count":1,"total_size":0,"countries":[]}"#.utf8)
            return (data, response)
        }
        await #expect(throws: MapManifest.Invalid.malformed) { try await bad.refresh(allowsCellular: false) }
        #expect(try await MapCatalog(root: root).cached()?.generatedAt == "first")
    }

    @Test func archiveNameMismatchDoesNotReplaceCachedCatalog() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let packs = ["north": try MapTestFiles.archive()]
        let catalog = MapCatalog(root: root) { try MapTestFiles.response($0, generation: "first", packs: packs) }
        _ = try await catalog.refresh(allowsCellular: false)
        let bad = MapCatalog(root: root) { request in
            let (data, response) = try MapTestFiles.response(request, generation: "second", packs: packs)
            let json = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "sample/north.pmtiles", with: "sample/south.pmtiles")
            return (Data(json.utf8), response)
        }
        await #expect(throws: MapManifest.Invalid.malformed) { try await bad.refresh(allowsCellular: false) }
        #expect(try await MapCatalog(root: root).cached()?.generatedAt == "first")
    }

    enum Overlap: CaseIterable, Sendable { case refresh, updates, newerFails, olderFails }

    @Test(arguments: Overlap.allCases)
    func overlappingRequestsUseTheLatestAcceptedCatalog(_ mode: Overlap) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let older = try MapTestFiles.archive("older")
        let newer = try MapTestFiles.archive("newer")
        let (entered, signalEntry) = AsyncStream<Bool>.makeStream()
        let (released, signalRelease) = AsyncStream<Bool>.makeStream()
        let catalog = MapCatalog(root: root) { request in
            if request.allowsCellularAccess {
                return try MapTestFiles.response(
                    request, status: mode == .newerFails ? 503 : 200, generation: "a-newer", packs: ["north": newer])
            }
            signalEntry.yield(true)
            _ = try await mapTestWait(released) { $0 }
            return try MapTestFiles.response(
                request, status: mode == .olderFails ? 503 : 200, generation: "z-older", packs: ["north": older])
        }
        let olderRequest = Task {
            switch mode {
            case .updates:
                let updates = try await catalog.updates(
                    installed: ["north": MapTestFiles.digest(older)], allowsCellular: false)
                #expect(updates == ["north": .available])
            case .olderFails:
                await #expect(throws: MapCatalog.Failure.http(503)) { try await catalog.refresh(allowsCellular: false) }
            case .refresh, .newerFails:
                let manifest = try await catalog.refresh(allowsCellular: false)
                #expect(manifest.generatedAt == (mode == .newerFails ? "z-older" : "a-newer"))
                #expect(manifest.region("north")?.sha256 == MapTestFiles.digest(mode == .newerFails ? older : newer))
            }
        }
        defer {
            olderRequest.cancel()
            signalRelease.finish()
            signalEntry.finish()
        }

        _ = try await mapTestWait(entered) { $0 }
        if mode == .newerFails {
            await #expect(throws: MapCatalog.Failure.http(503)) { try await catalog.refresh(allowsCellular: true) }
        } else {
            let manifest = try await catalog.refresh(allowsCellular: true)
            #expect(manifest.generatedAt == "a-newer")
            #expect(manifest.region("north")?.sha256 == MapTestFiles.digest(newer))
        }
        signalRelease.yield(true)
        try await olderRequest.value

        let cached = try await MapCatalog(root: root).cached()
        #expect(cached?.generatedAt == (mode == .newerFails ? "z-older" : "a-newer"))
        #expect(cached?.region("north")?.sha256 == MapTestFiles.digest(mode == .newerFails ? older : newer))
    }

    @Test func checkUpdatesContactsOnlyIndexAndPreservesLocalFiles() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let maps = root.appending(path: "maps")
        try FileManager.default.createDirectory(at: maps, withIntermediateDirectories: true)
        let old = try MapTestFiles.archive("removed")
        let file = maps.appending(path: "removed.pmtiles")
        try old.write(to: file)
        let new = try MapTestFiles.archive("new")
        let requests = RequestLog()
        let catalog = MapCatalog(root: root) { request in
            await requests.record(request)
            return try MapTestFiles.response(request, generation: "second", packs: ["same": old, "changed": new])
        }
        let hash = MapTestFiles.digest(old)
        let updates = try await catalog.updates(
            installed: ["same": hash, "changed": hash, "removed": hash], allowsCellular: false)
        #expect(updates == ["same": .current, "changed": .available, "removed": .absentFromCatalog])
        let seen = await requests.requests
        #expect(seen.map(\.url) == [MapManifest.server.appending(path: "index.json")])
        #expect(seen.first?.allowsCellularAccess == false)
        #expect(try Data(contentsOf: file) == old)
    }
}

private actor RequestLog {
    var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
}
