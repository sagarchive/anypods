#if os(macOS)
import Foundation
import IOBluetooth
import Observation
import AnyPodsCore

/// Timestamped, address-redacted diagnostic entry for the Diagnostics view and `ANYPODS_DEBUG=1`.
struct TraceEntry: Identifiable, Hashable {
    let id = UUID()
    let timestamp: Date
    let message: String
}

/// Shared ring-buffer log so both `ANYPODS_DEBUG=1` stderr and the in-app Diagnostics panel see every step.
@MainActor
@Observable
final class DiagnosticLog {
    static let shared = DiagnosticLog()
    private(set) var entries: [TraceEntry] = []
    private let maxEntries = 200

    func record(_ message: String) {
        if ProcessInfo.processInfo.environment["ANYPODS_DEBUG"] != nil {
            fputs("[hh] \(message)\n", stderr)
        }
        entries.append(TraceEntry(timestamp: .now, message: message))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    func clear() { entries.removeAll() }

    func exportText(deviceSummary: String) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        var lines = [
            "AnyPods Diagnostics (Bluetooth addresses masked)",
            deviceSummary,
            "---"
        ]
        for entry in entries {
            let masked = entry.message.replacingOccurrences(of: "([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}", with: "xx:xx:xx:xx:xx:xx", options: .regularExpression)
            lines.append("[\(fmt.string(from: entry.timestamp))] \(masked)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Set ANYPODS_DEBUG=1 to trace the connection steps on stderr; always captured in Diagnostics.
private let traceStart = Date()

func trace(_ message: @autoclosure () -> String) {
    let text = "+\(Int(Date().timeIntervalSince(traceStart) * 1000))ms " + message()
    if ProcessInfo.processInfo.environment["ANYPODS_DEBUG"] != nil {
        fputs("[hh] \(text)\n", stderr)
    }
    Task { @MainActor in
        let log = DiagnosticLog.shared
        // Avoid double-printing to stderr when recording from off-main callers.
        log.recordSilent(text)
    }
}

private extension DiagnosticLog {
    func recordSilent(_ message: String) {
        entries.append(TraceEntry(timestamp: .now, message: message))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }
}

/// Parsed SDP service record exposed by a Bluetooth headset.
struct DiscoveredSDPService: Identifiable, Hashable, Sendable {
    let id = UUID()
    let name: String
    let uuids: [String]
    let rfcommChannel: UInt8?
    let l2capPSM: UInt16?
}

/// The paired headset has no control service we speak (as opposed to a transient failure worth retrying).
enum LinkError: Error { case noControlService }

/// RFCOMM control channel to a paired headset, found by SDP service UUID (never by a hard-coded channel).
/// Every IOBluetooth call is pinned to `@MainActor` so delegate/RunLoop callbacks fire reliably on macOS.
/// Closing only closes the RFCOMM channel; the baseband link stays up so audio keeps playing.
final class RFCOMMTransport: NSObject, ByteTransport, IOBluetoothRFCOMMChannelDelegate, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var channel: IOBluetoothRFCOMMChannel?
    private var opening: CheckedContinuation<Void, Error>?

    private override init() {
        (incoming, continuation) = AsyncStream<Data>.makeStream()
        super.init()
    }

    // MARK: Paired Device & SDP Discovery (strictly @MainActor)

    @MainActor
    static func pairedDevice(forAddress address: String) -> IOBluetoothDevice? {
        let normalized = normalizeAddress(address)
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        if let match = paired.first(where: { normalizeAddress($0.addressString ?? "") == normalized }) {
            return match
        }
        return IOBluetoothDevice(addressString: address)
    }

    @MainActor
    static func discoverServices(
        address: String,
        forceRefresh: Bool = false,
        knownControlUUIDs: Set<String> = DriverRegistry.defaultRegistry().knownRFCOMMServiceUUIDs
    ) async throws -> [DiscoveredSDPService] {
        guard let device = pairedDevice(forAddress: address) else {
            throw DriverError.transportUnavailable("paired device not found")
        }
        let normalizedKnown = Set(knownControlUUIDs.map { $0.lowercased() })
        var services = parseServices(from: device, knownControlUUIDs: normalizedKnown)
        trace("cached SDP records: \(services.count)")

        let hasKnownControl = services.contains { svc in
            svc.rfcommChannel != nil && svc.uuids.contains { normalizedKnown.contains($0) }
        }
        if forceRefresh || services.isEmpty || !hasKnownControl {
            do {
                try await SDPQuery().run(device)
                services = parseServices(from: device, knownControlUUIDs: normalizedKnown)
                trace("after SDP query: \(services.count) record(s)")
            } catch {
                // Retry once with a freshly resolved device handle (macOS sometimes drops the first SDP callback after reconnect).
                trace("first SDP query failed (\(error)); retrying once")
                try? await Task.sleep(for: .milliseconds(400))
                let fresh = IOBluetoothDevice(addressString: address) ?? device
                try await SDPQuery().run(fresh)
                services = parseServices(from: fresh, knownControlUUIDs: normalizedKnown)
                trace("after retry SDP query: \(services.count) record(s)")
            }
        }
        return services
    }

    @MainActor
    static func open(address: String, serviceUUID: String, prediscovered: [DiscoveredSDPService]? = nil) async throws -> RFCOMMTransport {
        guard let device = pairedDevice(forAddress: address) else {
            throw DriverError.transportUnavailable("paired device not found")
        }
        let target = serviceUUID.lowercased()

        // 1. Check pre-discovered SDP services if already queried.
        if let channelID = prediscovered?.first(where: { $0.rfcommChannel != nil && $0.uuids.contains(target) })?.rfcommChannel {
            trace("using discovered RFCOMM channel \(channelID) for \(target)")
            let transport = RFCOMMTransport()
            try await transport.openChannel(on: device, id: channelID)
            trace("RFCOMM channel \(channelID) open")
            return transport
        }

        // 2. Direct API lookup OR attribute scan on cached records.
        if let channelID = lookupChannel(on: device, targetUUID: target) {
            trace("cached SDP hit for \(target) on RFCOMM channel \(channelID)")
            let transport = RFCOMMTransport()
            try await transport.openChannel(on: device, id: channelID)
            trace("RFCOMM channel \(channelID) open")
            return transport
        }

        // 3. Perform live SDP query on MainActor (with one retry on transient macOS flake).
        let discovered = try await discoverServices(address: address, forceRefresh: true)
        let refreshedDevice = pairedDevice(forAddress: address) ?? device

        if let channelID = discovered.first(where: { $0.rfcommChannel != nil && $0.uuids.contains(target) })?.rfcommChannel
            ?? lookupChannel(on: refreshedDevice, targetUUID: target) {
            trace("resolved \(target) on RFCOMM channel \(channelID)")
            let transport = RFCOMMTransport()
            try await transport.openChannel(on: refreshedDevice, id: channelID)
            trace("RFCOMM channel \(channelID) open")
            return transport
        }

        let summary = discovered.map { "\($0.name)[ch=\($0.rfcommChannel.map(String.init) ?? "-")]" }.joined(separator: ", ")
        trace("UUID \(target) not in SDP (\(discovered.count) records: \(summary))")
        throw LinkError.noControlService
    }

    @MainActor
    private static func lookupChannel(on device: IOBluetoothDevice, targetUUID: String, scanRecords: Bool = true) -> BluetoothRFCOMMChannelID? {
        if let uuid = sdpUUID(targetUUID), let record = device.getServiceRecord(for: uuid) {
            var channelID: BluetoothRFCOMMChannelID = 0
            if record.getRFCOMMChannelID(&channelID) == kIOReturnSuccess {
                return channelID
            }
        }
        guard scanRecords else { return nil }
        // Fallback: inspect every attribute of every SDP record (handles cases where getServiceRecord misses 128-bit UUIDs).
        for svc in parseServices(from: device) {
            if let ch = svc.rfcommChannel, svc.uuids.contains(targetUUID) {
                return ch
            }
        }
        return nil
    }

    @MainActor
    private static func parseServices(
        from device: IOBluetoothDevice,
        knownControlUUIDs: Set<String> = Set(DriverRegistry.defaultRegistry().knownRFCOMMServiceUUIDs.map { $0.lowercased() })
    ) -> [DiscoveredSDPService] {
        let records = (device.services as? [IOBluetoothSDPServiceRecord]) ?? []

        // Walking record attributes yields no UUIDs on some headsets (seen on a Sony WH-ULT900N), while macOS's own
        // UUID lookup resolves correctly. Ask it directly for each control service we speak, and tag the matching channel.
        var controlByChannel: [BluetoothRFCOMMChannelID: [String]] = [:]
        for uuid in knownControlUUIDs {
            if let channel = lookupChannel(on: device, targetUUID: uuid, scanRecords: false) {
                controlByChannel[channel, default: []].append(uuid)
            }
        }

        return records.map { record in
            var channel: BluetoothRFCOMMChannelID = 0
            var psm: BluetoothL2CAPPSM = 0
            let hasRFCOMM = record.getRFCOMMChannelID(&channel) == kIOReturnSuccess
            let hasL2CAP = record.getL2CAPPSM(&psm) == kIOReturnSuccess
            let tagged = hasRFCOMM ? (controlByChannel[channel] ?? []) : []
            return DiscoveredSDPService(
                name: record.getServiceName() ?? "(unnamed service)",
                uuids: Array(Set(extractUUIDs(from: record) + tagged)).sorted(),
                rfcommChannel: hasRFCOMM ? channel : nil,
                l2capPSM: hasL2CAP ? psm : nil
            )
        }
    }

    private static func normalizeAddress(_ address: String) -> String {
        address.lowercased().replacingOccurrences(of: ":", with: "-")
    }

    private static func sdpUUID(_ string: String) -> IOBluetoothSDPUUID? {
        guard let uuid = UUID(uuidString: string) else { return nil }
        return withUnsafeBytes(of: uuid.uuid) { IOBluetoothSDPUUID(bytes: $0.baseAddress, length: 16) }
    }

    private static func uuidString(_ uuid: IOBluetoothSDPUUID) -> String {
        var b = [UInt8](uuid as Data)
        let base: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
                             0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB]
        if b.count == 2 { b = [0, 0] + b + base[4...] }
        else if b.count == 4 { b += base[4...] }
        guard b.count == 16 else { return b.map { String(format: "%02x", $0) }.joined() }
        let h = b.map { String(format: "%02x", $0) }
        return [h[0..<4], h[4..<6], h[6..<8], h[8..<10], h[10..<16]].map { $0.joined() }.joined(separator: "-")
    }

    private static func extractUUIDs(in element: IOBluetoothSDPDataElement, depth: Int = 0) -> [String] {
        if let u = element.getUUIDValue() { return [uuidString(u)] }
        guard depth < 6, let children = element.getArrayValue() else { return [] }
        return children.flatMap { child -> [String] in
            if let e = child as? IOBluetoothSDPDataElement { return extractUUIDs(in: e, depth: depth + 1) }
            if let u = child as? IOBluetoothSDPUUID { return [uuidString(u)] }
            return []
        }
    }

    private static func extractUUIDs(from record: IOBluetoothSDPServiceRecord) -> [String] {
        var found: [String] = []
        for attribute in record.attributes.values {
            if let a = attribute as? IOBluetoothSDPServiceAttribute, let e = a.getDataElement() {
                found += extractUUIDs(in: e)
            }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0).inserted }
    }

    @MainActor
    private func openChannel(on device: IOBluetoothDevice, id: BluetoothRFCOMMChannelID) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            opening = c
            var opened: IOBluetoothRFCOMMChannel?
            let status = device.openRFCOMMChannelAsync(&opened, withChannelID: id, delegate: self)
            channel = opened
            if status != kIOReturnSuccess {
                finishOpening(.failure(DriverError.transportUnavailable("could not open channel \(id) (\(status))")))
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                self?.finishOpening(.failure(DriverError.timeout))
            }
        }
    }

    @MainActor
    private func finishOpening(_ result: Result<Void, Error>) {
        guard let c = opening else { return }
        opening = nil
        if case .failure = result { _ = channel?.close(); channel = nil } // don't leave a half-open channel with no reader
        c.resume(with: result)
    }

    // MARK: ByteTransport

    func send(_ data: Data) async throws {
        trace("tx \(data.map { String(format: "%02x", $0) }.joined())")
        try await MainActor.run {
            guard let channel = self.channel, channel.isOpen() else { throw DriverError.notConnected }
            let mtu = max(Int(channel.getMTU()), 1)
            var offset = 0
            while offset < data.count {
                let chunk = data[offset..<min(offset + mtu, data.count)]
                let status = chunk.withUnsafeBytes {
                    channel.writeSync(UnsafeMutableRawPointer(mutating: $0.baseAddress), length: UInt16(chunk.count))
                }
                guard status == kIOReturnSuccess else {
                    throw DriverError.transportUnavailable("write failed (\(status))")
                }
                offset += chunk.count
            }
        }
    }

    func close() async {
        await MainActor.run {
            _ = self.channel?.close()
            self.channel = nil
        }
        continuation.finish()
    }

    // MARK: IOBluetoothRFCOMMChannelDelegate

    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        Task { @MainActor in
            self.finishOpening(
                error == kIOReturnSuccess
                    ? .success(())
                    : .failure(DriverError.transportUnavailable("open failed (\(error))"))
            )
        }
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        let copy = Data(bytes: dataPointer, count: dataLength)
        trace("rx \(copy.map { String(format: "%02x", $0) }.joined())")
        continuation.yield(copy)
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        continuation.finish()
    }
}

/// One SDP query with a timeout, pinned strictly to `@MainActor` so IOBluetooth's RunLoop callback always fires.
@MainActor
private final class SDPQuery: NSObject {
    private var continuation: CheckedContinuation<Void, Error>?

    func run(_ device: IOBluetoothDevice) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            continuation = c
            let status = device.performSDPQuery(self)
            if status != kIOReturnSuccess {
                finish(.failure(DriverError.transportUnavailable("SDP query could not start (\(status))")))
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                self?.finish(.failure(DriverError.timeout))
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(with: result)
    }

    @objc nonisolated func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        Task { @MainActor in
            self.finish(
                status == kIOReturnSuccess
                    ? .success(())
                    : .failure(DriverError.transportUnavailable("SDP query failed (\(status))"))
            )
        }
    }
}
#endif
