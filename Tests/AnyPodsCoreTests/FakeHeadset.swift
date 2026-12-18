import Foundation
@testable import AnyPodsCore

/// Reusable scripted `ByteTransport` test harness for headphone drivers.
///
/// Supports scripted replies, byte-level split/chunked reads, coalesced (multi-frame) reads,
/// dropped frames (silence/timeout), rejected sets (ACK without state change), delayed responses,
/// and unsolicited headset notifications (physical button press, wear change, battery push).
actor FakeHeadset: ByteTransport {

    enum ReplyPlan: Sendable {
        /// Deliver frames immediately (optionally split into `chunkSize`-byte slices or merged into one read).
        case reply([Data], chunkSize: Int? = nil, merged: Bool = false)
        /// Deliver frames after a delay (simulates slow firmware or late state convergence).
        case delayed([Data], after: Duration, chunkSize: Int? = nil)
        /// Silently drop the outbound frame (tests driver timeout & recovery).
        case drop
        /// Send an ACK frame without changing headset state (tests read-back rejection detection).
        case reject(ack: Data)
        /// Close the transport immediately (simulates sudden Bluetooth disconnect).
        case close
    }

    typealias Handler = @Sendable (Data) async -> ReplyPlan

    nonisolated let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var handler: Handler
    private(set) var sentFrames: [Data] = []
    private(set) var isClosed = false
    private var pendingTasks: [Task<Void, Never>] = []

    init(handler: @escaping Handler) {
        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        self.incoming = stream
        self.continuation = cont
        self.handler = handler
    }

    func setHandler(_ handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ data: Data) async throws {
        guard !isClosed else { throw DriverError.notConnected }
        sentFrames.append(data)
        let plan = await handler(data)
        switch plan {
        case .reply(let frames, let chunkSize, let merged):
            deliver(frames, chunkSize: chunkSize, merged: merged)
        case .delayed(let frames, let delay, let chunkSize):
            let task = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.deliverIfOpen(frames, chunkSize: chunkSize, merged: false)
            }
            pendingTasks.append(task)
        case .drop:
            break
        case .reject(let ack):
            continuation.yield(ack)
        case .close:
            await close()
        }
    }

    /// Injects an unsolicited headset frame (e.g. physical button press, wear event, battery push).
    func pushUnsolicited(_ data: Data, after delay: Duration = .zero, chunkSize: Int? = nil) {
        guard !isClosed else { return }
        if delay == .zero {
            deliver([data], chunkSize: chunkSize, merged: false)
        } else {
            let task = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.deliverIfOpen([data], chunkSize: chunkSize, merged: false)
            }
            pendingTasks.append(task)
        }
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        for task in pendingTasks { task.cancel() }
        pendingTasks.removeAll()
        continuation.finish()
    }

    private func deliverIfOpen(_ frames: [Data], chunkSize: Int?, merged: Bool) {
        guard !isClosed else { return }
        deliver(frames, chunkSize: chunkSize, merged: merged)
    }

    private func deliver(_ frames: [Data], chunkSize: Int?, merged: Bool) {
        if merged {
            var combined = Data()
            for frame in frames { combined.append(frame) }
            if !combined.isEmpty { continuation.yield(combined) }
            return
        }
        for frame in frames {
            if let chunkSize, chunkSize > 0, frame.count > chunkSize {
                var offset = 0
                while offset < frame.count {
                    let end = min(offset + chunkSize, frame.count)
                    continuation.yield(frame.subdata(in: offset..<end))
                    offset = end
                }
            } else {
                continuation.yield(frame)
            }
        }
    }
}
