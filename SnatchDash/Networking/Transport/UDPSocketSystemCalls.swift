import Darwin

/// Fault injection exists only in Debug. Release specializes these inline wrappers
/// to the underlying syscall, without stored callbacks or a dynamic dispatch table.
struct UDPSocketSystemCalls: Sendable {
    enum Operation: Sendable, Hashable {
        case socket, getFlags, setFlags, bindInterface, enableBroadcast, bind, socketName
        case send, receive
    }

    #if DEBUG
        var failure: (@Sendable (Operation, Int32) -> Int32?)?
        var didClose: (@Sendable (Int32, Int32) -> Void)?
        var waitForWrite: (@Sendable () async throws -> Void)?
    #endif

    @inline(__always)
    func perform<Result: SignedInteger>(
        _ operation: Operation,
        descriptor: Int32,
        _ body: () -> Result
    ) -> Result {
        #if DEBUG
            if let code = failure?(operation, descriptor) {
                errno = code
                return -1
            }
        #endif
        return body()
    }

    @inline(__always)
    func close(_ descriptor: Int32) {
        let result = Darwin.close(descriptor)
        #if DEBUG
            didClose?(descriptor, result)
        #else
            _ = result
        #endif
    }
}
