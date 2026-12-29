import CoreVideo
import Foundation
import os

#if DEBUG && os(iOS)
    import CoreMedia

    enum AcceptanceVideoFact: Sendable {
        struct Sample: Sendable {
            let firstPTSMs: Int64?
            let lastPTSMs: Int64?
            let minIntervalMs: Int64?
            let maxIntervalMs: Int64?
            let accessUnits: Int
            let bytes: Int
            let minAUBytes: Int
            let maxAUBytes: Int
            let idrCount: Int
            let submissionDrops: Int
            let encoderDrops: Int
            let deliveryDrops: Int
            let fps: Double?
            let bitrate: Double?
            let partial: Bool
        }

        case started
        case encoderRequested(softwareOnly: Bool)
        case encoderSelected(hardwareAccelerated: Bool?)
        case backgroundSample(AcceptanceBackgroundStage, tickDelay: Duration? = nil)
        case missedTicks(first: Duration, profile: DashVideoProfile, count: Int, observed: Duration)
        case profileRequested(fps: Int, bitrate: Int, ptsMs: Int64)
        case format(profileIDC: Int, levelIDC: Int, width: Int, height: Int)
        case sample(Sample)
        case failure(stage: String, reason: String, status: Int32?, operation: String?)
        case codecRecovery(operation: String, status: Int32, outcome: CodecRecoveryOutcome)
        case ended(failed: Bool)

        static func diagnosticFailure(stage: String, error: any Error) -> Self {
            switch error as? DashVideoError {
            case .codec(let operation, let status):
                .failure(stage: stage, reason: "codec", status: status, operation: operation)
            case .invalidOutput:
                .failure(stage: stage, reason: "invalidOutput", status: nil, operation: nil)
            case .destinationUnavailable:
                .failure(stage: stage, reason: "destinationUnavailable", status: nil, operation: nil)
            case nil:
                .failure(stage: stage, reason: "other", status: nil, operation: nil)
            }
        }
    }

    private struct AcceptanceVideoDiagnostics {
        typealias Sink = @Sendable (UUID, AcceptanceVideoFact) -> Void

        let stream: UUID
        let sink: Sink
        private var profile: DashVideoProfile?
        private var configuration: Data?
        private var previousEncoderID: UInt64? = 0
        private var windowStart: Duration?
        private var firstPTS: Duration?
        private var lastPTS: Duration?
        private var minInterval: Duration?
        private var maxInterval: Duration?
        private var firstBytes = 0
        private var accessUnits = 0
        private var bytes = 0
        private var minAUBytes = 0
        private var maxAUBytes = 0
        private var idrCount = 0
        private var submissionDrops = 0
        private var encoderDrops = 0
        private var deliveryDrops = 0

        init(stream: UUID, sink: @escaping Sink) {
            self.stream = stream
            self.sink = sink
        }

        func emit(_ fact: AcceptanceVideoFact) { sink(stream, fact) }

        mutating func request(_ next: DashVideoProfile, pts: Duration, now: Duration) {
            if profile != next {
                profile = next
                emit(.profileRequested(fps: next.fps, bitrate: next.bitrate, ptsMs: Self.milliseconds(pts)))
            }
            beginWindow(at: now)
        }

        mutating func submitted(_ reserved: Bool, now: Duration) {
            if !reserved { submissionDrops += 1 }
            // Keep drop-only windows visible even when the encoder produces no output.
            if accessUnits == 0, let windowStart, now - windowStart >= .seconds(1) { flush() }
        }

        mutating func droppedDelivery(now: Duration) {
            beginWindow(at: now)
            deliveryDrops += 1
        }

        mutating func append(_ frame: DashEncodedFrame, now: Duration) {
            beginWindow(at: now)
            if configuration != frame.configuration {
                configuration = frame.configuration
                if let fact = Self.format(frame.configuration) { emit(fact) }
            }
            if let previousEncoderID, frame.id > previousEncoderID {
                // Reserved IDs missing from ordered output count here, not as submission drops.
                encoderDrops += Int(clamping: frame.id - previousEncoderID - 1)
            }
            previousEncoderID = frame.id
            let unit = frame.accessUnit
            let size = unit.annexB.count
            let pts = unit.presentationTime
            if let lastPTS {
                let interval = pts - lastPTS
                minInterval = min(minInterval ?? interval, interval)
                maxInterval = max(maxInterval ?? interval, interval)
            } else {
                firstPTS = pts
                firstBytes = size
            }
            lastPTS = pts
            minAUBytes = accessUnits == 0 ? size : min(minAUBytes, size)
            maxAUBytes = max(maxAUBytes, size)
            accessUnits += 1
            bytes += size
            if unit.isKeyFrame { idrCount += 1 }
            if let firstPTS, pts - firstPTS >= .seconds(1) { flush() }
        }

        mutating func resume() {
            flush()
            // Old-epoch outputs can be discarded, so their IDs do not prove a codec drop.
            previousEncoderID = nil
        }

        mutating func flush() {
            guard accessUnits > 0 || submissionDrops > 0 || encoderDrops > 0 || deliveryDrops > 0 else {
                windowStart = nil
                return
            }
            let span = (firstPTS.flatMap { first in lastPTS.map { $0 - first } } ?? .zero).components
            let seconds = Double(span.seconds) + Double(span.attoseconds) / 1e18
            emit(
                .sample(
                    .init(
                        firstPTSMs: firstPTS.map(Self.milliseconds),
                        lastPTSMs: lastPTS.map(Self.milliseconds),
                        minIntervalMs: minInterval.map(Self.milliseconds),
                        maxIntervalMs: maxInterval.map(Self.milliseconds),
                        accessUnits: accessUnits, bytes: bytes, minAUBytes: minAUBytes, maxAUBytes: maxAUBytes,
                        idrCount: idrCount, submissionDrops: submissionDrops, encoderDrops: encoderDrops,
                        deliveryDrops: deliveryDrops,
                        fps: seconds > 0 ? Double(accessUnits - 1) / seconds : nil,
                        bitrate: seconds > 0 ? Double(bytes - firstBytes) * 8 / seconds : nil,
                        partial: seconds < 1
                    )))
            windowStart = nil
            firstPTS = nil
            lastPTS = nil
            minInterval = nil
            maxInterval = nil
            firstBytes = 0
            accessUnits = 0
            bytes = 0
            minAUBytes = 0
            maxAUBytes = 0
            idrCount = 0
            submissionDrops = 0
            encoderDrops = 0
            deliveryDrops = 0
        }

        private mutating func beginWindow(at now: Duration) {
            if windowStart == nil { windowStart = now }
        }

        private static func milliseconds(_ duration: Duration) -> Int64 {
            let components = duration.components
            return components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        }

        private static func format(_ data: Data) -> AcceptanceVideoFact? {
            let units = AcceptanceAnnexB.units(in: data)
            guard let sps = units.first(where: { $0.type == 7 })?.payload, sps.count >= 4,
                let pps = units.first(where: { $0.type == 8 })?.payload
            else { return nil }
            return data.withUnsafeBytes { bytes in
                guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return nil }
                let pointers = [base + (sps.lowerBound - data.startIndex), base + (pps.lowerBound - data.startIndex)]
                var format: CMVideoFormatDescription?
                let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                guard status == noErr, let format else { return nil }
                let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                return .format(
                    profileIDC: Int(data[sps.lowerBound + 1]), levelIDC: Int(data[sps.lowerBound + 3]),
                    width: Int(dimensions.width), height: Int(dimensions.height))
            }
        }
    }
#endif

/// One producer and one ordered consumer belong to a single session run.
/// The encoder owns the finite input/output slots until the consumer acknowledges them.
actor DashVideoPipeline {
    private struct TickPlan {
        var deadline: Duration
        let profile: DashVideoProfile
        var missed = false

        func isOverdue(at now: Duration) -> Bool { now - deadline >= profile.interval }
    }

    private struct Run {
        let id: UUID
        let source: DashFrameSource
        let encoder: any DashVideoEncoding
        var epoch: UInt64
        var origin: Duration?
        var lastPresentationTime: Duration?
        var motion = DashVideoMotion()
        var pendingTick: TickPlan?
        var configuration: Data?
        var codecGeneration: DashCodecGeneration?
        var needsKeyFrame = true
        let recoveryLifetime: OSAllocatedUnfairLock<Bool>?
        #if DEBUG && os(iOS)
            var acceptance: AcceptanceVideoDiagnostics?
        #endif
    }

    private let destination: DashVideoDestination
    private let timing: DashTiming
    private let encoderFactory: DashVideoEncoderFactory
    private let stateChanged: @Sendable (DashVideoState) async -> Void
    private let sessionLifetime = OSAllocatedUnfairLock(initialState: true)
    private(set) var state: DashVideoState = .stopped
    private var run: Run?
    private var epoch: UInt64 = 0
    private var stopRevision: UInt64 = 0
    private var schedulerRevision: UInt64 = 0
    private var preparation: Task<Void, any Error>?
    private var producer: Task<Void, Never>?
    private var consumer: Task<Void, Never>?
    private var closing: Task<Void, Never>?

    #if DEBUG && os(iOS)
        private var acceptanceDiagnostics:
            (
                bind: @Sendable (UUID) -> Void,
                sink: @Sendable (UUID, AcceptanceVideoFact) -> Void
            )?

        /// Set before starting. The immutable per-run sink never follows a later generation.
        func setAcceptanceDiagnostics(
            bind: @escaping @Sendable (UUID) -> Void,
            sink: @escaping @Sendable (UUID, AcceptanceVideoFact) -> Void
        ) {
            acceptanceDiagnostics = (bind, sink)
        }
    #endif

    init(
        destination: DashVideoDestination,
        timing: DashTiming = .continuous,
        encoderFactory: @escaping DashVideoEncoderFactory = { DashVideoEncoder() },
        stateChanged: @escaping @Sendable (DashVideoState) async -> Void = { _ in }
    ) {
        self.destination = destination
        self.timing = timing
        self.encoderFactory = encoderFactory
        self.stateChanged = stateChanged
    }

    func start(source: DashFrameSource) async throws {
        try await start(source: source, stopRevision: stopRevision)
    }

    private func start(source: DashFrameSource, stopRevision request: UInt64) async throws {
        guard request == stopRevision else { throw CancellationError() }
        try Task.checkCancellation()
        if let closing {
            await closing.value
            try Task.checkCancellation()
            return try await start(source: source, stopRevision: request)
        }
        if let current = run {
            if current.source.id == source.id {
                if let preparation { try await waitForPreparation(preparation, id: current.id) }
                return
            }
            beginTeardown(failure: nil)
            await closing?.value
            return try await start(source: source, stopRevision: request)
        }
        epoch &+= 1
        let id = UUID()
        let recoveryLifetime = source.codecRecoveryAllowed.map { _ in OSAllocatedUnfairLock(initialState: true) }
        let recoveryAllowed: (@Sendable () -> Bool)?
        if let recoveryLifetime, let rideActive = source.codecRecoveryAllowed {
            recoveryAllowed = { [sessionLifetime] in
                sessionLifetime.withLock { $0 } && recoveryLifetime.withLock { $0 } && rideActive()
            }
        } else {
            recoveryAllowed = nil
        }
        let draw: @Sendable (CVPixelBuffer, Duration) throws -> Bool
        #if DEBUG && os(iOS)
            if let acceptanceDiagnostics {
                let sink = acceptanceDiagnostics.sink
                draw = { buffer, pts in
                    let drawn = try source.draw(buffer, pts)
                    if drawn { sink(id, .backgroundSample(.renderedFrame)) }
                    return drawn
                }
            } else {
                draw = source.draw
            }
        #else
            draw = source.draw
        #endif
        let frameSource = DashFrameSource(
            id: source.id, speed: source.speed, codecRecoveryAllowed: recoveryAllowed, schedule: source.schedule,
            sceneGeneration: source.sceneGeneration, draw: draw)
        let encoder = encoderFactory()
        run = Run(id: id, source: frameSource, encoder: encoder, epoch: epoch, recoveryLifetime: recoveryLifetime)
        #if DEBUG && os(iOS)
            if let acceptanceDiagnostics {
                acceptanceDiagnostics.bind(id)
                let sink = acceptanceDiagnostics.sink
                run?.acceptance = AcceptanceVideoDiagnostics(stream: id, sink: sink)
                (encoder as? DashVideoEncoder)?.setAcceptanceSink { sink(id, $0) }
            }
        #endif
        state = .preparing
        let task = Task { try await self.prepare(id: id) }
        preparation = task
        try await waitForPreparation(task, id: id)
    }

    private func waitForPreparation(_ task: Task<Void, any Error>, id: UUID) async throws {
        try await withTaskCancellationHandler {
            do {
                try await task.value
                try Task.checkCancellation()
            } catch {
                if run?.id == id { beginTeardown(failure: nil) }
                let pendingClose = closing
                await pendingClose?.value
                throw error
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func cancel(id: UUID) {
        guard run?.id == id else { return }
        beginTeardown(failure: nil)
    }

    private func prepare(id: UUID) async throws {
        guard let current = run, current.id == id else { throw CancellationError() }
        var stage = "encoderPrepare"
        do {
            await stateChanged(.preparing)
            try check(id: id)
            try await current.encoder.prepare()
            try check(id: id)
            if let schedule = current.source.schedule {
                stage = "frameSourceStart"
                try schedule.start()
            }
            stage = "projectionStart"
            try await destination.start()
            try check(id: id)
            let origin = timing.now()
            run?.origin = origin
            if let schedule = current.source.schedule, var active = run {
                active.pendingTick = planTick(for: &active, schedule: schedule, now: origin)
                run = active
            }
            #if DEBUG && os(iOS)
                run?.acceptance?.emit(.started)
            #endif
            state = .running
            await stateChanged(.running)
            try check(id: id)
            preparation = nil
            schedulerRevision &+= 1
            let revision = schedulerRevision
            producer = Task { await self.produce(id: id, revision: revision) }
            consumer = Task { await self.consume(id: id, encoder: current.encoder) }
        } catch {
            if run?.id == id {
                #if DEBUG && os(iOS)
                    if !(error is CancellationError) {
                        run?.acceptance?.emit(.diagnosticFailure(stage: stage, error: error))
                    }
                #endif
                beginTeardown(failure: error is CancellationError ? nil : error.localizedDescription)
            }
            throw error
        }
    }

    private func check(id: UUID) throws {
        try Task.checkCancellation()
        guard run?.id == id else { throw CancellationError() }
    }

    /// Closing a K1G owner is irreversible, even before its actor cleanup runs.
    nonisolated func invalidateSession() { sessionLifetime.withLock { $0 = false } }

    func stop() async {
        stopRevision &+= 1
        if run != nil { beginTeardown(failure: nil) }
        let pendingClose = closing
        await pendingClose?.value
    }

    /// Called while the connection's traffic gate is closed, before it is reopened.
    /// Old callbacks are discarded, but the same stream retains its PTS origin.
    func resume() async {
        guard run != nil else { return }
        epoch &+= 1
        run?.epoch = epoch
        run?.configuration = nil
        run?.needsKeyFrame = true
        #if DEBUG && os(iOS)
            run?.acceptance?.resume()
        #endif
        guard state == .running, preparation == nil else { return }
        schedulerRevision &+= 1
        let revision = schedulerRevision
        guard let id = run?.id else { return }
        let previous = producer
        previous?.cancel()
        await previous?.value
        guard run?.id == id, schedulerRevision == revision, state == .running else { return }
        if run?.source.schedule == nil {
            // A source without render lead can produce immediately on resume.
            if let current = run { accountMissedTicks(in: current, through: timing.now()) }
            run?.pendingTick = nil
        } else if run?.lastPresentationTime != nil {
            run?.pendingTick?.missed = true
        }
        producer = Task { await self.produce(id: id, revision: revision) }
    }

    private func planTick(for current: inout Run, schedule: DashFrameSchedule?, now: Duration) -> TickPlan {
        guard schedule != nil else {
            return current.pendingTick ?? TickPlan(deadline: now, profile: current.motion.profile)
        }
        if let pending = current.pendingTick, !pending.isOverdue(at: now) { return pending }
        let profile = current.motion.update(speed: current.source.speed(), now: now)
        let missed = accountMissedTicks(in: current, through: now)
        return TickPlan(deadline: now + profile.interval, profile: profile, missed: missed)
    }

    @discardableResult
    private func accountMissedTicks(
        in current: Run, through boundary: Duration, reservingLatest: Bool = false
    ) -> Bool {
        guard let tick = current.pendingTick, tick.deadline <= boundary else { return false }
        let count = Int((boundary - tick.deadline) / tick.profile.interval) + (reservingLatest ? 0 : 1)
        guard count > 0 else { return false }
        current.source.schedule?.reportSkippedTicks(count, profile: tick.profile)
        #if DEBUG && os(iOS)
            current.acceptance?.emit(
                .missedTicks(first: tick.deadline, profile: tick.profile, count: count, observed: boundary))
        #endif
        return true
    }

    private func produce(id: UUID, revision: UInt64) async {
        do {
            while var planned = run, planned.id == id, schedulerRevision == revision, !Task.isCancelled {
                let schedule = planned.source.schedule
                var tick = planTick(for: &planned, schedule: schedule, now: timing.now())
                planned.pendingTick = tick
                run = planned
                try await schedule?.prepare(timing, tick.deadline, tick.profile)
                let remaining = tick.deadline - timing.now()
                if remaining > .zero { try await timing.sleep(remaining) }
                try check(id: id)
                guard schedulerRevision == revision, var current = run,
                    let origin = current.origin
                else { return }
                let now = timing.now()
                let profile = current.motion.update(speed: current.source.speed(), now: now)
                if schedule != nil, tick.isOverdue(at: now) {
                    accountMissedTicks(in: current, through: now)
                    current.pendingTick = TickPlan(deadline: now + profile.interval, profile: profile, missed: true)
                    run = current
                    continue
                }
                let presentationTime = now - origin
                if let previous = current.lastPresentationTime, presentationTime < previous + .milliseconds(1) {
                    // RTP preserves milliseconds, not nanoseconds. Wait rather than
                    // fabricate PTS or submit two frames with the same wire timestamp.
                    tick.deadline = origin + previous + .milliseconds(1)
                    current.pendingTick = tick
                    run = current
                    continue
                }
                if schedule == nil, tick.isOverdue(at: now) {
                    accountMissedTicks(in: current, through: now, reservingLatest: true)
                }
                current.lastPresentationTime = presentationTime
                #if DEBUG && os(iOS)
                    current.acceptance?.emit(.backgroundSample(.frameTick, tickDelay: max(.zero, now - tick.deadline)))
                    current.acceptance?.request(profile, pts: presentationTime, now: now)
                #endif
                // The selected tick belongs to beginTick/finishTick even if submission is still in flight.
                let base = schedule == nil ? now : tick.deadline
                current.pendingTick = TickPlan(deadline: base + profile.interval, profile: profile)
                run = current
                let reserved: Bool
                do {
                    schedule?.beginTick(profile, tick.missed)
                    defer { finishTick(id: id, schedule: schedule) }
                    reserved = try await current.encoder.submit(
                        source: current.source, presentationTime: presentationTime,
                        profile: profile, epoch: current.epoch)
                }
                guard run?.id == id, schedulerRevision == revision else { return }
                #if DEBUG && os(iOS)
                    if run?.acceptance != nil { run?.acceptance?.submitted(reserved, now: timing.now()) }
                #else
                    _ = reserved
                #endif
            }
        } catch {
            guard ownsLiveRun(id), schedulerRevision == revision else { return }
            #if DEBUG && os(iOS)
                run?.acceptance?.emit(.diagnosticFailure(stage: "produce", error: error))
            #endif
            beginTeardown(failure: error.localizedDescription)
        }
    }

    private func finishTick(id: UUID, schedule: DashFrameSchedule?) {
        schedule?.finishTick()
        // Resume joins this producer before reading its plan, including when submission was cancelled.
        guard let current = run, current.id == id, let next = current.pendingTick else { return }
        let finished = timing.now()
        if accountMissedTicks(in: current, through: finished) {
            run?.pendingTick = TickPlan(deadline: finished + next.profile.interval, profile: next.profile, missed: true)
        }
    }

    private func consume(id: UUID, encoder: any DashVideoEncoding) async {
        do {
            for try await frame in encoder.output {
                do {
                    try await deliver(frame, id: id)
                } catch {
                    await encoder.acknowledge(frame.id)
                    throw error
                }
                await encoder.acknowledge(frame.id)
            }
            guard ownsLiveRun(id) else { return }
            #if DEBUG && os(iOS)
                run?.acceptance?.emit(.failure(stage: "consume", reason: "outputEnded", status: nil, operation: nil))
            #endif
            beginTeardown(failure: DashVideoError.invalidOutput("Поток энкодера завершён").localizedDescription)
        } catch {
            guard ownsLiveRun(id) else { return }
            #if DEBUG && os(iOS)
                run?.acceptance?.emit(.diagnosticFailure(stage: "consume", error: error))
            #endif
            beginTeardown(failure: error.localizedDescription)
        }
    }

    private func deliver(_ frame: DashEncodedFrame, id: UUID) async throws {
        guard canDeliver(frame, id: id) else { return }
        if run?.codecGeneration !== frame.codecGeneration {
            run?.codecGeneration = frame.codecGeneration
            run?.configuration = nil
            run?.needsKeyFrame = true
        }
        let needsKeyFrame = run?.needsKeyFrame == true && !frame.accessUnit.isKeyFrame
        #if DEBUG && os(iOS)
            if run?.acceptance != nil {
                let now = timing.now()
                if needsKeyFrame { run?.acceptance?.droppedDelivery(now: now) }
                run?.acceptance?.append(frame, now: now)
            }
        #endif
        // A discarded pre-resume output may be a reference frame. Resume delivery
        // only at a natural IDR; do not request a new GOP or send orphan P frames.
        if needsKeyFrame { return }
        if run?.configuration != frame.configuration {
            let configured = await destination.configure(frame.configuration)
            guard canDeliver(frame, id: id) else { return }
            guard configured else { throw DashVideoError.destinationUnavailable }
            run?.configuration = frame.configuration
        }
        let accessUnit = EncodedAccessUnit(
            annexB: frame.accessUnit.annexB, presentationTime: frame.accessUnit.presentationTime,
            isKeyFrame: frame.accessUnit.isKeyFrame, codecGeneration: frame.codecGeneration)
        let result = await destination.enqueue(accessUnit)
        guard canDeliver(frame, id: id) else { return }
        switch result {
        case .accepted: run?.needsKeyFrame = false
        case .queueFull:
            #if DEBUG && os(iOS)
                if run?.acceptance != nil { run?.acceptance?.droppedDelivery(now: timing.now()) }
            #endif
            break
        case .closed, .notReady, .notProjecting: throw DashVideoError.destinationUnavailable
        }
    }

    private func canDeliver(_ frame: DashEncodedFrame, id: UUID) -> Bool {
        run?.epoch == frame.epoch && state == .running && ownsLiveRun(id) && frame.codecGeneration?.isValid != false
    }

    private func ownsLiveRun(_ id: UUID) -> Bool {
        run?.id == id && !Task.isCancelled && sessionLifetime.withLock { $0 }
            && run?.source.codecRecoveryAllowed?() != false
    }

    /// Invalidate synchronously, then finish from an independent cleanup task. A failing
    /// producer/consumer must return rather than await the cleanup that joins that task.
    private func beginTeardown(failure: String?) {
        guard let current = run else { return }
        accountMissedTicks(in: current, through: timing.now())
        #if DEBUG && os(iOS)
            if var acceptance = current.acceptance { acceptance.flush() }
        #endif
        current.recoveryLifetime?.withLock { $0 = false }
        current.codecGeneration?.invalidate()
        run = nil
        epoch &+= 1
        schedulerRevision &+= 1
        let preparing = preparation
        let producing = producer
        let consuming = consumer
        preparation = nil
        producer = nil
        consumer = nil
        preparing?.cancel()
        producing?.cancel()
        consuming?.cancel()
        state = .stopping
        closing = Task {
            await self.stateChanged(.stopping)
            // Stop first: K1G stop must interrupt a still-pending projection start.
            await self.destination.stop()
            await current.encoder.close()
            _ = await preparing?.result
            await producing?.value
            await consuming?.value
            if preparing != nil { await self.destination.stop() }
            let sourceFailure: String?
            do {
                try await current.source.schedule?.stop()
                sourceFailure = nil
            } catch {
                sourceFailure = error.localizedDescription
            }
            #if DEBUG && os(iOS)
                (current.encoder as? DashVideoEncoder)?.setAcceptanceSink(nil)
                current.acceptance?.emit(.ended(failed: failure != nil || sourceFailure != nil))
            #endif
            await self.finishedTeardown(failure: failure ?? sourceFailure)
        }
    }

    private func finishedTeardown(failure: String?) async {
        closing = nil
        state = failure.map(DashVideoState.failed) ?? .stopped
        await stateChanged(state)
    }
}
