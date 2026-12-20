import Foundation
import Testing
@testable import AnyPodsCore

/// Verifies every vendor driver transmits zero state-mutating write commands during `connect()`.
/// (Sony and realme already assert this in `SonyMDRDriverTests` and `RealmeTLTests`; this suite
/// covers Nothing, Bose, Sennheiser and JBL so all six drivers are protected.)
struct DriverConnectSafetyTests {

    private actor RecordingTransport: ByteTransport {
        let incoming: AsyncStream<Data>
        private let cont: AsyncStream<Data>.Continuation
        private(set) var sent: [Data] = []
        private let onSend: (@Sendable (Data, AsyncStream<Data>.Continuation) -> Void)?

        init(onSend: (@Sendable (Data, AsyncStream<Data>.Continuation) -> Void)? = nil) {
            var c: AsyncStream<Data>.Continuation!
            self.incoming = AsyncStream { c = $0 }
            self.cont = c
            self.onSend = onSend
        }

        func push(_ data: Data) { cont.yield(data) }

        func send(_ data: Data) async throws {
            sent.append(data)
            onSend?(data, cont)
        }

        func close() async { cont.finish() }
    }

    @Test func nothingConnectSendsOnlyReadCommands() async throws {
        let link = RecordingTransport { raw, cont in
            var r = NothingFrameReassembler()
            for f in r.feed(raw) {
                switch f.command {
                case 0xC007:
                    cont.yield(NothingFrameCodec.encode(.init(command: 0xC007, operation: f.operation, payload: Data([0x01, 0x02, 80]))))
                case 0xC01E:
                    cont.yield(NothingFrameCodec.encode(.init(command: 0xC01E, operation: f.operation, payload: Data([0x01, 0x05, 0x00]))))
                default:
                    cont.yield(NothingFrameCodec.encode(.init(command: f.command, operation: f.operation, payload: Data())))
                }
            }
        }
        let driver = NothingNTLinkDriver(timeout: .milliseconds(250), probeTimeout: .milliseconds(100)) { _ in link }
        try await driver.connect(to: DeviceIdentity(displayName: "Nothing Ear (a)", brand: .nothing))

        var reassembler = NothingFrameReassembler()
        let frames = await link.sent.flatMap { reassembler.feed($0) }
        #expect(!frames.isEmpty)
        for frame in frames {
            // Every Nothing SET command lives in 0xF0xx.
            #expect((frame.command & 0xF000) != 0xF000, "Unexpected SET 0x\(String(format: "%04X", frame.command)) during connect")
        }
        await driver.disconnect()
    }

    @Test func boseConnectSendsOnlyGetOperations() async throws {
        let link = RecordingTransport { raw, cont in
            var r = BoseBMAPReassembler()
            for pkt in r.feed(raw) {
                if pkt.fblock == 0x00 && pkt.function == 0x02 {
                    // Advertise FBlocks 0x00, 0x01, 0x02
                    cont.yield(BoseBMAPCodec.encode(.init(fblock: 0x00, function: 0x02, op: .status, payload: [0xE0])))
                } else {
                    cont.yield(BoseBMAPCodec.encode(.init(fblock: pkt.fblock, function: pkt.function, op: .status, payload: [])))
                }
            }
        }
        let driver = BoseBMAPDriver(timeout: .milliseconds(250)) { _ in link }
        try await driver.connect(to: DeviceIdentity(displayName: "Bose QC Ultra", brand: .bose))

        var reassembler = BoseBMAPReassembler()
        let packets = await link.sent.flatMap { reassembler.feed($0) }
        #expect(!packets.isEmpty)
        for pkt in packets {
            #expect(pkt.op == BoseBMAPCodec.Op.get.rawValue, "Non-GET BMAP op \(pkt.op) sent during connect")
        }
        await driver.disconnect()
    }

    @Test func sennheiserConnectSendsNoSetCommands() async throws {
        let link = RecordingTransport { raw, cont in
            var r = SennheiserGAIAReassembler(useSPPWrapper: true)
            for pdu in r.feed(raw) {
                let rspHeader = pdu.baseHeader | 0x0100
                cont.yield(SennheiserGAIACodec.encodeSPPFrame(.init(vendorID: pdu.vendorID, header: rspHeader, payload: [])))
            }
        }
        let driver = SennheiserGAIADriver(useSPPWrapper: true, timeout: .milliseconds(250)) { _ in link }
        try await driver.connect(to: DeviceIdentity(displayName: "MOMENTUM 4", brand: .sennheiser))

        // Verified Sennheiser GAIA v3 mutating SET PDUs (GETs are the paired +1 IDs like 0x1601, 0x080D, 0x0806, 0x1002).
        let writeHeaders: Set<UInt16> = [
            0x0600, 0x0805, 0x080C, 0x0817, 0x1001, 0x1008,
            0x1402, 0x1403, 0x1404, 0x1405, 0x1600, 0x1606,
            0x1804, 0x1A00, 0x1A04, 0x2C00, 0x2C01, 0x2C02,
        ]
        var reassembler = SennheiserGAIAReassembler(useSPPWrapper: true)
        let pdus = await link.sent.flatMap { reassembler.feed($0) }
        #expect(!pdus.isEmpty)
        for pdu in pdus {
            #expect(!writeHeaders.contains(pdu.header), "Write PDU 0x\(String(format: "%04X", pdu.header)) sent during connect")
        }
        await driver.disconnect()
    }

    @Test func jblConnectSendsOnlyGetDeviceInfo() async throws {
        let link = RecordingTransport { raw, cont in
            let bytes = [UInt8](raw)
            guard bytes.count >= 8 else { return }
            let cmdID = UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)
            // Status 0x0000 + leftBattery (0x000D, len 1, val 80)
            let payload: [UInt8] = [0x00, 0x00, 0x0D, 0x00, 0x01, 0x00, 80]
            for frame in JBLHarmanCodec.chunkP4(commandID: cmdID, payload: payload) {
                cont.yield(frame)
            }
        }
        let driver = JBLHarmanDriver(timeout: .milliseconds(250)) { _ in link }
        try await driver.connect(to: DeviceIdentity(displayName: "JBL Tour One M3", brand: .jbl))

        let sent = await link.sent
        #expect(!sent.isEmpty)
        for frame in sent {
            let b = [UInt8](frame)
            #expect(b.count >= 8)
            let cmdID = UInt16(b[2]) | (UInt16(b[3]) << 8)
            #expect(cmdID == JBLHarmanCodec.HeaderCmd.getDeviceInfo, "Unexpected JBL cmd 0x\(String(format: "%04X", cmdID)) during connect")
        }
        await driver.disconnect()
    }
}
