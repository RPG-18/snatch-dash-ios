import Foundation

actor MapCatalog {
    enum Failure: Error, Equatable {
        case http(Int)
        case invalidServer
    }

    enum Update: Equatable, Sendable {
        case current, available, absentFromCatalog
    }

    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias Save = @Sendable (Data, URL) throws -> Void

    private let cache: URL
    private let base: URL
    private let fetch: Fetch
    private let save: Save
    private var requestSequence = 0
    private var lastAccepted: (sequence: Int, manifest: MapManifest)?

    init(
        root: URL, base: URL = MapManifest.server,
        fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0, delegate: CatalogRedirects()) },
        save: @escaping Save = { try $0.write(to: $1, options: .atomic) }
    ) {
        cache = root.appending(path: "index.json")
        self.base = base
        self.fetch = fetch
        self.save = save
    }

    func cached() throws -> MapManifest? {
        do {
            return try MapManifest.parse(Data(contentsOf: cache))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func refresh(allowsCellular: Bool) async throws -> MapManifest {
        requestSequence += 1
        let sequence = requestSequence
        let index = base.appending(path: "index.json")
        var request = URLRequest(url: index, cachePolicy: .reloadIgnoringLocalCacheData)
        request.allowsCellularAccess = allowsCellular
        let (data, response) = try await fetch(request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse, response.url == index else { throw Failure.invalidServer }
        guard response.statusCode == 200 else { throw Failure.http(response.statusCode) }
        let manifest = try MapManifest.parse(data)
        if let lastAccepted, lastAccepted.sequence > sequence { return lastAccepted.manifest }
        try FileManager.default.createDirectory(
            at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try save(data, cache)
        lastAccepted = (sequence, manifest)
        return manifest
    }

    func updates(installed: [String: String], allowsCellular: Bool) async throws -> [String: Update] {
        let manifest = try await refresh(allowsCellular: allowsCellular)
        return installed.reduce(into: [:]) { result, pack in
            guard let remote = manifest.region(pack.key) else {
                result[pack.key] = .absentFromCatalog
                return
            }
            result[pack.key] = remote.sha256.lowercased() == pack.value.lowercased() ? .current : .available
        }
    }
}

private final class CatalogRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
