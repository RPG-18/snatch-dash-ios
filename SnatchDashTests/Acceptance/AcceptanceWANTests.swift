#if DEBUG
    import Foundation
    import Testing
    @testable import SnatchDash

    @Suite("WAN and installed signing evidence")
    struct AcceptanceWANTests {
        private static let appleBody = Data(
            "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>\n".utf8)

        @Test func acceptsAppleResponseFromExactRequest() async {
            let probe = AcceptanceWAN { request in
                #expect(request.url?.absoluteString == "https://www.apple.com/library/test/success.html")
                #expect(request.httpMethod == "GET")
                #expect(request.timeoutInterval == 10)
                #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
                #expect(request.httpShouldHandleCookies == false)
                return .init(status: 200, body: Self.appleBody)
            }
            guard case .success(status: 200, durationMs: let duration) = await probe.run(simAvailable: true) else {
                Issue.record("Expected the Apple success response to pass")
                return
            }
            #expect(duration >= 0)
        }

        @Test func timeoutRecordsSafeCodeWithoutErrorContext() async throws {
            let probe = AcceptanceWAN { _ in
                throw URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "sensitive query"])
            }
            let result = await probe.run(simAvailable: true)
            guard case .failure(code: .timeout, status: nil, durationMs: let duration) = result else {
                Issue.record("Expected a timeout without an HTTP status")
                return
            }
            #expect(duration >= 0)
            let serialized = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            #expect(!serialized.contains("sensitive query"))
        }

        @Test func rejectsUnexpectedBodyWithoutLoggingIt() async throws {
            let probe = AcceptanceWAN { _ in
                .init(status: 200, body: Data("Success — sign in with private credentials".utf8))
            }
            let result = await probe.run(simAvailable: true)
            guard case .failure(code: .unexpectedBody, status: 200, durationMs: _) = result else {
                Issue.record("Expected unexpected-body failure despite the word Success")
                return
            }
            let serialized = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            #expect(!serialized.contains("private credentials"))
        }

        @Test func successBodyCannotOverrideHTTPStatus() async {
            let probe = AcceptanceWAN { _ in .init(status: 302, body: Self.appleBody) }
            guard case .failure(code: .httpStatus, status: 302, durationMs: _) = await probe.run(simAvailable: true)
            else {
                Issue.record("Expected the redirect status to fail even with a success body")
                return
            }
        }

        @Test func unavailableSIMDoesNotInvokeTransport() async {
            let probe = AcceptanceWAN { _ in
                Issue.record("No request should be sent when the operator has no SIM")
                return .init(status: 200, body: Self.appleBody)
            }
            #expect(await probe.run(simAvailable: false) == .simUnavailable)
        }

        @Test func cancellingProbeCancelsInFlightTransport() async {
            let (started, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let probe = AcceptanceWAN { _ in
                continuation.yield(())
                continuation.finish()
                try await Task.sleep(for: .seconds(2))
                Issue.record("Transport completed without being cancelled")
                return .init(status: 200, body: Self.appleBody)
            }
            let work = Task { await probe.run(simAvailable: true) }
            for await _ in started {
                work.cancel()
            }
            guard case .failure(code: .cancelled, status: nil, durationMs: _) = await work.value else {
                Issue.record("Expected a cancelled probe")
                return
            }
        }

        @Test func signingNeedsBothEntitlementSourcesUsageDescriptionAndSameArtifactConfirmation() throws {
            let present = AcceptanceSigning.EntitlementPair(signature: true, profile: true)
            let identifier = try #require(AcceptanceSigning.ArtifactID(rawValue: String(repeating: "A1", count: 32)))
            var signing = AcceptanceSigning(
                hotspotConfiguration: present,
                wifiInfo: present,
                multicast: present,
                usageDescriptionPresent: true,
                artifactID: identifier
            )
            #expect(!signing.isConfirmed)
            signing.installedArtifactConfirmed = true
            #expect(signing.isConfirmed)
            signing.hotspotConfiguration.signature = false
            #expect(!signing.isConfirmed)
            signing.hotspotConfiguration = present
            signing.wifiInfo.profile = false
            #expect(!signing.isConfirmed)
            signing.wifiInfo = present
            signing.multicast.profile = nil
            #expect(!signing.isConfirmed)
            signing.multicast = present
            signing.usageDescriptionPresent = false
            #expect(!signing.isConfirmed)
            signing.usageDescriptionPresent = true
            signing.artifactID = AcceptanceSigning.ArtifactID(rawValue: String(repeating: "b2", count: 32))
            #expect(!signing.installedArtifactConfirmed)
            signing.installedArtifactConfirmed = true
            #expect(!signing.isConfirmed)
        }

        @Test func signingAcceptsOnlyAValidatedDigestAtTheCodingBoundary() throws {
            let identifier = try #require(AcceptanceSigning.ArtifactID(rawValue: String(repeating: "AB", count: 32)))
            let signing = AcceptanceSigning(artifactID: identifier, installedArtifactConfirmed: true)
            let data = try JSONEncoder().encode(signing)
            let decoded = try JSONDecoder().decode(AcceptanceSigning.self, from: data)
            #expect(decoded == signing)
            #expect(decoded.artifactID?.rawValue == String(repeating: "ab", count: 32))
            #expect(AcceptanceSigning.ArtifactID(rawValue: String(repeating: "zz", count: 32)) == nil)

            let input = Data(
                """
                {"hotspotConfiguration":{},"wifiInfo":{},"multicast":{},
                 "artifactID":"/private/signed.app","installedArtifactConfirmed":true}
                """.utf8)
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(AcceptanceSigning.self, from: input)
            }
        }
    }
#endif
