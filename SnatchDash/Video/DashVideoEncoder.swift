import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
#if DEBUG && os(iOS)
    import os
#endif

/// Codec state and VT/pool operations are confined to `queue`. The unchecked conformance
/// bridges the legacy Core Foundation APIs, not shared access to their mutable objects.
final class DashVideoEncoder: DashVideoEncoding, @unchecked Sendable {
    typealias EncodeFrame =
        @Sendable (
            VTCompressionSession, CVPixelBuffer, CMTime, CFDictionary?,
            UnsafeMutablePointer<VTEncodeInfoFlags>, @escaping VTCompressionOutputHandler
        ) -> OSStatus

    typealias PrepareFrames = @Sendable (VTCompressionSession) -> OSStatus

    let output: AsyncThrowingStream<DashEncodedFrame, any Error>
    private let continuation: AsyncThrowingStream<DashEncodedFrame, any Error>.Continuation
    private let queue = DispatchQueue(label: "snatch-dash.video-encoder", qos: .userInitiated)
    private let encodeFrame: EncodeFrame
    private let prepareFrames: PrepareFrames
    #if DEBUG && os(iOS)
        private let softwareOnly: Bool
        private typealias AcceptanceSink = @Sendable (AcceptanceVideoFact) -> Void
        private let acceptanceSink = OSAllocatedUnfairLock<AcceptanceSink?>(initialState: nil)

        func setAcceptanceSink(_ sink: (@Sendable (AcceptanceVideoFact) -> Void)?) {
            acceptanceSink.withLock { $0 = sink }
        }
    #endif
    private var session: VTCompressionSession?
    private var pool: CVPixelBufferPool?
    private var closed = false
    private var bitrate = DashVideoProfile.idle.bitrate
    private var nextID: UInt64 = 1
    private var slots: [UInt64: Slot] = [:]
    private var deliveryOrder: [UInt64] = []
    private var hasOutput = false
    private var lastPresentationTime: CMTime?
    private var codecGeneration = DashCodecGeneration()
    private var sceneGeneration: DashCodecGeneration?
    private var compositeGeneration: DashCodecGeneration?
    private var keyedGeneration: DashCodecGeneration?
    private var recovery = Recovery.available

    private enum Recovery {
        case available, attempted, cancelled
    }

    private enum Completion {
        case frame(AVCOutput.Frame)
        case dropped
    }

    private struct Slot {
        let epoch: UInt64
        let generation: DashCodecGeneration
        var completion: Completion?
        var delivered = false
    }

    private static let nativeEncode: EncodeFrame = { session, buffer, timestamp, properties, flags, callback in
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: timestamp, duration: .invalid,
            frameProperties: properties, infoFlagsOut: flags, outputHandler: callback
        )
    }

    private static let nativePrepare: PrepareFrames = { VTCompressionSessionPrepareToEncodeFrames($0) }

    convenience init() {
        self.init(encode: Self.nativeEncode)
    }

    #if DEBUG && os(iOS)
        convenience init(softwareOnly: Bool) {
            self.init(encode: Self.nativeEncode, softwareOnly: softwareOnly)
        }
    #endif

    private init(
        encode: @escaping EncodeFrame, prepareFrames: @escaping PrepareFrames = DashVideoEncoder.nativePrepare,
        softwareOnly: Bool = false
    ) {
        #if DEBUG && os(iOS)
            self.softwareOnly = softwareOnly
        #endif
        let stream = AsyncThrowingStream<DashEncodedFrame, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(2)
        )
        output = stream.stream
        continuation = stream.continuation
        encodeFrame = encode
        self.prepareFrames = prepareFrames
    }

    #if DEBUG
        /// Tests can inject VT submission and preparation results without replacing session
        /// creation, property setup, drawing, buffers, ordering or teardown.
        convenience init(encodeFrame: @escaping EncodeFrame, prepareFrames: PrepareFrames? = nil) {
            self.init(encode: encodeFrame, prepareFrames: prepareFrames ?? Self.nativePrepare)
        }
    #endif

    deinit {
        // No queued operation can still reference this instance. Release codec resources on the
        // same queue even when an owner omitted close; output handlers capture the owner weakly.
        let resources = RetiredResources(session: session, pool: pool)
        queue.async { resources.invalidate() }
        continuation.finish()
    }

    func prepare() async throws {
        try await perform { cancellation in
            try cancellation.check()
            guard !self.closed else { throw CancellationError() }
            guard self.recovery != .cancelled else { throw CancellationError() }
            guard self.session == nil else { return }
            do {
                try self.prepareOnQueue()
                try cancellation.check()
            } catch {
                self.shutdown(throwing: error)
                throw error
            }
        }
    }

    /// A returned `true` means an ID was reserved, even if the codec discarded the frame.
    func submit(
        source: DashFrameSource, presentationTime: Duration, profile: DashVideoProfile, epoch: UInt64
    ) async throws -> Bool {
        try await perform { [self] cancellation in
            try cancellation.check()
            guard !self.closed else { throw CancellationError() }
            guard self.recovery != .cancelled else { return false }
            guard let session = self.session, let pool = self.pool else {
                throw DashVideoError.invalidOutput("encoder is not prepared")
            }
            guard self.slots.count < 2 else { return false }
            do {
                let timestamp = try Self.timestamp(presentationTime)
                if let last = self.lastPresentationTime, CMTimeCompare(timestamp, last) <= 0 {
                    throw DashVideoError.invalidOutput("non-increasing presentation timestamp")
                }
                var buffer: CVPixelBuffer?
                let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
                    kCFAllocatorDefault, pool,
                    [kCVPixelBufferPoolAllocationThresholdKey: 3] as CFDictionary, &buffer
                )
                if status == kCVReturnWouldExceedAllocationThreshold { return false }
                try Self.requireSuccess(status, "allocate pixel buffer")
                guard let buffer else {
                    throw DashVideoError.invalidOutput("pixel pool returned no buffer")
                }
                let generation = self.generation(for: source.sceneGeneration?())
                guard generation.isValid, try source.draw(buffer, presentationTime), generation.isValid else {
                    return false
                }
                try cancellation.check()
                if self.bitrate != profile.bitrate {
                    try self.setProperty(kVTCompressionPropertyKey_AverageBitRate, value: profile.bitrate as CFNumber)
                    self.bitrate = profile.bitrate
                }
                let id = self.nextID
                self.nextID += 1
                // Reserve before invoking VT: its handler can run before encodeFrame returns.
                self.slots[id] = Slot(epoch: epoch, generation: generation)
                self.deliveryOrder.append(id)
                let forceKeyFrame = self.keyedGeneration !== generation
                let properties = forceKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
                let recoveryAllowed = source.codecRecoveryAllowed
                var flags: VTEncodeInfoFlags = []
                let encodeStatus = self.encodeFrame(session, buffer, timestamp, properties, &flags) {
                    [weak self] status, flags, sample in
                    guard let self else { return }
                    // Retain the immutable sample before the borrowed callback argument expires.
                    let result = CallbackResult(status: status, flags: flags, sample: sample)
                    self.queue.async { self.complete(id: id, result: result, recoveryAllowed: recoveryAllowed) }
                }
                self.lastPresentationTime = timestamp
                if try self.recoverIfNeeded(encodeStatus, operation: "encode frame", allowed: recoveryAllowed) {
                    return true
                }
                try Self.requireSuccess(encodeStatus, "encode frame")
                if flags.contains(.frameDropped) {
                    self.finish(id: id, completion: .dropped)
                }
                return true
            } catch is CancellationError {
                // Resume cancels the obsolete producer, not its reusable codec session. Before
                // encode there is no reserved slot or timestamp to roll back; after encode the
                // normal callback/acknowledgement path still owns any submitted frame.
                throw CancellationError()
            } catch {
                self.shutdown(throwing: error)
                throw error
            }
        }
    }

    func acknowledge(_ id: UInt64) async {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.slots[id]?.delivered == true { self.slots.removeValue(forKey: id) }
                continuation.resume()
            }
        }
    }

    func close() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.shutdown(throwing: nil)
                continuation.resume()
            }
        }
    }

    private func prepareOnQueue() throws {
        let specification: CFDictionary?
        #if DEBUG && os(iOS)
            let observesSelection = acceptanceSink.withLock { sink in
                sink?(.encoderRequested(softwareOnly: softwareOnly))
                return sink != nil
            }
            if softwareOnly {
                guard #available(iOS 17.4, *) else {
                    throw DashVideoError.invalidOutput("Программный H.264 требует iOS 17.4 или новее")
                }
                let hardwareKey = kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder
                specification = [hardwareKey: kCFBooleanFalse] as CFDictionary
            } else {
                specification = nil
            }
        #else
            specification = nil
        #endif
        var created: VTCompressionSession?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: 526,
            kCVPixelBufferHeightKey: 300,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: String],
        ]
        try Self.requireSuccess(
            VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: 526, height: 300, codecType: kCMVideoCodecType_H264,
                encoderSpecification: specification, imageBufferAttributes: attributes as CFDictionary,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                compressionSessionOut: &created
            ), "create session"
        )
        guard let created else { throw DashVideoError.invalidOutput("missing compression session") }
        session = created
        try setProperty(kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_4_1)
        try setProperty(kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        try setProperty(kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        try setProperty(kVTCompressionPropertyKey_ExpectedFrameRate, value: 4 as CFNumber)
        try setProperty(kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 8 as CFNumber)
        try setProperty(kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        try Self.requireSuccess(prepareFrames(created), "prepare session")
        #if DEBUG && os(iOS)
            if observesSelection || softwareOnly {
                let hardware = Self.hardwareAcceleration(of: created)
                acceptanceSink.withLock { $0?(.encoderSelected(hardwareAccelerated: hardware)) }
                if softwareOnly, hardware == true {
                    throw DashVideoError.invalidOutput("VideoToolbox выбрал аппаратный H.264 вместо программного")
                }
            }
        #endif
        // The independent BGRA pool and its allocation bound survive a codec-only replacement.
        guard pool == nil else { return }
        var createdPool: CVPixelBufferPool?
        try Self.requireSuccess(
            CVPixelBufferPoolCreate(
                kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
                attributes as CFDictionary, &createdPool
            ), "create pixel pool"
        )
        guard let createdPool else { throw DashVideoError.invalidOutput("missing pixel pool") }
        pool = createdPool
    }

    #if DEBUG && os(iOS)
        private static func hardwareAcceleration(of session: VTCompressionSession) -> Bool? {
            guard #available(iOS 17.4, *) else { return nil }
            var value: Unmanaged<CFTypeRef>?
            let status = VTSessionCopyProperty(
                session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                allocator: kCFAllocatorDefault, valueOut: &value
            )
            let property = value?.takeRetainedValue()
            guard status == noErr else { return nil }
            return property as? Bool
        }
    #endif

    private func setProperty(_ key: CFString, value: CFTypeRef) throws {
        guard let session else { throw DashVideoError.invalidOutput("missing compression session") }
        try Self.requireSuccess(VTSessionSetProperty(session, key: key, value: value), "set \(key)")
    }

    private static func requireSuccess(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw DashVideoError.codec(operation, status) }
    }

    private static func timestamp(_ duration: Duration) throws -> CMTime {
        let components = duration.components
        let (seconds, overflow) = components.seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let (value, additionOverflow) = seconds.addingReportingOverflow(components.attoseconds / 1_000_000_000)
        guard !overflow, !additionOverflow, value >= 0 else {
            throw DashVideoError.invalidOutput("invalid input presentation timestamp")
        }
        return CMTime(value: value, timescale: 1_000_000_000)
    }

    private func complete(id: UInt64, result: CallbackResult, recoveryAllowed: (@Sendable () -> Bool)?) {
        guard !closed, let slot = slots[id], slot.completion == nil, !slot.delivered else { return }
        do {
            // Scene revocation discards the frame, not errors from the still-current VT session.
            if try recoverIfNeeded(result.status, operation: "compression callback", allowed: recoveryAllowed) {
                return
            }
            try Self.requireSuccess(result.status, "compression callback")
            if !slot.generation.isValid || result.flags.contains(.frameDropped) {
                finish(id: id, completion: .dropped)
            } else if let sample = result.sample {
                let frame = try AVCOutput.frame(from: sample)
                #if DEBUG && os(iOS)
                    acceptanceSink.withLock { $0?(.backgroundSample(.encodedAU)) }
                #endif
                finish(id: id, completion: .frame(frame))
            } else {
                throw DashVideoError.invalidOutput("compression returned no sample")
            }
        } catch {
            shutdown(throwing: error)
        }
    }

    /// Resolves both VT error paths on the codec queue; any callbacks queued by invalidation
    /// carry IDs that have already lost their undelivered slots.
    private func recoverIfNeeded(_ status: OSStatus, operation: String, allowed: (@Sendable () -> Bool)?) throws -> Bool
    {
        guard status == kVTInvalidSessionErr, hasOutput, recovery == .available, let allowed, allowed() else {
            return false
        }
        recovery = .attempted
        codecGeneration.invalidate()
        for id in deliveryOrder { slots.removeValue(forKey: id) }
        deliveryOrder.removeAll()
        hasOutput = false
        recordRecovery(operation, status, .started)
        invalidateSession()

        guard allowed() else {
            cancelRecovery(operation, status)
            return true
        }
        do {
            try prepareOnQueue()
        } catch {
            guard allowed() else {
                cancelRecovery(operation, status)
                return true
            }
            recordRecovery(operation, status, .failed)
            throw error
        }
        guard allowed() else {
            cancelRecovery(operation, status)
            return true
        }
        codecGeneration = DashCodecGeneration()
        compositeGeneration = nil
        recordRecovery(operation, status, .succeeded)
        return true
    }

    private func cancelRecovery(_ operation: String, _ status: OSStatus) {
        invalidateSession()
        recovery = .cancelled
        // The owner superseded this stream; leave it open until its normal close so
        // ending the stream now does not surface as a terminal producer failure.
        recordRecovery(operation, status, .cancelled)
    }

    private func recordRecovery(_ operation: String, _ status: OSStatus, _ outcome: CodecRecoveryOutcome) {
        #if DEBUG && os(iOS)
            acceptanceSink.withLock { $0?(.codecRecovery(operation: operation, status: status, outcome: outcome)) }
        #endif
    }

    private func generation(for scene: DashCodecGeneration?) -> DashCodecGeneration {
        guard let scene else { return codecGeneration }
        if sceneGeneration === scene, let compositeGeneration { return compositeGeneration }
        let generation = DashCodecGeneration(codec: codecGeneration, scene: scene)
        sceneGeneration = scene
        compositeGeneration = generation
        return generation
    }

    private func finish(id: UInt64, completion: Completion) {
        guard slots[id]?.completion == nil, slots[id]?.delivered == false else { return }
        slots[id]?.completion = completion
        while let first = deliveryOrder.first, let slot = slots[first], let completion = slot.completion {
            deliveryOrder.removeFirst()
            switch completion {
            case .dropped:
                slots.removeValue(forKey: first)
            case .frame(let frame):
                guard slot.generation.isValid else {
                    slots.removeValue(forKey: first)
                    continue
                }
                guard hasOutput || frame.accessUnit.isKeyFrame else {
                    shutdown(throwing: DashVideoError.invalidOutput("first encoded frame is not IDR"))
                    return
                }
                guard keyedGeneration === slot.generation || frame.accessUnit.isKeyFrame else {
                    slots.removeValue(forKey: first)
                    continue
                }
                slots[first]?.delivered = true
                // The stream already owns the immutable frame; do not retain a second copy in the slot.
                slots[first]?.completion = nil
                let result = continuation.yield(
                    DashEncodedFrame(
                        id: first, epoch: slot.epoch, configuration: frame.configuration,
                        accessUnit: frame.accessUnit, codecGeneration: slot.generation)
                )
                switch result {
                case .enqueued:
                    hasOutput = true
                    keyedGeneration = slot.generation
                case .dropped:
                    shutdown(throwing: DashVideoError.invalidOutput("encoded output bridge overflow"))
                    return
                case .terminated:
                    shutdown(throwing: nil)
                    return
                @unknown default:
                    shutdown(throwing: DashVideoError.invalidOutput("unknown output bridge result"))
                    return
                }
            }
        }
    }

    private func invalidateSession() {
        // Output handlers own captured IDs, not unretained frame/session refcons. Invalidate may
        // call them synchronously; they only enqueue retained envelopes and never wait on queue.
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
    }

    private func shutdown(throwing error: (any Error)?) {
        guard !closed else { return }
        closed = true
        codecGeneration.invalidate()
        invalidateSession()
        pool = nil
        slots.removeAll()
        deliveryOrder.removeAll()
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    private func perform<Value: Sendable>(
        _ operation: @escaping @Sendable (Cancellation) throws -> Value
    ) async throws -> Value {
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        try cancellation.check()
                        let value = try operation(cancellation)
                        try cancellation.check()
                        continuation.resume(returning: value)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

/// Only the callback-to-queue hop holds this immutable, retained CoreMedia sample. No mutation is
/// allowed on either side; byte extraction happens exclusively on the encoder's serial queue.
private struct CallbackResult: @unchecked Sendable {
    let status: OSStatus
    let flags: VTEncodeInfoFlags
    let sample: CMSampleBuffer?
}

/// Immutable ownership transfer to the resource queue when deinit cannot retain its owner.
private struct RetiredResources: @unchecked Sendable {
    let session: VTCompressionSession?
    let pool: CVPixelBufferPool?

    func invalidate() {
        if let session { VTCompressionSessionInvalidate(session) }
        withExtendedLifetime(pool) {}
    }
}

/// NSLock is used only by synchronous methods; the cancelled flag is never accessed unlocked.
private final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.withLock { cancelled = true }
    }

    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
}
