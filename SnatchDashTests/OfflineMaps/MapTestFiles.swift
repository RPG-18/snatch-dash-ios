import CryptoKit
import Foundation
import Testing
import os

@testable import SnatchDash

enum MapTestFiles {
    static func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "map-tests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    static func archive(_ suffix: String = "") throws -> Data {
        // Generated single-tile vector fixture from ThorMapKit SDK acceptance samples (no real map data).
        var data = try #require(
            Data(
                base64Encoded: """
                    UE1UaWxlcwPAAAAAAAAAAAkAAAAAAAAAfwAAAAAAAAAUAAAAAAAAAMkAAAAAAAAAAAAAAAAAAADJ
                    AAAAAAAAAB4AAAAAAAAAAQAAAAAAAAABAAAAAAAAAAEAAAAAAAAAAQECAQoPAC62lAAXW8oA0klr
                    AOmkNQ8AAAAAAAAAAHsidmVjdG9yX2xheWVycyI6W119AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
                    AAAAAAAAAAAAAAAAAAAAAAAAAAAAAdWq1aoDAR4BH4sIAAAAAAAC/5Pi4GJM1GhwqGACACDdW/kK
                    AAAA
                    """, options: .ignoreUnknownCharacters))
        data.append(contentsOf: suffix.utf8)
        return data
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func response(
        _ request: URLRequest, status: Int = 200, generation: String = "first", packs: [String: Data] = [:]
    ) throws -> (Data, URLResponse) {
        let regions = packs.map { code, data in
            """
            {"code":"\(code)","path":"sample/\(code).pmtiles","size":\(data.count),"sha256":"\(digest(data))"}
            """
        }.joined(separator: ",")
        let json = """
            {"version":1,"generated_at":"\(generation)","file_count":\(packs.count),"total_size":\(packs.values.reduce(0) { $0 + $1.count }),
             "countries":[{"iso":"sample","mode":"subjects","regions":[\(regions)]}]}
            """
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(json.utf8), response)
    }
}

final class MapTestTransfer: MapTransferring {
    struct Request: Sendable {
        let attempt: UUID
        let url: URL
        let cellular: Bool
        var usedResumeData = false
    }

    struct Path: Sendable {
        let allowsCellular: Bool
        let send: AsyncStream<Bool>.Continuation
    }

    let events: AsyncStream<MapTransfer.Event>
    let requests: AsyncStream<Request>
    let paths: AsyncStream<Path>
    private let sendEvent: AsyncStream<MapTransfer.Event>.Continuation
    private let sendRequest: AsyncStream<Request>.Continuation
    private let sendPath: AsyncStream<Path>.Continuation
    private let active = OSAllocatedUnfairLock(initialState: Set<UUID>())
    private let starts = OSAllocatedUnfairLock(initialState: 0)
    var requestCount: Int { starts.withLock { $0 } }
    let staging: URL

    init(staging: URL) {
        self.staging = staging
        (events, sendEvent) = AsyncStream.makeStream()
        (requests, sendRequest) = AsyncStream.makeStream()
        (paths, sendPath) = AsyncStream.makeStream()
    }

    func start(attemptID: UUID, url: URL, allowsCellularAccess: Bool, resumeData: MapTransfer.ResumeData?) throws {
        starts.withLock { $0 += 1 }
        _ = active.withLock { $0.insert(attemptID) }
        sendRequest.yield(
            Request(attempt: attemptID, url: url, cellular: allowsCellularAccess, usedResumeData: resumeData != nil))
    }

    func connectivity(allowsCellular: Bool) -> AsyncStream<Bool> {
        let (stream, sink) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        sendPath.yield(Path(allowsCellular: allowsCellular, send: sink))
        return stream
    }

    func activeAttempts() async -> Set<UUID> { active.withLock { $0 } }

    func acknowledgeCompletion(attemptID: UUID) { _ = active.withLock { $0.remove(attemptID) } }
    func cancel(attemptID: UUID) async { acknowledgeCompletion(attemptID: attemptID) }

    func progress(_ request: Request, bytes: Int64) {
        sendEvent.yield(.progress(attemptID: request.attempt, received: bytes, expected: nil))
    }

    func finish(_ request: Request, bytes: Data) throws {
        let stage = MapTransfer.stagedURL(for: request.attempt, in: staging)
        try bytes.write(to: stage)
        send(request, result: .success(stage))
    }

    func finishBackground(_ barrier: MapBackgroundBarrier) {
        sendEvent.yield(.backgroundEventsFinished(barrier))
    }

    func send(_ request: Request, result: Result<URL, MapTransfer.Failure>) {
        _ = active.withLock { $0.insert(request.attempt) }
        sendEvent.yield(.completed(attemptID: request.attempt, result: result))
    }
}

func mapTestWait<T: Sendable>(
    _ stream: AsyncStream<T>, where predicate: @escaping @Sendable (T) -> Bool
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            for await element in stream where predicate(element) { return element }
            throw CancellationError()
        }
        group.addTask {
            try await Task.sleep(for: .seconds(3))
            throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        return try #require(try await group.next())
    }
}
