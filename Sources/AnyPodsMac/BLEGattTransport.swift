#if os(macOS)
import Foundation
@preconcurrency import CoreBluetooth
import AnyPodsCore

/// BLE GATT `ByteTransport` (one write characteristic + one notify characteristic, CCCD `0x2902` via
/// `peripheral.setNotifyValue(true, for:)`).
///
/// Correlation design:
/// - macOS CoreBluetooth hides peripheral MACs behind opaque UUIDs / Resolvable Private Addresses (RPAs).
/// - A BLE peripheral is NEVER matched to a Classic-paired device by BLE address alone.
/// - Instead, `BLEGattTransport` parses vendor BLE advertisement manufacturer/service data via
///   `BLEAdvertisementMatcher` (Section E of `docs/re/*.md`) and correlates against the Classic `DeviceIdentity`
///   by Classic MAC hint or unique local-name hint. Even after correlation, only the declared GATT service +
///   characteristic UUIDs authorize driver attachment.
/// - Opening a BLE GATT control link never alters CoreAudio routing or Classic A2DP/HFP state.
final class BLEGattTransport: NSObject, ByteTransport, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {

    private let endpoint: BLEEndpointDescriptor
    private let targetIdentity: DeviceIdentity
    private let queue = DispatchQueue(label: "anypods.ble.gatt")

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    private var openContinuation: CheckedContinuation<Void, Error>?
    private var writeContinuation: CheckedContinuation<Void, Error>?
    private var readyToWriteContinuation: CheckedContinuation<Void, Error>?
    private var writeQueue: [(Data, CheckedContinuation<Void, Error>)] = []
    private var isWriting = false
    private var isClosed = false
    private var openTimeoutWork: DispatchWorkItem?

    private let streamPair: (stream: AsyncStream<Data>, continuation: AsyncStream<Data>.Continuation)

    var incoming: AsyncStream<Data> { streamPair.stream }

    private init(endpoint: BLEEndpointDescriptor, targetIdentity: DeviceIdentity) {
        self.endpoint = endpoint
        self.targetIdentity = targetIdentity
        self.streamPair = AsyncStream.makeStream(of: Data.self)
        super.init()
    }

    /// Scans for a peripheral exposing `endpoint.serviceUUID` that correlates to `identity`, connects,
    /// discovers characteristics, and enables CCCD `0x2902` notifications on `endpoint.notifyCharacteristicUUID`.
    static func open(
        for identity: DeviceIdentity,
        endpoint: BLEEndpointDescriptor,
        timeout: TimeInterval = 8
    ) async throws -> BLEGattTransport {
        let transport = BLEGattTransport(endpoint: endpoint, targetIdentity: identity)
        try await transport.connect(timeout: timeout)
        return transport
    }

    /// Quick passive discovery check: returns connected CoreBluetooth peripherals already exposing any of `serviceUUIDs`
    /// whose advertisement/name correlates with `identity` (does not disturb Classic audio).
    static func discoverConnectedServiceUUIDs(
        for identity: DeviceIdentity,
        candidateServiceUUIDs: Set<String>
    ) async -> Set<String> {
        guard !candidateServiceUUIDs.isEmpty else { return [] }
        return await BLEConnectedServiceProbe.probe(identity: identity, serviceUUIDs: candidateServiceUUIDs)
    }

    private func connect(timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: DriverError.notConnected)
                    return
                }
                self.openContinuation = continuation
                let work = DispatchWorkItem { [weak self] in
                    self?.finishOpen(with: .failure(DriverError.timeout))
                    self?.cleanupOnQueue()
                }
                self.openTimeoutWork = work
                self.queue.asyncAfter(deadline: .now() + timeout, execute: work)
                self.central = CBCentralManager(delegate: self, queue: self.queue)
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self, !self.isClosed else {
                    continuation.resume(throwing: DriverError.notConnected)
                    return
                }
                self.writeQueue.append((data, continuation))
                self.drainWritesOnQueue()
            }
        }
    }

    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                self?.cleanupOnQueue()
                continuation.resume()
            }
        }
    }

    // MARK: - Serialized Chunked Writes

    private func drainWritesOnQueue() {
        guard !isWriting, !writeQueue.isEmpty else { return }
        guard !isClosed, let peripheral, let writeChar = writeCharacteristic else {
            let pending = writeQueue
            writeQueue.removeAll()
            for (_, cont) in pending { cont.resume(throwing: DriverError.notConnected) }
            return
        }

        let (payload, cont) = writeQueue.removeFirst()
        let supportsWithoutResp = writeChar.properties.contains(.writeWithoutResponse)
        let writeType: CBCharacteristicWriteType = (endpoint.writeWithoutResponse && supportsWithoutResp)
            ? .withoutResponse
            : (writeChar.properties.contains(.write) ? .withResponse : .withoutResponse)

        let maxLen = max(20, peripheral.maximumWriteValueLength(for: writeType))
        let chunks = Self.chunk(payload, maxLength: maxLen)

        isWriting = true
        if writeType == .withoutResponse {
            writeChunksWithoutResponse(chunks, index: 0, on: peripheral, char: writeChar, finalContinuation: cont)
        } else {
            writeChunksSequentially(chunks, index: 0, on: peripheral, char: writeChar, finalContinuation: cont)
        }
    }

    private func writeChunksWithoutResponse(
        _ chunks: [Data],
        index: Int,
        on peripheral: CBPeripheral,
        char: CBCharacteristic,
        finalContinuation: CheckedContinuation<Void, Error>
    ) {
        guard !isClosed else {
            isWriting = false
            finalContinuation.resume(throwing: DriverError.notConnected)
            return
        }
        guard index < chunks.count else {
            isWriting = false
            finalContinuation.resume()
            drainWritesOnQueue()
            return
        }

        let chunk = chunks[index]
        if peripheral.canSendWriteWithoutResponse {
            peripheral.writeValue(chunk, for: char, type: .withoutResponse)
            writeChunksWithoutResponse(chunks, index: index + 1, on: peripheral, char: char, finalContinuation: finalContinuation)
            return
        }

        Task { [weak self] in
            do {
                try await self?.waitUntilReadyToSendWithoutResponse()
                self?.queue.async {
                    guard let self, !self.isClosed else {
                        finalContinuation.resume(throwing: DriverError.notConnected)
                        return
                    }
                    peripheral.writeValue(chunk, for: char, type: .withoutResponse)
                    self.writeChunksWithoutResponse(chunks, index: index + 1, on: peripheral, char: char, finalContinuation: finalContinuation)
                }
            } catch {
                self?.queue.async {
                    self?.isWriting = false
                    finalContinuation.resume(throwing: error)
                    self?.drainWritesOnQueue()
                }
            }
        }
    }

    private func waitUntilReadyToSendWithoutResponse() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self, !self.isClosed else {
                    cont.resume(throwing: DriverError.notConnected)
                    return
                }
                if self.peripheral?.canSendWriteWithoutResponse == true {
                    cont.resume()
                    return
                }
                self.readyToWriteContinuation = cont
            }
        }
    }

    private func writeChunksSequentially(
        _ chunks: [Data],
        index: Int,
        on peripheral: CBPeripheral,
        char: CBCharacteristic,
        finalContinuation: CheckedContinuation<Void, Error>
    ) {
        guard !isClosed else {
            isWriting = false
            finalContinuation.resume(throwing: DriverError.notConnected)
            return
        }
        guard index < chunks.count else {
            isWriting = false
            finalContinuation.resume()
            drainWritesOnQueue()
            return
        }

        let chunk = chunks[index]
        Task { [weak self] in
            do {
                try await self?.writeSingleWithResponse(chunk, on: peripheral, char: char)
                self?.queue.async {
                    self?.writeChunksSequentially(chunks, index: index + 1, on: peripheral, char: char, finalContinuation: finalContinuation)
                }
            } catch {
                self?.queue.async {
                    self?.isWriting = false
                    finalContinuation.resume(throwing: error)
                    self?.drainWritesOnQueue()
                }
            }
        }
    }

    private func writeSingleWithResponse(_ data: Data, on peripheral: CBPeripheral, char: CBCharacteristic) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self, !self.isClosed else {
                    cont.resume(throwing: DriverError.notConnected)
                    return
                }
                self.writeContinuation = cont
                peripheral.writeValue(data, for: char, type: .withResponse)
            }
        }
    }

    static func chunk(_ data: Data, maxLength: Int) -> [Data] {
        guard maxLength > 0, data.count > maxLength else { return [data] }
        var parts: [Data] = []
        var offset = 0
        while offset < data.count {
            let end = min(offset + maxLength, data.count)
            parts.append(data.subdata(in: offset..<end))
            offset = end
        }
        return parts
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard openContinuation != nil else { return }
        guard central.state == .poweredOn else {
            if central.state == .poweredOff || central.state == .unauthorized || central.state == .unsupported {
                finishOpen(with: .failure(DriverError.transportUnavailable("BLE unavailable (\(central.state.rawValue))")))
            }
            return
        }

        let serviceCBUUID = CBUUID(string: endpoint.serviceUUID)

        // First check already-connected peripherals exposing this GATT service, correlated by name/hint.
        let connected = central.retrieveConnectedPeripherals(withServices: [serviceCBUUID])
        if let matched = connected.first(where: { matchesTarget(peripheral: $0, advertisementData: [:]) }) {
            trace("BLE GATT: reusing connected peripheral for service \(endpoint.serviceUUID)")
            connectPeripheral(matched, via: central)
            return
        }

        trace("BLE GATT: scanning for service \(endpoint.serviceUUID)")
        central.scanForPeripherals(withServices: [serviceCBUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard self.peripheral == nil else { return }
        guard matchesTarget(peripheral: peripheral, advertisementData: advertisementData) else { return }
        central.stopScan()
        trace("BLE GATT: correlated peripheral for service \(endpoint.serviceUUID) (RSSI \(RSSI.intValue) dBm)")
        connectPeripheral(peripheral, via: central)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([CBUUID(string: endpoint.serviceUUID)])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finishOpen(with: .failure(error ?? DriverError.transportUnavailable("BLE connect failed")))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        cleanupOnQueue(disconnectError: error ?? DriverError.notConnected)
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            finishOpen(with: .failure(error))
            return
        }
        let targetService = CBUUID(string: endpoint.serviceUUID)
        guard let service = peripheral.services?.first(where: { $0.uuid == targetService }) else {
            finishOpen(with: .failure(DriverError.transportUnavailable("BLE service \(endpoint.serviceUUID) missing")))
            return
        }
        let chars = Array(Set([
            CBUUID(string: endpoint.writeCharacteristicUUID),
            CBUUID(string: endpoint.notifyCharacteristicUUID),
        ]))
        peripheral.discoverCharacteristics(chars, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            finishOpen(with: .failure(error))
            return
        }
        let writeUUID = CBUUID(string: endpoint.writeCharacteristicUUID)
        let notifyUUID = CBUUID(string: endpoint.notifyCharacteristicUUID)
        writeCharacteristic = service.characteristics?.first { $0.uuid == writeUUID }
        notifyCharacteristic = service.characteristics?.first { $0.uuid == notifyUUID }

        guard writeCharacteristic != nil, let notifyChar = notifyCharacteristic else {
            finishOpen(with: .failure(DriverError.transportUnavailable("BLE characteristics missing for \(endpoint.serviceUUID)")))
            return
        }
        // CoreBluetooth writes CCCD 0x2902 automatically when enabling notifications.
        peripheral.setNotifyValue(true, for: notifyChar)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            finishOpen(with: .failure(error))
            return
        }
        guard characteristic.uuid == CBUUID(string: endpoint.notifyCharacteristicUUID) else { return }
        if characteristic.isNotifying {
            trace("BLE GATT: CCCD notifications enabled on \(endpoint.notifyCharacteristicUUID)")
            finishOpen(with: .success(()))
        } else {
            finishOpen(with: .failure(DriverError.transportUnavailable("BLE notify disabled")))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let cont = writeContinuation else { return }
        writeContinuation = nil
        if let error { cont.resume(throwing: error) } else { cont.resume() }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let cont = readyToWriteContinuation else { return }
        readyToWriteContinuation = nil
        cont.resume()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value, !value.isEmpty else { return }
        streamPair.continuation.yield(value)
    }

    // MARK: - Helpers

    private func connectPeripheral(_ peripheral: CBPeripheral, via central: CBCentralManager) {
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    private func matchesTarget(peripheral: CBPeripheral, advertisementData: [String: Any]) -> Bool {
        let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let hint = mfgData.flatMap { BLEAdvertisementMatcher.parseManufacturerData($0) }
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        return BLEAdvertisementMatcher.correlate(hint: hint, localName: localName, against: [targetIdentity]) != nil
    }

    private func finishOpen(with result: Result<Void, Error>) {
        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        guard let cont = openContinuation else { return }
        openContinuation = nil
        cont.resume(with: result)
    }

    private func cleanupOnQueue(disconnectError: Error = DriverError.notConnected) {
        isClosed = true
        isWriting = false
        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        central?.stopScan()
        if let peripheral, let notifyChar = notifyCharacteristic, notifyChar.isNotifying {
            peripheral.setNotifyValue(false, for: notifyChar)
        }
        if let peripheral, let central {
            central.cancelPeripheralConnection(peripheral)
        }
        if let cont = openContinuation {
            openContinuation = nil
            cont.resume(throwing: disconnectError)
        }
        if let cont = writeContinuation {
            writeContinuation = nil
            cont.resume(throwing: disconnectError)
        }
        if let cont = readyToWriteContinuation {
            readyToWriteContinuation = nil
            cont.resume(throwing: disconnectError)
        }
        let pending = writeQueue
        writeQueue.removeAll()
        for (_, cont) in pending { cont.resume(throwing: disconnectError) }
        streamPair.continuation.finish()
        peripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
    }
}

/// Short-lived CoreBluetooth probe checking already-connected peripherals exposing known vendor GATT services.
private final class BLEConnectedServiceProbe: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private let identity: DeviceIdentity
    private let serviceUUIDs: Set<String>
    private let queue = DispatchQueue(label: "anypods.ble.probe")
    private var central: CBCentralManager?
    private var continuation: CheckedContinuation<Set<String>, Never>?
    private var timeoutWork: DispatchWorkItem?

    static func probe(identity: DeviceIdentity, serviceUUIDs: Set<String>) async -> Set<String> {
        await withCheckedContinuation { cont in
            let probe = BLEConnectedServiceProbe(identity: identity, serviceUUIDs: serviceUUIDs, continuation: cont)
            probe.start()
        }
    }

    private init(identity: DeviceIdentity, serviceUUIDs: Set<String>, continuation: CheckedContinuation<Set<String>, Never>) {
        self.identity = identity
        self.serviceUUIDs = serviceUUIDs
        self.continuation = continuation
        super.init()
    }

    private func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let work = DispatchWorkItem { [weak self] in self?.finish([]) }
            self.timeoutWork = work
            self.queue.asyncAfter(deadline: .now() + 1.2, execute: work)
            self.central = CBCentralManager(delegate: self, queue: self.queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            if central.state != .unknown && central.state != .resetting { finish([]) }
            return
        }
        var found: Set<String> = []
        for uuid in serviceUUIDs {
            let peripherals = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: uuid)])
            if peripherals.contains(where: {
                BLEAdvertisementMatcher.correlate(hint: nil, localName: $0.name, against: [identity]) != nil
            }) {
                found.insert(uuid.uppercased())
            }
        }
        finish(found)
    }

    private func finish(_ result: Set<String>) {
        timeoutWork?.cancel()
        timeoutWork = nil
        guard let cont = continuation else { return }
        continuation = nil
        central = nil
        cont.resume(returning: result)
    }
}
#endif
