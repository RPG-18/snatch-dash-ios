import Darwin
import Foundation
import Testing

@testable import SnatchDash

struct MapTransferTests {
    private static let mapURL = MapManifest.server.appending(path: "ru/region.pmtiles")
    private static let payload = Data("map-data".utf8)

    private struct Staging {
        let root = FileManager.default.temporaryDirectory.appending(
            path: UUID().uuidString, directoryHint: .isDirectory)
        let attemptID = UUID()

        var temporary: URL { root.appending(path: "system-temp", directoryHint: .notDirectory) }
        var directory: URL { root.appending(path: "staging", directoryHint: .isDirectory) }
        var staged: URL { MapTransfer.stagedURL(for: attemptID, in: directory) }

        func prepare(_ bytes: Data = MapTransferTests.payload) throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try bytes.write(to: temporary)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }

        func accept(
            _ response: URLResponse?, resume: MapTransfer.ResumeData.Source? = nil, offset: Int64? = nil
        ) throws -> URL {
            try MapTransfer.stageDownload(
                at: temporary, response: response, attemptID: attemptID, in: directory, baseURL: MapManifest.server,
                resumeSource: resume, resumeOffset: offset
            )
        }
    }

    private static func response(
        _ code: Int = 200, url: URL = mapURL, headers: [String: String] = [:]
    ) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers))
    }

    private static func resumableSource() throws -> MapTransfer.ResumeData.Source {
        let response = try response(headers: ["ETag": #""v1""#])
        return .init(url: mapURL, allowsCellularAccess: false, validator: try #require(MapTransfer.Validator(response)))
    }

    @Test func taskSnapshotPrecedesDelegateDrain() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let plain = session.downloadTask(with: Self.mapURL)
        let resumed = session.downloadTask(with: Self.mapURL)
        let unknown = session.downloadTask(with: Self.mapURL)
        let plainID = UUID()
        let resumedID = UUID()
        let completedID = UUID()
        plain.taskDescription = plainID.uuidString
        resumed.taskDescription = try MapTransfer.taskDescription(attemptID: resumedID, source: Self.resumableSource())

        let snapshot = await MapTransfer.snapshotAttempts([plain, resumed, unknown]) {
            plain.taskDescription = nil
            plain.cancel()
            return [resumedID, completedID]
        }
        #expect(snapshot == [plainID, resumedID, completedID])
    }

    @Test func listedCompletedTaskStillContributesItsAttempt() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (completions, sink) = AsyncStream.makeStream(of: Void.self)
        defer { sink.finish() }
        let id = UUID()
        let task = session.downloadTask(with: Self.mapURL) { _, _, _ in sink.yield(()) }
        task.taskDescription = id.uuidString
        task.cancel()
        _ = try await mapTestWait(completions) { _ in true }
        #expect(task.state == .completed)
        #expect(await MapTransfer.snapshotAttempts([task]) { [] } == [id])
    }

    @Test func successfulResponseMovesTheSystemFileToTheAttemptPath() throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()

        let result = try fixture.accept(Self.response())

        #expect(result.lastPathComponent == fixture.attemptID.uuidString + ".download")
        #expect(try Data(contentsOf: fixture.staged) == Self.payload)
        #expect(!FileManager.default.fileExists(atPath: fixture.temporary.path))
    }

    @Test func aSecondDeliveryDoesNotReplaceAnAlreadyStagedAttempt() throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        _ = try fixture.accept(Self.response())
        try Data("replacement".utf8).write(to: fixture.temporary)
        let response = try Self.response()

        #expect(try fixture.accept(response) == fixture.staged)
        #expect(try Data(contentsOf: fixture.staged) == Self.payload)
        #expect(try Data(contentsOf: fixture.temporary) == Data("replacement".utf8))
        #expect(throws: MapTransfer.Failure.httpStatus(503)) { try fixture.accept(Self.response(503)) }
    }

    @Test(arguments: [false, true])
    func duplicateStageRejectsDirectoriesAndSymlinks(_ symlink: Bool) throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        let files = FileManager.default
        try files.createDirectory(at: fixture.directory, withIntermediateDirectories: false)
        if symlink {
            try files.createSymbolicLink(at: fixture.staged, withDestinationURL: fixture.temporary)
        } else {
            try files.createDirectory(at: fixture.staged, withIntermediateDirectories: false)
        }
        #expect(throws: MapTransfer.Failure.staging(code: Int(EEXIST))) {
            try fixture.accept(Self.response())
        }
        #expect(try Data(contentsOf: fixture.temporary) == Self.payload)
    }

    enum ReassociatedCompletion: CaseIterable, Sendable { case staged, missing, cancelled, invalidSource }

    @Test(arguments: ReassociatedCompletion.allCases)
    func reassociatedCompletionChecksExistingStage(_ kind: ReassociatedCompletion) async throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        if kind != .missing { _ = try fixture.accept(Self.response()) }

        let (events, sink) = AsyncStream.makeStream(of: MapTransfer.Event.self)
        defer { sink.finish() }
        let delegate = MapTransfer.Delegate(
            stagingDirectory: fixture.directory, baseURL: MapManifest.server, allowsCellularAccess: false, sink: sink)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: Self.mapURL)
        task.taskDescription = fixture.attemptID.uuidString + (kind == .invalidSource ? ":" : "")
        if kind == .cancelled {
            task.cancel()
        } else {
            delegate.urlSession(session, task: task, didCompleteWithError: nil)
        }
        let event = try await mapTestWait(events) { _ in true }
        guard case .completed(let attempt, let result) = event else {
            Issue.record("Expected completion for the reassociated task")
            return
        }
        #expect(attempt == fixture.attemptID)
        switch kind {
        case .staged:
            #expect(try result.get() == fixture.staged)
            #expect(try Data(contentsOf: fixture.staged) == Self.payload)
        case .missing: #expect(throws: MapTransfer.Failure.invalidResponse) { try result.get() }
        case .cancelled: #expect(throws: MapTransfer.Failure.cancelled) { try result.get() }
        case .invalidSource: #expect(throws: MapTransfer.Failure.resumeConflict) { try result.get() }
        }
    }

    @Test(arguments: [204, 206, 404, 416, 503])
    func rejectsHTTPFailuresAndUnrequestedPartialResponses(_ status: Int) throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        let response = try Self.response(status)

        #expect(throws: MapTransfer.Failure.httpStatus(status)) { try fixture.accept(response) }
        #expect(!FileManager.default.fileExists(atPath: fixture.staged.path))
    }

    @Test(arguments: [
        "https://elsewhere.invalid/snatch-dash-maps/ru/region.pmtiles",
        "https://storage.yandexcloud.net/snatch-dash-maps-other/ru/region.pmtiles",
        "https://storage.yandexcloud.net/snatch-dash-maps/%2e%2e/region.pmtiles",
        "http://storage.yandexcloud.net/snatch-dash-maps/ru/region.pmtiles",
    ])
    func rejectsFinalURLsOutsideTheMapBase(_ target: String) throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        let url = try #require(URL(string: target))
        let response = try Self.response(url: url)

        #expect(throws: MapTransfer.Failure.disallowedURL) { try fixture.accept(response) }
        #expect(!FileManager.default.fileExists(atPath: fixture.staged.path))
        #expect(throws: MapTransfer.Failure.disallowedURL) {
            try MapTransfer.request(for: url, baseURL: MapManifest.server, allowsCellularAccess: false)
        }
    }

    @Test func acceptsAnAssembledFileFromNativeResumption() throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        let response = try Self.response(206, headers: ["Content-Range": "bytes 4-7/8", "ETag": #""v1""#])

        let result = try fixture.accept(response, resume: Self.resumableSource(), offset: 4)

        #expect(try Data(contentsOf: result) == Self.payload)
    }

    enum ReassociatedResponse: CaseIterable, Sendable {
        case confirmed, zero, legacyDescription, changedValidator, falseRange
    }

    @Test(arguments: ReassociatedResponse.allCases)
    func reassociationPreservesOnlyConfirmedResumeOffsets(_ kind: ReassociatedResponse) throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        let (_, sink) = AsyncStream.makeStream(of: MapTransfer.Event.self)
        let delegate = MapTransfer.Delegate(
            stagingDirectory: fixture.directory, baseURL: MapManifest.server, allowsCellularAccess: false, sink: sink)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: Self.mapURL)
        let source = try Self.resumableSource()
        task.taskDescription = try MapTransfer.taskDescription(attemptID: fixture.attemptID, source: source)
        let legacy = task.taskDescription
        delegate.urlSession(session, downloadTask: task, didResumeAtOffset: 4, expectedTotalBytes: 8)
        if kind == .zero {
            delegate.urlSession(session, downloadTask: task, didResumeAtOffset: 0, expectedTotalBytes: 8)
        }

        let restoredDelegate = MapTransfer.Delegate(
            stagingDirectory: fixture.directory, baseURL: MapManifest.server, allowsCellularAccess: false, sink: sink)
        let restoredSession = URLSession(configuration: .ephemeral, delegate: restoredDelegate, delegateQueue: nil)
        defer { restoredSession.invalidateAndCancel() }
        let restored = restoredSession.downloadTask(with: Self.mapURL)
        restored.taskDescription = kind == .legacyDescription ? legacy : task.taskDescription
        let decoded = try #require(try MapTransfer.resumeSource(restored.taskDescription))
        #expect(decoded.url == source.url)
        #expect(decoded.allowsCellularAccess == source.allowsCellularAccess)
        #expect(decoded.validator == source.validator)
        #expect(decoded.confirmedOffset == (kind == .legacyDescription ? nil : kind == .zero ? 0 : 4))

        let response: HTTPURLResponse
        switch kind {
        case .changedValidator: response = try Self.response(headers: ["ETag": #""v2""#])
        case .falseRange: response = try Self.response(206, headers: ["Content-Range": "bytes 3-7/8"])
        default: response = try Self.response()
        }
        if kind == .confirmed {
            #expect(try Data(contentsOf: fixture.accept(response, resume: decoded)) == Self.payload)
            #expect(throws: MapTransfer.Failure.resumeConflict) {
                try fixture.accept(response, resume: decoded, offset: 0)
            }
        } else {
            #expect(throws: MapTransfer.Failure.resumeConflict) { try fixture.accept(response, resume: decoded) }
        }
    }

    @Test func rejectsAnUnassembledSuffix() throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare(Data(Self.payload.suffix(4)))
        let response = try Self.response(206, headers: ["Content-Range": "bytes 4-7/8"])
        let source = try Self.resumableSource()

        #expect(throws: MapTransfer.Failure.resumeConflict) { try fixture.accept(response, resume: source) }
        #expect(!FileManager.default.fileExists(atPath: fixture.staged.path))
    }

    @Test(arguments: [200, 412, 416])
    func rejectsNativeResumeFallbackAndServerPreconditionFailures(_ status: Int) throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        let response = try Self.response(status)
        let source = try Self.resumableSource()

        #expect(throws: MapTransfer.Failure.resumeConflict) { try fixture.accept(response, resume: source, offset: 0) }
        #expect(!FileManager.default.fileExists(atPath: fixture.staged.path))
    }

    @Test(arguments: ["bytes 0-7/8", "bytes 4-6/8", "bytes 3-7/8", "bytes 4-7/*", "bytes +4-7/8"])
    func rejectsInvalidContentRanges(_ range: String) throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        let response = try Self.response(206, headers: ["Content-Range": range])
        let source = try Self.resumableSource()

        #expect(throws: MapTransfer.Failure.resumeConflict) { try fixture.accept(response, resume: source, offset: 4) }
    }

    @Test func rejectsNativeResumptionDespiteAValidRangeWhenTheValidatorChanges() throws {
        let fixture = Staging()
        defer { fixture.cleanup() }
        try fixture.prepare()
        let response = try Self.response(206, headers: ["Content-Range": "bytes 4-7/8", "ETag": #""v2""#])
        let source = try Self.resumableSource()

        #expect(throws: MapTransfer.Failure.resumeConflict) { try fixture.accept(response, resume: source) }
    }

    @Test(arguments: [true, false])
    func enforcesCellularPolicyOnBothTheSessionAndRequest(_ allowsCellularAccess: Bool) throws {
        let configuration = MapTransfer.configuration(allowsCellularAccess: allowsCellularAccess)
        let otherConfiguration = MapTransfer.configuration(allowsCellularAccess: !allowsCellularAccess)
        let request = try MapTransfer.request(
            for: Self.mapURL, baseURL: MapManifest.server, allowsCellularAccess: allowsCellularAccess
        )
        let identifier = try #require(configuration.identifier)

        #expect(configuration.allowsCellularAccess == allowsCellularAccess)
        #expect(request.allowsCellularAccess == allowsCellularAccess)
        #expect(configuration.sessionSendsLaunchEvents)
        #expect(MapTransfer.ownsSession(identifier: identifier))
        #expect(otherConfiguration.identifier != identifier)
    }

    @Test(arguments: [
        [:], ["ETag": "weak"], ["ETag": #"W/"v1""#],
        ["Last-Modified": "Tue, 29 Dec 2026 10:00:00 GMT", "Date": "Tue, 29 Dec 2026 10:00:59 GMT"],
    ])
    func osResumeBytesWithoutAStrongValidatorAreNotRetained(_ headers: [String: String]) throws {
        let response = try Self.response(headers: headers)
        let error = NSError(
            domain: NSURLErrorDomain, code: URLError.networkConnectionLost.rawValue,
            userInfo: [NSURLSessionDownloadTaskResumeData: Data([1])]
        )
        #expect(Self.resumeData(error, response: response) == nil)
    }

    @Test(arguments: [
        ["ETag": #""v1""#],
        ["Last-Modified": "Tue, 29 Dec 2026 10:00:00 GMT", "Date": "Tue, 29 Dec 2026 10:01:00 GMT"],
    ])
    func retainsOnlyNativeResumeBytesForTheSameResource(_ headers: [String: String]) throws {
        let response = try Self.response(headers: headers)
        let withoutBytes = NSError(domain: NSURLErrorDomain, code: URLError.networkConnectionLost.rawValue)
        let withBytes = NSError(
            domain: NSURLErrorDomain, code: URLError.networkConnectionLost.rawValue,
            userInfo: [NSURLSessionDownloadTaskResumeData: Data([1])]
        )
        let alternateURL = Self.mapURL.deletingLastPathComponent().appending(path: "other.pmtiles")
        let redirected = try Self.response(url: alternateURL, headers: headers)
        let data = try #require(Self.resumeData(withBytes, response: response))

        #expect(data.matches(url: Self.mapURL, allowsCellularAccess: false))
        #expect(!data.matches(url: Self.mapURL, allowsCellularAccess: true))
        #expect(!data.matches(url: alternateURL, allowsCellularAccess: false))
        #expect(Self.resumeData(withoutBytes, response: response) == nil)
        #expect(Self.resumeData(withBytes, response: redirected) == nil)
    }

    private static func resumeData(_ error: NSError, response: URLResponse) -> MapTransfer.ResumeData? {
        MapTransfer.nativeResumeData(
            from: error, response: response, originalURL: mapURL, allowsCellularAccess: false,
            baseURL: MapManifest.server
        )
    }

    @Test func emitsCumulativeByteProgressAndTerminalOutcomeBeforeBackgroundFinish() async throws {
        let fixture = Staging()
        let (events, sink) = AsyncStream.makeStream(of: MapTransfer.Event.self)
        let batches = MapBackgroundBatches()
        let identifier = try #require(MapTransfer.configuration(allowsCellularAccess: false).identifier)
        let first = try #require(batches.register(identifier))
        let delegate = MapTransfer.Delegate(
            stagingDirectory: fixture.directory, baseURL: MapManifest.server, allowsCellularAccess: false, sink: sink,
            batches: batches
        )
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: Self.mapURL)
        task.taskDescription = fixture.attemptID.uuidString

        delegate.urlSession(
            session, downloadTask: task, didWriteData: 10, totalBytesWritten: 40, totalBytesExpectedToWrite: 100
        )
        delegate.urlSession(
            session, downloadTask: task, didWriteData: 10, totalBytesWritten: 50,
            totalBytesExpectedToWrite: NSURLSessionTransferSizeUnknown
        )
        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.notConnectedToInternet))
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        let second = try #require(batches.register(identifier))
        sink.finish()

        var iterator = events.makeAsyncIterator()
        guard case .progress(let firstID, let firstReceived, let firstExpected) = await iterator.next(),
            case .progress(let secondID, let secondReceived, let secondExpected) = await iterator.next(),
            case .completed(let finishedID, .failure(.interrupted(let errorCode, nil))) = await iterator.next(),
            case .backgroundEventsFinished(let barrier) = await iterator.next()
        else {
            Issue.record("Expected two byte counts, an interruption, then the background event barrier")
            return
        }
        #expect(firstID == fixture.attemptID && secondID == fixture.attemptID && finishedID == fixture.attemptID)
        #expect(firstReceived == 40 && firstExpected == 100)
        #expect(secondReceived == 50 && secondExpected == nil)
        #expect(errorCode == URLError.notConnectedToInternet.rawValue)
        #expect(barrier == first)
        #expect(barrier != second)
    }
}
