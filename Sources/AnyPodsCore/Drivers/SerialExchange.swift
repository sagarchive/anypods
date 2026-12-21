import Foundation

/// Shared serialized request/reply coordinator for Bluetooth headset drivers.
///
/// Guarantees:
/// - Strict FIFO serialization (one in-flight exchange at a time per device).
/// - Waiter registration happens synchronously BEFORE bytes hit the transport, preventing
///   fast-reply races where a response arrives before the waiter is installed.
/// - Bounded timeouts whose sleep tasks are cancelled immediately upon reply or failure.
/// - Unsolicited packets pass through (`deliver(_:)` returns `false`) without disturbing waiters.
/// - `failAll(_:)` deterministically drains all pending waiters on disconnect or link drop.
public actor SerialExchange<Packet: Sendable> {
    private struct Waiter {
        let matches: @Sendable (Packet) -> Bool
        /// Called once, on this actor, with the reply or the failure.
        let complete: (Result<Packet, Error>) -> Void
        var timeoutTask: Task<Void, Never>?
    }

    /// Collects the replies of one batch; only touched on the actor.
    private final class BatchState: @unchecked Sendable {   // only ever touched on the actor
        var results: [Packet?]
        var remaining: Int
        var continuation: CheckedContinuation<Void, Never>?
        init(count: Int) { results = Array(repeating: nil, count: count); remaining = count }
        func record(_ index: Int, _ result: Result<Packet, Error>) {
            if case .success(let packet) = result { results[index] = packet }
            remaining -= 1
            if remaining == 0 { continuation?.resume(); continuation = nil }
        }
    }

    private var busy = false
    private var turnQueue: [CheckedContinuation<Void, Never>] = []
    private var waiters: [UUID: Waiter] = [:]

    public init() {}

    /// Runs one serialized request/reply exchange: acquires the FIFO turn, registers the waiter
    /// before calling `send`, waits for a matching packet or `timeout`, and releases the turn.
    public func exchange(
        timeout: Duration,
        send: @escaping @Sendable () async throws -> Void,
        matching matches: @escaping @Sendable (Packet) -> Bool
    ) async throws -> Packet {
        await acquireTurn()
        defer { releaseTurn() }

        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.finish(id, .failure(DriverError.timeout))
            }
            waiters[id] = Waiter(matches: matches, complete: { continuation.resume(with: $0) }, timeoutTask: timeoutTask)
            Task { [weak self] in
                do {
                    try await send()
                } catch {
                    await self?.finish(id, .failure(error))
                }
            }
        }
    }

    /// Waits for an unsolicited or expected packet without sending anything (e.g. initial push on connect).
    public func waitForNext(
        timeout: Duration,
        matching matches: @escaping @Sendable (Packet) -> Bool
    ) async throws -> Packet {
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.finish(id, .failure(DriverError.timeout))
            }
            waiters[id] = Waiter(matches: matches, complete: { continuation.resume(with: $0) }, timeoutTask: timeoutTask)
        }
    }

    /// Sends several requests back to back and collects their replies, in the order given (`nil` = no reply in time).
    /// Every waiter is registered before the first byte is sent. One turn for the whole batch, so it cannot interleave
    /// with another exchange. Use it only for reads the device is known to answer out of lock-step.
    public func exchangeBatch(
        timeout: Duration,
        items: [(send: @Sendable () async throws -> Void, matches: @Sendable (Packet) -> Bool)]
    ) async -> [Packet?] {
        guard !items.isEmpty else { return [] }
        await acquireTurn()
        defer { releaseTurn() }
        let state = BatchState(count: items.count)
        var ids: [UUID] = []
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            state.continuation = continuation
            for (index, item) in items.enumerated() {
                let id = UUID()
                ids.append(id)
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    await self?.finish(id, .failure(DriverError.timeout))
                }
                waiters[id] = Waiter(matches: item.matches, complete: { state.record(index, $0) }, timeoutTask: timeoutTask)
            }
            let sendIDs = ids
            let sends = items.map(\.send)
            Task { [weak self] in
                for (index, send) in sends.enumerated() {   // frames leave in the order given
                    do { try await send() } catch { await self?.finish(sendIDs[index], .failure(error)) }
                }
            }
        }
        return state.results
    }

    /// Routes an incoming packet to the first matching waiter.
    /// Returns `true` if a waiter consumed the packet, `false` if it should be handled as unsolicited.
    @discardableResult
    public func deliver(_ packet: Packet) -> Bool {
        guard let (id, _) = waiters.first(where: { $0.value.matches(packet) }) else {
            return false
        }
        finish(id, .success(packet))
        return true
    }

    /// Fails all pending waiters (e.g. on disconnect or transport drop).
    public func failAll(_ error: Error) {
        for id in Array(waiters.keys) {
            finish(id, .failure(error))
        }
    }

    // MARK: - Internal

    private func acquireTurn() async {
        if busy {
            await withCheckedContinuation { turnQueue.append($0) }
        } else {
            busy = true
        }
    }

    private func releaseTurn() {
        if turnQueue.isEmpty {
            busy = false
        } else {
            turnQueue.removeFirst().resume()
        }
    }

    private func finish(_ id: UUID, _ result: Result<Packet, Error>) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeoutTask?.cancel()
        waiter.complete(result)
    }
}
