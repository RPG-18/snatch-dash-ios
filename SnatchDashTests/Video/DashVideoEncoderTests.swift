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

        enum RecoverySignal: Sendable {
            case submit, callback, both

            var operation: String { self == .callback ? "compression callback" : "encode frame" }
        }

        @Test(
            "One replacement drops old callbacks and retains loaned slots",
            arguments: [RecoverySignal.submit, .callback, .both]
        )
        func recoversOnce(_ signal: RecoverySignal) async throws {
            let pending = PendingCallbacks()
            let encoder = recoveryEncoder(pending, signal: signal)
            #if os(iOS)
                let events = observeRecovery(encoder)
            #endif
            try await withEncoder(encoder) { encoder in
                let source = Self.recoverySource(allowed: { true })
                var iterator = encoder.output.makeAsyncIterator()
                try #require(
                    await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 5))
                try pending.complete(index: 0)
                let first = try #require(await iterator.next())
                let former = try #require(first.codecGeneration)
                #expect(former.isValid)

                try #require(
                    await encoder.submit(
                        source: source, presentationTime: .milliseconds(500), profile: .moving, epoch: 5))
                if signal == .callback { pending.fail(index: 1, status: kVTInvalidSessionErr) }
                await encoder.acknowledge(0)  // barrier after the asynchronous error
                #expect(!former.isValid)
                pending.fail(index: 1, status: kVTInvalidSessionErr)
                try pending.complete(index: 1)

                try #require(
                    await encoder.submit(source: source, presentationTime: .seconds(1), profile: .moving, epoch: 5))
                #expect(pending.forcedKeyFrame(index: 2))
                var sps = AVCFixture.sps
                sps[3] = 0x1F
                try pending.complete(index: 2, sps: sps)
                let resumed = try #require(await iterator.next())
                let current = try #require(resumed.codecGeneration)
                #expect(current !== former && current.isValid)
                #expect(resumed.id > first.id + 1)
                #expect(resumed.epoch == first.epoch)
                #expect(resumed.accessUnit.presentationTime == .seconds(1))
                #expect(resumed.accessUnit.isKeyFrame)
                #expect(resumed.configuration == AVCFixture.annexB([Data(sps), Data(AVCFixture.pps)]))

                // The old loan still costs a slot; neither late callback may free it.
                #expect(
                    try await !encoder.submit(
                        source: source, presentationTime: .seconds(2), profile: .moving, epoch: 5))
                await encoder.acknowledge(first.id)
                try #require(
                    await encoder.submit(source: source, presentationTime: .seconds(2), profile: .moving, epoch: 5))
                pending.fail(index: 3, status: kVTInvalidSessionErr)
                await #expect(throws: DashVideoError.codec("compression callback", kVTInvalidSessionErr)) {
                    try await iterator.next()
                }
                #if os(iOS)
                    #expect(
                        events.withLock { $0 } == [
                            .init(operation: signal.operation, status: kVTInvalidSessionErr, outcome: "started"),
                            .init(operation: signal.operation, status: kVTInvalidSessionErr, outcome: "succeeded"),
                        ])
                #endif
            }
        }

        @Test("A revoked scene still reports current codec errors, but retired callbacks are ignored")
        func revokedSceneCallbackRecoversCurrentSession() async throws {
            let pending = PendingCallbacks()
            try await withEncoder(recoveryEncoder(pending, signal: .callback)) { encoder in
                let source = Self.recoverySource(allowed: { true })
                let scene = DashCodecGeneration()
                let revokedSource = DashFrameSource(
                    codecRecoveryAllowed: { true }, sceneGeneration: { scene }, draw: source.draw)
                var iterator = encoder.output.makeAsyncIterator()

                try #require(await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 5))
                try pending.complete(index: 0)
                let first = try #require(await iterator.next())
                let former = try #require(first.codecGeneration)
                await encoder.acknowledge(first.id)

                try #require(
                    await encoder.submit(
                        source: revokedSource, presentationTime: .milliseconds(500), profile: .idle, epoch: 5))
                scene.invalidate()
                pending.fail(index: 1, status: kVTInvalidSessionErr)
                await encoder.acknowledge(0)  // barrier after the asynchronous error
                #expect(!former.isValid)

                try #require(
                    await encoder.submit(source: source, presentationTime: .seconds(1), profile: .idle, epoch: 5))
                #expect(pending.forcedKeyFrame(index: 2))
                pending.fail(index: 1, status: kVTParameterErr)
                try pending.complete(index: 2)
                let resumed = try #require(await iterator.next())
                let current = try #require(resumed.codecGeneration)
                #expect(current !== former && current.isValid)
                #expect(resumed.accessUnit.presentationTime == .seconds(1))
                #expect(resumed.accessUnit.isKeyFrame)
            }
        }

        @Test("Replacement discards a completed but unyielded old frame")
        func discardsOldOrderedCompletion() async throws {
            let pending = PendingCallbacks()
            try await withEncoder(recoveryEncoder(pending, signal: .callback)) { encoder in
                let source = Self.recoverySource(allowed: { true })
                var iterator = encoder.output.makeAsyncIterator()
                try #require(
                    await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 5))
                try pending.complete(index: 0)
                let first = try #require(await iterator.next())
                await encoder.acknowledge(first.id)
                try #require(
                    await encoder.submit(source: source, presentationTime: .seconds(1), profile: .idle, epoch: 5))
                try #require(
                    await encoder.submit(source: source, presentationTime: .seconds(2), profile: .idle, epoch: 5))
                try pending.complete(index: 2)
                pending.fail(index: 1, status: kVTInvalidSessionErr)
                try pending.complete(index: 1)

                // Both unyielded slots must be immediately reusable.
                try #require(
                    await encoder.submit(source: source, presentationTime: .seconds(3), profile: .idle, epoch: 5))
                try #require(
                    await encoder.submit(source: source, presentationTime: .seconds(4), profile: .idle, epoch: 5))
                try pending.complete(index: 3)
                let resumed = try #require(await iterator.next())
                #expect(resumed.id > first.id + 2)
                #expect(resumed.accessUnit.presentationTime == .seconds(3))
                #expect(resumed.accessUnit.isKeyFrame)
            }
        }

        enum TerminalInvalidation: Sendable {
            case beforeFirstOutput, parameterError, noGate, deniedGate

            var status: OSStatus { self == .parameterError ? kVTParameterErr : kVTInvalidSessionErr }
        }

        @Test(
            "Prior output, the exact VT status and active ownership are required",
            arguments: [TerminalInvalidation.beforeFirstOutput, .parameterError, .noGate, .deniedGate]
        )
        func terminalInvalidation(_ reason: TerminalInvalidation) async throws {
            let pending = PendingCallbacks()
            try await withEncoder(recoveryEncoder(pending, signal: .callback)) { encoder in
                let allowed: (@Sendable () -> Bool)? =
                    reason == .noGate ? nil : { @Sendable in reason != .deniedGate }
                let source = Self.recoverySource(allowed: allowed)
                var iterator = encoder.output.makeAsyncIterator()
                var failingIndex = 0
                try #require(
                    await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 5))
                if reason != .beforeFirstOutput {
                    try pending.complete(index: 0)
                    let first = try #require(await iterator.next())
                    await encoder.acknowledge(first.id)
                    try #require(
                        await encoder.submit(source: source, presentationTime: .seconds(1), profile: .idle, epoch: 5))
                    failingIndex = 1
                }
                pending.fail(index: failingIndex, status: reason.status)
                await #expect(throws: DashVideoError.codec("compression callback", reason.status)) {
                    try await iterator.next()
                }
            }
        }

        @Test("The discarded submission's PTS cannot be reused")
        func recoveryDoesNotReusePTS() async throws {
            let pending = PendingCallbacks()
            try await withEncoder(recoveryEncoder(pending, signal: .submit)) { encoder in
                let source = Self.recoverySource(allowed: { true })
                var iterator = encoder.output.makeAsyncIterator()
                try #require(
                    await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 5))
                try pending.complete(index: 0)
                let first = try #require(await iterator.next())
                await encoder.acknowledge(first.id)
                try #require(
                    await encoder.submit(source: source, presentationTime: .seconds(1), profile: .idle, epoch: 5))
                await #expect(throws: DashVideoError.invalidOutput("non-increasing presentation timestamp")) {
                    try await encoder.submit(source: source, presentationTime: .seconds(1), profile: .idle, epoch: 5)
                }
            }
        }

        enum ReplacementDuringPreparation: Sendable {
            case activeOwner, retireOnSuccess, retireOnFailure

            var retireOwner: Bool { self != .activeOwner }
            var failPreparation: Bool { self != .retireOnSuccess }
        }

        @Test(
            "Ownership revoked during preparation wins over either VT result",
            arguments: [ReplacementDuringPreparation.activeOwner, .retireOnSuccess, .retireOnFailure]
        )
        func replacementDuringPreparation(_ scenario: ReplacementDuringPreparation) async throws {
            let pending = PendingCallbacks()
            let preparation = RecoveryPreparation(failPreparation: scenario.failPreparation)
            defer { preparation.latch.release() }
            let encoder = recoveryEncoder(pending, signal: .submit, prepareFrames: preparation.prepare)
            #if os(iOS)
                let events = observeRecovery(encoder)
            #endif
            try await withEncoder(encoder) { encoder in
                let source = Self.recoverySource(allowed: { preparation.isAllowed })
                var iterator = encoder.output.makeAsyncIterator()
                try #require(
                    await encoder.submit(source: source, presentationTime: .zero, profile: .idle, epoch: 5))
                try pending.complete(index: 0)
                let first = try #require(await iterator.next())
                await encoder.acknowledge(first.id)

                let submission = Task {
                    try await encoder.submit(source: source, presentationTime: .seconds(1), profile: .moving, epoch: 5)
                }
                var entered = preparation.latch.entered.makeAsyncIterator()
                _ = await entered.next()
                if scenario.retireOwner { preparation.retire() }
                preparation.latch.release()

                if scenario.retireOwner {
                    #expect(try await submission.value)
                    await encoder.close()
                    #expect(try await iterator.next() == nil)
                } else {
                    let failure = DashVideoError.codec("prepare session", kVTParameterErr)
                    await #expect(throws: failure) { try await submission.value }
                    await #expect(throws: failure) { try await iterator.next() }
                }
                #if os(iOS)
                    #expect(
                        events.withLock { $0 } == [
                            .init(operation: "encode frame", status: kVTInvalidSessionErr, outcome: "started"),
                            .init(
                                operation: "encode frame", status: kVTInvalidSessionErr,
                                outcome: scenario.retireOwner ? "cancelled" : "failed"),
                        ])
                #endif
            }
        }

        private func recoveryEncoder(
            _ pending: PendingCallbacks, signal: RecoverySignal,
            prepareFrames: DashVideoEncoder.PrepareFrames? = nil
        ) -> DashVideoEncoder {
            DashVideoEncoder(
                encodeFrame: { _, _, timestamp, properties, flags, callback in
                    let key = kVTEncodeFrameOptionKey_ForceKeyFrame as String
                    let forced = (properties as? [String: Bool])?[key] == true
                    let index = pending.append(timestamp: timestamp, callback: callback, forcedKeyFrame: forced)
                    if index == 1, signal != .callback {
                        if signal == .both { callback(kVTInvalidSessionErr, [], nil) }
                        return kVTInvalidSessionErr
                    }
                    flags.pointee = .asynchronous
                    return noErr
                }, prepareFrames: prepareFrames)
        }

        private static func recoverySource(allowed: (@Sendable () -> Bool)?) -> DashFrameSource {
            DashFrameSource(codecRecoveryAllowed: allowed, draw: source.draw)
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

            private struct RecoveryEvent: Equatable, Sendable {
                let operation: String
                let status: OSStatus
                let outcome: String
            }

            private func observeRecovery(_ encoder: DashVideoEncoder) -> OSAllocatedUnfairLock<[RecoveryEvent]> {
                let events = OSAllocatedUnfairLock<[RecoveryEvent]>(initialState: [])
                encoder.setAcceptanceSink { fact in
                    if case .codecRecovery(let operation, let status, let outcome) = fact {
                        let event = RecoveryEvent(operation: operation, status: status, outcome: outcome.rawValue)
                        events.withLock { $0.append(event) }
                    }
                }
                return events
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
    /// The lock protects the callback history; each immutable entry is copied out before invocation.
    private final class PendingCallbacks: @unchecked Sendable {
        private struct Pending {
            let timestamp: CMTime
            let callback: VTCompressionOutputHandler
            let forcedKeyFrame: Bool
        }

        private let lock = NSLock()
        private var pending: [Pending] = []

        @discardableResult
        func append(
            timestamp: CMTime, callback: @escaping VTCompressionOutputHandler, forcedKeyFrame: Bool = false
        ) -> Int {
            lock.withLock {
                let index = pending.count
                pending.append(Pending(timestamp: timestamp, callback: callback, forcedKeyFrame: forcedKeyFrame))
                return index
            }
        }

        func forcedKeyFrame(index: Int) -> Bool {
            lock.withLock { pending[index].forcedKeyFrame }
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

    /// Only rebuilding waits on the latch, so the test can revoke ownership before VT returns.
    private final class RecoveryPreparation: @unchecked Sendable {
        let latch = DrawCancellationGate()
        private let failPreparation: Bool
        private let lock = NSLock()
        private var invocationCount = 0
        private var allowed = true

        init(failPreparation: Bool) {
            self.failPreparation = failPreparation
        }

        var isAllowed: Bool { lock.withLock { allowed } }

        func retire() {
            lock.withLock { allowed = false }
        }

        func prepare(_ session: VTCompressionSession) -> OSStatus {
            let first = lock.withLock {
                invocationCount += 1
                return invocationCount == 1
            }
            if !first {
                latch.draw()
                if failPreparation { return kVTParameterErr }
            }
            return VTCompressionSessionPrepareToEncodeFrames(session)
        }
    }
#endif

/// The wait runs only inside the encoder's dispatch queue, never on a cooperative executor.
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
