#if DEBUG
    import Foundation

    struct AcceptanceWAN: Sendable {
        enum FailureCode: String, Codable, Equatable, Sendable {
            case timeout, cancelled, offline, dns, cannotConnect, tls, transport
            case nonHTTPResponse, httpStatus, unexpectedBody
        }

        enum Result: Codable, Equatable, Sendable {
            case simUnavailable
            case success(status: Int, durationMs: Int)
            case failure(code: FailureCode, status: Int?, durationMs: Int)
        }

        struct Response: Sendable {
            let status: Int?
            let body: Data
        }

        typealias Transport = @Sendable (URLRequest) async throws -> Response

        private static let endpoint = URL(string: "https://www.apple.com/library/test/success.html")!
        private static let timeout: TimeInterval = 10
        private static let maximumBodyBytes = 256
        private static let expectedBody = "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"

        private let transport: Transport

        init(transport: @escaping Transport = AcceptanceWAN.fetch) {
            self.transport = transport
        }

        func run(simAvailable: Bool) async -> Result {
            guard simAvailable else { return .simUnavailable }
            let start = ContinuousClock.now
            do {
                try Task.checkCancellation()
                var request = URLRequest(
                    url: Self.endpoint,
                    cachePolicy: .reloadIgnoringLocalCacheData,
                    timeoutInterval: Self.timeout
                )
                request.httpMethod = "GET"
                request.httpShouldHandleCookies = false
                request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
                let response = try await transport(request)
                try Task.checkCancellation()
                let duration = Self.milliseconds(since: start)
                guard let status = response.status else {
                    return .failure(code: .nonHTTPResponse, status: nil, durationMs: duration)
                }
                guard status == 200 else {
                    return .failure(code: .httpStatus, status: status, durationMs: duration)
                }
                guard
                    String(decoding: response.body, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines) == Self.expectedBody
                else {
                    return .failure(code: .unexpectedBody, status: status, durationMs: duration)
                }
                return .success(status: status, durationMs: duration)
            } catch {
                return .failure(
                    code: Self.failureCode(for: error),
                    status: nil,
                    durationMs: Self.milliseconds(since: start)
                )
            }
        }

        private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
            let duration = start.duration(to: .now).components
            return Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000)
        }

        private static func failureCode(for error: any Error) -> FailureCode {
            if Task.isCancelled || error is CancellationError { return .cancelled }
            switch (error as? URLError)?.code {
            case .timedOut: return .timeout
            case .cancelled: return .cancelled
            case .notConnectedToInternet, .networkConnectionLost: return .offline
            case .cannotFindHost, .dnsLookupFailed: return .dns
            case .cannotConnectToHost: return .cannotConnect
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
                .clientCertificateRequired:
                return .tls
            default: return .transport
            }
        }

        private static func fetch(_ request: URLRequest) async throws -> Response {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            let session = URLSession(configuration: configuration, delegate: ProbeDelegate(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let (bytes, response) = try await session.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            guard status == 200 else { return Response(status: status, body: Data()) }

            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                var body = Data()
                for try await byte in bytes {
                    guard body.count < maximumBodyBytes else { return Response(status: status, body: Data()) }
                    body.append(byte)
                }
                return Response(status: status, body: body)
            } onCancel: { [task = bytes.task] in
                task.cancel()
            }
        }

        private final class ProbeDelegate: NSObject, URLSessionTaskDelegate {
            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                willPerformHTTPRedirection response: HTTPURLResponse,
                newRequest request: URLRequest
            ) async -> URLRequest? {
                nil
            }

            func urlSession(
                _ session: URLSession,
                didReceive challenge: URLAuthenticationChallenge
            ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
                Self.disposition(for: challenge)
            }

            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                didReceive challenge: URLAuthenticationChallenge
            ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
                Self.disposition(for: challenge)
            }

            private static func disposition(
                for challenge: URLAuthenticationChallenge
            ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
                if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                    return (.performDefaultHandling, nil)
                }
                return (.rejectProtectionSpace, nil)
            }
        }
    }
#endif
