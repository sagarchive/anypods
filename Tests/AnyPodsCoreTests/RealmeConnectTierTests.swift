import Foundation
import Testing
@testable import AnyPodsCore

/// Fake earbuds for the two-tier connect. Answers every command with `[0x00]` unless it has a richer reply.
/// `silent` commands never get a reply; `slow` commands get their reply after the given delay.
private actor ConnectFakeBuds: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = RealmeTLReassembler()
    private(set) var requests: [RealmeTLCodec.Packet] = []
    private(set) var multipointRepliesDelivered = 0
    private let silent: Set<UInt16>
    private let slow: [UInt16: Duration]

    init(silent: Set<UInt16> = [], slow: [UInt16: Duration] = [:]) {
        self.silent = silent
        self.slow = slow
        (incoming, out) = AsyncStream<Data>.makeStream()
    }

    func send(_ data: Data) async throws {
        for packet in reassembler.feed(data) {
            requests.append(packet)
            if silent.contains(packet.command) { continue }
            let reply = RealmeTLCodec.encode(.init(
                command: packet.command | 0x8000,
                transferID: packet.transferID,
                data: body(for: packet.command)
            ))
            if let delay = slow[packet.command] {
                Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    await self?.deliver(reply, command: packet.command)
                }
            } else {
                out.yield(reply)
            }
        }
    }

    func close() async { out.finish() }

    private func deliver(_ reply: Data, command: UInt16) {
        if command == 0x0112 { multipointRepliesDelivered += 1 }
        out.yield(reply)
    }

    private func body(for command: UInt16) -> [UInt8] {
        switch command {
        case 0x0106: [0x00, 0x03, 0x01, 0xD2 /* 0x80|82 */, 0x02, 80, 0x03, 55]
        case 0x010C: [0x00, 0x01, 0x01, 0x01]                       // noise control: off
        case 0x010D: [0x00, 0x01, 0x11, 0x01]                       // dual connection on, so the multipoint list is asked
        default: [0x00]
        }
    }
}

@Suite struct RealmeConnectTierTests {
    private let identity = DeviceIdentity(displayName: "realme Buds Air 5 Pro", bluetoothAddress: "AA:BB:CC:00:00:02", brand: .realme)

    /// Driver wired to `fake`, plus a closure that waits (at most 5 s) for the next background-tier snapshot.
    private func makeDriver(_ fake: ConnectFakeBuds) -> (RealmeTLDriver, () async -> HeadphoneSnapshot?) {
        let (stream, continuation) = AsyncStream<HeadphoneSnapshot>.makeStream()
        let driver = RealmeTLDriver(
            timeout: .seconds(2),
            onUnsolicited: { continuation.yield($0) },
            transportFactory: { _ in fake }
        )
        Task {
            try? await Task.sleep(for: .seconds(5))
            continuation.finish()
        }
        return (driver, { var iterator = stream.makeAsyncIterator(); return await iterator.next() })
    }

    @Test func connectReturnsBeforeSlowMultipointListArrives() async throws {
        let fake = ConnectFakeBuds(slow: [0x0112: .milliseconds(400)])
        let (driver, nextUpdate) = makeDriver(fake)

        try await driver.connect(to: identity)
        #expect(await driver.isConnected)
        #expect(await fake.multipointRepliesDelivered == 0)
        // Essential capabilities only: multipoint is not known yet.
        #expect(try await driver.readCapabilities().support(for: .multipoint) == nil)
        #expect(try await driver.readCapabilities().support(for: .battery) != nil)

        // The optional tier finishes after the slow reply and tells the app to re-read capabilities.
        let update = try #require(await nextUpdate())
        #expect(await fake.multipointRepliesDelivered == 1)
        #expect(update.connected)
        #expect(try await driver.readCapabilities().support(for: .multipoint) != nil)
        await driver.disconnect()
    }

    @Test func handshakeSkipsCommandsNobodyReads() async throws {
        let fake = ConnectFakeBuds()
        let (driver, nextUpdate) = makeDriver(fake)

        try await driver.connect(to: identity)
        _ = await nextUpdate()
        let sent = await fake.requests.map(\.command)
        #expect(sent.contains(0x0100))
        #expect(sent.contains(0x0104))
        #expect(!sent.contains(0x0101))  // mtu
        #expect(!sent.contains(0x0102))  // vendor id
        #expect(!sent.contains(0x0103))  // product id
        await driver.disconnect()
    }

    @Test func snapshotWithinThreeSecondsReusesTheConnectReadings() async throws {
        let fake = ConnectFakeBuds()
        let (driver, nextUpdate) = makeDriver(fake)

        try await driver.connect(to: identity)
        let batteryReadsAfterConnect = await fake.requests.filter { $0.command == 0x0106 }.count
        #expect(batteryReadsAfterConnect == 1)

        _ = try await driver.readSnapshot()
        _ = try await driver.readSnapshot()
        let batteryReadsAfterSnapshots = await fake.requests.filter { $0.command == 0x0106 }.count
        #expect(batteryReadsAfterSnapshots == batteryReadsAfterConnect)

        _ = await nextUpdate()
        await driver.disconnect()
    }

    @Test func silentEqPresetDoesNotHoldUpConnect() async throws {
        let fake = ConnectFakeBuds(silent: [0x010F])
        let (driver, nextUpdate) = makeDriver(fake)

        let start = ContinuousClock.now
        try await driver.connect(to: identity)
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(2))
        #expect(await driver.isConnected)

        _ = await nextUpdate()  // the optional tier still finishes (its EQ read times out at 500 ms)
        await driver.disconnect()
    }
}
