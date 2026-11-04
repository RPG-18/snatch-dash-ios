import Foundation

protocol DashSessionService: Sendable {
    func run() async throws
    func close(farewell: Bool) async
    func events() async -> AsyncStream<K1GSessionEvent>
}

enum K1GSessionState: Sendable, Equatable {
    case initialized
    case handshaking
    case ready(peer: String)
    case projecting(peer: String)
    case stoppingProjection(peer: String)
    case closing
    case closed
    case failed(String)
}

enum K1GSessionEvent: Sendable, Equatable {
    case stateChanged(K1GSessionState)
    case ready(peer: String)
    case projectionStarted(peer: String)
    case projectionStopped
    case failed(String)
    case button(UInt8)
    case decoderOpened(keyFrame: Bool)
    case telemetry(sub: UInt8, value: Data)
    case identity(sub: UInt8, plaintext: Data?)
}

enum K1GSessionError: Error, LocalizedError, Sendable, Equatable {
    case alreadyRun
    case closed
    case authenticationTimedOut
    case authenticationRejected
    case invalidPeer(String)
    case watchdogTimedOut
    case projectionNotReady
    case transport(String)
    case protocolFailure(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRun:
            "A K1G session can only be run once."
        case .closed:
            "The K1G session is closed."
        case .authenticationTimedOut:
            "The dash did not complete authentication within 15 seconds."
        case .authenticationRejected:
            "The dash exhausted the authentication rejection budget."
        case .invalidPeer(let address):
            "The authentication response came from outside the selected subnet: \(address)."
        case .watchdogTimedOut:
            "The dash sent no valid control datagram for more than 10 seconds."
        case .projectionNotReady:
            "Projection requires a ready K1G session."
        case .transport(let message):
            "K1G transport failed: \(message)"
        case .protocolFailure(let message):
            "K1G protocol failed: \(message)"
        }
    }
}

struct K1GRouteSnapshot: Sendable, Equatable {
    var title: String
    var maneuver: UInt8?
    var primaryUnit: UInt8?
    var totalDistance: UInt16?
    var totalUnit: UInt8?
    var etaHHMM: String?

    init(
        title: String,
        maneuver: UInt8? = nil,
        primaryUnit: UInt8? = nil,
        totalDistance: UInt16? = nil,
        totalUnit: UInt8? = nil,
        etaHHMM: String? = nil
    ) {
        self.title = title
        self.maneuver = maneuver
        self.primaryUnit = primaryUnit
        self.totalDistance = totalDistance
        self.totalUnit = totalUnit
        self.etaHHMM = etaHHMM
    }
}

struct K1GNavigationSnapshot: Sendable, Equatable {
    var maneuver: UInt8
    var primaryDistance: UInt16
    var primaryUnit: UInt8
    var totalDistance: UInt16
    var totalUnit: UInt8

    init(
        maneuver: UInt8,
        primaryDistance: UInt16,
        primaryUnit: UInt8,
        totalDistance: UInt16,
        totalUnit: UInt8
    ) {
        self.maneuver = maneuver
        self.primaryDistance = primaryDistance
        self.primaryUnit = primaryUnit
        self.totalDistance = totalDistance
        self.totalUnit = totalUnit
    }
}

enum K1GPlaybackState: Sendable, Equatable {
    case unknown
    case paused
    case playing
}

struct K1GMediaSnapshot: Sendable, Equatable {
    var title: String
    var album: String
    var artist: String
    var playback: K1GPlaybackState
    var artworkJPEG: Data?

    init(
        title: String,
        album: String,
        artist: String,
        playback: K1GPlaybackState = .unknown,
        artworkJPEG: Data? = nil
    ) {
        self.title = title
        self.album = album
        self.artist = artist
        self.playback = playback
        self.artworkJPEG = artworkJPEG
    }
}

struct K1GCallSnapshot: Sendable, Equatable {
    var callerName: String

    init(callerName: String) {
        self.callerName = callerName
    }
}

enum K1GProjectionEnqueueResult: Sendable, Equatable {
    case accepted
    case queueFull
    case notReady
    case notProjecting
    case closed
}
