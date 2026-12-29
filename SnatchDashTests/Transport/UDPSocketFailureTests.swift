#if DEBUG
    import Darwin
    import Foundation
    import Testing
    @testable import SnatchDash

    private typealias SocketOperation = UDPSocketSystemCalls.Operation

    // Safety: the lock protects every access to the fault queue and descriptor ledger.
    private final class SocketFaultPlan: @unchecked Sendable {
        struct Snapshot {
            var owned: Set<Int32>
            var closeFailures: [Int32]
            var boundPort: UInt16?
        }

        private let lock = NSLock()
        private var failures: [SocketOperation: [Int32]]
        private var owned: Set<Int32> = []
        private var closeFailures: [Int32] = []
        private var boundPort: UInt16?

        init(_ failures: [SocketOperation: [Int32]]) {
            self.failures = failures
        }

        var systemCalls: UDPSocketSystemCalls {
            UDPSocketSystemCalls(
                failure: { [self] operation, descriptor in
                    let failure = lock.withLock { () -> Int32? in
                        if descriptor >= 0 { owned.insert(descriptor) }
                        guard var pending = failures[operation], !pending.isEmpty else { return nil }
                        let code = pending.removeFirst()
                        failures[operation] = pending
                        return code
                    }
                    if operation == .socketName {
                        var address = sockaddr_in()
                        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                        let result = withUnsafeMutablePointer(to: &address) { pointer in
                            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                getsockname(descriptor, $0, &length)
                            }
                        }
                        if result == 0 {
                            lock.withLock { boundPort = UInt16(bigEndian: address.sin_port) }
                        }
                    }
                    return failure
                },
                didClose: { [self] descriptor, result in
                    lock.withLock {
                        if result == 0 {
                            owned.remove(descriptor)
                        } else {
                            closeFailures.append(result)
                        }
                    }
                }
            )
        }

        func snapshot() -> Snapshot {
            lock.withLock { Snapshot(owned: owned, closeFailures: closeFailures, boundPort: boundPort) }
        }
    }

    @Suite("UDP syscall failures")
    struct UDPSocketFailureTests {
        @Test(arguments: [
            SocketOperation.socket, .getFlags, .setFlags, .bindInterface,
            .enableBroadcast, .bind, .socketName,
        ])
        fileprivate func failedOpenReleasesEveryOwnedDescriptor(stage: SocketOperation) async throws {
            let index = if_nametoindex("lo0")
            let plan = SocketFaultPlan([stage: [EIO]])
            do {
                let unexpected = try await UDPDatagramSocket.open(
                    interfaceIndex: index,
                    broadcast: true,
                    systemCalls: plan.systemCalls
                )
                await unexpected.close()
                Issue.record("The injected open failure was ignored")
            } catch let error as DashTransportError {
                guard case .systemCall(_, EIO) = error else {
                    Issue.record("Unexpected failure: \(error)")
                    return
                }
            }
            let failed = plan.snapshot()
            #expect(failed.owned.isEmpty)
            #expect(failed.closeFailures.isEmpty)

            // A failure after bind must release the actual kernel port, not just the wrapper.
            let replacement = try await UDPDatagramSocket.open(
                interfaceIndex: index,
                localPort: failed.boundPort ?? 0
            )
            let peer = try await UDPDatagramSocket.open(interfaceIndex: index)
            try await peer.send(Data([0xA5]), host: "127.0.0.1", port: replacement.localPort)
            #expect(try await replacement.receive().data == Data([0xA5]))
            await peer.close()
            await replacement.close()
        }

        @Test(arguments: [SocketOperation.send, .receive])
        fileprivate func interruptionAndWouldBlockRetryRealDatagram(direction: SocketOperation) async throws {
            let index = if_nametoindex("lo0")
            let plan = SocketFaultPlan([direction: [EINTR, EAGAIN]])
            let sender = try await UDPDatagramSocket.open(interfaceIndex: index, systemCalls: plan.systemCalls)
            let receiver = try await UDPDatagramSocket.open(interfaceIndex: index, systemCalls: plan.systemCalls)
            let payload = Data([0x10, 0x20, 0x30])
            try await sender.send(payload, host: "127.0.0.1", port: receiver.localPort)
            let received = try await receiver.receive()
            #expect(received == DashDatagram(data: payload, host: "127.0.0.1", port: sender.localPort))
            await sender.close()
            await receiver.close()
            #expect(plan.snapshot().owned.isEmpty)
            #expect(plan.snapshot().closeFailures.isEmpty)
        }

        @Test(arguments: [SocketOperation.send, .receive])
        fileprivate func terminalErrorDoesNotConsumeFollowingDatagram(direction: SocketOperation) async throws {
            let index = if_nametoindex("lo0")
            let plan = SocketFaultPlan([direction: [EIO]])
            let sender = try await UDPDatagramSocket.open(interfaceIndex: index, systemCalls: plan.systemCalls)
            let receiver = try await UDPDatagramSocket.open(interfaceIndex: index, systemCalls: plan.systemCalls)
            if direction == .send {
                await #expect(throws: DashTransportError.self) {
                    try await sender.send(Data([0xDE]), host: "127.0.0.1", port: receiver.localPort)
                }
            } else {
                await #expect(throws: DashTransportError.self) { try await receiver.receive() }
            }
            let valid = Data([0xBE, 0xEF])
            try await sender.send(valid, host: "127.0.0.1", port: receiver.localPort)
            #expect(try await receiver.receive().data == valid)
            await sender.close()
            await receiver.close()
            #expect(plan.snapshot().owned.isEmpty)
        }
    }
#endif
