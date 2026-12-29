import Darwin
import Foundation
import Testing
@testable import SnatchDash

struct UDPDatagramSocketTests {
    @Test func exchangesDatagramsOnIsolatedLoopbackPorts() async throws {
        let interfaceIndex = try loopbackInterfaceIndex()
        let receiver = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        let sender = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)

        do {
            let payload = Data([0x10, 0x20, 0x30, 0x40])
            try await sender.send(payload, host: "127.0.0.1", port: receiver.localPort)
            let datagram = try await receiver.receive()

            #expect(datagram.data == payload)
            #expect(datagram.host == "127.0.0.1")
            #expect(datagram.port == sender.localPort)
            #expect(receiver.localPort != 0)
            #expect(sender.localPort != 0)
        } catch {
            await sender.close()
            await receiver.close()
            throw error
        }

        await sender.close()
        await receiver.close()
    }

    @Test func controlReceiveSocketIsReadyBeforeFirstSend() async throws {
        let interfaceIndex = try loopbackInterfaceIndex()
        let link = try DashLink(
            ssid: "isolated-loopback-test",
            interfaceName: "lo0",
            interfaceIndex: interfaceIndex,
            address: "127.0.0.1",
            netmask: "255.255.255.252"
        )

        let peer = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        let transport = try await DashUDPTransport.open(
            link: link,
            controlLocalPort: 0,
            receivePort: 0,
            controlRemotePort: peer.localPort
        )
        let receivePort = transport.receivePort

        do {
            // Darwin does not deliver the synthetic 127.0.0.3 directed-broadcast
            // destination on lo0. Keep this socket test isolated and exercise RX
            // before any TX; actual interface broadcast is covered by the UDP smoke.
            let reply = Data([0x07, 0x01, 0x01])
            try await peer.send(reply, host: "127.0.0.1", port: receivePort)
            let receivedReply = try await transport.receive()
            #expect(receivedReply.data == reply)
            #expect(receivedReply.host == "127.0.0.1")
            #expect(receivedReply.port == peer.localPort)
        } catch {
            await transport.close()
            await peer.close()
            throw error
        }

        await transport.close()
        await peer.close()
    }

    @Test func cancellingReceiveCompletesOnceAndSocketRemainsUsable() async throws {
        let interfaceIndex = try loopbackInterfaceIndex()
        let receiver = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        let sender = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)

        await withTaskGroup(of: ReaderOutcome.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        return .datagram(try await receiver.receive())
                    } catch is CancellationError {
                        return .cancelled
                    } catch let error as DashTransportError {
                        return .transportError(error)
                    } catch {
                        return .unexpectedError
                    }
                }
            }

            let firstOutcome = await group.next()
            #expect(firstOutcome == .transportError(.concurrentReceive))
            group.cancelAll()
            let cancelledOutcome = await group.next()
            #expect(cancelledOutcome == .cancelled)
        }

        do {
            let payload = Data([0xAA, 0x55])
            try await sender.send(payload, host: "127.0.0.1", port: receiver.localPort)
            let datagram = try await receiver.receive()
            #expect(datagram.data == payload)
        } catch {
            await sender.close()
            await receiver.close()
            throw error
        }

        await sender.close()
        await receiver.close()
    }

    @Test func enforcesSingleReaderWithoutDroppingDatagram() async throws {
        let interfaceIndex = try loopbackInterfaceIndex()
        let receiver = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        let sender = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)

        await withTaskGroup(of: ReaderOutcome.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        return .datagram(try await receiver.receive())
                    } catch let error as DashTransportError {
                        return .transportError(error)
                    } catch {
                        return .unexpectedError
                    }
                }
            }

            let firstOutcome = await group.next()
            #expect(firstOutcome == .transportError(.concurrentReceive))

            do {
                try await sender.send(
                    Data([0xCC]),
                    host: "127.0.0.1",
                    port: receiver.localPort
                )
            } catch {
                Issue.record("Failed to release active reader: \(error)")
            }

            let secondOutcome = await group.next()
            #expect(
                secondOutcome
                    == .datagram(
                        DashDatagram(data: Data([0xCC]), host: "127.0.0.1", port: sender.localPort)
                    ))
        }

        await sender.close()
        await receiver.close()
    }

    @Test func closeWakesReaderBeforeDescriptorCanBeReused() async throws {
        let interfaceIndex = try loopbackInterfaceIndex()
        let oldSocket = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        let blockedReceive = Task {
            try await oldSocket.receive()
        }
        await Task.yield()
        await oldSocket.close()

        do {
            _ = try await blockedReceive.value
            Issue.record("Closed socket unexpectedly produced a datagram")
        } catch {
            #expect(error as? DashTransportError == .closed)
        }

        let replacement = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        let sender = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        do {
            try await sender.send(
                Data([0x7E]),
                host: "127.0.0.1",
                port: replacement.localPort
            )
            let datagram = try await replacement.receive()
            #expect(datagram.data == Data([0x7E]))
        } catch {
            await sender.close()
            await replacement.close()
            throw error
        }

        await sender.close()
        await replacement.close()
    }

    @Test func partialDashTransportOpenRollsBackReceiveSocket() async throws {
        let interfaceIndex = try loopbackInterfaceIndex()
        let link = try loopbackLink(interfaceIndex: interfaceIndex)

        let receivePortReservation = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        let receivePort = receivePortReservation.localPort
        await receivePortReservation.close()

        let occupiedControlPort = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        let controlPort = occupiedControlPort.localPort

        do {
            _ = try await DashUDPTransport.open(
                link: link,
                controlLocalPort: controlPort,
                receivePort: receivePort,
                controlRemotePort: controlPort
            )
            Issue.record("Overlapping control socket unexpectedly opened")
        } catch let error as DashTransportError {
            guard case let .systemCall(operation, code) = error else {
                Issue.record("Unexpected transport error: \(error)")
                await occupiedControlPort.close()
                return
            }
            #expect(operation == "bind")
            #expect(code == EADDRINUSE)
        }

        let probe = try await UDPDatagramSocket.open(
            interfaceIndex: interfaceIndex,
            localPort: receivePort
        )
        #expect(probe.localPort == receivePort)

        await probe.close()
        await occupiedControlPort.close()
    }

    @Test func dashTransportCanCloseAndReopenWithEphemeralPorts() async throws {
        let interfaceIndex = try loopbackInterfaceIndex()
        let link = try loopbackLink(interfaceIndex: interfaceIndex)

        let first = try await DashUDPTransport.open(
            link: link,
            controlLocalPort: 0,
            receivePort: 0,
            controlRemotePort: 1
        )
        await first.close()

        let second = try await DashUDPTransport.open(
            link: link,
            controlLocalPort: 0,
            receivePort: 0,
            controlRemotePort: 1
        )
        await second.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func socketDeadlineCancelsAnEmptyStream() async {
        let (events, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        await #expect(throws: SocketWaitError.timeout) {
            try await withSocketDeadline(timeout: .milliseconds(50)) {
                var iterator = events.makeAsyncIterator()
                let received = await iterator.next() != nil
                try Task.checkCancellation()
                try #require(received)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func socketDeadlineCancelsReceiveWithoutClosingTheSocket() async throws {
        let interfaceIndex = try loopbackInterfaceIndex()
        let socket = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
        do {
            await #expect(throws: SocketWaitError.timeout) {
                try await withSocketDeadline(timeout: .milliseconds(50)) { try await socket.receive() }
            }
            let payload = Data([0xA5])
            try await socket.send(payload, host: "127.0.0.1", port: socket.localPort)
            let received = try await withSocketDeadline { try await socket.receive() }
            #expect(received.data == payload)
        } catch {
            await socket.close()
            throw error
        }
        await socket.close()
    }

    #if DEBUG
        @Test func eagainRetryDoesNotCrossPausedTrafficBarrier() async throws {
            let interfaceIndex = try loopbackInterfaceIndex()
            let receiver = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
            let probe = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
            let retry = ControlledWriteRetry()
            let (events, eventContinuation) = AsyncStream<PausedSendEvent>.makeStream()
            let gate = DashTrafficGate(onBlocked: {
                eventContinuation.yield(.blocked)
            })
            let sender = try await UDPDatagramSocket.open(
                interfaceIndex: interfaceIndex,
                trafficGate: gate,
                systemCalls: retry.systemCalls
            )
            let payload = Data([0x31, 0x41, 0x59])
            let send = Task {
                let outcome = await sendOutcome {
                    try await sender.send(payload, host: "127.0.0.1", port: receiver.localPort)
                }
                eventContinuation.yield(.finished(outcome))
                return outcome
            }

            await retry.waitUntilWriteWait()
            gate.setPaused(true)
            retry.makeWritable()

            var iterator = events.makeAsyncIterator()
            #expect(await iterator.next() == .blocked)

            let probePayload = Data([0xA5])
            try await probe.send(probePayload, host: "127.0.0.1", port: receiver.localPort)
            #expect(try await receiver.receive().data == probePayload)

            gate.setPaused(false)
            #expect(await send.value == .sent)
            #expect(try await receiver.receive().data == payload)

            await sender.close()
            await probe.close()
            await receiver.close()
            gate.close()
            eventContinuation.finish()
        }

        @Test("An invalidated codec cannot send after a paused gate or EAGAIN wait", arguments: [true, false])
        func pendingCodecDatagramIsSkipped(waitAtTrafficGate: Bool) async throws {
            let interfaceIndex = try loopbackInterfaceIndex()
            let receiver = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
            let retry = ControlledWriteRetry(failFirstSend: !waitAtTrafficGate)
            let (blocked, blockedContinuation) = AsyncStream<Void>.makeStream()
            let gate = DashTrafficGate(onBlocked: { blockedContinuation.yield() })
            gate.setPaused(waitAtTrafficGate)
            let sender = try await UDPDatagramSocket.open(
                interfaceIndex: interfaceIndex,
                trafficGate: gate,
                systemCalls: retry.systemCalls
            )
            let generation = DashCodecGeneration()
            let pendingSend = Task {
                try await sender.send(
                    Data([0xA1]), host: "127.0.0.1", port: receiver.localPort, codecGeneration: generation)
            }

            if waitAtTrafficGate {
                var iterator = blocked.makeAsyncIterator()
                _ = await iterator.next()
            } else {
                await retry.waitUntilWriteWait()
            }

            generation.invalidate()
            gate.setPaused(false)
            retry.makeWritable()

            do {
                #expect(try await pendingSend.value == .obsoleteCodecGeneration)
                #expect(retry.sendAttempts == (waitAtTrafficGate ? 0 : 1))

                let fresh = Data([0xB2])
                let result = try await sender.send(
                    fresh, host: "127.0.0.1", port: receiver.localPort, codecGeneration: DashCodecGeneration())
                #expect(result == .sent)
                #expect(try await receiver.receive().data == fresh)
            } catch {
                await sender.close()
                await receiver.close()
                throw error
            }

            await sender.close()
            await receiver.close()
            blockedContinuation.finish()
        }

        @Test(.timeLimit(.minutes(1)))
        func revokedControlDatagramSkipsSyscallAndReusesSequence() async throws {
            let interfaceIndex = try loopbackInterfaceIndex()
            let link = try loopbackLink(interfaceIndex: interfaceIndex)
            let receiver = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
            let (blocked, blockedContinuation) = AsyncStream<Void>.makeStream()
            let gate = DashTrafficGate(onBlocked: { blockedContinuation.yield() })
            let retry = ControlledWriteRetry(failFirstSend: false)
            let sender = try await UDPDatagramSocket.open(
                interfaceIndex: interfaceIndex, trafficGate: gate, systemCalls: retry.systemCalls)
            let transport = DashUDPTransport(
                link: link,
                controlRemotePort: receiver.localPort,
                transmitter: LoopbackControlSender(socket: sender),
                receiver: receiver,
                initialSequence: 0xFF,
                trafficGate: gate
            )
            let routeCard = try K1GPacket.build([K1GTLV(type: 0x05, subtype: 0x01, value: Data())])
            let activeNav = try K1GPacket.build([K1GTLV(type: 0x05, subtype: 0x02, value: Data())])
            let heartbeat = try K1GCodec.encode(.heartbeat())
            let expectedRouteCard = try K1GPacket.patchSequence(routeCard, sequence: 0xFF)
            let expectedHeartbeat = try K1GPacket.patchSequence(heartbeat, sequence: 0)
            let lifetime = DashCodecGeneration()
            defer { blockedContinuation.finish() }

            do {
                try #require(try await transport.send(routeCard, guidanceLifetime: lifetime) == .sent)
                let first = try await withSocketDeadline { try await receiver.receive() }
                #expect(first.data == expectedRouteCard)
            } catch {
                await transport.close()
                throw error
            }

            gate.setPaused(true)
            let stalled = Task { try await transport.send(activeNav, guidanceLifetime: lifetime) }
            do {
                try await withSocketDeadline {
                    var iterator = blocked.makeAsyncIterator()
                    let received = await iterator.next() != nil
                    try Task.checkCancellation()
                    try #require(received)
                }
                lifetime.invalidate()
                gate.setPaused(false)
                #expect(try await stalled.value == .obsoleteCodecGeneration)
            } catch {
                lifetime.invalidate()
                stalled.cancel()
                gate.setPaused(false)
                blockedContinuation.finish()
                await transport.close()
                _ = await stalled.result
                throw error
            }

            do {
                #expect(retry.sendAttempts == 1)
                try await transport.send(heartbeat)
                let last = try await withSocketDeadline { try await receiver.receive() }
                #expect(last.data == expectedHeartbeat)
                #expect(retry.sendAttempts == 2)
            } catch {
                await transport.close()
                throw error
            }
            await transport.close()
        }

        @Test func cancellationAndCloseCompleteWhileSocketIsPaused() async throws {
            let interfaceIndex = try loopbackInterfaceIndex()
            let receiver = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
            let probe = try await UDPDatagramSocket.open(interfaceIndex: interfaceIndex)
            let (blocked, blockedContinuation) = AsyncStream<Void>.makeStream()
            let gate = DashTrafficGate(onBlocked: {
                blockedContinuation.yield()
            })
            gate.setPaused(true)
            let sender = try await UDPDatagramSocket.open(
                interfaceIndex: interfaceIndex,
                trafficGate: gate
            )

            let active = Task {
                await sendOutcome {
                    try await sender.send(Data([0x10]), host: "127.0.0.1", port: receiver.localPort)
                }
            }
            var blockedIterator = blocked.makeAsyncIterator()
            _ = await blockedIterator.next()

            let queued = Task {
                await sendOutcome {
                    try await sender.send(Data([0x20]), host: "127.0.0.1", port: receiver.localPort)
                }
            }
            queued.cancel()
            #expect(await queued.value == .cancelled)

            await sender.close()
            #expect(await active.value == .cancelled)
            gate.setPaused(false)
            try await gate.wait()

            let probePayload = Data([0x7E])
            try await probe.send(probePayload, host: "127.0.0.1", port: receiver.localPort)
            #expect(try await receiver.receive().data == probePayload)

            await probe.close()
            await receiver.close()
            gate.close()
            blockedContinuation.finish()
        }

        @Test func closingControlTransportClosesSharedGateAndWakesRTPAttempt() async throws {
            let interfaceIndex = try loopbackInterfaceIndex()
            let link = try loopbackLink(interfaceIndex: interfaceIndex)
            let (blocked, blockedContinuation) = AsyncStream<Void>.makeStream()
            let gate = DashTrafficGate(onBlocked: {
                blockedContinuation.yield()
            })
            gate.setPaused(true)
            let control = try await DashUDPTransport.open(
                link: link,
                controlLocalPort: 0,
                receivePort: 0,
                controlRemotePort: 1,
                trafficGate: gate
            )
            let rtp = try await UDPDatagramSocket.open(
                interfaceIndex: interfaceIndex,
                trafficGate: gate
            )
            let controlPacket = try K1GPacket.build([
                K1GTLV(type: 0x01, subtype: 0x01, value: Data())
            ])
            let controlSend = Task {
                await sendOutcome {
                    try await control.send(controlPacket)
                }
            }
            let rtpSend = Task {
                await sendOutcome {
                    try await rtp.send(Data([0x80]), host: "127.0.0.1", port: 1)
                }
            }
            var blockedIterator = blocked.makeAsyncIterator()
            _ = await blockedIterator.next()
            _ = await blockedIterator.next()

            await control.close()

            #expect(await controlSend.value == .cancelled)
            #expect(await rtpSend.value == .cancelled)
            await #expect(throws: CancellationError.self) {
                try await gate.wait()
            }

            await rtp.close()
            blockedContinuation.finish()
        }
    #endif
}

private enum SocketWaitError: Error { case timeout }

private func withSocketDeadline<T: Sendable>(
    timeout: Duration = .seconds(3), _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw SocketWaitError.timeout
        }
        defer { group.cancelAll() }
        return try #require(try await group.next())
    }
}

private enum ReaderOutcome: Sendable, Equatable {
    case datagram(DashDatagram)
    case transportError(DashTransportError)
    case unexpectedError
    case cancelled
}

#if DEBUG
    private enum SocketSendOutcome: Sendable, Equatable {
        case sent
        case cancelled
        case transport(DashTransportError)
        case unexpected
    }

    private enum PausedSendEvent: Sendable, Equatable {
        case blocked
        case finished(SocketSendOutcome)
    }

    private func sendOutcome(
        _ operation: @escaping @Sendable () async throws -> Void
    ) async -> SocketSendOutcome {
        do {
            try await operation()
            return .sent
        } catch is CancellationError {
            return .cancelled
        } catch let error as DashTransportError {
            return .transport(error)
        } catch {
            return .unexpected
        }
    }

    private struct LoopbackControlSender: DashDatagramSending {
        let socket: UDPDatagramSocket

        func send(
            _ data: Data, host: String, port: UInt16, codecGeneration: DashCodecGeneration?
        ) async throws -> DashDatagramSendResult {
            try await socket.send(data, host: "127.0.0.1", port: port, codecGeneration: codecGeneration)
        }

        func close() async { await socket.close() }
    }

    private final class ControlledWriteRetry: @unchecked Sendable {
        private let lock = NSLock()
        private var shouldFail: Bool
        private var attempts = 0
        private var writeContinuation: CheckedContinuation<Void, Never>?
        private var writable = false
        private let writeWaits: AsyncStream<Void>
        private let writeWaitContinuation: AsyncStream<Void>.Continuation

        init(failFirstSend: Bool = true) {
            shouldFail = failFirstSend
            (writeWaits, writeWaitContinuation) = AsyncStream.makeStream()
        }

        var sendAttempts: Int { lock.withLock { attempts } }

        var systemCalls: UDPSocketSystemCalls {
            UDPSocketSystemCalls(
                failure: { [self] operation, _ in
                    guard operation == .send else { return nil }
                    return lock.withLock {
                        attempts += 1
                        guard shouldFail else { return nil }
                        shouldFail = false
                        return EAGAIN
                    }
                },
                waitForWrite: { [self] in
                    writeWaitContinuation.yield()
                    await withCheckedContinuation { continuation in
                        let resumeNow = lock.withLock {
                            if writable {
                                writable = false
                                return true
                            }
                            writeContinuation = continuation
                            return false
                        }
                        if resumeNow {
                            continuation.resume()
                        }
                    }
                }
            )
        }

        func waitUntilWriteWait() async {
            var iterator = writeWaits.makeAsyncIterator()
            _ = await iterator.next()
        }

        func makeWritable() {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                guard let continuation = writeContinuation else {
                    writable = true
                    return nil
                }
                writeContinuation = nil
                return continuation
            }
            continuation?.resume()
        }
    }
#endif

private func loopbackInterfaceIndex() throws -> UInt32 {
    let interfaceIndex = if_nametoindex("lo0")
    try #require(interfaceIndex != 0)
    return interfaceIndex
}

private func loopbackLink(interfaceIndex: UInt32) throws -> DashLink {
    try DashLink(
        ssid: "isolated-loopback-test",
        interfaceName: "lo0",
        interfaceIndex: interfaceIndex,
        address: "127.0.0.1",
        netmask: "255.0.0.0"
    )
}
