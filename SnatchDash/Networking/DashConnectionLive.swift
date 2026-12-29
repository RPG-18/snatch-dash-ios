import Foundation

extension DashConnectionServices {
    static func live() -> Self {
        let wifi = DashWiFi()
        return Self(
            join: { try await wifi.join(ssid: $0, password: $1) },
            link: { try await wifi.currentLink(ssid: $0) },
            open: { link in
                let gate = DashTrafficGate()
                let transport = try await DashUDPTransport.open(link: link, trafficGate: gate)
                #if DEBUG && os(iOS)
                    let acceptanceWire = AcceptanceWireAudit()
                #endif
                let session = K1GSession(
                    ssid: link.ssid,
                    transport: transport,
                    link: link,
                    rtpFactory: { link, peer in
                        let socket = try await UDPDatagramSocket.open(
                            interfaceIndex: link.interfaceIndex,
                            trafficGate: gate
                        )
                        return RTPStream(
                            send: { packet, generation in
                                #if DEBUG && os(iOS)
                                    let ticket = acceptanceWire.ticket()
                                #endif
                                let result: DashDatagramSendResult
                                do {
                                    result = try await socket.send(
                                        packet, host: peer, port: 5000, codecGeneration: generation)
                                } catch {
                                    #if DEBUG && os(iOS)
                                        if let ticket, !(error is CancellationError) {
                                            if let transportError = error as? DashTransportError,
                                                case let .systemCall(operation, code) = transportError
                                            {
                                                acceptanceWire.emit(
                                                    .rtpSendFailed(operation: operation, code: code), ticket: ticket)
                                            } else {
                                                acceptanceWire.emit(
                                                    .rtpSendFailed(operation: "other", code: nil), ticket: ticket)
                                            }
                                        }
                                    #endif
                                    throw error
                                }
                                #if DEBUG && os(iOS)
                                    if let ticket, result == .sent {
                                        acceptanceWire.count(.rtpTX, ticket: ticket)
                                    }
                                #endif
                                return result
                            },
                            closeTransport: { await socket.close() }
                        )
                    }
                )
                let handle = DashSessionHandle(
                    run: { try await session.run() },
                    close: { await session.close(farewell: $0) },
                    events: {
                        let events = await session.events()
                        let (stream, continuation) = AsyncStream<DashSessionHandle.Signal>.makeStream()
                        let forwarding = Task {
                            for await event in events {
                                guard !Task.isCancelled else { break }
                                switch event {
                                case .projectionStarted: continuation.yield(.projection(true))
                                case .projectionStopped: continuation.yield(.projection(false))
                                case .button(let code): continuation.yield(.button(code))
                                case .failed(let reason): continuation.yield(.ended(reason))
                                default: break
                                }
                            }
                            continuation.finish()
                        }
                        continuation.onTermination = { _ in forwarding.cancel() }
                        return stream
                    },
                    setTrafficPaused: { gate.setPaused($0) },
                    updateMedia: { await session.updateMedia($0, requireProjection: true) },
                    setGuidanceFeed: { await session.setGuidanceFeed($0) },
                    video: DashVideoDestination(
                        start: { try await session.startProjection() },
                        stop: { await session.stopProjection() },
                        configure: { await session.updateCodecConfiguration($0) },
                        enqueue: { await session.enqueue($0) }
                    ),
                    terminalFailure: { await session.terminalFailureReason() }
                )
                #if DEBUG && os(iOS)
                    var observedHandle = handle
                    observedHandle.setAcceptanceObserver = { observer in
                        await session.setAcceptanceObserver(observer, audit: acceptanceWire)
                    }
                    return observedHandle
                #else
                    return handle
                #endif
            }
        )
    }
}
