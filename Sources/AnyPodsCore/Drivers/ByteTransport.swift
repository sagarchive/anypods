import Foundation

/// A bidirectional byte pipe to a headset (RFCOMM on macOS, a fake in tests).
/// `incoming` finishes when the link drops.
public protocol ByteTransport: Sendable {
    var incoming: AsyncStream<Data> { get }
    func send(_ data: Data) async throws
    func close() async
}
