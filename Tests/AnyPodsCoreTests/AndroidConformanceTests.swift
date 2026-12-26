import Foundation
import Testing
@testable import AnyPodsCore

/// The Android TV app has its own Kotlin copy of these protocols (`android/core`). The files checked here hold it to this one:
/// whole conversations with the fake headsets, and what every parser makes of thousands of damaged payloads. The Kotlin tests
/// read the same files.
///
/// After a deliberate protocol change: `ANYPODS_WRITE_CONFORMANCE=1 swift test --filter AndroidConformance`, then make the
/// Kotlin tests pass again.
@Suite(.serialized) struct AndroidConformanceTests {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("android/core/src/test/resources/conformance")
    private static let environment = ProcessInfo.processInfo.environment

    private func check(_ name: String, _ lines: [String]) throws {
        let text = lines.joined(separator: "\n") + "\n"
        let file = Self.folder.appendingPathComponent(name)
        if Self.environment["ANYPODS_WRITE_CONFORMANCE"] != nil {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        let expected = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let actual = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(expected.count == actual.count, "\(name): number of lines")
        for (n, pair) in zip(expected, actual).enumerated() where pair.0 != pair.1 {
            Issue.record("\(name):\(n + 1) differs\n  file: \(pair.0)\n  now:  \(pair.1)")
            return
        }
    }

    // MARK: Conversations

    private static let realmeScript = [
        "noise transparency", "noise adaptive", "noise off", "noise noiseCancellation", "noise windReduction", "anc 1", "anc 2 wind",
        "anc 2 nowind", "anc 9", "game on", "game off", "quality off", "spatial fixed", "spatial off", "preset deep_bass", "preset nope",
        "bands 1,-2,3,-4,5,-6", "bands 2.5,-2.5,0.4,-0.5,9,-9", "bands 1,2", "preset original", "bands 0,0,0,0,0,0", "bass 5", "bass -9",
        "bind left touchSurface hold volumeUp", "bind right touchSurface doubleTap voiceAssistant", "bind left dial rotate volumeUp",
        "unbind left touchSurface hold", "multipoint off", "multipoint on", "host connect 10:20:30:40:50:60", "host disconnect 10:20:30:40:50:60",
        "host forget 10:20:30:40:50:60", "host connect nonsense", "ambient 5", "ult ult1", "speak on",
        "hear 0204 0102013202b2", "hear 0204 03010101", "hear 0504 02", "hear 8124 00fb0504", "refresh",
    ]

    @Test func realmeConversation() async throws {
        try check("realme.txt", try await record(RealmeTLDriver(timeout: .seconds(2)) { _ in throw DriverError.notConnected }, FullFakeRealmeBuds(),
                                                 name: "realme Buds Air 5 Pro", script: Self.realmeScript))
    }

    @Test func realmeWithoutASavedEqualizer() async throws {
        let fake = FullFakeRealmeBuds()
        await fake.setNoSavedProfile(true)
        try check("realme-new.txt", try await record(RealmeTLDriver(timeout: .seconds(2)) { _ in throw DriverError.notConnected }, fake,
                                                     name: "realme Buds Air 5 Pro", script: ["bands 1,2,3,4,5,6", "bands 0,0,0,0,0,0"]))
    }

    private static let sonyScript = [
        "noise transparency", "noise off", "noise noiseCancellation", "noise adaptive", "ambient 14", "ambient 99", "voice on", "voice off",
        "see 3 voice", "preset bass", "preset custom", "preset nope", "bands 1,2,3,-4,-5,-6", "bands 2.5,-2.5,40,-40", "ult ult2", "ult off",
        "preset bright", "ult ult1", "keypreset right_side playback_control", "keypreset right_side custom1", "keypreset left_side custom1",
        "keypreset left_side nope", "bind left touchSurface singleTap nextTrack", "bind left touchSurface hold voiceAssistant",
        "bind right touchSurface singleTap nextTrack", "unbind left touchSurface singleTap", "unbind right touchSurface singleTap",
        "multipoint off", "multipoint on", "host connect 11:22:33:44:55:03", "host switchSource 11:22:33:44:55:02",
        "host disconnect 11-22-33-44-55-03", "host forget 11:22:33:44:55:03", "host connect nonsense", "speak on", "speak off", "autooff 180",
        "autooff none", "autooff 7", "quality off", "quality on", "upscale on", "limit on 4", "limit off", "game on", "bass 2", "effect ult1 off",
        "hear t2 f50001", "hear t1 6917010101010a", "hear t1 5903a00206100f0e0d0c0b", "hear t1 25002d01", "hear t1 6917", "refresh",
    ]

    @Test func sonyConversation() async throws {
        try check("sony-ult.txt", try await record(SonyMDRDriver(timeout: .seconds(2)) { _ in throw DriverError.notConnected }, FakeULT900NHeadset(),
                                                   name: "WH-ULT900N", script: Self.sonyScript))
    }

    /// The functions the first Sony lacks: earbud and case battery, plain equalizer, ULT button, NC/AMB button, older multipoint.
    @Test func sonyWithTheOtherFunctions() async throws {
        try check("sony-other.txt", try await record(SonyMDRDriver(timeout: .seconds(2)) { _ in throw DriverError.notConnected }, MemorySony(),
                                                     name: "WF-1000XM6", script: [
            "noise transparency", "ambient 14", "voice on", "noise off", "ambient 99", "see 3 voice", "see 0", "noise noiseCancellation", "anc 1",
            "preset bass", "preset custom", "bands 1,2,3,-4,-5,-6", "bands 11,-11,0.5", "ult ult1", "effect ult2 off", "effect ult1 off", "effect flat on",
            "keypreset nc_amb_button nc_off", "keypreset nc_amb_button nope", "unbind headset button shortPress", "keypreset left_side custom1",
            "bind left touchSurface hold voiceAssistant", "bind left touchSurface hold volumeUp", "speak on", "autooff 15", "autooff none", "quality on",
            "upscale off", "multipoint off", "host connect 11:22:33:44:55:01", "limit on 2", "limit off",
            "hear t1 250128013200", "hear t1 693004", "hear t1 f90c01", "hear t1 e90001", "hear t1 29050000", "hear t2 39000131313a32323a33333a34343a35353a303103034d616301", "hear t1 5940010100",
        ]))
    }

    @Test func sonyThatAppliesWritesLate() async throws {
        try check("sony-slow.txt", try await record(SonyMDRDriver(timeout: .seconds(2)) { _ in throw DriverError.notConnected },
                                                    FakeULT900NHeadset(eqBandCount: 10, eqLevelSteps: 13, writeLag: 2),
                                                    name: "WH-1000XM6", script: ["preset bass", "bands 6,5,4,3,2,1,0,-1,-2,-9", "ult ult2"]))
    }

    @Test func sonyThatIgnoresWrites() async throws {
        try check("sony-stubborn.txt", try await record(SonyMDRDriver(timeout: .seconds(2)) { _ in throw DriverError.notConnected },
                                                        FakeULT900NHeadset(ignoresSets: true), name: "WH-ULT900N", script: ["preset bass"]))
    }

    /// `T` is what the driver sent, `R` what came back, `P` what the headset said unasked, `=` the state afterwards, `X` a failure.
    private func record(_ driver: some RecordableDriver, _ fake: any ByteTransport, name: String, script: [String]) async throws -> [String] {
        let link = RecordingTransport(fake)
        let live = driver.over(link)
        var lines = ["> connect \(name)"]
        try await live.connect(to: DeviceIdentity(displayName: name))
        await live.waitForCompleteDiscovery()
        lines += live.inOrder(await link.tape.take())
        lines += ["! " + Canonical.text(try await live.readCapabilities()), "= " + Canonical.text(await live.currentSnapshot())]
        for line in script {
            lines.append("> " + line)
            let words = line.split(separator: " ").map(String.init)
            if words[0] == "hear" {
                let before = Canonical.text(await live.currentSnapshot())
                await link.push(live.wire(words[1], Canonical.bytes(words[2])))
                var quiet = 0
                for _ in 0..<400 where quiet < 10 {
                    try await Task.sleep(for: .milliseconds(20))
                    let heard = Canonical.text(await live.currentSnapshot()) != before
                    let asked = await link.tape.events.count > 2
                    quiet = heard || asked ? quiet + 1 : 0
                }
                #expect(quiet == 10, "nothing came of: \(line)")
            } else if line == "refresh" {
                try await live.readAgain()
            } else {
                do {
                    try await live.perform(try #require(Canonical.command(line)))
                } catch let error as DriverError {
                    lines += live.inOrder(await link.tape.take())
                    lines.append("X " + Canonical.text(error))
                }
            }
            lines += live.inOrder(await link.tape.take())
            lines.append("= " + Canonical.text(await live.currentSnapshot()))
        }
        await live.disconnect()
        return lines
    }

    // MARK: Parsers

    @Test func damagedPayloads() throws {
        let perParser = Int(Self.environment["ANYPODS_CONFORMANCE_CASES"] ?? "") ?? 30
        var random = SplitMix(state: 20_261_226)
        var lines: [String] = []
        for (name, seeds, parse) in ParserVectors.all {
            for n in 0..<perParser {
                var bytes = n < seeds.count ? seeds[n] : seeds[Int(random.next() % UInt64(seeds.count))]
                if n >= seeds.count { random.damage(&bytes) }
                lines.append("\(name) \(Canonical.hex(bytes)) \(Canonical.printable(parse(bytes)))")
            }
        }
        lines += ParserVectors.other()
        try check(Self.environment["ANYPODS_CONFORMANCE_FILE"] ?? "parsers.txt", lines)
    }
}

// MARK: - Recording

struct TapeEvent: Sendable {
    let kind: String
    let bytes: [UInt8]
    var line: String { kind + " " + Canonical.hex(bytes) }
}

actor Tape {
    private(set) var events: [TapeEvent] = []
    func add(_ kind: String, _ data: Data) { events.append(TapeEvent(kind: kind, bytes: [UInt8](data))) }
    func take() -> [TapeEvent] {
        defer { events = [] }
        return events
    }
}

private final class RecordingTransport: ByteTransport {
    let incoming: AsyncStream<Data>
    let tape = Tape()
    private let out: AsyncStream<Data>.Continuation
    private let inner: any ByteTransport

    init(_ inner: any ByteTransport) {
        self.inner = inner
        (incoming, out) = AsyncStream<Data>.makeStream()
        Task { [tape, out] in
            for await chunk in inner.incoming {
                await tape.add("R", chunk)
                out.yield(chunk)
            }
            out.finish()
        }
    }

    func send(_ data: Data) async throws {
        await tape.add("T", data)
        try await inner.send(data)
    }

    func push(_ data: Data) async {
        await tape.add("P", data)
        out.yield(data)
    }

    func close() async { await inner.close() }
}

protocol RecordableDriver: HeadphoneDriver {
    func over(_ link: any ByteTransport) -> Self
    func wire(_ kind: String, _ payload: [UInt8]) -> Data
    /// Questions and answers overlap differently in every run. This puts each answer right behind its question.
    func inOrder(_ events: [TapeEvent]) -> [String]
    func waitForCompleteDiscovery() async
    /// The state as it is, without asking the headset.
    func currentSnapshot() async -> HeadphoneSnapshot
    func readAgain() async throws
}

extension RealmeTLDriver: RecordableDriver {
    nonisolated func over(_ link: any ByteTransport) -> RealmeTLDriver { RealmeTLDriver(timeout: .seconds(2)) { _ in link } }
    nonisolated func wire(_ kind: String, _ payload: [UInt8]) -> Data {
        RealmeTLCodec.encode(.init(command: UInt16(kind, radix: 16)!, transferID: 0xF0, data: payload))
    }

    nonisolated func inOrder(_ events: [TapeEvent]) -> [String] {
        func id(_ event: TapeEvent) -> UInt8? {
            var reader = RealmeTLReassembler()
            return reader.feed(Data(event.bytes)).first?.transferID
        }
        return events.filter { $0.kind == "P" }.map(\.line) + events.filter { $0.kind == "T" }.flatMap { sent in
            [sent.line] + events.filter { $0.kind == "R" && id($0) == id(sent) }.map(\.line)
        }
    }

    func currentSnapshot() async -> HeadphoneSnapshot {
        lastFullRead = Date()
        return (try? await readSnapshot()) ?? HeadphoneSnapshot(identity: DeviceIdentity(displayName: "?"), connected: false)
    }

    func readAgain() async throws {
        lastFullRead = .distantPast
        _ = try await readSnapshot()
    }
}

extension SonyMDRDriver: RecordableDriver {
    nonisolated func over(_ link: any ByteTransport) -> SonyMDRDriver { SonyMDRDriver(timeout: .seconds(2)) { _ in link } }
    nonisolated func wire(_ kind: String, _ payload: [UInt8]) -> Data {
        SonyFrameCodec.encode(SonyFrame(type: kind == "t1" ? SonyTable1.frameType : SonyTable2.frameType, sequence: 0, payload: Data(payload)))
    }

    /// The headset acknowledges each command before it answers, and the driver acknowledges each answer, both in order.
    nonisolated func inOrder(_ events: [TapeEvent]) -> [String] {
        func isAck(_ event: TapeEvent) -> Bool { event.bytes.count > 1 && event.bytes[1] == SonyFrame.ack }
        var ourAcks = events.filter { $0.kind == "T" && isAck($0) }.map(\.line)[...]
        func acknowledged(_ event: TapeEvent) -> [String] { [event.line] + [ourAcks.popFirst()].compactMap { $0 } }
        var lines = events.filter { $0.kind == "P" }.flatMap(acknowledged)
        var heard = events.filter { $0.kind == "R" }[...]
        for sent in events where sent.kind == "T" && !isAck(sent) {
            lines.append(sent.line)
            if let ack = heard.popFirst() { lines.append(ack.line) }
            while let next = heard.first, !isAck(next) { lines += acknowledged(heard.removeFirst()) }
        }
        return lines
    }

    func currentSnapshot() async -> HeadphoneSnapshot { buildSnapshot() }

    func readAgain() async throws {
        lastFullRead = .distantPast
        _ = try await readSnapshot()
    }
}

/// Answers from memory. Whatever is written comes back in the next answer, and is announced like real headsets do.
private actor MemorySony: ByteTransport {
    nonisolated let incoming: AsyncStream<Data>
    private let out: AsyncStream<Data>.Continuation
    private var reassembler = SonyFrameReassembler()
    private var sequence: UInt8 = 0
    /// Payloads by table and question.
    private var answers: [[UInt8]: [UInt8]] = [:]

    init() {
        (incoming, out) = AsyncStream<Data>.makeStream()
        let t1: [UInt8] = [0x20, 0x21, 0x22, 0x25, 0x50, 0x58, 0x62, 0x69, 0xD1, 0xD2, 0xE1, 0xE2, 0xFC, 0xFE]
        let t2: [UInt8] = [0x30, 0x53, 0x55, 0xF0]
        var keys = SonyStage1Tests.sampleF103Fixture
        keys[1] = 0x0E
        let table1: [[UInt8]] = [
            [0x01, 0x00, 0x02, 0x00, 0x01, 0x01], [0x05, 0x01, 10] + Array("WF-1000XM6".utf8), [0x05, 0x02, 5] + Array("2.0.1".utf8),
            [0x07, 0x00, UInt8(t1.count)] + t1.flatMap { [$0, 0] }, [0x23, 0x00, 60, 0], [0x23, 0x01, 70, 0, 65, 1], [0x23, 0x02, 40, 1],
            [0x27, 0x05, 0x01, 0x01], [0x51, 0x00, 6, 21, 3, 0x00, 0, 0x16, 0, 0xA0, 0], [0x5B, 0x00, 0], [0x57, 0x00, 0xA0, 6, 10, 11, 12, 9, 8, 7],
            [0x51, 0x40, 1, 0], [0x57, 0x40, 3, 2, 0, 3, 0, 5, 1], [0x67, 0x17, 1, 1, 1, 1, 12], [0x67, 0x30, 1],
            [0xD1, 0xD1, 1, 0] + Array("Touch sensor panel".utf8), [0xD1, 0xD2, 1, 0] + Array("Connect to 2 devices simultaneously".utf8), [0xD7, 0xD2, 0, 0],
            [0xE7, 0x00, 1], [0xE7, 0x01, 0], [0xF7, 0x0C, 1], keys, [0xF7, 0x0E, 2, 0x71, 0x20], [0xFB, 0x0E, 2, 0x71, 1, 0, 0x20, 0x20, 0],
        ]
        let table2: [[UInt8]] = [
            [0x07, 0x00, UInt8(t2.count)] + t2.flatMap { [$0, 0] }, [0x31, 0x00, 8, 2, 1], [0x51, 0x03, 0, 0], [0x53, 0x05, 0], [0x57, 0x05, 1], [0xF3, 0x00, 3],
            [0x37, 0x00, 1] + Array("11:22:33:44:55:01".utf8) + [0, 3] + Array("Mac".utf8) + [0],
        ]
        for (table, all) in [(SonyTable1.frameType, table1), (SonyTable2.frameType, table2)] {
            for answer in all { answers[[table, answer[0] - 1, answer[0] == 0x01 ? 0 : answer[1]]] = answer }
        }
    }

    func send(_ data: Data) async throws {
        for frame in reassembler.feed(data) where frame.type != SonyFrame.ack {
            let p = [UInt8](frame.payload)
            out.yield(SonyFrameCodec.encode(SonyFrame(type: SonyFrame.ack, sequence: 1 &- frame.sequence)))
            guard p.count > 1 else { continue }
            if let answer = answers[[frame.type, p[0], p[1]]] {
                emit(frame.type, answer)
            } else if p[0] >= 2, let old = answers[[frame.type, p[0] - 2, p[1]]] {
                // A preset is sent without bands. The answer has them.
                let isPreset = frame.type == SonyTable1.frameType && p.starts(with: [0x58, 0x00]) && p.count == 4 && p[3] == 0
                let body = isPreset ? p[1...2] + old.dropFirst(3) : p.dropFirst()
                answers[[frame.type, p[0] - 2, p[1]]] = [p[0] - 1] + body
                emit(frame.type, [p[0] + 1] + body)
            }
        }
    }

    private func emit(_ type: UInt8, _ payload: [UInt8]) {
        out.yield(SonyFrameCodec.encode(SonyFrame(type: type, sequence: sequence, payload: Data(payload))))
        sequence ^= 1
    }

    func close() async { out.finish() }
}

struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// One to three changes: a byte replaced, removed or inserted, or the end cut off.
    mutating func damage(_ bytes: inout [UInt8]) {
        for _ in 0...(next() % 3) {
            let at = bytes.isEmpty ? 0 : Int(next() % UInt64(bytes.count))
            switch next() % 5 {
            case 0, 1: if !bytes.isEmpty { bytes[at] = UInt8(truncatingIfNeeded: next()) }
            case 2: if !bytes.isEmpty { bytes[at] = [0x00, 0x01, 0x7F, 0x80, 0xFF][Int(next() % 5)] }
            case 3: bytes.insert(UInt8(truncatingIfNeeded: next()), at: at)
            default: bytes.removeLast(min(bytes.count, Int(next() % 4)))
            }
        }
    }
}
