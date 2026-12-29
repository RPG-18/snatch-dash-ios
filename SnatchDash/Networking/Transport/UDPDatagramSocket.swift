import Darwin
import Dispatch
import Foundation

struct DashDatagram: Sendable, Equatable {
    let data: Data
    let host: String
    let port: UInt16
}

enum DashTransportError: Error, Sendable, Equatable {
    case closed
    case concurrentReceive
    case invalidIPv4(String)
    case systemCall(operation: String, code: Int32)
}

extension DashTransportError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .closed:
            "UDP-канал закрыт."
        case .concurrentReceive:
            "UDP-канал уже обслуживается другим получателем."
        case let .invalidIPv4(address):
            "Некорректный IPv4-адрес назначения «\(address)»."
        case let .systemCall(operation, code) where code == EACCES || code == EPERM:
            "Локальный обмен запрещён системой. Проверьте доступ к локальной сети и entitlement broadcast. \(operation), errno \(code)."
        case let .systemCall(operation, code):
            "Ошибка UDP \(operation): errno \(code) (\(String(cString: strerror(code))))."
        }
    }
}

enum DashDatagramSendResult: Sendable, Equatable {
    case sent
    case obsoleteCodecGeneration
}

protocol DashDatagramSending: Sendable {
    func send(
        _ data: Data, host: String, port: UInt16, codecGeneration: DashCodecGeneration?
    ) async throws -> DashDatagramSendResult
    func close() async
}

protocol DashDatagramReceiving: Sendable {
    func receive() async throws -> DashDatagram
    func close() async
}

actor UDPDatagramSocket: DashDatagramSending, DashDatagramReceiving {
    nonisolated let localPort: UInt16

    private let core: SocketCore
    private let trafficGate: DashTrafficGate?
    private var receiveBuffer = [UInt8](repeating: 0, count: 65_536)
    private var receiveInProgress = false
    private var isClosed = false
    private var pendingSends: [PendingSend] = []
    private var pendingSendIndex = 0
    private var sendLoopRunning = false
    private var sendLoopTask: Task<Void, Never>?
    private var currentSendOperation: Task<DashDatagramSendResult, Error>?

    private init(core: SocketCore, localPort: UInt16, trafficGate: DashTrafficGate?) {
        self.core = core
        self.localPort = localPort
        self.trafficGate = trafficGate
    }

    static func open(
        interfaceIndex: UInt32,
        localPort: UInt16 = 0,
        broadcast: Bool = false,
        trafficGate: DashTrafficGate? = nil,
        systemCalls: UDPSocketSystemCalls = .init()
    ) async throws -> UDPDatagramSocket {
        guard interfaceIndex != 0 else {
            throw DashTransportError.systemCall(operation: "IP_BOUND_IF", code: ENXIO)
        }

        let descriptor = systemCalls.perform(.socket, descriptor: -1) {
            Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        }
        guard descriptor >= 0 else {
            throw DashTransportError.systemCall(operation: "socket", code: errno)
        }

        var ownsDescriptor = true
        defer {
            if ownsDescriptor {
                systemCalls.close(descriptor)
            }
        }

        let existingFlags = systemCalls.perform(.getFlags, descriptor: descriptor) {
            fcntl(descriptor, F_GETFL)
        }
        guard existingFlags >= 0,
            systemCalls.perform(
                .setFlags, descriptor: descriptor,
                {
                    fcntl(descriptor, F_SETFL, existingFlags | O_NONBLOCK)
                }) == 0
        else {
            throw DashTransportError.systemCall(operation: "fcntl(O_NONBLOCK)", code: errno)
        }

        var boundInterface = interfaceIndex
        guard
            systemCalls.perform(
                .bindInterface, descriptor: descriptor,
                {
                    setsockopt(
                        descriptor,
                        IPPROTO_IP,
                        IP_BOUND_IF,
                        &boundInterface,
                        socklen_t(MemoryLayout.size(ofValue: boundInterface))
                    )
                }) == 0
        else {
            throw DashTransportError.systemCall(operation: "setsockopt(IP_BOUND_IF)", code: errno)
        }

        if broadcast {
            var enabled: Int32 = 1
            guard
                systemCalls.perform(
                    .enableBroadcast, descriptor: descriptor,
                    {
                        setsockopt(
                            descriptor,
                            SOL_SOCKET,
                            SO_BROADCAST,
                            &enabled,
                            socklen_t(MemoryLayout.size(ofValue: enabled))
                        )
                    }) == 0
            else {
                throw DashTransportError.systemCall(operation: "setsockopt(SO_BROADCAST)", code: errno)
            }
        }

        var localAddress = sockaddr_in()
        localAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        localAddress.sin_family = sa_family_t(AF_INET)
        localAddress.sin_port = localPort.bigEndian
        localAddress.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindResult = systemCalls.perform(.bind, descriptor: descriptor) {
            withUnsafePointer(to: &localAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    Darwin.bind(
                        descriptor,
                        socketAddress,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
        }
        guard bindResult == 0 else {
            throw DashTransportError.systemCall(operation: "bind", code: errno)
        }

        var actualAddress = sockaddr_in()
        var actualAddressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = systemCalls.perform(.socketName, descriptor: descriptor) {
            withUnsafeMutablePointer(to: &actualAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    getsockname(descriptor, socketAddress, &actualAddressLength)
                }
            }
        }
        guard nameResult == 0 else {
            throw DashTransportError.systemCall(operation: "getsockname", code: errno)
        }

        let core = SocketCore(descriptor: descriptor, systemCalls: systemCalls)
        ownsDescriptor = false
        return UDPDatagramSocket(
            core: core,
            localPort: UInt16(bigEndian: actualAddress.sin_port),
            trafficGate: trafficGate
        )
    }

    func send(_ data: Data, host: String, port: UInt16) async throws {
        _ = try await send(data, host: host, port: port, codecGeneration: nil)
    }

    func send(
        _ data: Data,
        host: String,
        port: UInt16,
        codecGeneration: DashCodecGeneration?
    ) async throws -> DashDatagramSendResult {
        let cancellation = DashSendCancellation<DashDatagramSendResult>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard !isClosed else {
                throw DashTransportError.closed
            }

            return try await withCheckedThrowingContinuation { continuation in
                cancellation.installCompletion(continuation)
                pendingSends.append(
                    PendingSend(
                        data: data,
                        host: host,
                        port: port,
                        codecGeneration: codecGeneration,
                        cancellation: cancellation
                    )
                )
                guard !sendLoopRunning else {
                    return
                }
                sendLoopRunning = true
                let task = Task { await drainSends() }
                sendLoopTask = task
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    func receive() async throws -> DashDatagram {
        try Task.checkCancellation()
        guard !isClosed else {
            throw DashTransportError.closed
        }
        guard !receiveInProgress else {
            throw DashTransportError.concurrentReceive
        }

        receiveInProgress = true
        defer { receiveInProgress = false }

        while true {
            try Task.checkCancellation()
            let descriptor = try core.descriptor()
            var sourceAddress = sockaddr_in()
            var sourceAddressLength = socklen_t(MemoryLayout<sockaddr_in>.size)

            let received = core.systemCalls.perform(.receive, descriptor: descriptor) {
                receiveBuffer.withUnsafeMutableBytes { buffer in
                    withUnsafeMutablePointer(to: &sourceAddress) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                            Darwin.recvfrom(
                                descriptor,
                                buffer.baseAddress,
                                buffer.count,
                                0,
                                socketAddress,
                                &sourceAddressLength
                            )
                        }
                    }
                }
            }

            if received >= 0 {
                let data = receiveBuffer.withUnsafeBytes { buffer in
                    Data(bytes: buffer.baseAddress!, count: received)
                }
                return DashDatagram(
                    data: data,
                    host: Self.hostString(sourceAddress.sin_addr),
                    port: UInt16(bigEndian: sourceAddress.sin_port)
                )
            }

            let errorCode = errno
            switch errorCode {
            case EINTR:
                continue
            case EAGAIN:
                try await core.wait(for: .read)
            default:
                throw DashTransportError.systemCall(operation: "recvfrom", code: errorCode)
            }
        }
    }

    func close() async {
        guard !isClosed else {
            await core.close()
            await sendLoopTask?.value
            return
        }

        isClosed = true
        currentSendOperation?.cancel()
        while pendingSendIndex < pendingSends.count {
            let pending = pendingSends[pendingSendIndex]
            pending.cancellation.resume(
                throwing: pending.cancellation.isCancelled
                    ? CancellationError()
                    : DashTransportError.closed
            )
            pendingSendIndex += 1
        }
        pendingSends.removeAll(keepingCapacity: false)
        pendingSendIndex = 0
        await core.close()
        await sendLoopTask?.value
    }

    private func drainSends() async {
        while pendingSendIndex < pendingSends.count, !isClosed {
            let pending = pendingSends[pendingSendIndex]
            pendingSendIndex += 1
            guard !pending.cancellation.isCancelled else {
                pending.cancellation.resume(throwing: CancellationError())
                continue
            }

            let operation = Task { try await sendImmediately(pending) }
            currentSendOperation = operation
            pending.cancellation.install {
                operation.cancel()
            }
            do {
                let result = try await operation.value
                currentSendOperation = nil
                pending.cancellation.resume(returning: result)
            } catch {
                currentSendOperation = nil
                pending.cancellation.resume(throwing: error)
            }
        }
        pendingSends.removeAll(keepingCapacity: !isClosed)
        pendingSendIndex = 0
        sendLoopRunning = false
        sendLoopTask = nil
    }

    private func sendImmediately(_ pending: PendingSend) async throws -> DashDatagramSendResult {
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = pending.port.bigEndian
        guard pending.host.withCString({ inet_pton(AF_INET, $0, &destination.sin_addr) }) == 1 else {
            throw DashTransportError.invalidIPv4(pending.host)
        }

        while true {
            try Task.checkCancellation()
            let descriptor = try core.descriptor()

            func attemptSend() -> (sent: Int, errorCode: Int32)? {
                if let generation = pending.codecGeneration {
                    return generation.withValidity {
                        sendDatagram(pending.data, to: &destination, descriptor: descriptor)
                    }
                }
                return sendDatagram(pending.data, to: &destination, descriptor: descriptor)
            }

            let result: (sent: Int, errorCode: Int32)?
            if let trafficGate {
                switch try trafficGate.performSocketAttempt(attemptSend) {
                case .paused:
                    guard pending.codecGeneration?.isValid != false else { return .obsoleteCodecGeneration }
                    try await trafficGate.wait()
                    continue
                case let .performed(attempt):
                    result = attempt
                }
            } else {
                result = attemptSend()
            }

            guard let (sent, errorCode) = result else { return .obsoleteCodecGeneration }
            if sent == pending.data.count {
                return .sent
            }
            if sent >= 0 {
                throw DashTransportError.systemCall(operation: "sendto(partial)", code: EMSGSIZE)
            }

            switch errorCode {
            case EINTR:
                continue
            case EAGAIN:
                #if DEBUG
                    if let waitForWrite = core.systemCalls.waitForWrite {
                        try await waitForWrite()
                    } else {
                        try await core.wait(for: .write)
                    }
                #else
                    try await core.wait(for: .write)
                #endif
            default:
                throw DashTransportError.systemCall(operation: "sendto", code: errorCode)
            }
        }
    }

    private func sendDatagram(
        _ data: Data,
        to destination: inout sockaddr_in,
        descriptor: Int32
    ) -> (sent: Int, errorCode: Int32) {
        let sent = core.systemCalls.perform(.send, descriptor: descriptor) {
            data.withUnsafeBytes { buffer in
                withUnsafePointer(to: &destination) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                        Darwin.sendto(
                            descriptor,
                            buffer.baseAddress,
                            buffer.count,
                            0,
                            socketAddress,
                            socklen_t(MemoryLayout<sockaddr_in>.size)
                        )
                    }
                }
            }
        }
        return (sent, sent < 0 ? errno : 0)
    }

    private static func hostString(_ address: in_addr) -> String {
        var address = address
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let result = withUnsafePointer(to: &address) { pointer in
            inet_ntop(AF_INET, pointer, &buffer, socklen_t(INET_ADDRSTRLEN))
        }
        precondition(result != nil)
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}

private struct PendingSend {
    let data: Data
    let host: String
    let port: UInt16
    let codecGeneration: DashCodecGeneration?
    let cancellation: DashSendCancellation<DashDatagramSendResult>
}

// Safety: cancellation, completion and the installed child-operation callback are
// protected by lock. This can become a Mutex-backed value once the deployment target
// permits it.
final class DashSendCancellation<Success: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var completionFinished = false
    private var completion: CheckedContinuation<Success, Error>?
    private var cancelOperation: (@Sendable () -> Void)?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func installCompletion(_ continuation: CheckedContinuation<Success, Error>) {
        lock.lock()
        if cancelled {
            completionFinished = true
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        } else {
            completion = continuation
            lock.unlock()
        }
    }

    func install(_ operation: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            operation()
        } else {
            cancelOperation = operation
            lock.unlock()
        }
    }

    func resume(returning value: Success) {
        finish(with: .success(value))
    }

    func resume(throwing error: any Error) {
        finish(with: .failure(error))
    }

    func cancel() {
        let operation: (@Sendable () -> Void)?
        let continuation: CheckedContinuation<Success, Error>?
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        operation = cancelOperation
        cancelOperation = nil
        if operation != nil || completionFinished {
            // Once a syscall operation exists, its observed result decides whether bytes
            // reached the kernel. Cancellation wakes that operation but cannot predeclare
            // it unsent.
            continuation = nil
        } else {
            completionFinished = true
            continuation = completion
            completion = nil
        }
        lock.unlock()

        operation?()
        continuation?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<Success, any Error>) {
        lock.lock()
        guard !completionFinished else {
            lock.unlock()
            return
        }
        completionFinished = true
        cancelOperation = nil
        let continuation = completion
        completion = nil
        lock.unlock()

        continuation?.resume(with: result)
    }
}

enum SocketReadiness: Sendable {
    case read
    case write
}

// Safety: source activation state is accessed only while sourceLock is held; Dispatch
// handlers never access the actor directly. This can become a Mutex-backed value once the
// deployment target permits Synchronization.Mutex.
private final class SocketCore: @unchecked Sendable {
    let systemCalls: UDPSocketSystemCalls
    private let state: SocketState
    private let readSource: any DispatchSourceRead
    private let writeSource: any DispatchSourceWrite
    private let sourceLock = NSLock()
    private var readSourceActive = false
    private var writeSourceActive = false
    private var closingSources = false

    init(descriptor: Int32, systemCalls: UDPSocketSystemCalls) {
        let state = SocketState(descriptor: descriptor, systemCalls: systemCalls)
        let queue = DispatchQueue(
            label: "com.snatchdash.udp.\(descriptor)",
            qos: .userInitiated
        )
        let readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)

        self.state = state
        self.systemCalls = systemCalls
        self.readSource = readSource
        self.writeSource = writeSource

        readSource.setEventHandler { [weak self] in
            self?.handleReadiness(.read)
        }
        writeSource.setEventHandler { [weak self] in
            self?.handleReadiness(.write)
        }
        readSource.setCancelHandler { [state] in
            state.sourceCancelled()
        }
        writeSource.setCancelHandler { [state] in
            state.sourceCancelled()
        }
    }

    deinit {
        requestClose()
    }

    func descriptor() throws -> Int32 {
        try state.descriptor()
    }

    func wait(for readiness: SocketReadiness) async throws {
        try await state.wait(for: readiness) { [weak self] in
            self?.activateSource(for: readiness)
        }
    }

    func close() async {
        requestClose()
        await state.waitUntilClosed()
    }

    private func handleReadiness(_ readiness: SocketReadiness) {
        sourceLock.lock()
        guard !closingSources else {
            sourceLock.unlock()
            return
        }
        switch readiness {
        case .read where readSourceActive:
            readSourceActive = false
            readSource.suspend()
        case .write where writeSourceActive:
            writeSourceActive = false
            writeSource.suspend()
        default:
            break
        }
        sourceLock.unlock()

        state.signal(readiness)
    }

    private func activateSource(for readiness: SocketReadiness) {
        sourceLock.lock()
        guard !closingSources else {
            sourceLock.unlock()
            return
        }
        switch readiness {
        case .read where !readSourceActive:
            readSourceActive = true
            readSource.resume()
        case .write where !writeSourceActive:
            writeSourceActive = true
            writeSource.resume()
        default:
            break
        }
        sourceLock.unlock()
    }

    private func requestClose() {
        guard state.requestClose() else {
            return
        }

        sourceLock.lock()
        closingSources = true
        if !readSourceActive {
            readSourceActive = true
            readSource.resume()
        }
        if !writeSourceActive {
            writeSourceActive = true
            writeSource.resume()
        }
        readSource.cancel()
        writeSource.cancel()
        sourceLock.unlock()
    }
}

// Safety: every mutable field and every continuation collection is protected by lock.
// This can become a Mutex-backed value once the deployment target permits
// Synchronization.Mutex.
private final class SocketState: @unchecked Sendable {
    private let lock = NSLock()
    private let fileDescriptor: Int32
    private let systemCalls: UDPSocketSystemCalls
    private var closeRequested = false
    private var descriptorClosed = false
    private var remainingSources = 2
    private var readReady = false
    private var writeReady = false
    private var nextWaiterIdentifier: UInt64 = 0
    private var readWaiters: [UInt64: CheckedContinuation<Void, Error>] = [:]
    private var writeWaiters: [UInt64: CheckedContinuation<Void, Error>] = [:]
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    init(descriptor: Int32, systemCalls: UDPSocketSystemCalls) {
        fileDescriptor = descriptor
        self.systemCalls = systemCalls
    }

    func descriptor() throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        guard !closeRequested else {
            throw DashTransportError.closed
        }
        return fileDescriptor
    }

    func wait(
        for readiness: SocketReadiness,
        onRegistered: @escaping @Sendable () -> Void
    ) async throws {
        let identifier = allocateWaiterIdentifier()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                if register(continuation, identifier: identifier, readiness: readiness) {
                    onRegistered()
                }
            }
        } onCancel: {
            self.cancelWait(identifier: identifier, readiness: readiness)
        }
    }

    func signal(_ readiness: SocketReadiness) {
        var continuation: CheckedContinuation<Void, Error>?
        lock.lock()
        if !closeRequested {
            switch readiness {
            case .read:
                if let entry = readWaiters.popFirst() {
                    continuation = entry.value
                } else {
                    readReady = true
                }
            case .write:
                if let entry = writeWaiters.popFirst() {
                    continuation = entry.value
                } else {
                    writeReady = true
                }
            }
        }
        lock.unlock()
        continuation?.resume()
    }

    func requestClose() -> Bool {
        var waiters: [CheckedContinuation<Void, Error>] = []
        lock.lock()
        guard !closeRequested else {
            lock.unlock()
            return false
        }
        closeRequested = true
        waiters.append(contentsOf: readWaiters.values)
        waiters.append(contentsOf: writeWaiters.values)
        readWaiters.removeAll(keepingCapacity: false)
        writeWaiters.removeAll(keepingCapacity: false)
        lock.unlock()

        for waiter in waiters {
            waiter.resume(throwing: DashTransportError.closed)
        }
        return true
    }

    func sourceCancelled() {
        lock.lock()
        remainingSources -= 1
        let shouldClose = remainingSources == 0
        lock.unlock()

        guard shouldClose else {
            return
        }
        systemCalls.close(fileDescriptor)

        lock.lock()
        descriptorClosed = true
        let waiters = closeWaiters
        closeWaiters.removeAll(keepingCapacity: false)
        lock.unlock()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitUntilClosed() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if descriptorClosed {
                lock.unlock()
                continuation.resume()
            } else {
                closeWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    private func register(
        _ continuation: CheckedContinuation<Void, Error>,
        identifier: UInt64,
        readiness: SocketReadiness
    ) -> Bool {
        lock.lock()
        if closeRequested {
            lock.unlock()
            continuation.resume(throwing: DashTransportError.closed)
            return false
        }
        if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }

        switch readiness {
        case .read where readReady:
            readReady = false
            lock.unlock()
            continuation.resume()
            return false
        case .write where writeReady:
            writeReady = false
            lock.unlock()
            continuation.resume()
            return false
        case .read:
            readWaiters[identifier] = continuation
            lock.unlock()
            return true
        case .write:
            writeWaiters[identifier] = continuation
            lock.unlock()
            return true
        }
    }

    private func allocateWaiterIdentifier() -> UInt64 {
        lock.lock()
        let identifier = nextWaiterIdentifier
        nextWaiterIdentifier &+= 1
        lock.unlock()
        return identifier
    }

    private func cancelWait(identifier: UInt64, readiness: SocketReadiness) {
        let continuation: CheckedContinuation<Void, Error>?
        lock.lock()
        switch readiness {
        case .read:
            continuation = readWaiters.removeValue(forKey: identifier)
        case .write:
            continuation = writeWaiters.removeValue(forKey: identifier)
        }
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
}
