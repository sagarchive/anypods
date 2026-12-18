import Foundation

/// RFCOMM is a byte stream: one read can hold half a frame, several frames, or junk
/// left over from a reconnect. Feed raw chunks in, get whole verified frames out.
public struct NothingFrameReassembler: Sendable {
    /// Real NT Link payloads are tiny; a larger length field means we latched onto a false preamble.
    public static let maxFrameBytes = 1024

    private static let preamble: [UInt8] = [0x55, 0x60, 0x01]
    private var buffer = Data() // always zero-based: every reassignment goes through Data(...)

    public init() {}

    public mutating func feed(_ chunk: Data) -> [NothingFrameCodec.Frame] {
        buffer.append(chunk)
        var frames: [NothingFrameCodec.Frame] = []

        while true {
            guard let start = preambleIndex() else {
                buffer = Data(buffer.suffix(2)) // may be the front of a preamble split across reads
                break
            }
            if start > 0 { buffer = Data(buffer.dropFirst(start)) }
            guard buffer.count >= 8 else { break }

            let total = 10 + (Int(buffer[5]) | Int(buffer[6]) << 8)
            if total > Self.maxFrameBytes { buffer = Data(buffer.dropFirst()); continue }
            guard buffer.count >= total else { break }

            if let frame = try? NothingFrameCodec.decode(buffer.prefix(total)) {
                frames.append(frame)
                buffer = Data(buffer.dropFirst(total))
            } else {
                buffer = Data(buffer.dropFirst()) // bad CRC: resync on the next preamble
            }
        }
        return frames
    }

    public mutating func reset() { buffer = Data() }

    private func preambleIndex() -> Int? {
        guard buffer.count >= 3 else { return nil }
        return (0...(buffer.count - 3)).first { Array(buffer[$0..<($0 + 3)]) == Self.preamble }
    }
}
