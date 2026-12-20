import Foundation
import Testing
@testable import AnyPodsCore

struct SerialExchangeTests {

    @Test func deliversFastSynchronousReplyWithoutRacing() async throws {
        let bus = SerialExchange<Int>()
        let value = try await bus.exchange(
            timeout: .seconds(1),
            send: { _ = await bus.deliver(42) },
            matching: { $0 == 42 }
        )
        #expect(value == 42)
    }

    @Test func serializesConcurrentExchangesInOrder() async throws {
        let bus = SerialExchange<String>()
        actor Log {
            var events: [String] = []
            func add(_ e: String) { events.append(e) }
        }
        let log = Log()

        async let first: String = bus.exchange(
            timeout: .seconds(1),
            send: {
                await log.add("send-1")
                try await Task.sleep(for: .milliseconds(30))
                _ = await bus.deliver("reply-1")
            },
            matching: { $0 == "reply-1" }
        )
        // Give task 1 a moment to enter first.
        try await Task.sleep(for: .milliseconds(5))
        async let second: String = bus.exchange(
            timeout: .seconds(1),
            send: {
                await log.add("send-2")
                _ = await bus.deliver("reply-2")
            },
            matching: { $0 == "reply-2" }
        )

        let (r1, r2) = try await (first, second)
        #expect(r1 == "reply-1")
        #expect(r2 == "reply-2")
        #expect(await log.events == ["send-1", "send-2"])
    }

    @Test func timesOutWhenNoMatchingPacketArrives() async {
        let bus = SerialExchange<Int>()
        await #expect(throws: DriverError.self) {
            _ = try await bus.exchange(
                timeout: .milliseconds(30),
                send: { _ = await bus.deliver(99) },
                matching: { $0 == 1 }
            )
        }
    }

    @Test func unsolicitedPacketsReturnFalseAndFailAllDrainsWaiters() async {
        let bus = SerialExchange<Int>()
        #expect(await bus.deliver(7) == false)

        let pending = Task {
            try await bus.waitForNext(timeout: .seconds(5), matching: { $0 == 10 })
        }
        try? await Task.sleep(for: .milliseconds(10))
        await bus.failAll(DriverError.notConnected)
        await #expect(throws: DriverError.self) {
            _ = try await pending.value
        }
    }
}
