import Testing
@testable import AnyPodsCore

@Suite struct SerialExchangeBatchTests {
    @Test func aBatchCollectsRepliesInOrderEvenWhenTheyArriveBackwards() async {
        let bus = SerialExchange<Int>()
        let replies = await bus.exchangeBatch(timeout: .seconds(1), items: [
            (send: { _ = Task { await bus.deliver(2) } }, matches: { $0 == 2 }),
            (send: { _ = Task { await bus.deliver(1) } }, matches: { $0 == 1 }),
            (send: { _ = Task { await bus.deliver(3) } }, matches: { $0 == 3 }),
        ])
        #expect(replies == [2, 1, 3])
    }

    @Test func aSilentRequestYieldsNilWhileTheOthersStillAnswer() async {
        let bus = SerialExchange<Int>()
        let replies = await bus.exchangeBatch(timeout: .milliseconds(150), items: [
            (send: { _ = Task { await bus.deliver(1) } }, matches: { $0 == 1 }),
            (send: { }, matches: { $0 == 2 }),
        ])
        #expect(replies == [1, nil])
    }
}
