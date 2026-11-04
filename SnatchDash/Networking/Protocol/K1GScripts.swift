import Foundation

struct K1GClockTime: Sendable, Equatable {
    let hour: Int
    let minute: Int
    let second: Int
}

struct K1GScriptStep: Sendable, Equatable {
    let command: K1GCommand
    let pauseAfter: Duration
}

enum K1GScripts {
    static func initialBurst(hostname: String, time: K1GClockTime) -> [K1GScriptStep] {
        let pause = Duration.milliseconds(20)
        return [
            K1GScriptStep(command: .authRequest, pauseAfter: pause),
            K1GScriptStep(command: .hostnameAnnounce(hostname), pauseAfter: pause),
            K1GScriptStep(
                command: .timeSync(hour: time.hour, minute: time.minute, second: time.second),
                pauseAfter: pause
            ),
            K1GScriptStep(
                command: captured(sequence: 0x03, tlv: K1GTLV(type: 0x05, subtype: 0x57, bytes: 0x55)),
                pauseAfter: pause
            ),
            K1GScriptStep(
                command: captured(sequence: 0x04, tlv: K1GTLV(type: 0x05, subtype: 0x56, bytes: 0xAA)),
                pauseAfter: pause
            ),
            K1GScriptStep(
                command: captured(sequence: 0x05, tlv: K1GTLV(type: 0x06, subtype: 0x05, bytes: 0xAA)),
                pauseAfter: pause
            ),
            K1GScriptStep(
                command: captured(sequence: 0x06, tlv: K1GTLV(type: 0x05, subtype: 0x17, bytes: 0xAA)),
                pauseAfter: pause
            ),
            K1GScriptStep(
                command: captured(
                    sequence: 0x08,
                    tlv: K1GTLV(
                        type: 0x0A,
                        subtype: 0x02,
                        value: Data([0xAA, 0x55, 0, 0, 0, 0, 0, 0])
                    )
                ),
                pauseAfter: pause
            ),
            K1GScriptStep(
                command: .capturedBurstStep(
                    tlvs: [
                        K1GTLV(type: 0x06, subtype: 0x08, bytes: 0xFF),
                        K1GTLV(type: 0x06, subtype: 0x03, bytes: 0x55),
                        K1GTLV(type: 0x06, subtype: 0x04, bytes: 0xA2),
                        K1GTLV(type: 0x06, subtype: 0x0F, bytes: 0xAA),
                        K1GTLV(type: 0x06, subtype: 0x01, bytes: 0x01),
                        K1GTLV(type: 0x05, subtype: 0x4C, bytes: 0x13),
                        K1GTLV(type: 0x05, subtype: 0x2D, bytes: 0x00, 0x00),
                        K1GTLV(type: 0x05, subtype: 0x1B, bytes: 0x19),
                        K1GTLV(type: 0x05, subtype: 0x21, bytes: 0x32),
                        K1GTLV(type: 0x05, subtype: 0x4D, bytes: 0x32),
                    ],
                    sequence: 0x09,
                    // The capture declares ten for ten TLVs instead of header + TLVs.
                    segmentCount: 10
                ),
                pauseAfter: pause
            ),
        ]
    }

    static func enterNavMode(destinationName: String) -> [K1GScriptStep] {
        var steps = [
            K1GScriptStep(command: .navContext, pauseAfter: .milliseconds(40)),
            K1GScriptStep(command: .emptyLists, pauseAfter: .milliseconds(40)),
        ]
        for index in 0..<4 {
            steps.append(
                K1GScriptStep(
                    command: .routeCard(
                        K1GRouteCard(title: destinationName, projectionOn: false)
                    ),
                    pauseAfter: .milliseconds(index == 0 ? 100 : 500)
                )
            )
        }
        steps.append(contentsOf: [
            K1GScriptStep(command: .projectionFrame, pauseAfter: .milliseconds(60)),
            K1GScriptStep(command: .navPlaceholder, pauseAfter: .milliseconds(10)),
            K1GScriptStep(command: .navStart, pauseAfter: .milliseconds(40)),
            K1GScriptStep(
                command: .routeCard(K1GRouteCard(title: destinationName, projectionOn: true)),
                pauseAfter: .zero
            ),
        ])
        return steps
    }

    private static func captured(sequence: UInt8, tlv: K1GTLV) -> K1GCommand {
        .capturedBurstStep(tlvs: [tlv], sequence: sequence, segmentCount: 2)
    }
}
