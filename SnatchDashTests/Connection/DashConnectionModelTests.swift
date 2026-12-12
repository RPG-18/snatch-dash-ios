import Foundation
import Observation
import Testing

@testable import SnatchDash

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DashConnectionModelTests {
    enum FormEdit: CaseIterable {
        case unchanged, clearPassword, changeSSID, explicitPasswordBeforeSSID

        var expected: DashCredentials.Value {
            switch self {
            case .unchanged: .init(ssid: "K1G-SAVED", password: "saved secret")
            case .clearPassword: .init(ssid: "K1G-SAVED", password: "")
            case .changeSSID: .init(ssid: "K1G-NEW", password: "")
            case .explicitPasswordBeforeSSID: .init(ssid: "K1G-NEW", password: "new secret")
            }
        }
    }

    @Test(arguments: FormEdit.allCases)
    func submitsAndSavesVisibleCredentials(edit: FormEdit) async throws {
        try await withConnection(target: edit.expected.ssid) { model, harness, clock, credentials in
            switch edit {
            case .unchanged: break
            case .clearPassword: model.password = ""
            case .changeSSID: model.ssid = "K1G-NEW"
            case .explicitPasswordBeforeSSID:
                model.password = "new secret"
                model.ssid = "K1G-NEW"
            }
            model.connect()
            try await reachReady(model, clock: clock)
            #expect(await harness.submissions == [edit.expected])
            #expect(try credentials.load() == edit.expected)
        }
    }

    @Test func duplicateConnectDoesNotOverwriteAcceptedCredentials() async throws {
        try await withConnection(target: "K1G-SAVED") { model, harness, clock, credentials in
            model.password = "accepted secret"
            model.connect()
            model.password = "edited after submission"
            model.connect()

            try await reachReady(model, clock: clock)
            let accepted = DashCredentials.Value(ssid: "K1G-SAVED", password: "accepted secret")
            #expect(await harness.submissions == [accepted])
            #expect(try credentials.load() == accepted)
            #expect(model.password == "edited after submission")
        }
    }

    @Test func rejectedSSIDDoesNotBlockCorrectedSubmission() async throws {
        try await withConnection(target: "K1G-SAVED") { model, harness, clock, credentials in
            model.ssid = ""
            model.connect()
            try await waitForModel(model) { $0.snapshot.phase == .failed && $0.canConnect }

            model.ssid = "K1G-SAVED"
            model.password = "corrected secret"
            model.connect()
            try await reachReady(model, clock: clock)
            let corrected = DashCredentials.Value(ssid: "K1G-SAVED", password: "corrected secret")
            #expect(await harness.submissions == [corrected])
            #expect(try credentials.load() == corrected)
        }
    }

    private func withConnection(
        target: String,
        _ exercise: (DashConnectionModel, CredentialJoinHarness, ConnectionTestClock, DashCredentials) async throws ->
            Void
    ) async throws {
        let credentials = DashCredentials(service: "SnatchDashTests.\(UUID().uuidString)")
        defer { try? credentials.delete() }
        try credentials.save(.init(ssid: "K1G-SAVED", password: "saved secret"))
        let link = try DashLink(
            ssid: target, interfaceName: "test-wifi", interfaceIndex: 1,
            address: "192.168.50.10", netmask: "255.255.255.0")
        let harness = CredentialJoinHarness(link: link)
        let clock = ConnectionTestClock()
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        let model = DashConnectionModel(connection: connection, credentials: credentials)
        do {
            try await exercise(model, harness, clock, credentials)
        } catch {
            await connection.disconnect()
            throw error
        }
        await connection.disconnect()
    }

    private func reachReady(_ model: DashConnectionModel, clock: ConnectionTestClock) async throws {
        // Wait until the post-join delay has registered before advancing the test clock.
        for await delay in clock.sleeps where delay == .seconds(1) {
            clock.advance(.seconds(1))
            try await waitForModel(model) { $0.snapshot.phase == .ready }
            return
        }
        throw CancellationError()
    }

    private func waitForModel(
        _ model: DashConnectionModel, until predicate: (DashConnectionModel) -> Bool
    ) async throws {
        while true {
            let (changes, changed) = AsyncStream<Void>.makeStream()
            defer { changed.finish() }
            let reached = withObservationTracking {
                predicate(model)
            } onChange: {
                changed.yield(())
            }
            if reached { return }
            var iterator = changes.makeAsyncIterator()
            guard await iterator.next() != nil else { throw CancellationError() }
        }
    }
}

private actor CredentialJoinHarness {
    let link: DashLink
    private(set) var submissions: [DashCredentials.Value] = []

    init(link: DashLink) { self.link = link }

    nonisolated var services: DashConnectionServices {
        DashConnectionServices(
            join: { await self.join(ssid: $0, password: $1) },
            link: { await self.associatedLink(ssid: $0) },
            open: { _ in
                let (events, continuation) = AsyncStream<DashSessionHandle.Signal>.makeStream()
                return DashSessionHandle(
                    run: {}, close: { _ in continuation.finish() }, events: { events },
                    setTrafficPaused: { _ in }, updateMedia: { _ in },
                    video: .init(start: {}, stop: {}, configure: { _ in true }, enqueue: { _ in .accepted }))
            })
    }

    private func join(ssid: String, password: String) {
        submissions.append(.init(ssid: ssid, password: password))
    }

    private func associatedLink(ssid: String) -> DashLink? {
        !submissions.isEmpty && link.ssid == ssid ? link : nil
    }
}
