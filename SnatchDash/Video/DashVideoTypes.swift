import CoreVideo
import Foundation
import os

enum CodecRecoveryOutcome: String, Sendable {
    case started, succeeded, failed, cancelled
}

/// Frames already handed to another executor may outlive their VT session.
final class DashCodecGeneration: Sendable {
    private let valid = OSAllocatedUnfairLock(initialState: true)
    private let parents: (codec: DashCodecGeneration, scene: DashCodecGeneration)?

    init() { parents = nil }

    init(codec: DashCodecGeneration, scene: DashCodecGeneration) { parents = (codec, scene) }

    var isValid: Bool { withValidity { true } ?? false }

    /// Runs on the caller's executor without suspension; the syscall body must not block.
    func withValidity<Result>(_ body: () -> Result) -> Result? {
        valid.withLockUnchecked { active in
            guard active else { return nil }
            guard let parents else { return body() }
            return parents.codec.withValidity { parents.scene.withValidity(body) } ?? nil
        }
    }

    func invalidate() { valid.withLock { $0 = false } }
}

/// Preparation uses the producer's deadline; drawing remains synchronous on the encoder queue.
struct DashFrameSchedule: Sendable {
    let start: @Sendable () throws -> Void
    let prepare: @Sendable (DashTiming, Duration, DashVideoProfile) async throws -> Void
    let beginTick: @Sendable (DashVideoProfile, Bool) -> Void
    let finishTick: @Sendable () -> Void
    let stop: @Sendable () async throws -> Void
    var skipTicks: (@Sendable (DashVideoProfile, Int) -> Void)? = nil

    func reportSkippedTicks(_ count: Int, profile: DashVideoProfile) {
        skipTicks?(profile, count)
    }
}

/// Drawing is synchronous on the encoder's serial queue, never on MainActor.
/// The buffer is borrowed only for this call: finish all writes before returning,
/// do not retain it, and return false until a complete image is available.
struct DashFrameSource: Sendable {
    let id: UUID
    let speed: @Sendable () -> Double
    let codecRecoveryAllowed: (@Sendable () -> Bool)?
    let schedule: DashFrameSchedule?
    let sceneGeneration: (@Sendable () -> DashCodecGeneration)?
    let draw: @Sendable (CVPixelBuffer, Duration) throws -> Bool

    init(
        id: UUID = UUID(),
        speed: @escaping @Sendable () -> Double = { 0 },
        codecRecoveryAllowed: (@Sendable () -> Bool)? = nil,
        schedule: DashFrameSchedule? = nil,
        sceneGeneration: (@Sendable () -> DashCodecGeneration)? = nil,
        draw: @escaping @Sendable (CVPixelBuffer, Duration) throws -> Bool
    ) {
        self.id = id
        self.speed = speed
        self.codecRecoveryAllowed = codecRecoveryAllowed
        self.schedule = schedule
        self.sceneGeneration = sceneGeneration
        self.draw = draw
    }
}

enum DashVideoProfile: Sendable, Equatable {
    case idle, moving

    var fps: Int { self == .moving ? 4 : 2 }
    var bitrate: Int { self == .moving ? 200_000 : 100_000 }
    var interval: Duration { self == .moving ? .milliseconds(250) : .milliseconds(500) }
}

struct DashEncodedFrame: Sendable {
    let id: UInt64
    let epoch: UInt64
    let configuration: Data
    let accessUnit: EncodedAccessUnit
    let codecGeneration: DashCodecGeneration?

    init(
        id: UInt64, epoch: UInt64, configuration: Data, accessUnit: EncodedAccessUnit,
        codecGeneration: DashCodecGeneration? = nil
    ) {
        self.id = id
        self.epoch = epoch
        self.configuration = configuration
        self.accessUnit = accessUnit
        self.codecGeneration = codecGeneration
    }
}

/// One instance belongs to one pipeline run. A slot remains occupied until acknowledge,
/// including while the output waits for its consumer; the stream cannot hide a backlog.
protocol DashVideoEncoding: Sendable {
    var output: AsyncThrowingStream<DashEncodedFrame, any Error> { get }
    func prepare() async throws
    func submit(
        source: DashFrameSource, presentationTime: Duration, profile: DashVideoProfile, epoch: UInt64
    ) async throws -> Bool
    func acknowledge(_ id: UInt64) async
    func close() async
}

typealias DashVideoEncoderFactory = @Sendable () -> any DashVideoEncoding

struct DashVideoDestination: Sendable {
    var start: @Sendable () async throws -> Void
    var stop: @Sendable () async -> Void
    var configure: @Sendable (Data) async -> Bool
    var enqueue: @Sendable (EncodedAccessUnit) async -> K1GProjectionEnqueueResult
}

enum DashVideoState: Sendable, Equatable {
    case stopped, preparing, running, stopping
    case failed(String)
}

enum DashVideoError: Error, LocalizedError, Sendable, Equatable {
    case codec(String, Int32)
    case invalidOutput(String)
    case destinationUnavailable

    var errorDescription: String? {
        switch self {
        case .codec(let operation, let status): "VideoToolbox \(operation): \(status)"
        case .invalidOutput(let reason): "Некорректный видеокадр: \(reason)"
        case .destinationUnavailable: "Видеосессия недоступна"
        }
    }
}
