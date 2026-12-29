import Foundation
import Testing

@testable import SnatchDash

@Suite(.timeLimit(.minutes(1))) struct MapAccessTests {
    @Test func reconnectStillExcludesMapPublication() async throws {
        let access = MapAccess()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let navigation = RideNavigation()
        let ride = RideFrameSource(navigation: navigation)
        var projection: DashFrameSource? = try await RideMapSource.open(directory: directory, access: access)
            .source(for: ride)
        try await makeStream(projection)

        let (waiting, notify) = AsyncStream<Bool>.makeStream()
        let marker = directory.appending(path: "published")
        let writer = Task {
            defer { notify.finish() }
            let lease = try await access.acquireWriter { notify.yield(true) }
            defer { withExtendedLifetime(lease) {} }
            try Task.checkCancellation()
            try Data("new version".utf8).write(to: marker)
        }
        defer { writer.cancel() }
        var events = waiting.makeAsyncIterator()
        #expect(await events.next() == true)
        try await makeStream(projection)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        projection = nil
        try await writer.value
        #expect(try Data(contentsOf: marker) == Data("new version".utf8))
    }

    @Test func failedOpenReleasesAccess() async throws {
        let access = MapAccess()
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let original = Data("not a directory".utf8)
        try original.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: CocoaError.self) {
            _ = try await RideMapSource.open(directory: file, access: access)
        }

        let replacement = Data("replacement".utf8)
        try await access.withWriter { try replacement.write(to: file, options: .atomic) }
        #expect(try Data(contentsOf: file) == replacement)
    }

    @Test func openWaitsBeforeTouchingDirectoryAndCanCancelWhileWaiting() async throws {
        let (waiting, notify) = AsyncStream<Bool>.makeStream()
        let access = MapAccess { notify.yield(true) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let writer = try await access.acquireWriter()
        defer { withExtendedLifetime(writer) {} }
        let opening = Task {
            defer { notify.finish() }
            return try await RideMapSource.open(directory: directory, access: access)
        }
        defer { opening.cancel() }
        var events = waiting.makeAsyncIterator()
        #expect(await events.next() == true)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        opening.cancel()
        await #expect(throws: CancellationError.self) { _ = try await opening.value }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    @Test func cancellingQueuedWriterLetsAnotherReaderOpenDuringExistingRead() async throws {
        let access = MapAccess()
        let first = try await access.acquireReader()
        defer { withExtendedLifetime(first) {} }

        let (waiting, notify) = AsyncStream<Bool>.makeStream()
        let writer = Task {
            defer { notify.finish() }
            return try await access.acquireWriter { notify.yield(true) }
        }
        defer { writer.cancel() }
        var events = waiting.makeAsyncIterator()
        #expect(await events.next() == true)
        writer.cancel()
        await #expect(throws: CancellationError.self) { _ = try await writer.value }

        // The first reader still holds its lease; the cancelled writer must not keep this reader queued.
        let second = try await access.acquireReader()
        withExtendedLifetime(second) {}
    }

    private func makeStream(_ projection: DashFrameSource?) async throws {
        let schedule = try #require(projection?.schedule)
        try schedule.start()
        try await schedule.stop()
    }
}
