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
        deliveries.finish("cellular")
        #expect(calls == ["old", "cellular"])
        deliveries.finish("wifi")
        #expect(calls == ["old", "cellular", "new"])
    }

    @Test func aBarrierDrainsItsQueueBeforeAnyLateFailure() throws {
        let deliveries = MapBackgroundDeliveries()
        var calls: [Int] = []
        let old = try #require(deliveries.register("wifi") { calls.append(1) })
        _ = deliveries.register("wifi") { calls.append(2) }
        deliveries.finish("wifi")
        #expect(calls == [1, 2])

        _ = deliveries.register("wifi") { calls.append(3) }
        deliveries.fail("wifi", id: old)
        #expect(calls == [1, 2])
        deliveries.finish("wifi")
        #expect(calls == [1, 2, 3])
    }

    @Test func earlyBarrierIsConsumedExactlyOnceForItsSession() {
        let deliveries = MapBackgroundDeliveries()
        var calls: [Int] = []
        deliveries.finish("wifi")
        #expect(deliveries.register("cellular") { calls.append(1) } != nil)
        #expect(deliveries.register("wifi") { calls.append(2) } == nil)
        #expect(deliveries.register("wifi") { calls.append(3) } != nil)
        #expect(calls == [2])
        deliveries.finish("wifi")
        #expect(calls == [2, 3])
        deliveries.finish("cellular")
        #expect(calls == [2, 3, 1])
    }
}
