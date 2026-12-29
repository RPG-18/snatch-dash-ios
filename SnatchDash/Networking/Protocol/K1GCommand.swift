import Foundation

struct K1GTLV: Sendable, Equatable {
    let type: UInt8
    let subtype: UInt8
    let value: Data

    init(type: UInt8, subtype: UInt8, value: Data = Data()) {
        self.type = type
        self.subtype = subtype
        self.value = value
    }

    init(type: UInt8, subtype: UInt8, bytes: UInt8...) {
        self.init(type: type, subtype: subtype, value: Data(bytes))
    }
}

enum K1GZoomState: UInt8, Sendable, Equatable {
    case applied = 0x30
    case atMaximum = 0x20
    case atMinimum = 0x10
}

struct K1GRouteCard: Sendable, Equatable {
    var title: String
    var projectionOn: Bool = false
    var maneuver: UInt8? = nil
    var primaryUnit: UInt8? = nil
    var totalDistance: UInt16? = nil
    var totalUnit: UInt8? = nil
    var etaHHMM: String? = nil
}

struct K1GActiveNav: Sendable, Equatable {
    var maneuver: UInt8 = K1GGlyphs.maneuverStraight
    var primaryDistance: UInt16 = 500
    var primaryUnit: UInt8 = K1GGlyphs.unitMeters
    var totalDistance: UInt16 = 500
    var totalUnit: UInt8 = K1GGlyphs.unitMeters
    var projectionOn: Bool = true
}

enum K1GCommand: Sendable, Equatable {
    case authRequest
    case authSendKey(Data)
    case timeSync(hour: Int, minute: Int, second: Int)
    case hostnameAnnounce(String)

    case navContext
    case emptyLists
    case navStart
    case navPlaceholder

    case projectionFrame
    case projectionOn
    case projectionStop
    case projectionOff

    case decoderOpenedAck(keyFrame: Bool)
    case buttonAck(UInt8)
    case zoomLimit(K1GZoomState)

    case heartbeat(tempC: Int = 25, musicVolume: UInt8 = 0x13, callVolume: UInt8 = 0x19)
    case routeCard(K1GRouteCard)
    case activeNav(K1GActiveNav)
    #if DEBUG && os(iOS)
        case guidanceClearProbe
    #endif

    case nowPlaying(title: String, album: String, artist: String)
    case mediaActive(Bool)
    case mediaPlayback(Bool)
    case albumArtMarker(Bool)
    case albumArtChunk(Data)
    case callNotify(String)
    case callClear

    case capturedBurstStep(tlvs: [K1GTLV], sequence: UInt8, segmentCount: UInt16)
}

enum K1GMessage: Sendable, Equatable {
    case authModulus(Data)
    case authExponent(Data)
    case authResult(accepted: Bool)
    case decoderOpened(keyFrame: Bool)
    case button(code: UInt8, raw: Data)
    case identity(subtype: UInt8, cipher: Data)
    case telemetry(subtype: UInt8, value: Data)
    case unknown(K1GTLV)
}

enum K1GGlyphs {
    static let maneuverStraight: UInt8 = 0x09
    static let maneuverTurnLeft: UInt8 = 0x14
    static let maneuverTurnRight: UInt8 = 0x15
    static let roundaboutClockwiseBase: UInt8 = 0x0A
    static let roundaboutClockwiseExit10Base: UInt8 = 0x46
    static let roundaboutCounterclockwiseBase: UInt8 = 0x31
    static let roundaboutCounterclockwiseExit10Base: UInt8 = 0x50
    static let unitKilometerTenths: UInt8 = 0x10
    static let unitMeters: UInt8 = 0x30

    static let button05: UInt8 = 0x05
    static let button06: UInt8 = 0x06
    static let button07: UInt8 = 0x07
    static let button09: UInt8 = 0x09
    static let button0A: UInt8 = 0x0A
    static let button22: UInt8 = 0x22
}
