import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
#if DEBUG && os(iOS)
    import os
#endif
@testable import SnatchDash

@Suite("Native dash video encoder", .timeLimit(.minutes(1)))
struct DashVideoEncoderTests {
    @Test("Native output retains both slots until consumer acknowledgement")
    func nativeOwnership() async throws {
        try await withEncoder { encoder in
            let unavailable = DashFrameSource { _, _ in false }
            #expect(try await !encoder.submit(source: unavailable, presentationTime: .zero, profile: .idle, epoch: 91))
            let source = Self.source
            #expect(try await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 91))
            #expect(
                try await encoder.submit(
                    source: source, presentationTime: .milliseconds(250), profile: .moving, epoch: 91))
            #expect(
                try await !encoder.submit(
                    source: source, presentationTime: .milliseconds(500), profile: .moving, epoch: 91))
            var iterator = encoder.output.makeAsyncIterator()
            let first = try #require(await iterator.next())
            let second = try #require(await iterator.next())
            #expect(first.id < second.id)
            #expect(first.epoch == 91 && second.epoch == 91)
            #expect(first.accessUnit.isKeyFrame)
            #expect(!first.configuration.isEmpty)
            #expect(!first.accessUnit.annexB.isEmpty)
            #expect(first.accessUnit.presentationTime == .zero)
            #expect(second.accessUnit.presentationTime == .milliseconds(250))
            // Receiving the bytes is deliberately not an implicit acknowledgement.
            #expect(
                try await !encoder.submit(
                    source: source, presentationTime: .milliseconds(750), profile: .idle, epoch: 91))
            await encoder.acknowledge(first.id)
            await encoder.acknowledge(first.id)
            #expect(try await encoder.submit(source: source, presentationTime: .seconds(1), profile: .idle, epoch: 91))
            await encoder.acknowledge(second.id)
            let third = try #require(await iterator.next())
            #expect(third.accessUnit.presentationTime == .seconds(1))
            await encoder.acknowledge(third.id)
            await encoder.close()
            #expect(try await iterator.next() == nil)
        }
    }

    @Test("A new encoder starts cleanly after complete teardown")
    func nativeReopen() async throws {
        for epoch in UInt64(1)...2 {
            try await withEncoder { encoder in
                #expect(
                    try await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: epoch)
                )
                #expect(
                    try await encoder.submit(
                        source: Self.source, presentationTime: .milliseconds(500), profile: .idle, epoch: epoch))
                var iterator = encoder.output.makeAsyncIterator()
                let first = try #require(await iterator.next())
                let second = try #require(await iterator.next())
                #expect(first.epoch == epoch && second.epoch == epoch)
                #expect(first.accessUnit.isKeyFrame)
                await encoder.acknowledge(first.id)
                await encoder.acknowledge(second.id)
            }
        }
    }

    @Test("Closing before prepare is final and idempotent")
    func closeBeforePrepare() async throws {
        let encoder = DashVideoEncoder()
        await encoder.close()
        await encoder.close()
        await #expect(throws: CancellationError.self) { try await encoder.prepare() }
        await #expect(throws: CancellationError.self) {
            try await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: 1)
        }
        var iterator = encoder.output.makeAsyncIterator()
        #expect(try await iterator.next() == nil)
    }

    @Test("Cancelled submission never enters the frame source")
    func cancelledSubmission() async throws {
        try await withEncoder { encoder in
            let source = DashFrameSource { _, _ in
                Issue.record("A cancelled submission entered draw")
                return true
            }
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 1)
            }
            await #expect(throws: CancellationError.self) { try await task.value }
        }
    }

    @Test("Cancelling a draw preserves the encoder for the resumed epoch")
    func cancellationDuringDraw() async throws {
        let gate = DrawCancellationGate()
        defer { gate.release() }
        try await withEncoder { encoder in
            let blocked = DashFrameSource { _, _ in
                gate.draw()
                return true
            }
            let submission = Task {
                try await encoder.submit(
                    source: blocked, presentationTime: .zero, profile: .idle, epoch: 1)
            }
            var entered = gate.entered.makeAsyncIterator()
            _ = await entered.next()
            submission.cancel()
            gate.release()
            await #expect(throws: CancellationError.self) { try await submission.value }

            // The cancelled image never entered VT: PTS zero and both slots are still available.
            #expect(
                try await encoder.submit(
                    source: Self.source, presentationTime: .zero, profile: .idle, epoch: 2))
            #expect(
                try await encoder.submit(
                    source: Self.source, presentationTime: .milliseconds(500), profile: .idle, epoch: 2))
            var iterator = encoder.output.makeAsyncIterator()
            let first = try #require(await iterator.next())
            let second = try #require(await iterator.next())
            #expect(first.epoch == 2 && second.epoch == 2)
            #expect(first.accessUnit.isKeyFrame)
            #expect(first.accessUnit.presentationTime == .zero)
            #expect(second.accessUnit.presentationTime == .milliseconds(500))
            await encoder.acknowledge(first.id)
            await encoder.acknowledge(second.id)
        }
    }

    @Test("A source failure terminates the stream and releases prepared resources")
    func failedSource() async throws {
        try await withEncoder { encoder in
            let source = DashFrameSource { _, _ in throw DrawFailure.failed }
            await #expect(throws: DrawFailure.self) {
                try await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 1)
            }
            var iterator = encoder.output.makeAsyncIterator()
            await #expect(throws: DrawFailure.self) { try await iterator.next() }
        }
    }

    #if DEBUG
        @Test("Synchronous callbacks reserve first and preserve each sample PTS")
        func synchronousCompletion() async throws {
            let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, _, callback in
                do {
                    callback(noErr, [], try AVCFixture.sample(timestamp: timestamp))
                    return noErr
                } catch {
                    return -1
                }
            })
            try await withEncoder(encoder) { encoder in
                #expect(
                    try await encoder.submit(
                        source: Self.source, presentationTime: .milliseconds(125), profile: .idle, epoch: 3))
                #expect(
                    try await encoder.submit(
                        source: Self.source, presentationTime: .milliseconds(875), profile: .moving, epoch: 3))
                var iterator = encoder.output.makeAsyncIterator()
                let first = try #require(await iterator.next())
                let second = try #require(await iterator.next())
                #expect(first.accessUnit.presentationTime == .milliseconds(125))
                #expect(second.accessUnit.presentationTime == .milliseconds(875))
                #expect(
                    try await !encoder.submit(
                        source: Self.source, presentationTime: .seconds(1), profile: .moving, epoch: 3))
                await encoder.acknowledge(first.id)
                await encoder.acknowledge(second.id)
            }
        }

        @Test("A synchronous error wins over a callback queued before encode returns")
        func synchronousFailure() async throws {
            let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, _, callback in
                if let sample = try? AVCFixture.sample(timestamp: timestamp) { callback(noErr, [], sample) }
                return -1234
            })
            try await withEncoder(encoder) { encoder in
                #if os(iOS)
                    let count = observeOutput(encoder)
                #endif
                await #expect(throws: DashVideoError.codec("encode frame", -1234)) {
                    try await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: 1)
                }
                #if os(iOS)
                    await encoder.acknowledge(0)
                    #expect(count.withLock { $0 } == 0)
                #endif
                var iterator = encoder.output.makeAsyncIterator()
                await #expect(throws: DashVideoError.codec("encode frame", -1234)) { try await iterator.next() }
            }
        }

        @Test("Synchronous drop and its callback release one slot, exactly once")
        func synchronousDrop() async throws {
            let encoder = DashVideoEncoder(encodeFrame: { _, _, _, _, flags, callback in
                flags.pointee = .frameDropped
                callback(noErr, .frameDropped, nil)
                return noErr
            })
            try await withEncoder(encoder) { (encoder: DashVideoEncoder) async throws -> Void in
                #if os(iOS)
                    let count = observeOutput(encoder)
                #endif
                for tick in 0..<6 {
                    #expect(
                        try await encoder.submit(
                            source: Self.source, presentationTime: .milliseconds(tick * 250), profile: .idle, epoch: 1))
                }
                #if os(iOS)
                    await encoder.acknowledge(0)
                    #expect(count.withLock { $0 } == 0)
                #endif
                await encoder.close()
                var iterator = encoder.output.makeAsyncIterator()
                #expect(try await iterator.next() == nil)
            }
        }

        @Test("Out-of-order callbacks retain ordered IDs and per-frame configuration")
        func orderedConfigurationChange() async throws {
            let pending = PendingCallbacks()
            let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, flags, callback in
                pending.append(timestamp: timestamp, callback: callback)
                flags.pointee = .asynchronous
                return noErr
            })
            try await withEncoder(encoder) { encoder in
                #expect(
                    try await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: 7))
                #expect(
                    try await encoder.submit(
                        source: Self.source, presentationTime: .milliseconds(500), profile: .idle, epoch: 7))
                var changed = AVCFixture.sps
                changed[3] = 0x1F
                #if os(iOS)
                    let count = observeOutput(encoder)
                #endif
                try pending.complete(index: 1, sps: changed)
                #if os(iOS)
                    try pending.complete(index: 1, sps: changed)
                    await encoder.acknowledge(0)
                    #expect(count.withLock { $0 } == 1)
                #endif
                try pending.complete(index: 0)
                #if os(iOS)
                    await encoder.acknowledge(0)
                    #expect(count.withLock { $0 } == 2)
                #endif
                var iterator = encoder.output.makeAsyncIterator()
                let first = try #require(await iterator.next())
                let second = try #require(await iterator.next())
                #expect(first.id < second.id)
                #expect(first.configuration != second.configuration)
                #expect(second.configuration == AVCFixture.annexB([Data(changed), Data(AVCFixture.pps)]))
                #expect(first.accessUnit.presentationTime == .zero)
                #expect(second.accessUnit.presentationTime == .milliseconds(500))
            }
        }

        @Test("Late and duplicate callbacks after close cannot publish or touch freed refcons")
        func lateCompletion() async throws {
            let pending = PendingCallbacks()
            let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, flags, callback in
                pending.append(timestamp: timestamp, callback: callback)
                flags.pointee = .asynchronous
                return noErr
            })
            try await withEncoder(encoder) { encoder in
                #expect(
                    try await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: 1))
                #expect(
                    try await encoder.submit(
                        source: Self.source, presentationTime: .milliseconds(500), profile: .idle, epoch: 1))
                #if os(iOS)
                    let count = observeOutput(encoder)
                #endif
                await encoder.close()
                try pending.complete(index: 0)
                try pending.complete(index: 1)
                try pending.complete(index: 0)
                await encoder.acknowledge(0)  // serial barrier after enqueued callbacks
                #if os(iOS)
                    #expect(count.withLock { $0 } == 0)
                #endif
                var iterator = encoder.output.makeAsyncIterator()
                #expect(try await iterator.next() == nil)
            }
        }

        @Test("An asynchronous callback error terminates the current run")
        func asynchronousFailure() async throws {
            let pending = PendingCallbacks()
            let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, flags, callback in
                pending.append(timestamp: timestamp, callback: callback)
                flags.pointee = .asynchronous
                return noErr
            })
            try await withEncoder(encoder) { (encoder: DashVideoEncoder) async throws -> Void in
                #expect(
                    try await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: 1))
                #if os(iOS)
                    let count = observeOutput(encoder)
                #endif
                pending.fail(index: 0, status: -4321)
                #if os(iOS)
                    await encoder.acknowledge(0)
                    #expect(count.withLock { $0 } == 0)
                #endif
                var iterator = encoder.output.makeAsyncIterator()
                await #expect(throws: DashVideoError.codec("compression callback", -4321)) { try await iterator.next() }
                await #expect(throws: CancellationError.self) {
                    try await encoder.submit(
                        source: Self.source, presentationTime: .milliseconds(500), profile: .idle, epoch: 1)
                }
            }
        }

        @Test("The first actual encoded output must contain an IDR")
        func missingFirstIDR() async throws {
            let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, _, callback in
                if let sample = try? AVCFixture.sample(nals: [Data([0x41, 0x11])], timestamp: timestamp) {
                    callback(noErr, [], sample)
                }
                return noErr
            })
            try await withEncoder(encoder) { encoder in
                #if os(iOS)
                    let count = observeOutput(encoder)
                #endif
                _ = try await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: 1)
                #if os(iOS)
                    await encoder.acknowledge(0)
                    #expect(count.withLock { $0 } == 1)
                #endif
                var iterator = encoder.output.makeAsyncIterator()
                await #expect(throws: DashVideoError.invalidOutput("first encoded frame is not IDR")) {
                    try await iterator.next()
                }
            }
        }

        #if os(iOS)
            @available(iOS 17.4, *)
            @Test func softwareOnlyEncodesAnIDRWithoutHardware() async throws {
                enum ModeFact: Equatable, Sendable {
                    case requestedSoftware(Bool)
                    case selectedHardware(Bool?)
                }

                let encoder = DashVideoEncoder(softwareOnly: true)
                let modes = OSAllocatedUnfairLock<[ModeFact]>(initialState: [])
                encoder.setAcceptanceSink { fact in
                    switch fact {
                    case .encoderRequested(let software): modes.withLock { $0.append(.requestedSoftware(software)) }
                    case .encoderSelected(let hardware): modes.withLock { $0.append(.selectedHardware(hardware)) }
                    default: break
                    }
                }
                try await withEncoder(encoder) { encoder in
                    let observed = modes.withLock { $0 }
                    #expect(observed.count == 2 && observed.first == .requestedSoftware(true))
                    // Simulator can decline to report the backend even though it accepts the software-only session.
                    let selected = try #require(observed.last)
                    #expect(selected == .selectedHardware(false) || selected == .selectedHardware(nil))
                    try #require(
                        await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: 1))
                    var iterator = encoder.output.makeAsyncIterator()
                    let frame = try #require(await iterator.next())
                    #expect(frame.accessUnit.isKeyFrame)
                    #expect(!frame.configuration.isEmpty)
                }
            }

            @Test func detachingOutputObserverDoesNotDiscardPendingFrame() async throws {
                let pending = PendingCallbacks()
                let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, flags, callback in
                    pending.append(timestamp: timestamp, callback: callback)
                    flags.pointee = .asynchronous
                    return noErr
                })
                try await withEncoder(encoder) { encoder in
                    let count = observeOutput(encoder)
                    try #require(
                        await encoder.submit(source: Self.source, presentationTime: .zero, profile: .idle, epoch: 1))
                    encoder.setAcceptanceSink(nil)
                    try pending.complete(index: 0)
                    var iterator = encoder.output.makeAsyncIterator()
                    let frame = try #require(await iterator.next())
                    #expect(frame.accessUnit.isKeyFrame)
                    #expect(count.withLock { $0 } == 0)
                }
            }

            private func observeOutput(_ encoder: DashVideoEncoder) -> OSAllocatedUnfairLock<Int> {
                let count = OSAllocatedUnfairLock(initialState: 0)
                encoder.setAcceptanceSink { fact in
                    if case .backgroundSample(.encodedAU, _) = fact { count.withLock { $0 += 1 } }
                }
                return count
            }
        #endif
    #endif

    private static var source: DashFrameSource {
        DashFrameSource { buffer, time in
            let status = CVPixelBufferLockBaseAddress(buffer, [])
            guard status == kCVReturnSuccess else { throw DashVideoError.codec("lock test buffer", status) }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let address = CVPixelBufferGetBaseAddress(buffer) else { return false }
            let shade: UInt8 = time == .zero ? 0x33 : 0xAA
            address.initializeMemory(
                as: UInt8.self, repeating: shade,
                count: CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
            )
            return true
        }
    }

    private func withEncoder(
        _ encoder: DashVideoEncoder = DashVideoEncoder(),
        body: (DashVideoEncoder) async throws -> Void
    ) async throws {
        do {
            try await encoder.prepare()
            try await body(encoder)
            await encoder.close()
        } catch {
            await encoder.close()
            throw error
        }
    }

    private enum DrawFailure: Error { case failed }
}

#if DEBUG
    /// Tests retain only two callbacks, independently of the codec queue. The lock protects the
    /// array and each immutable timestamp/Sendable handler is copied out before invoking it.
    private final class PendingCallbacks: @unchecked Sendable {
        private struct Pending {
            let timestamp: CMTime
            let callback: VTCompressionOutputHandler
        }

        private let lock = NSLock()
        private var pending: [Pending] = []

        func append(timestamp: CMTime, callback: @escaping VTCompressionOutputHandler) {
            lock.withLock { pending.append(Pending(timestamp: timestamp, callback: callback)) }
        }

        func complete(index: Int, sps: [UInt8] = AVCFixture.sps) throws {
            let result = lock.withLock { pending[index] }
            result.callback(noErr, [], try AVCFixture.sample(timestamp: result.timestamp, sps: sps))
        }

        func fail(index: Int, status: OSStatus) {
            let result = lock.withLock { pending[index] }
            result.callback(status, [], nil)
        }
    }
#endif

/// The wait runs only inside the encoder's dispatch-queue draw, never on a cooperative executor.
/// NSCondition protects release; the stream lets the async test cancel at that exact boundary.
private final class DrawCancellationGate: @unchecked Sendable {
    let entered: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let condition = NSCondition()
    private var released = false

    init() {
        let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        entered = stream.stream
        continuation = stream.continuation
    }

    func draw() {
        condition.lock()
        continuation.yield(())
        while !released { condition.wait() }
        condition.unlock()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
        continuation.finish()
    }
}
