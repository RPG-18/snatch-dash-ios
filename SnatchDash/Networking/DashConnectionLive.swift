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
                            send: { try await socket.send($0, host: peer, port: 5000) },
                            closeTransport: { await socket.close() }
                        )
                    }
                )
                return DashSessionHandle(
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
                    setTrafficPaused: { gate.setPaused($0) }
                )
            }
        )
    }
}
