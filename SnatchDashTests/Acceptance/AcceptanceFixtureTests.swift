#if DEBUG
    import Foundation
    import ImageIO
    import Testing
    import os
    @testable import SnatchDash

    @Suite("Acceptance reference video and artwork", .timeLimit(.minutes(1)))
    struct AcceptanceFixtureTests {
        @Test("Bundled reference contains four complete AUs, each cycle beginning at its IDR")
        func bundledFixture() throws {
            let fixture = try AcceptanceFixture.load()
            let rawURL = try #require(Bundle.main.url(forResource: "ChangingFrames", withExtension: "h264"))
            let raw = try Data(contentsOf: rawURL)
            #expect(fixture.accessUnits.reduce(into: Data()) { $0.append($1.annexB) } == raw)
            #expect(fixture.accessUnits.map(\.presentationTime) == [0, 250, 500, 750].map { .milliseconds($0) })
            #expect(fixture.accessUnits.map(\.isKeyFrame) == [true, false, false, false])
            #expect(AcceptanceAnnexB.units(in: fixture.configuration).map(\.type) == [7, 8])
        }

        @Test("Corrupt bytes and AU boundaries produce distinct failures")
        func rejectsBadResource() throws {
            let rawURL = try #require(Bundle.main.url(forResource: "ChangingFrames", withExtension: "h264"))
            let jsonURL = try #require(Bundle.main.url(forResource: "ChangingFrames.fixture", withExtension: "json"))
            let raw = try Data(contentsOf: rawURL)
            let json = try Data(contentsOf: jsonURL)
            var corrupt = raw
            corrupt[corrupt.startIndex] ^= 0x80
            #expect(throws: AcceptanceStimulusError.fixtureChecksum) {
                try AcceptanceFixture(bytes: corrupt, metadata: json)
            }
            var document = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
            var table = try #require(document["accessUnits"] as? [[String: Int]])
            table[0]["byteCount"] = 966
            table[1]["byteCount"] = 1233
            document["accessUnits"] = table
            let shifted = try JSONSerialization.data(withJSONObject: document)
            #expect(throws: AcceptanceStimulusError.fixtureStructure) {
                try AcceptanceFixture(bytes: raw, metadata: shifted)
            }
        }

        @Test(
            "Reference playback repeats monotonically and resumes on an IDR after an overrun", arguments: [false, true])
        func cadence(suspendAfterFirstFrame: Bool) async throws {
            let fixture = try AcceptanceFixture.load()
            let clock = FixtureClock()
            let recorder = FixtureDestination(clock: clock, suspendAfterFirstFrame: suspendAfterFirstFrame)
            await #expect(throws: DashVideoError.destinationUnavailable) {
                try await fixture.play(to: recorder.destination, timing: clock.timing)
            }
            let frames = await recorder.frames
            if suspendAfterFirstFrame {
                #expect(
                    frames.map(\.presentationTime)
                        == [0, 3000, 3250, 3500, 3750, 4000, 4250, 4500].map { .milliseconds($0) })
                #expect(frames.map(\.isKeyFrame) == [true, true, false, false, false, true, false, false])
            } else {
                #expect(frames.map(\.presentationTime) == (0..<8).map { .milliseconds($0 * 250) })
                #expect(frames.map(\.isKeyFrame) == [true, false, false, false, true, false, false, false])
            }
        }

        @Test("Cancellation while a fixture AU is in flight never starts the next AU")
        func cancellationBetweenAccessUnits() async throws {
            let fixture = try AcceptanceFixture.load()
            let clock = FixtureClock()
            let recorder = FixtureDestination(clock: clock, suspendAfterFirstFrame: false, holdFirstFrame: true)
            var entered = recorder.firstEnqueue.makeAsyncIterator()
            let playback = Task {
                defer { recorder.finish() }
                try await fixture.play(to: recorder.destination, timing: clock.timing)
            }
            let enteredFirstEnqueue = await entered.next()
            try #require(enteredFirstEnqueue == true)
            playback.cancel()
            await recorder.releaseFirstFrame()
            await #expect(throws: CancellationError.self) { try await playback.value }
            #expect(await recorder.frames.map(\.presentationTime) == [.zero])
        }

        @Test("Acceptance covers decode as different complete JPEGs")
        func artworkDecodes() throws {
            let a = try AcceptanceCover.a.media()
            let b = try AcceptanceCover.b.media()
            #expect(a.title == "Обложка A")
            #expect(b.title == "Обложка B")
            #expect(a.artworkJPEG != b.artworkJPEG)
            for media in [a, b] {
                let jpeg = try #require(media.artworkJPEG)
                let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
                let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                #expect(image.width == 160)
                #expect(image.height == 160)
            }
        }
    }

    private struct FixtureClock: Sendable {
        private struct State: Sendable {
            var time: Duration = .zero
            var sleeps = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var timing: DashTiming {
            DashTiming(
                now: { state.withLock { $0.time } },
                sleep: { duration in
                    try Task.checkCancellation()
                    try state.withLock {
                        $0.sleeps += 1
                        guard $0.sleeps < 30 else { throw CancellationError() }
                        $0.time += duration
                    }
                },
                date: { Date(timeIntervalSince1970: 0) }
            )
        }

        func advance(_ duration: Duration) { state.withLock { $0.time += duration } }
    }

    private actor FixtureDestination {
        let clock: FixtureClock
        let suspendAfterFirstFrame: Bool
        let holdFirstFrame: Bool
        nonisolated let firstEnqueue: AsyncStream<Bool>
        private nonisolated let entered: AsyncStream<Bool>.Continuation
        private var blockedFrame: CheckedContinuation<Void, Never>?
        private var started = false
        private var configured = false
        private(set) var frames: [EncodedAccessUnit] = []

        init(clock: FixtureClock, suspendAfterFirstFrame: Bool, holdFirstFrame: Bool = false) {
            self.clock = clock
            self.suspendAfterFirstFrame = suspendAfterFirstFrame
            self.holdFirstFrame = holdFirstFrame
            (firstEnqueue, entered) = AsyncStream.makeStream()
        }

        nonisolated func finish() { entered.finish() }

        func releaseFirstFrame() {
            blockedFrame?.resume()
            blockedFrame = nil
        }

        nonisolated var destination: DashVideoDestination {
            DashVideoDestination(
                start: { await self.start() }, stop: {}, configure: { await self.configure($0) },
                enqueue: { await self.enqueue($0) })
        }

        private func start() { started = true }

        private func configure(_ data: Data) -> Bool {
            configured = started && AcceptanceAnnexB.units(in: data).map(\.type) == [7, 8]
            return configured
        }

        private func enqueue(_ frame: EncodedAccessUnit) async -> K1GProjectionEnqueueResult {
            guard configured, frames.count < 8 else { return .closed }
            frames.append(frame)
            if frames.count == 1 {
                if suspendAfterFirstFrame { clock.advance(.seconds(3)) }
                if holdFirstFrame {
                    await withCheckedContinuation { continuation in
                        blockedFrame = continuation
                        entered.yield(true)
                    }
                }
            }
            return .accepted
        }
    }
#endif
