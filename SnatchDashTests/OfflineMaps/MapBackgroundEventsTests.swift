import Testing

@testable import SnatchDash

@MainActor
struct MapBackgroundEventsTests {
    @Test func failureCompletesOnlyItsOwnRegistration() throws {
        let deliveries = MapBackgroundDeliveries()
        var calls: [String] = []
        let old = try #require(deliveries.register("wifi") { calls.append("old") })
        _ = deliveries.register("wifi") { calls.append("new") }
        _ = deliveries.register("cellular") { calls.append("cellular") }

        deliveries.fail("cellular", id: old)
        #expect(calls.isEmpty)
        deliveries.fail("wifi", id: old)
        deliveries.fail("wifi", id: old)
        #expect(calls == ["old"])
        let cellular = deliveries.batches.emit("cellular")
        deliveries.finish(cellular)
        #expect(calls == ["old", "cellular"])
        let wifi = deliveries.batches.emit("wifi")
        deliveries.finish(wifi)
        #expect(calls == ["old", "cellular", "new"])
    }

    @Test func aBarrierDrainsItsQueueBeforeAnyLateFailure() throws {
        let deliveries = MapBackgroundDeliveries()
        var calls: [Int] = []
        let old = try #require(deliveries.register("wifi") { calls.append(1) })
        _ = deliveries.register("wifi") { calls.append(2) }
        let first = deliveries.batches.emit("wifi")
        deliveries.finish(first)
        #expect(calls == [1, 2])

        _ = deliveries.register("wifi") { calls.append(3) }
        deliveries.fail("wifi", id: old)
        #expect(calls == [1, 2])
        let second = deliveries.batches.emit("wifi")
        deliveries.finish(second)
        #expect(calls == [1, 2, 3])
    }

    @Test func earlyBarrierIsConsumedExactlyOnceForItsSession() {
        let deliveries = MapBackgroundDeliveries()
        var calls: [Int] = []
        let early = deliveries.batches.emit("wifi")
        #expect(deliveries.batches.emit("wifi") == early)
        deliveries.finish(early)
        #expect(deliveries.batches.emit("wifi") == early)
        #expect(deliveries.register("cellular") { calls.append(1) } != nil)
        #expect(deliveries.register("wifi") { calls.append(2) } == nil)
        #expect(deliveries.register("wifi") { calls.append(3) } != nil)
        #expect(calls == [2])
        let wifi = deliveries.batches.emit("wifi")
        deliveries.finish(wifi)
        #expect(calls == [2, 3])
        let cellular = deliveries.batches.emit("cellular")
        deliveries.finish(cellular)
        #expect(calls == [2, 3, 1])
    }

    @Test(arguments: [false, true])
    func failedRegistrationCannotLendItsBarrierToTheNextBatch(_ emitBeforeFailure: Bool) throws {
        let deliveries = MapBackgroundDeliveries()
        var calls: [Int] = []
        let id = try #require(deliveries.register("wifi") { calls.append(1) })
        let emitted = emitBeforeFailure ? deliveries.batches.emit("wifi") : nil
        deliveries.fail("wifi", id: id)
        let old = emitted ?? deliveries.batches.emit("wifi")

        if !emitBeforeFailure { deliveries.finish(old) }
        #expect(deliveries.register("wifi") { calls.append(2) } != nil)
        if emitBeforeFailure { deliveries.finish(old) }
        #expect(calls == [1])

        let next = deliveries.batches.emit("wifi")
        deliveries.finish(next)
        deliveries.fail("wifi", id: id)
        #expect(calls == [1, 2])
    }

    @Test(arguments: [1, 2])
    func retiredBarriersCannotFinishNewRegistrations(_ retiredCount: Int) throws {
        let deliveries = MapBackgroundDeliveries()
        var calls: [Int] = []
        let retired = try (1...retiredCount).map { number in
            let id = try #require(deliveries.register("wifi") { calls.append(number) })
            let barrier = try #require(deliveries.batches.register("wifi"))
            deliveries.fail("wifi", id: id)
            return barrier
        }
        let failed = Array(1...retiredCount)
        #expect(deliveries.register("wifi") { calls.append(3) } != nil)
        #expect(deliveries.register("cellular") { calls.append(4) } != nil)
        #expect(calls == failed)
        for expected in retired {
            let barrier = deliveries.batches.emit("wifi")
            #expect(barrier == expected)
            deliveries.finish(barrier)
            #expect(calls == failed)
        }
        deliveries.finish(deliveries.batches.emit("cellular"))
        #expect(calls == failed + [4])
        let current = deliveries.batches.emit("wifi")
        deliveries.finish(current)
        deliveries.finish(current)
        #expect(calls == failed + [4, 3])
    }

    @Test func registrationCanJoinAnEmittedButUnprocessedEarlyBarrier() {
        let deliveries = MapBackgroundDeliveries()
        var calls: [Int] = []
        let early = deliveries.batches.emit("wifi")
        #expect(deliveries.register("wifi") { calls.append(1) } != nil)
        #expect(deliveries.register("wifi") { calls.append(2) } != nil)
        #expect(calls.isEmpty)

        deliveries.finish(early)
        #expect(calls == [1])
        let next = deliveries.batches.emit("wifi")
        deliveries.finish(next)
        #expect(calls == [1, 2])
    }
}
