import Foundation
import os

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

struct K1GClearPolicy: Sendable {
    struct Firmware: Sendable {
        let modelSubtype: UInt8
        let model: Data
        let versionSubtype: UInt8
        let version: Data
    }

    static let verified: [Firmware] = []

    private let verified: [Firmware]
    private var matches: [(model: Bool, version: Bool)]

    init(verified: [Firmware] = Self.verified) {
        self.verified = verified
        matches = Array(repeating: (false, false), count: verified.count)
    }

    func forNewSession() -> Self { .init(verified: verified) }

    mutating func observe(subtype: UInt8, value: Data?) {
        for index in verified.indices {
            let rule = verified[index]
            if subtype == rule.modelSubtype {
                matches[index].model = !rule.model.isEmpty && value == rule.model
            }
            if subtype == rule.versionSubtype {
                matches[index].version = !rule.version.isEmpty && value == rule.version
            }
        }
    }

    var allowsEmptyTitle: Bool {
        verified.indices.contains {
            matches[$0].model && matches[$0].version && verified[$0].modelSubtype != verified[$0].versionSubtype
        }
    }
}

typealias K1GGuidanceSource = @Sendable (Date) -> K1GGuidanceSnapshot?

final class K1GGuidanceFeed: Sendable {
    typealias GuidanceAbsence = @Sendable () -> DashCodecGeneration?

    private struct Binding: Sendable {
        let owner: UUID
        let absence: GuidanceAbsence?
        let source: K1GGuidanceSource
        let lifetime = DashCodecGeneration()
        #if DEBUG && os(iOS)
            var probeEnabled = false
        #endif
    }

    private let binding = OSAllocatedUnfairLock<Binding?>(initialState: nil)

    func bind(owner: UUID, absence: GuidanceAbsence? = nil, source: @escaping K1GGuidanceSource) {
        binding.withLock {
            $0?.lifetime.invalidate()
            $0 = Binding(owner: owner, absence: absence, source: source)
        }
    }

    func clear(owner: UUID) {
        binding.withLock {
            guard $0?.owner == owner else { return }
            $0?.lifetime.invalidate()
            $0 = nil
        }
    }

    func reset() {
        binding.withLock {
            $0?.lifetime.invalidate()
            $0 = nil
        }
    }

    func snapshot(at date: Date) -> K1GGuidanceSnapshot? {
        guard let current = binding.withLock({ $0 }), var snapshot = current.source(date),
            current.lifetime.isValid
        else { return nil }
        snapshot.lifetime = DashCodecGeneration(codec: current.lifetime, scene: snapshot.lifetime)
        snapshot.bindingOwner = current.owner
        return snapshot
    }

    #if DEBUG && os(iOS)
        func enableClearProbe(owner: UUID) {
            binding.withLock {
                guard $0?.owner == owner else { return }
                $0?.probeEnabled = true
            }
        }
    #endif

    func clearLifetime(for owner: UUID, permission: DashCodecGeneration?) -> DashCodecGeneration? {
        guard let current = binding.withLock({ $0 }), current.owner == owner,
            let absence = current.absence?(), absence.isValid, current.lifetime.isValid
        else { return nil }
        #if DEBUG && os(iOS)
            if current.probeEnabled { return DashCodecGeneration(codec: current.lifetime, scene: absence) }
        #endif
        guard let permission, permission.isValid else { return nil }
        let lifetime = DashCodecGeneration(codec: current.lifetime, scene: absence)
        return DashCodecGeneration(codec: permission, scene: lifetime)
    }
}

struct K1GGuidanceSnapshot: Sendable {
    let title: String
    let etaHHMM: String
    let navigation: K1GNavigationSnapshot
    var lifetime: DashCodecGeneration
    var bindingOwner: UUID? = nil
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
