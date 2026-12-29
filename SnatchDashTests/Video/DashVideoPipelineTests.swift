import Foundation
import Testing
import os
#if DEBUG && os(iOS)
    import CoreMedia
    import VideoToolbox
#endif

@testable import SnatchDash

@Suite(.timeLimit(.minutes(1)))
struct DashVideoPipelineTests {
    private func source() -> DashFrameSource { DashFrameSource { _, _ in true } }

    @Test func delayedResultsKeepSubmissionPTSAndQueueFullDoesNotRetry() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination(results: [.queueFull, .accepted, .accepted])
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var acknowledgements = encoder.acknowledgements.makeAsyncIterator()
        try await pipeline.start(source: source())
        let first = try #require(await submissions.next())
        #expect(await sleeps.next() == .milliseconds(500))
        clock.advance(.milliseconds(500))
        let second = try #require(await submissions.next())
        #expect(await sleeps.next() == .milliseconds(500))
        clock.advance(.milliseconds(500))
        let dropped = try #require(await submissions.next())
        #expect(!dropped.accepted)
        #expect(await sleeps.next() == .milliseconds(500))
        let initialConfig = Data([0x67, 1, 0x68, 1])
        let changedConfig = Data([0x67, 2, 0x68, 2])
        await encoder.emit(first, configuration: initialConfig)
        #expect(await acknowledgements.next() == first.id)
        clock.advance(.milliseconds(500))
        let fourth = try #require(await submissions.next())
        #expect(fourth.accepted)
        await encoder.emit(second, configuration: changedConfig)
        #expect(await acknowledgements.next() == second.id)
        await encoder.emit(fourth, configuration: changedConfig)
        #expect(await acknowledgements.next() == fourth.id)
        #expect(first.presentationTime == .zero)
        #expect(second.presentationTime == .milliseconds(500))
        #expect(fourth.presentationTime == .milliseconds(1500))
        #expect(
            await sink.deliveries == [
                .configuration(initialConfig), .frame(.zero, .queueFull),
                .configuration(changedConfig), .frame(.milliseconds(500), .accepted),
                .frame(.milliseconds(1500), .accepted),
            ])
        await pipeline.stop()
    }

    @Test func concurrentStartsForSamePreparingSourceShareOneRun() async throws {
        let encoder = PipelineTestEncoder(blockPreparation: true)
        let unused = PipelineTestEncoder()
        let sequence = PipelineTestEncoderSequence([encoder, unused])
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: ConnectionTestClock().timing,
            encoderFactory: { sequence.next() })
        var preparations = encoder.preparations.makeAsyncIterator()
        var submissions = encoder.submissions.makeAsyncIterator()
        let frameSource = source()
        let first = Task { try await pipeline.start(source: frameSource) }
        #expect(await preparations.next() != nil)
        let second = Task { try await pipeline.start(source: frameSource) }
        await encoder.releasePreparation()
        try await first.value
        try await second.value
        #expect(await submissions.next()?.presentationTime == .zero)
        #expect(await unused.attempts.isEmpty)
        #expect(await pipeline.state == .running)
        await pipeline.stop()
    }

    @Test func repeatedStartKeepsOneTimelineAndMotionChangesProfileTogether() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let speed = OSAllocatedUnfairLock(initialState: 0.0)
        let frameSource = DashFrameSource(speed: { speed.withLock { $0 } }) { _, _ in true }
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var acknowledgements = encoder.acknowledgements.makeAsyncIterator()
        try await pipeline.start(source: frameSource)
        let idle = try #require(await submissions.next())
        #expect(idle.profile == .idle)
        #expect(await sleeps.next() == .milliseconds(500))
        try await pipeline.start(source: frameSource)
        speed.withLock { $0 = 1 }
        clock.advance(.milliseconds(500))
        let moving = try #require(await submissions.next())
        #expect(moving.presentationTime == .milliseconds(500))
        #expect(moving.profile.fps == 4)
        #expect(moving.profile.bitrate == 200_000)
        #expect(await sleeps.next() == .milliseconds(250))
        await encoder.emit(idle, configuration: Data([1]))
        #expect(await acknowledgements.next() == idle.id)
        speed.withLock { $0 = 0 }
        clock.advance(.milliseconds(250))
        let dwelling = try #require(await submissions.next())
        #expect(dwelling.profile == .moving)
        await pipeline.stop()
    }

    @Test func scheduledSourceReceivesFutureDeadlinesAcrossMotionAndLateWake() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let speed = OSAllocatedUnfairLock(initialState: 0.0)
        let requests = AsyncStream<(Duration, DashVideoProfile)>.makeStream()
        let selections = AsyncStream<Bool>.makeStream()
        let skipped = OSAllocatedUnfairLock(initialState: [Int]())
        let schedule = DashFrameSchedule(
            start: {},
            prepare: { _, deadline, profile in requests.continuation.yield((deadline, profile)) },
            beginTick: { _, missed in selections.continuation.yield(missed) },
            finishTick: {}, stop: {},
            skipTicks: { _, count in skipped.withLock { $0.append(count) } })
        let source = DashFrameSource(speed: { speed.withLock { $0 } }, schedule: schedule) { _, _ in true }
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var preparing = requests.stream.makeAsyncIterator()
        var selecting = selections.stream.makeAsyncIterator()
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        let origin = clock.timing.now()

        try await pipeline.start(source: source)
        let initial = try #require(await preparing.next())
        #expect(initial.0 - origin == .milliseconds(500))
        #expect(initial.1 == .idle)
        #expect(await sleeps.next() == .milliseconds(500))
        clock.advance(.milliseconds(500))
        let first = try #require(await submissions.next())
        #expect(first.presentationTime == .milliseconds(500))
        #expect(await selecting.next() == false)

        let next = try #require(await preparing.next())
        #expect(next.0 - origin == .seconds(1))
        #expect(await sleeps.next() == .milliseconds(500))
        speed.withLock { $0 = 1 }
        clock.advance(.milliseconds(1500))

        let resumed = try #require(await preparing.next())
        #expect(resumed.0 - origin == .milliseconds(2250))
        #expect(resumed.1 == .moving)
        #expect(await sleeps.next() == .milliseconds(250))
        #expect(await encoder.attempts.map(\.presentationTime) == [.milliseconds(500)])
        clock.advance(.milliseconds(250))
        let moving = try #require(await submissions.next())
        #expect(moving.profile == .moving)
        #expect(moving.presentationTime == .milliseconds(2250))
        #expect(await selecting.next() == true)
        let following = try #require(await preparing.next())
        #expect(following.0 - origin == .milliseconds(2500))
        #expect(following.1 == .moving)
        #expect(skipped.withLock { $0 } == [3])
        await pipeline.stop()
    }

    enum ScheduledWake: CaseIterable, Sendable { case jitter, startsIdle, overdue }

    @Test(arguments: ScheduledWake.allCases)
    func scheduledLateWakePreservesCadenceUntilAFullIntervalIsMissed(_ wake: ScheduledWake) async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let speed = OSAllocatedUnfairLock(initialState: wake == .startsIdle ? 0.0 : 1.0)
        let requests = AsyncStream<(Duration, DashVideoProfile)>.makeStream()
        let skipped = OSAllocatedUnfairLock(initialState: [Int]())
        let schedule = DashFrameSchedule(
            start: {},
            prepare: { _, deadline, profile in requests.continuation.yield((deadline, profile)) },
            beginTick: { _, _ in }, finishTick: {}, stop: {},
            skipTicks: { _, count in skipped.withLock { $0.append(count) } })
        let source = DashFrameSource(speed: { speed.withLock { $0 } }, schedule: schedule) { _, _ in true }
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var preparing = requests.stream.makeAsyncIterator()
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        try await pipeline.start(source: source)

        let initialDeadline: Duration = .milliseconds(wake == .startsIdle ? 500 : 250)
        let initial = try #require(await preparing.next())
        try #require(initial.0 == initialDeadline)
        #expect(initial.1 == (wake == .startsIdle ? .idle : .moving))
        try #require(await sleeps.next() == initialDeadline)
        speed.withLock { $0 = 1 }
        switch wake {
        case .jitter: clock.advance(.milliseconds(350))
        case .startsIdle: clock.advance(.milliseconds(510))
        case .overdue: clock.advance(.milliseconds(500))
        }
        if wake == .overdue {
            let next = try #require(await preparing.next())
            try #require(next.0 == .milliseconds(750))
            try #require(await sleeps.next() == .milliseconds(250))
            #expect(await encoder.attempts.isEmpty)
            #expect(skipped.withLock { $0 } == [2])
        } else {
            let presentations = wake == .jitter ? [350, 600, 850] : [510]
            let deadlines = wake == .jitter ? [500, 750, 1000] : [750]
            for (index, (pts, deadline)) in zip(presentations, deadlines).enumerated() {
                let frame = try #require(await submissions.next())
                #expect(frame.presentationTime == .milliseconds(pts) && frame.accepted)
                #expect(frame.profile == .moving)
                if index == 0 { await encoder.acknowledge(frame.id) }
                let next = try #require(await preparing.next())
                try #require(next.0 == .milliseconds(deadline))
                #expect(next.1 == .moving)
                try #require(await sleeps.next() == .milliseconds(deadline - pts))
                if index + 1 < presentations.count { clock.advance(.milliseconds(250)) }
            }
            #expect(skipped.withLock { $0 }.isEmpty)
        }
        await pipeline.stop()
    }

    @Test(arguments: [false, true])
    func overdueMovingPlanCountsOriginalCadenceOnce(resume: Bool) async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let speed = OSAllocatedUnfairLock(initialState: 1.0)
        let skipped = OSAllocatedUnfairLock(initialState: [(DashVideoProfile, Int)]())
        let ticks = AsyncStream<Bool>.makeStream()
        let schedule = DashFrameSchedule(
            start: {}, prepare: { _, _, _ in },
            beginTick: { _, missed in ticks.continuation.yield(missed) },
            finishTick: {}, stop: {},
            skipTicks: { profile, count in skipped.withLock { $0.append((profile, count)) } })
        let source = DashFrameSource(speed: { speed.withLock { $0 } }, schedule: schedule) { _, _ in true }
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var selecting = ticks.stream.makeAsyncIterator()
        try await pipeline.start(source: source)

        for tick in 1...8 {
            try #require(await sleeps.next() == .milliseconds(250))
            clock.advance(.milliseconds(250))
            let submission = try #require(await submissions.next())
            #expect(submission.presentationTime == .milliseconds(tick * 250))
            #expect(submission.profile == .moving)
            #expect(await selecting.next() == false)
        }
        try #require(await sleeps.next() == .milliseconds(250))
        speed.withLock { $0 = 0 }

        // At 2.55s the 2.25s wake is 300ms late: overdue at 4fps, not at the new 2fps.
        if resume {
            clock.jumpWithoutWaking(.milliseconds(550))
            await pipeline.resume()
        } else {
            clock.advance(.milliseconds(550))
        }
        try #require(await sleeps.next() == .milliseconds(500))
        #expect(await encoder.attempts.last?.presentationTime == .seconds(2))
        if resume {
            // Replacing the producer again must keep the new deadline, without recounting old ticks.
            clock.jumpWithoutWaking(.milliseconds(25))
            await pipeline.resume()
            let remaining = try #require(await sleeps.next())
            #expect(remaining == .milliseconds(475))
            clock.advance(remaining)
        } else {
            clock.advance(.milliseconds(500))
        }
        let submission = try #require(await submissions.next())
        #expect(submission.presentationTime == .milliseconds(3050))
        #expect(submission.profile == .idle)
        #expect(await selecting.next() == true)
        #expect(skipped.withLock { $0.map(\.0) } == [.moving])
        #expect(skipped.withLock { $0.map(\.1) } == [2])
        await pipeline.stop()
    }

    enum StopPoint: CaseIterable, Sendable { case prepare, sleep, submit }

    @Test(arguments: StopPoint.allCases)
    func stopCountsOnlyUnreservedDeadlinesThroughTheStopInstant(_ point: StopPoint) async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder(blockSubmission: point == .submit)
        let sink = PipelineTestDestination()
        let skipped = OSAllocatedUnfairLock(initialState: [Int]())
        #if DEBUG && os(iOS)
            let facts = OSAllocatedUnfairLock(initialState: [AcceptanceVideoFact]())
        #endif
        let schedule = DashFrameSchedule(
            start: {},
            prepare: { timing, _, _ in
                if point == .prepare { try await timing.sleep(.seconds(5)) }
            },
            beginTick: { _, _ in }, finishTick: {}, stop: {},
            skipTicks: { _, count in skipped.withLock { $0.append(count) } })
        let source = DashFrameSource(speed: { 1 }, schedule: schedule) { _, _ in true }
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        #if DEBUG && os(iOS)
            await pipeline.setAcceptanceDiagnostics(bind: { _ in }) { _, fact in facts.withLock { $0.append(fact) } }
        #endif
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        try await pipeline.start(source: source)
        try #require(await sleeps.next() == (point == .prepare ? .seconds(5) : .milliseconds(250)))
        if point == .submit {
            clock.advance(.milliseconds(250))
            _ = try #require(await submissions.next())
        }
        clock.jumpWithoutWaking(point == .submit ? .milliseconds(750) : .seconds(1))
        await pipeline.stop()
        clock.advance(.seconds(5))
        let submitted = point == .submit ? 1 : 0
        #expect(await encoder.attempts.count == submitted)
        #expect(skipped.withLock { $0 } == [4 - submitted])
        #if DEBUG && os(iOS)
            let videoFacts = facts.withLock { $0 }
            let batches = videoFacts.filter { if case .missedTicks = $0 { true } else { false } }
            let batch = try #require(batches.first)
            guard case .missedTicks(let first, let profile, let count, let observed) = batch else { return }
            #expect(batches.count == 1)
            #expect(first == .milliseconds((submitted + 1) * 250))
            #expect(profile == .moving)
            #expect(count == 4 - submitted)
            #expect(observed == .seconds(1))
            #expect(
                videoFacts.filter { if case .backgroundSample(.frameTick, _) = $0 { true } else { false } }.count
                    == submitted)
        #endif
    }

    @Test func initialMotionTransitionSurvivesUntilTheFirstTick() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let speed = OSAllocatedUnfairLock(initialState: 1.0)
        let schedule = DashFrameSchedule(
            start: {}, prepare: { _, _, _ in }, beginTick: { _, _ in }, finishTick: {}, stop: {})
        let source = DashFrameSource(speed: { speed.withLock { $0 } }, schedule: schedule) { _, _ in true }
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var sleeps = clock.sleeps.makeAsyncIterator()
        var submissions = encoder.submissions.makeAsyncIterator()
        try await pipeline.start(source: source)
        for tick in 1...8 {
            try #require(await sleeps.next() == .milliseconds(250))
            speed.withLock { $0 = tick == 1 ? 0.7 : 0.4 }
            clock.advance(.milliseconds(250))
            let frame = try #require(await submissions.next())
            #expect(frame.profile == (tick == 8 ? .idle : .moving))
        }
        await pipeline.stop()
    }

    @Test func slowSubmissionSkipsMissedTicksInsteadOfCatchingUp() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder(blockSubmission: true)
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        try await pipeline.start(source: source())
        let first = try #require(await submissions.next())
        clock.jumpWithoutWaking(.seconds(5))
        await encoder.releaseSubmission()
        #expect(await sleeps.next() == .milliseconds(500))
        #expect(await encoder.attempts == [first])
        clock.advance(.milliseconds(500))
        let next = try #require(await submissions.next())
        #expect(next.presentationTime == .milliseconds(5500))
        #expect(next.profile == .idle)
        await pipeline.stop()
    }

    @Test func immediateResumeWaitsForDistinctWireMillisecond() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        try await pipeline.start(source: source())
        let first = try #require(await submissions.next())
        #expect(await sleeps.next() == .milliseconds(500))
        await pipeline.resume()
        #expect(await sleeps.next() == .milliseconds(1))
        #expect(await encoder.attempts == [first])
        clock.advance(.milliseconds(1))
        let resumed = try #require(await submissions.next())
        #expect(resumed.presentationTime == .milliseconds(1))
        #expect(resumed.epoch != first.epoch)
        await pipeline.stop()
    }

    @Test(arguments: [false, true])
    func controlResumeReportsElapsedDeadlinesBeforeNewEpochFrame(blockSubmission: Bool) async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder(blockSubmission: blockSubmission)
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        #if DEBUG && os(iOS)
            let facts = OSAllocatedUnfairLock(initialState: [AcceptanceVideoFact]())
            await pipeline.setAcceptanceDiagnostics(bind: { _ in }) { _, fact in facts.withLock { $0.append(fact) } }
        #endif
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        try await pipeline.start(source: source())
        let first = try #require(await submissions.next())
        #expect(first.presentationTime == .zero)
        if !blockSubmission { try #require(await sleeps.next() == .milliseconds(500)) }

        clock.jumpWithoutWaking(.seconds(1))
        if blockSubmission {
            let resume = Task { await pipeline.resume() }
            await encoder.releaseSubmission()
            await resume.value
        } else {
            await pipeline.resume()
        }
        let resumed = try #require(await submissions.next())
        #expect(resumed.presentationTime == .seconds(1) && resumed.accepted)
        #expect(resumed.epoch != first.epoch)
        if !blockSubmission {
            await encoder.acknowledge(first.id)
            try #require(await sleeps.next() == .milliseconds(500))
            await pipeline.resume()
            try #require(await sleeps.next() == .milliseconds(1))
            #expect(await encoder.attempts == [first, resumed])
            clock.advance(.milliseconds(1))
            let next = try #require(await submissions.next())
            #expect(next.presentationTime == .milliseconds(1001) && next.accepted)
            #expect(next.epoch != resumed.epoch)
        }

        #if DEBUG && os(iOS)
            let log = facts.withLock { $0 }
            let batches = log.indices.filter { if case .missedTicks = log[$0] { true } else { false } }
            let frames = log.indices.filter {
                if case .backgroundSample(.frameTick, _) = log[$0] { true } else { false }
            }
            try #require(batches.count == 1 && frames.count == (blockSubmission ? 2 : 3))
            let batch = batches[0]
            #expect(frames[0] < batch && batch < frames[1])
            if case .missedTicks(let deadline, let profile, let count, let observed) = log[batch] {
                #expect(deadline == .milliseconds(500))
                #expect(profile == .idle && count == 2)
                #expect(observed == .seconds(1))
            }
        #endif
        await pipeline.stop()
    }

    #if DEBUG && os(iOS)
        @Test(arguments: [(999, 0), (1000, 1), (1550, 2)])
        func controlLateWakeReportsMissesBeforeResume(_ scenario: (Int, Int)) async throws {
            let (wakeMs, skipped) = scenario
            let wake = Duration.milliseconds(wakeMs)
            let clock = ConnectionTestClock()
            let encoder = PipelineTestEncoder()
            let sink = PipelineTestDestination()
            let pipeline = DashVideoPipeline(
                destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
            let facts = OSAllocatedUnfairLock(initialState: [AcceptanceVideoFact]())
            await pipeline.setAcceptanceDiagnostics(bind: { _ in }) { _, fact in facts.withLock { $0.append(fact) } }

            var submissions = encoder.submissions.makeAsyncIterator()
            var sleeps = clock.sleeps.makeAsyncIterator()
            try await pipeline.start(source: source())
            let first = try #require(await submissions.next())
            #expect(first.presentationTime == .zero && first.accepted)
            try #require(await sleeps.next() == .milliseconds(500))

            clock.advance(wake)
            let late = try #require(await submissions.next())
            #expect(late.presentationTime == wake && late.accepted)
            #expect(late.epoch == first.epoch)

            let log = facts.withLock { $0 }
            let batches = log.indices.filter { if case .missedTicks = log[$0] { true } else { false } }
            let frames = log.indices.filter {
                if case .backgroundSample(.frameTick, _) = log[$0] { true } else { false }
            }
            #expect(frames.count == 2)
            #expect(batches.count == (skipped > 0 ? 1 : 0))
            if skipped > 0, let batch = batches.first, frames.count == 2,
                case .missedTicks(let deadline, let profile, let count, let observed) = log[batch]
            {
                #expect(frames[0] < batch && batch < frames[1])
                #expect(deadline == .milliseconds(500))
                #expect(profile == .idle && count == skipped)
                #expect(observed == wake)
            }

            await encoder.acknowledge(first.id)
            try #require(await sleeps.next() == .milliseconds(500))
            await pipeline.resume()
            try #require(await sleeps.next() == .milliseconds(1))
            clock.advance(.milliseconds(1))
            let resumed = try #require(await submissions.next())
            #expect(resumed.presentationTime == wake + .milliseconds(1) && resumed.accepted)
            #expect(resumed.epoch != late.epoch)
            let finalBatchCount = facts.withLock {
                $0.count { if case .missedTicks = $0 { true } else { false } }
            }
            #expect(finalBatchCount == batches.count)
            await pipeline.stop()
        }
    #endif

    @Test func resumeWaitsForNaturalKeyFrameAfterDiscardingReferenceOutput() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var acknowledgements = encoder.acknowledgements.makeAsyncIterator()
        try await pipeline.start(source: source())
        let first = try #require(await submissions.next())
        await encoder.emit(first, configuration: Data([1]))
        #expect(await acknowledgements.next() == first.id)
        #expect(await sleeps.next() == .milliseconds(500))
        clock.advance(.milliseconds(500))
        let old = try #require(await submissions.next())
        #expect(await sleeps.next() == .milliseconds(500))
        clock.jumpWithoutWaking(.seconds(10))
        await pipeline.resume()
        let predicted = try #require(await submissions.next())
        #expect(await sleeps.next() == .milliseconds(500))
        await encoder.emit(old, configuration: Data([1]), isKeyFrame: false)
        #expect(await acknowledgements.next() == old.id)
        await encoder.emit(predicted, configuration: Data([2]), isKeyFrame: false)
        #expect(await acknowledgements.next() == predicted.id)
        #expect(await sink.deliveries == [.configuration(Data([1])), .frame(.zero, .accepted)])
        clock.advance(.milliseconds(500))
        let keyFrame = try #require(await submissions.next())
        await encoder.emit(keyFrame, configuration: Data([2]))
        #expect(await acknowledgements.next() == keyFrame.id)
        #expect(
            await sink.deliveries == [
                .configuration(Data([1])), .frame(.zero, .accepted),
                .configuration(Data([2])), .frame(.seconds(11), .accepted),
            ])
        await pipeline.stop()
    }

    @Test func resumeDiscardsOldEpochAndPreservesTimeline() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var acknowledgements = encoder.acknowledgements.makeAsyncIterator()
        try await pipeline.start(source: source())
        let old = try #require(await submissions.next())
        #expect(await sleeps.next() == .milliseconds(500))
        clock.jumpWithoutWaking(.seconds(100))
        await pipeline.resume()
        let resumed = try #require(await submissions.next())
        #expect(resumed.epoch != old.epoch)
        #expect(resumed.presentationTime == .seconds(100))
        await encoder.emit(old, configuration: Data([1]))
        #expect(await acknowledgements.next() == old.id)
        #expect(await sink.deliveries.isEmpty)
        await encoder.emit(resumed, configuration: Data([2]))
        #expect(await acknowledgements.next() == resumed.id)
        #expect(
            await sink.deliveries == [
                .configuration(Data([2])), .frame(.seconds(100), .accepted),
            ])
        #expect(await sleeps.next() == .milliseconds(500))
        clock.advance(.milliseconds(500))
        let next = try #require(await submissions.next())
        #expect(next.presentationTime == .milliseconds(100_500))
        await pipeline.stop()
    }

    #if DEBUG && os(iOS)
        @Test func synchronousCodecReplacementCountsOneEncoderDrop() async throws {
            let clock = ConnectionTestClock()
            let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, _, callback in
                if CMTimeCompare(timestamp, CMTime(value: 1, timescale: 2)) == 0 { return kVTInvalidSessionErr }
                guard let sample = try? AVCFixture.sample(timestamp: timestamp) else { return kVTParameterErr }
                callback(noErr, [], sample)
                return noErr
            })
            let frames = AsyncStream<EncodedAccessUnit>.makeStream()
            let destination = DashVideoDestination(
                start: {}, stop: { frames.continuation.finish() }, configure: { _ in true },
                enqueue: { frame in
                    frames.continuation.yield(frame)
                    return .accepted
                })
            let pipeline = DashVideoPipeline(
                destination: destination, timing: clock.timing, encoderFactory: { encoder })
            let samples = OSAllocatedUnfairLock<[AcceptanceVideoFact.Sample]>(initialState: [])
            await pipeline.setAcceptanceDiagnostics(bind: { _ in }) { _, fact in
                if case .sample(let sample) = fact { samples.withLock { $0.append(sample) } }
            }
            var output = frames.stream.makeAsyncIterator()
            var sleeps = clock.sleeps.makeAsyncIterator()

            try await pipeline.start(source: DashFrameSource(codecRecoveryAllowed: { true }) { _, _ in true })
            let first = await output.next()
            #expect(await sleeps.next() == .milliseconds(500))
            clock.advance(.milliseconds(500))
            #expect(await sleeps.next() == .milliseconds(500))
            clock.advance(.milliseconds(500))
            let replacement = await output.next()
            await pipeline.stop()

            #expect(first?.presentationTime == .zero && first?.isKeyFrame == true)
            #expect(replacement?.presentationTime == .seconds(1) && replacement?.isKeyFrame == true)
            let sample = try #require(samples.withLock { $0.first })
            #expect(sample.accessUnits == 2 && sample.idrCount == 2)
            #expect(sample.encoderDrops == 1)
            #expect(sample.submissionDrops == 0)
            #expect(sample.deliveryDrops == 0)
        }

        @Test func encoderAuditContinuesDuringBlockedDestinationConfiguration() async throws {
            let clock = ConnectionTestClock()
            let encoder = DashVideoEncoder(encodeFrame: { _, _, timestamp, _, _, callback in
                if let sample = try? AVCFixture.sample(timestamp: timestamp) { callback(noErr, [], sample) }
                return noErr
            })
            let destination = PipelineTestDestination(blockConfiguration: true)
            let pipeline = DashVideoPipeline(
                destination: destination.destination, timing: clock.timing, encoderFactory: { encoder })
            let count = OSAllocatedUnfairLock(initialState: 0)
            await pipeline.setAcceptanceDiagnostics(bind: { _ in }) { _, fact in
                if case .backgroundSample(.encodedAU, _) = fact { count.withLock { $0 += 1 } }
            }
            var configurations = destination.configurations.makeAsyncIterator()
            var sleeps = clock.sleeps.makeAsyncIterator()
            try await pipeline.start(source: source())

            #expect(await configurations.next() != nil)
            #expect(await sleeps.next() == .milliseconds(500))
            #expect(count.withLock { $0 } == 1)
            clock.advance(.milliseconds(500))
            #expect(await sleeps.next() == .milliseconds(500))
            await encoder.acknowledge(0)
            #expect(count.withLock { $0 } == 2)
            #expect(await destination.deliveries.count == 1)
            await pipeline.stop()
        }
    #endif

    @Test(arguments: [false, true])
    func invalidationDuringConfigurationCannotPublishOldAccessUnit(stop: Bool) async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination(blockConfiguration: true)
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var configurations = sink.configurations.makeAsyncIterator()
        var acknowledgements = encoder.acknowledgements.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        try await pipeline.start(source: source())
        let old = try #require(await submissions.next())
        #expect(await sleeps.next() == .milliseconds(500))
        await encoder.emit(old, configuration: Data([1]))
        #expect(await configurations.next() == Data([1]))
        if stop {
            await pipeline.stop()
            #expect(await sink.deliveries == [.configuration(Data([1]))])
            #expect(await encoder.isClosed)
        } else {
            clock.jumpWithoutWaking(.seconds(10))
            await pipeline.resume()
            let fresh = try #require(await submissions.next())
            #expect(await sleeps.next() == .milliseconds(500))
            await encoder.emit(fresh, configuration: Data([2]), isKeyFrame: false)
            await sink.releaseConfiguration()
            #expect(await acknowledgements.next() == old.id)
            #expect(await acknowledgements.next() == fresh.id)
            #expect(await sink.deliveries == [.configuration(Data([1]))])
            clock.advance(.milliseconds(500))
            let keyFrame = try #require(await submissions.next())
            await encoder.emit(keyFrame, configuration: Data([2]))
            #expect(await acknowledgements.next() == keyFrame.id)
            #expect(
                await sink.deliveries == [
                    .configuration(Data([1])), .configuration(Data([2])),
                    .frame(.milliseconds(10_500), .accepted),
                ])
            await pipeline.stop()
        }
    }

    @Test(arguments: [false, true])
    func stopInterruptsPartialStartAndAllowsFreshRun(blockDestination: Bool) async throws {
        let old = PipelineTestEncoder(blockPreparation: !blockDestination)
        let replacement = PipelineTestEncoder()
        let sequence = PipelineTestEncoderSequence([old, replacement])
        let sink = PipelineTestDestination(blockStart: blockDestination)
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: ConnectionTestClock().timing,
            encoderFactory: { sequence.next() })
        var preparation = old.preparations.makeAsyncIterator()
        var starts = sink.starts.makeAsyncIterator()
        var submissions = replacement.submissions.makeAsyncIterator()
        let frameSource = source()
        let starting = Task { try await pipeline.start(source: frameSource) }
        if blockDestination {
            #expect(await starts.next() != nil)
        } else {
            #expect(await preparation.next() != nil)
        }
        await pipeline.stop()
        do {
            try await starting.value
            Issue.record("A stopped preparation must not report a successful start")
        } catch is CancellationError {
            // Expected: teardown invalidated the partially acquired run.
        }
        #expect(await pipeline.state == .stopped)
        #expect(await sink.deliveries.isEmpty)
        #expect(await old.isClosed)
        try await pipeline.start(source: frameSource)
        let fresh = try #require(await submissions.next())
        #expect(fresh.presentationTime == .zero)
        #expect(await pipeline.state == .running)
        await pipeline.stop()
    }

    @Test func cancellingCallerCleansPendingPreparationWithoutExplicitStop() async throws {
        let encoder = PipelineTestEncoder(blockPreparation: true)
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(destination: sink.destination, encoderFactory: { encoder })
        var preparations = encoder.preparations.makeAsyncIterator()
        let frameSource = source()
        let starting = Task { try await pipeline.start(source: frameSource) }
        #expect(await preparations.next() != nil)
        starting.cancel()
        do {
            try await starting.value
            Issue.record("Cancellation must reach the start caller")
        } catch is CancellationError {
            // The cancellation handler owns cleanup even though this caller is cancelled.
        }
        #expect(await encoder.isClosed)
        #expect(await pipeline.state == .stopped)
        #expect(await sink.deliveries.isEmpty)
    }

    @Test func cancelledStopCallerStillJoinsAllOwnedWork() async throws {
        let encoder = PipelineTestEncoder(blockSubmission: true)
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(destination: sink.destination, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        try await pipeline.start(source: source())
        _ = try #require(await submissions.next())
        let stopping = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await pipeline.stop()
        }
        await stopping.value
        #expect(await encoder.isClosed)
        #expect(await sink.isStopped)
        #expect(await sink.deliveries.isEmpty)
        #expect(await pipeline.state == .stopped)
    }

    @Test(arguments: [K1GProjectionEnqueueResult.closed, .notReady, .notProjecting])
    func destinationRejectionStopsProducer(result: K1GProjectionEnqueueResult) async throws {
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination(results: [result])
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: ConnectionTestClock().timing,
            encoderFactory: { encoder }, stateChanged: { await sink.record($0) })
        var submissions = encoder.submissions.makeAsyncIterator()
        var states = sink.states.makeAsyncIterator()
        var acknowledgements = encoder.acknowledgements.makeAsyncIterator()
        try await pipeline.start(source: source())
        let frame = try #require(await submissions.next())
        await encoder.emit(frame, configuration: Data([1]))
        #expect(await acknowledgements.next() == frame.id)
        while let state = await states.next() {
            if case .failed = state { break }
        }
        #expect(await encoder.isClosed)
        #expect(await sink.isStopped)
        #expect(await sink.deliveries == [.configuration(Data([1])), .frame(.zero, result)])
        await pipeline.stop()
    }

    @Test func failedConfigurationNeverPublishesItsAccessUnit() async throws {
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination(configurationAccepted: false)
        let pipeline = DashVideoPipeline(
            destination: sink.destination, encoderFactory: { encoder },
            stateChanged: { await sink.record($0) })
        var submissions = encoder.submissions.makeAsyncIterator()
        var states = sink.states.makeAsyncIterator()
        try await pipeline.start(source: source())
        let frame = try #require(await submissions.next())
        await encoder.emit(frame, configuration: Data([9]))
        while let state = await states.next() {
            if case .failed = state { break }
        }
        #expect(await sink.deliveries == [.configuration(Data([9]))])
        #expect(await encoder.isClosed)
        await pipeline.stop()
    }

    @Test func codecReplacementReconfiguresBeforeIDREvenWithIdenticalParameters() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var acknowledgements = encoder.acknowledgements.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        let old = DashCodecGeneration()
        let fresh = DashCodecGeneration()
        let config = Data([1, 2])

        try await pipeline.start(source: source())
        let first = try #require(await submissions.next())
        await encoder.emit(first, configuration: config, codecGeneration: old)
        #expect(await acknowledgements.next() == first.id)
        try #require(await sleeps.next() != nil)
        clock.advance(.milliseconds(500))
        let stale = try #require(await submissions.next())
        old.invalidate()
        await encoder.emit(stale, configuration: Data([3]), codecGeneration: old)
        #expect(await acknowledgements.next() == stale.id)
        try #require(await sleeps.next() != nil)
        clock.advance(.milliseconds(500))
        let recovered = try #require(await submissions.next())
        await encoder.emit(recovered, configuration: config, codecGeneration: fresh)
        #expect(await acknowledgements.next() == recovered.id)
        #expect(
            await sink.deliveries == [
                .configuration(config), .frame(first.presentationTime, .accepted),
                .configuration(config), .frame(recovered.presentationTime, .accepted),
            ])
        #expect(recovered.presentationTime > first.presentationTime)
        await pipeline.stop()
    }

    @Test func invalidatedGenerationCannotEnqueueAfterSuspendedConfiguration() async throws {
        let clock = ConnectionTestClock()
        let encoder = PipelineTestEncoder()
        let sink = PipelineTestDestination(blockConfiguration: true)
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: clock.timing, encoderFactory: { encoder })
        var submissions = encoder.submissions.makeAsyncIterator()
        var configurations = sink.configurations.makeAsyncIterator()
        var acknowledgements = encoder.acknowledgements.makeAsyncIterator()
        let generation = DashCodecGeneration()
        try await pipeline.start(source: source())
        let old = try #require(await submissions.next())
        let config = Data([1, 2])
        await encoder.emit(old, configuration: config, codecGeneration: generation)
        #expect(await configurations.next() == config)

        generation.invalidate()
        await sink.releaseConfiguration()

        #expect(await acknowledgements.next() == old.id)
        #expect(await sink.deliveries == [.configuration(config)])
        await pipeline.stop()
    }

    @Test func encoderFailureIsTerminalUntilExplicitStart() async throws {
        let encoder = PipelineTestEncoder()
        let replacement = PipelineTestEncoder()
        let sequence = PipelineTestEncoderSequence([encoder, replacement])
        let sink = PipelineTestDestination()
        let pipeline = DashVideoPipeline(
            destination: sink.destination, timing: ConnectionTestClock().timing,
            encoderFactory: { sequence.next() }, stateChanged: { await sink.record($0) })
        var submissions = encoder.submissions.makeAsyncIterator()
        var replacements = replacement.submissions.makeAsyncIterator()
        var states = sink.states.makeAsyncIterator()
        let frameSource = source()
        try await pipeline.start(source: frameSource)
        _ = try #require(await submissions.next())
        await encoder.fail()
        while let state = await states.next() {
            if case .failed = state { break }
        }
        #expect(await encoder.isClosed)
        #expect(await replacement.attempts.isEmpty)
        try await pipeline.start(source: frameSource)
        #expect(await replacements.next()?.presentationTime == .zero)
        await pipeline.stop()
    }
}

private struct PipelineTestSubmission: Sendable, Equatable {
    let id: UInt64
    let epoch: UInt64
    let presentationTime: Duration
    let profile: DashVideoProfile
    let accepted: Bool
}

private actor PipelineTestEncoder: DashVideoEncoding {
    nonisolated let output: AsyncThrowingStream<DashEncodedFrame, any Error>
    private let outputContinuation: AsyncThrowingStream<DashEncodedFrame, any Error>.Continuation
    nonisolated let submissions: AsyncStream<PipelineTestSubmission>
    private let submitted: AsyncStream<PipelineTestSubmission>.Continuation
    nonisolated let preparations: AsyncStream<Bool>
    private let prepared: AsyncStream<Bool>.Continuation
    nonisolated let acknowledgements: AsyncStream<UInt64>
    private let acknowledged: AsyncStream<UInt64>.Continuation
    private var preparationGate: CheckedContinuation<Void, any Error>?
    private var submissionGate: CheckedContinuation<Void, any Error>?
    private var blockPreparation: Bool
    private var blockSubmission: Bool
    private var pending: Set<UInt64> = []
    private(set) var attempts: [PipelineTestSubmission] = []
    private(set) var isClosed = false

    init(blockPreparation: Bool = false, blockSubmission: Bool = false) {
        self.blockPreparation = blockPreparation
        self.blockSubmission = blockSubmission
        (output, outputContinuation) = AsyncThrowingStream.makeStream()
        (submissions, submitted) = AsyncStream.makeStream()
        (preparations, prepared) = AsyncStream.makeStream()
        (acknowledgements, acknowledged) = AsyncStream.makeStream()
    }

    func prepare() async throws {
        if blockPreparation {
            try await withCheckedThrowingContinuation { continuation in
                preparationGate = continuation
                prepared.yield(true)
            }
        } else {
            prepared.yield(true)
        }
        try Task.checkCancellation()
    }

    func submit(
        source: DashFrameSource, presentationTime: Duration, profile: DashVideoProfile, epoch: UInt64
    ) async throws -> Bool {
        let accepted = pending.count < 2 && !isClosed
        let frame = PipelineTestSubmission(
            id: UInt64(attempts.count), epoch: epoch, presentationTime: presentationTime,
            profile: profile, accepted: accepted)
        attempts.append(frame)
        if accepted { pending.insert(frame.id) }
        if blockSubmission {
            blockSubmission = false
            try await withCheckedThrowingContinuation { continuation in
                submissionGate = continuation
                submitted.yield(frame)
            }
        } else {
            submitted.yield(frame)
        }
        try Task.checkCancellation()
        return accepted
    }

    func releasePreparation() {
        preparationGate?.resume()
        preparationGate = nil
    }

    func releaseSubmission() {
        submissionGate?.resume()
        submissionGate = nil
    }

    func emit(
        _ frame: PipelineTestSubmission, configuration: Data, isKeyFrame: Bool = true,
        codecGeneration: DashCodecGeneration? = nil
    ) {
        guard pending.contains(frame.id) else { return }
        outputContinuation.yield(
            DashEncodedFrame(
                id: frame.id, epoch: frame.epoch, configuration: configuration,
                accessUnit: EncodedAccessUnit(
                    annexB: Data([
                        0, 0, 0, 1, isKeyFrame ? 0x65 : 0x41, UInt8(truncatingIfNeeded: frame.id),
                    ]),
                    presentationTime: frame.presentationTime, isKeyFrame: isKeyFrame),
                codecGeneration: codecGeneration))
    }

    func acknowledge(_ id: UInt64) {
        pending.remove(id)
        acknowledged.yield(id)
    }

    func fail() { outputContinuation.finish(throwing: DashVideoError.invalidOutput("test failure")) }

    func close() {
        isClosed = true
        preparationGate?.resume(throwing: CancellationError())
        preparationGate = nil
        submissionGate?.resume(throwing: CancellationError())
        submissionGate = nil
        pending.removeAll()
        outputContinuation.finish()
    }
}

private final class PipelineTestEncoderSequence: Sendable {
    private let encoders: OSAllocatedUnfairLock<[PipelineTestEncoder]>

    init(_ encoders: [PipelineTestEncoder]) {
        self.encoders = OSAllocatedUnfairLock(initialState: encoders)
    }

    func next() -> PipelineTestEncoder { encoders.withLock { $0.removeFirst() } }
}

private actor PipelineTestDestination {
    enum Delivery: Sendable, Equatable {
        case configuration(Data)
        case frame(Duration, K1GProjectionEnqueueResult)
    }

    nonisolated let starts: AsyncStream<Bool>
    private let started: AsyncStream<Bool>.Continuation
    nonisolated let states: AsyncStream<DashVideoState>
    private let changed: AsyncStream<DashVideoState>.Continuation
    nonisolated let configurations: AsyncStream<Data>
    private let configured: AsyncStream<Data>.Continuation
    private var configurationGate: CheckedContinuation<Bool, Never>?
    private var blockConfiguration: Bool
    private var startGate: CheckedContinuation<Void, any Error>?
    private var blockStart: Bool
    private let configurationAccepted: Bool
    private var results: [K1GProjectionEnqueueResult]
    private(set) var deliveries: [Delivery] = []
    private(set) var isStopped = false

    init(
        results: [K1GProjectionEnqueueResult] = [], blockStart: Bool = false,
        configurationAccepted: Bool = true, blockConfiguration: Bool = false
    ) {
        self.results = results
        self.blockStart = blockStart
        self.configurationAccepted = configurationAccepted
        self.blockConfiguration = blockConfiguration
        (starts, started) = AsyncStream.makeStream()
        (states, changed) = AsyncStream.makeStream()
        (configurations, configured) = AsyncStream.makeStream()
    }

    nonisolated var destination: DashVideoDestination {
        DashVideoDestination(
            start: { try await self.start() }, stop: { await self.stop() },
            configure: { await self.configure($0) }, enqueue: { await self.enqueue($0) })
    }

    private func start() async throws {
        isStopped = false
        if blockStart {
            blockStart = false
            try await withCheckedThrowingContinuation { continuation in
                startGate = continuation
                started.yield(true)
            }
        } else {
            started.yield(true)
        }
        try Task.checkCancellation()
    }

    private func stop() {
        isStopped = true
        startGate?.resume(throwing: CancellationError())
        startGate = nil
        configurationGate?.resume(returning: false)
        configurationGate = nil
    }

    private func configure(_ configuration: Data) async -> Bool {
        deliveries.append(.configuration(configuration))
        if blockConfiguration {
            blockConfiguration = false
            return await withCheckedContinuation { continuation in
                configurationGate = continuation
                configured.yield(configuration)
            }
        }
        configured.yield(configuration)
        return configurationAccepted
    }

    func releaseConfiguration() {
        configurationGate?.resume(returning: configurationAccepted)
        configurationGate = nil
    }

    private func enqueue(_ frame: EncodedAccessUnit) -> K1GProjectionEnqueueResult {
        let result = results.isEmpty ? .accepted : results.removeFirst()
        deliveries.append(.frame(frame.presentationTime, result))
        return result
    }

    func record(_ state: DashVideoState) { changed.yield(state) }
}
