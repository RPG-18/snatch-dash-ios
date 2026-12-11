import CoreVideo
import Foundation

/// Drawing is synchronous on the encoder's serial queue, never on MainActor.
/// The buffer is borrowed only for this call: finish all writes before returning,
/// do not retain it, and return false until a complete image is available.
struct DashFrameSource: Sendable {
    let id: UUID
    let speed: @Sendable () -> Double
    let draw: @Sendable (CVPixelBuffer, Duration) throws -> Bool

    init(
        id: UUID = UUID(),
        speed: @escaping @Sendable () -> Double = { 0 },
        draw: @escaping @Sendable (CVPixelBuffer, Duration) throws -> Bool
    ) {
        self.id = id
        self.speed = speed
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
