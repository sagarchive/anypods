#if os(macOS)
import Foundation
import IOBluetooth
import AnyPodsCore

/// Result of resolving, opening, connecting, and reading capabilities for a matched headphone driver.
struct AttachedDriver: Sendable {
    let driver: any HeadphoneDriver
    let capabilities: HeadphoneCapabilities
    let services: [DiscoveredSDPService]
    let transportKind: TransportKind
    let rfcommChannel: UInt8?
    let matchedServiceUUID: String
}

/// Owns `DriverRegistry` and turns discovered Bluetooth services into a connected, capability-probed driver.
///
/// Flow:
/// 1. Discover Classic SDP services (and, only if no Classic RFCOMM control service matches, probe connected BLE GATT).
/// 2. Ask `DriverRegistry.resolve` — brand/name alone NEVER selects a driver.
/// 3. Build the required `ByteTransport` (`RFCOMMTransport` or `BLEGattTransport`).
/// 4. Connect (read-only inquiries only) and call `readCapabilities()`.
@MainActor
final class DriverCoordinator {
    let registry: DriverRegistry

    init(registry: DriverRegistry = DriverRegistry.defaultRegistry()) {
        self.registry = registry
    }

    func attach(
        device: IOBluetoothDevice,
        address: String,
        name: String,
        callbacks: DriverCallbacks
    ) async throws -> AttachedDriver {
        let services = try await RFCOMMTransport.discoverServices(
            address: address,
            knownControlUUIDs: registry.knownRFCOMMServiceUUIDs
        )
        let rfcommUUIDs = Set(services.flatMap(\.uuids).map { $0.uppercased() })

        trace("SDP discovered \(services.count) service(s) for \(name)")
        for svc in services {
            let chDesc = svc.rfcommChannel.map { "RFCOMM ch \($0)" } ?? (svc.l2capPSM.map { "L2CAP 0x\(String($0, radix: 16))" } ?? "no channel")
            trace("  service '\(svc.name)' (\(chDesc)): \(svc.uuids.joined(separator: ", "))")
        }

        let identity = DeviceIdentity(
            displayName: name,
            bluetoothAddress: address,
            formFactor: DeviceFormFactor.infer(name: name, minorClass: UInt32(device.deviceClassMinor))
        )

        // Prefer vendor-unique Classic RFCOMM first; only probe BLE GATT when no vendor-unique RFCOMM
        // service matched AND the device's inferred brand corresponds to a registered BLE driver.
        // Generic SPP (`00001101-...`) is only used when `brandHint` matches Bose or JBL.
        var resolution = registry.resolve(rfcommServiceUUIDs: rfcommUUIDs, brandHint: nil)
        if resolution == nil {
            let bleCandidates = registry.bleCandidateServiceUUIDs(for: identity.brand)
            if !bleCandidates.isEmpty {
                let bleUUIDs = await BLEGattTransport.discoverConnectedServiceUUIDs(
                    for: identity,
                    candidateServiceUUIDs: bleCandidates
                )
                if !bleUUIDs.isEmpty {
                    trace("BLE GATT probe found service(s) for \(name): \(bleUUIDs.sorted().joined(separator: ", "))")
                    resolution = registry.resolve(rfcommServiceUUIDs: rfcommUUIDs, bleServiceUUIDs: bleUUIDs, brandHint: identity.brand)
                }
            }
        }
        if resolution == nil {
            resolution = registry.resolve(rfcommServiceUUIDs: rfcommUUIDs, brandHint: identity.brand)
        }

        guard let resolution else {
            throw LinkError.noControlService
        }

        let transport: any ByteTransport
        let matchedChannel: UInt8?

        switch resolution.requirement {
        case .rfcomm:
            let lowerUUID = resolution.matchedServiceUUID.lowercased()
            matchedChannel = services.first(where: { $0.rfcommChannel != nil && $0.uuids.contains(lowerUUID) })?.rfcommChannel
            transport = try await RFCOMMTransport.open(
                address: address,
                serviceUUID: lowerUUID,
                prediscovered: services
            )
        case .bleGatt(let endpoint):
            matchedChannel = nil
            transport = try await BLEGattTransport.open(for: identity, endpoint: endpoint)
        }

        let driver = resolution.registration.makeDriver(
            transport: transport,
            transportKind: resolution.requirement.kind,
            callbacks: callbacks
        )
        let capabilities: HeadphoneCapabilities
        do {
            try await driver.connect(to: identity)
            capabilities = try await driver.readCapabilities()
        } catch {
            await driver.disconnect()
            throw error
        }

        return AttachedDriver(
            driver: driver,
            capabilities: capabilities,
            services: services,
            transportKind: resolution.requirement.kind,
            rfcommChannel: matchedChannel,
            matchedServiceUUID: resolution.matchedServiceUUID
        )
    }
}
#endif
