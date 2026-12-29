import Darwin
import Foundation
import Network
import os

protocol MapTransferring: Sendable {
    var events: AsyncStream<MapTransfer.Event> { get }

    func start(attemptID: UUID, url: URL, allowsCellularAccess: Bool, resumeData: MapTransfer.ResumeData?) throws
    func connectivity(allowsCellular: Bool) -> AsyncStream<Bool>
    func activeAttempts() async -> Set<UUID>
    func acknowledgeCompletion(attemptID: UUID)
    func cancel(attemptID: UUID) async
}

final class MapTransfer: MapTransferring {
    enum Event: Sendable {
        case progress(attemptID: UUID, received: Int64, expected: Int64?)
        case completed(attemptID: UUID, result: Result<URL, Failure>)
        case backgroundEventsFinished(MapBackgroundBarrier)
    }

    enum Failure: Error, Equatable {
        case interrupted(code: Int, resumeData: ResumeData?)
        case resumeConflict
        case httpStatus(Int)
        case invalidResponse
        case disallowedURL
        case staging(code: Int)
        case cancelled
        case noSpace
    }

    struct ResumeData: Codable, Equatable, Sendable {
        struct Source: Codable, Equatable, Sendable {
            let url: URL
            let allowsCellularAccess: Bool
            let validator: Validator
            var confirmedOffset: Int64? = nil
        }

        fileprivate let source: Source
        fileprivate let bytes: Data

        func matches(url: URL, allowsCellularAccess: Bool) -> Bool {
            source.url == url && source.allowsCellularAccess == allowsCellularAccess
        }
    }

    struct Validator: Codable, Equatable, Sendable {
        let header: String
        let value: String

        init?(_ response: HTTPURLResponse) {
            if let tag = response.value(forHTTPHeaderField: "ETag") {
                let bytes = tag.utf8
                // A weak or malformed ETag cannot authorize reuse of existing bytes.
                guard bytes.count >= 2, bytes.first == 34, bytes.last == 34,
                    bytes.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) || $0 >= 128 })
                else { return nil }
                header = "ETag"
                value = tag
            } else {
                guard let modified = response.value(forHTTPHeaderField: "Last-Modified"),
                    let date = response.value(forHTTPHeaderField: "Date")
                else { return nil }
                let parser = DateFormatter()
                parser.locale = Locale(identifier: "en_US_POSIX")
                parser.timeZone = TimeZone(secondsFromGMT: 0)
                parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                // HTTP allows clients to treat Last-Modified as strong with this margin.
                guard let lastModified = parser.date(from: modified),
                    let responseDate = parser.date(from: date), responseDate.timeIntervalSince(lastModified) >= 60
                else { return nil }
                header = "Last-Modified"
                value = modified
            }
        }
    }

    private let baseURL: URL
    private let wifiSession: URLSession
    private let cellularSession: URLSession
    private let eventSink: AsyncStream<Event>.Continuation
    private let delegateQueue: OperationQueue
    private let completed = OSAllocatedUnfairLock(initialState: Set<UUID>())
    private let pathSinks = OSAllocatedUnfairLock(initialState: [UUID: AsyncStream<Bool>.Continuation]())
    private let pathQueue = DispatchQueue(label: "io.github.rpg18.snatchdash.maps.path")
    // One long-lived consumer persists results in the same order as the delegate calls.
    let events: AsyncStream<Event>

    init(
        stagingDirectory: URL, baseURL: URL = MapManifest.server, batches: MapBackgroundBatches = MapBackgroundBatches()
    ) {
        self.baseURL = baseURL
        let (events, sink) = AsyncStream.makeStream(of: Event.self)
        self.events = events
        eventSink = sink
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        delegateQueue = queue
        wifiSession = Self.makeSession(stagingDirectory, baseURL, false, queue, sink, completed, batches)
        cellularSession = Self.makeSession(stagingDirectory, baseURL, true, queue, sink, completed, batches)
    }

    deinit {
        wifiSession.finishTasksAndInvalidate()
        cellularSession.finishTasksAndInvalidate()
        eventSink.finish()
        for sink in pathSinks.withLock({ $0 }).values { sink.finish() }
    }

    private static func makeSession(
        _ stagingDirectory: URL, _ baseURL: URL, _ allowsCellularAccess: Bool, _ queue: OperationQueue,
        _ sink: AsyncStream<Event>.Continuation, _ completed: OSAllocatedUnfairLock<Set<UUID>>,
        _ batches: MapBackgroundBatches
    ) -> URLSession {
        URLSession(
            configuration: configuration(allowsCellularAccess: allowsCellularAccess),
            delegate: Delegate(
                stagingDirectory: stagingDirectory, baseURL: baseURL, allowsCellularAccess: allowsCellularAccess,
                sink: sink, completed: completed, batches: batches
            ),
            delegateQueue: queue
        )
    }

    static func ownsSession(identifier: String) -> Bool {
        identifier == identifierForSession(allowsCellularAccess: false)
            || identifier == identifierForSession(allowsCellularAccess: true)
    }

    private static func identifierForSession(allowsCellularAccess: Bool) -> String {
        allowsCellularAccess ? "io.github.rpg18.snatchdash.maps.cellular" : "io.github.rpg18.snatchdash.maps.wifi"
    }

    static func configuration(allowsCellularAccess: Bool) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(
            withIdentifier: identifierForSession(allowsCellularAccess: allowsCellularAccess)
        )
        configuration.allowsCellularAccess = allowsCellularAccess
        configuration.sessionSendsLaunchEvents = true
        configuration.urlCache = nil
        return configuration
    }

    static func request(for url: URL, baseURL: URL, allowsCellularAccess: Bool) throws(Failure) -> URLRequest {
        guard MapManifest.contains(url, in: baseURL) else { throw .disallowedURL }
        var request = URLRequest(url: url)
        request.allowsCellularAccess = allowsCellularAccess
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func start(attemptID: UUID, url: URL, allowsCellularAccess: Bool, resumeData: ResumeData?) throws {
        let request = try Self.request(for: url, baseURL: baseURL, allowsCellularAccess: allowsCellularAccess)
        let session = allowsCellularAccess ? cellularSession : wifiSession
        let task: URLSessionDownloadTask
        let description: String
        if let resumeData {
            guard resumeData.matches(url: url, allowsCellularAccess: allowsCellularAccess) else {
                throw Failure.resumeConflict
            }
            var source = resumeData.source
            source.confirmedOffset = nil
            description = try Self.taskDescription(attemptID: attemptID, source: source)
            task = session.downloadTask(withResumeData: resumeData.bytes)
        } else {
            description = try Self.taskDescription(attemptID: attemptID, source: nil)
            task = session.downloadTask(with: request)
        }
        task.taskDescription = description
        #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("--offline-map-install"),
                let index = arguments.firstIndex(of: "--offline-map-delay"),
                let value = arguments.dropFirst(index + 1).first,
                let seconds = Int(value), (1...300).contains(seconds)
            {
                task.earliestBeginDate = Date(timeIntervalSinceNow: Double(seconds))
            }
        #endif
        task.resume()
    }

    func connectivity(allowsCellular: Bool) -> AsyncStream<Bool> {
        let monitor = allowsCellular ? NWPathMonitor() : NWPathMonitor(prohibitedInterfaceTypes: [.cellular])
        let id = UUID()
        let (stream, sink) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pathSinks.withLock { $0[id] = sink }
        monitor.pathUpdateHandler = { [weak self] path in
            let sink = self?.pathSinks.withLock { $0[id] }
            sink?.yield(path.status == .satisfied)
        }
        sink.onTermination = { [weak self] _ in
            monitor.cancel()
            _ = self?.pathSinks.withLock { $0.removeValue(forKey: id) }
        }
        monitor.start(queue: pathQueue)
        return stream
    }

    func activeAttempts() async -> Set<UUID> {
        let tasks = await allTasks()
        return await Self.snapshotAttempts(tasks) {
            await withCheckedContinuation { continuation in
                self.delegateQueue.addBarrierBlock { continuation.resume() }
            }
            return self.completed.withLock { $0 }
        }
    }

    static func snapshotAttempts(
        _ tasks: [URLSessionTask], drain: @Sendable () async -> Set<UUID>
    ) async -> Set<UUID> {
        // Task metadata can change while the delegate drains queued completions.
        let listed = Set(tasks.lazy.compactMap { attemptID($0.taskDescription) })
        return await drain().union(listed)
    }

    func acknowledgeCompletion(attemptID: UUID) {
        _ = completed.withLock { $0.remove(attemptID) }
    }

    func cancel(attemptID: UUID) async {
        for task in await allTasks() where Self.attemptID(task.taskDescription) == attemptID {
            task.cancel()
        }
    }

    private func allTasks() async -> [URLSessionTask] {
        async let wifi = wifiSession.allTasks
        async let cellular = cellularSession.allTasks
        return await wifi + cellular
    }

    private static func attemptID(_ description: String?) -> UUID? {
        guard let description else { return nil }
        return UUID(uuidString: String(description.prefix(36)))
    }

    static func taskDescription(attemptID: UUID, source: ResumeData.Source?) throws -> String {
        guard let source else { return attemptID.uuidString }
        return attemptID.uuidString + ":" + (try JSONEncoder().encode(source)).base64EncodedString()
    }

    static func resumeSource(_ description: String?) throws(Failure) -> ResumeData.Source? {
        guard let description, let separator = description.firstIndex(of: ":") else { return nil }
        guard let data = Data(base64Encoded: String(description.suffix(from: description.index(after: separator)))),
            let source = try? JSONDecoder().decode(ResumeData.Source.self, from: data)
        else { throw .resumeConflict }
        return source
    }

    static func stagedURL(for attemptID: UUID, in directory: URL) -> URL {
        directory.appending(path: attemptID.uuidString + ".download", directoryHint: .notDirectory)
    }

    static func stageDownload(
        at temporaryURL: URL, response: URLResponse?, attemptID: UUID, in stagingDirectory: URL, baseURL: URL,
        resumeSource: ResumeData.Source? = nil, resumeOffset: Int64? = nil
    ) throws(Failure) -> URL {
        let total = try acceptedResponse(
            response, baseURL: baseURL, resumeSource: resumeSource, resumeOffset: resumeOffset
        )
        let destination = stagedURL(for: attemptID, in: stagingDirectory)
        do {
            if let total {
                let values = try temporaryURL.resourceValues(forKeys: [.fileSizeKey])
                guard values.fileSize.map(Int64.init) == total else { throw Failure.resumeConflict }
            }
            try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            // Both paths are on the app container volume. Never replace a previously staged attempt.
            try temporaryURL.withUnsafeFileSystemRepresentation { source in
                try destination.withUnsafeFileSystemRepresentation { target in
                    guard let source, let target else { throw Failure.staging(code: Int(EINVAL)) }
                    guard renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 else {
                        let code = errno
                        if code == EEXIST, (try? MapPackStore.stageExists(destination)) == true { return }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                    }
                }
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw stagingFailure(error)
        }
        return destination
    }

    private static func stagingFailure(_ error: any Error) -> Failure {
        let error = error as NSError
        return isOutOfSpace(error) ? .noSpace : .staging(code: error.code)
    }

    // A resumed 206 describes only the suffix. URLSession (not the app) must assemble the entire file.
    private static func acceptedResponse(
        _ response: URLResponse?, baseURL: URL, resumeSource: ResumeData.Source?, resumeOffset: Int64?
    ) throws(Failure) -> Int64? {
        guard let response = response as? HTTPURLResponse else { throw .invalidResponse }
        guard let url = response.url, MapManifest.contains(url, in: baseURL) else { throw .disallowedURL }
        let status = response.statusCode
        let range = response.value(forHTTPHeaderField: "Content-Range")
        if let resumeSource {
            let resumeOffset = resumeOffset ?? resumeSource.confirmedOffset
            guard resumeSource.url == url else { throw .resumeConflict }
            if status == 412 || status == 416 { throw .resumeConflict }
            if status == 200 || status == 206 {
                let validator = resumeSource.validator
                if let newValue = response.value(forHTTPHeaderField: validator.header), newValue != validator.value {
                    throw .resumeConflict
                }
                if status == 206 {
                    guard let total = range.flatMap({ resumedSize($0, resumeOffset: resumeOffset) }) else {
                        throw .resumeConflict
                    }
                    return total
                }
                // URLSession can present the original response; only an acknowledged nonzero offset proves reuse.
                guard let resumeOffset, resumeOffset > 0, range == nil else { throw .resumeConflict }
                return nil
            }
        }
        guard status == 200 else { throw .httpStatus(status) }
        guard range == nil else { throw .invalidResponse }
        return nil
    }

    private static func resumedSize(_ range: String, resumeOffset: Int64?) -> Int64? {
        guard range.prefix(6).lowercased() == "bytes " else { return nil }
        let bounds = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard bounds.count == 2, let total = rangeNumber(bounds[1]), total > 0 else { return nil }
        let offsets = bounds[0].split(separator: "-", omittingEmptySubsequences: false)
        guard offsets.count == 2, let start = rangeNumber(offsets[0]), start > 0, start < total,
            rangeNumber(offsets[1]) == total - 1, resumeOffset == nil || resumeOffset == start
        else { return nil }
        return total
    }

    private static func rangeNumber(_ value: Substring) -> Int64? {
        guard value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(value)
    }

    static func nativeResumeData(
        from error: NSError, response: URLResponse?, originalURL: URL?, allowsCellularAccess: Bool, baseURL: URL
    ) -> ResumeData? {
        guard error.domain == NSURLErrorDomain,
            let bytes = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !bytes.isEmpty,
            let http = response as? HTTPURLResponse, http.statusCode == 200 || http.statusCode == 206,
            let url = http.url, url == originalURL, MapManifest.contains(url, in: baseURL),
            let validator = Validator(http)
        else { return nil }
        return ResumeData(
            source: .init(url: url, allowsCellularAccess: allowsCellularAccess, validator: validator), bytes: bytes
        )
    }

    private static func isOutOfSpace(_ error: NSError) -> Bool {
        if (error.domain == NSPOSIXErrorDomain && (error.code == Int(ENOSPC) || error.code == Int(EDQUOT)))
            || (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileWriteOutOfSpace.rawValue)
        {
            return true
        }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isOutOfSpace) ?? false
    }

    final class Delegate: NSObject, URLSessionDownloadDelegate {
        private struct Delivery {
            var resumeOffset: Int64?
            var staged: Result<URL, Failure>?
        }

        private let stagingDirectory: URL
        private let baseURL: URL
        private let allowsCellularAccess: Bool
        private let sink: AsyncStream<Event>.Continuation
        private let deliveries = OSAllocatedUnfairLock(initialState: [Int: Delivery]())
        private let completed: OSAllocatedUnfairLock<Set<UUID>>
        private let batches: MapBackgroundBatches

        init(
            stagingDirectory: URL, baseURL: URL, allowsCellularAccess: Bool, sink: AsyncStream<Event>.Continuation,
            completed: OSAllocatedUnfairLock<Set<UUID>> = OSAllocatedUnfairLock(initialState: []),
            batches: MapBackgroundBatches = MapBackgroundBatches()
        ) {
            self.stagingDirectory = stagingDirectory
            self.baseURL = baseURL
            self.allowsCellularAccess = allowsCellularAccess
            self.sink = sink
            self.completed = completed
            self.batches = batches
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
            expectedTotalBytes: Int64
        ) {
            let description = downloadTask.taskDescription
            guard let attempt = MapTransfer.attemptID(description) else { return }
            deliveries.withLock { $0[downloadTask.taskIdentifier, default: Delivery()].resumeOffset = fileOffset }
            do {
                if var source = try MapTransfer.resumeSource(description) {
                    source.confirmedOffset = fileOffset
                    downloadTask.taskDescription = try MapTransfer.taskDescription(attemptID: attempt, source: source)
                }
            } catch {
                // Preserve the attempt ID but invalidate its resume metadata, including on reassociation.
                downloadTask.taskDescription = attempt.uuidString + ":"
                return
            }
            progress(downloadTask, received: fileOffset, expected: expectedTotalBytes)
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
        ) {
            progress(downloadTask, received: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }

        private func progress(_ task: URLSessionDownloadTask, received: Int64, expected: Int64) {
            guard let attemptID = MapTransfer.attemptID(task.taskDescription) else { return }
            sink.yield(.progress(attemptID: attemptID, received: received, expected: expected < 0 ? nil : expected))
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
        ) {
            guard let attemptID = MapTransfer.attemptID(downloadTask.taskDescription) else { return }
            let identifier = downloadTask.taskIdentifier
            let offset = deliveries.withLock { $0[identifier]?.resumeOffset }
            let result: Result<URL, Failure>
            do throws(Failure) {
                result = .success(
                    try MapTransfer.stageDownload(
                        at: location, response: downloadTask.response, attemptID: attemptID, in: stagingDirectory,
                        baseURL: baseURL, resumeSource: try MapTransfer.resumeSource(downloadTask.taskDescription),
                        resumeOffset: offset
                    ))
            } catch {
                result = .failure(error)
            }
            deliveries.withLock { $0[identifier, default: Delivery()].staged = result }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let delivery = deliveries.withLock { $0.removeValue(forKey: task.taskIdentifier) }
            guard let attemptID = MapTransfer.attemptID(task.taskDescription) else { return }
            let result =
                delivery?.staged
                ?? completion(
                    for: task, attempt: attemptID, error: error, offset: delivery?.resumeOffset)
            _ = completed.withLock { $0.insert(attemptID) }
            sink.yield(.completed(attemptID: attemptID, result: result))
        }

        private func completion(
            for task: URLSessionTask, attempt: UUID, error: (any Error)?, offset: Int64?
        ) -> Result<URL, Failure> {
            guard error == nil else { return .failure(failure(for: task, error: error, offset: offset)) }
            let stage = MapTransfer.stagedURL(for: attempt, in: stagingDirectory)
            do {
                guard try MapPackStore.stageExists(stage) else {
                    return .failure(failure(for: task, error: nil, offset: offset))
                }
                let source = try MapTransfer.resumeSource(task.taskDescription)
                if let response = task.response {
                    _ = try MapTransfer.acceptedResponse(
                        response, baseURL: baseURL, resumeSource: source, resumeOffset: offset)
                }
                return .success(stage)
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .failure(MapTransfer.stagingFailure(error))
            }
        }

        private func failure(for task: URLSessionTask, error: (any Error)?, offset: Int64?) -> Failure {
            let error = error.map { $0 as NSError }
            if let error, error.domain == NSURLErrorDomain, error.code == URLError.cancelled.rawValue {
                return .cancelled
            }
            if let error, MapTransfer.isOutOfSpace(error) { return .noSpace }
            let resumeSource: ResumeData.Source?
            do throws(Failure) {
                resumeSource = try MapTransfer.resumeSource(task.taskDescription)
                if let response = task.response {
                    _ = try MapTransfer.acceptedResponse(
                        response, baseURL: baseURL, resumeSource: resumeSource, resumeOffset: offset
                    )
                }
            } catch {
                return error
            }
            guard let error else { return .invalidResponse }
            let resumeData = MapTransfer.nativeResumeData(
                from: error, response: task.response, originalURL: task.originalRequest?.url,
                allowsCellularAccess: allowsCellularAccess, baseURL: baseURL
            )
            if resumeSource != nil && resumeData == nil { return .resumeConflict }
            return .interrupted(code: error.code, resumeData: resumeData)
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            let identifier = MapTransfer.identifierForSession(allowsCellularAccess: allowsCellularAccess)
            sink.yield(.backgroundEventsFinished(batches.emit(identifier)))
        }
    }
}
