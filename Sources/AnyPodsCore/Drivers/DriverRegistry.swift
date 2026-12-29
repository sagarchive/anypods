import Foundation

/// A registered driver factory paired with its declarative service-UUID / transport manifest.
public struct DriverRegistration: Sendable {
    public let descriptor: DriverDescriptor
    public let confidence: SupportConfidence
    private let factory: @Sendable (any ByteTransport, TransportKind, DriverCallbacks) -> any HeadphoneDriver

    public init(
        descriptor: DriverDescriptor,
        confidence: SupportConfidence = .protocolKnown,
        factory: @escaping @Sendable (any ByteTransport, DriverCallbacks) -> any HeadphoneDriver
    ) {
        self.descriptor = descriptor
        self.confidence = confidence
        self.factory = { transport, _, callbacks in factory(transport, callbacks) }
    }

    public init(
        descriptor: DriverDescriptor,
        confidence: SupportConfidence = .protocolKnown,
        transportAwareFactory: @escaping @Sendable (any ByteTransport, TransportKind, DriverCallbacks) -> any HeadphoneDriver
    ) {
        self.descriptor = descriptor
        self.confidence = confidence
        self.factory = transportAwareFactory
    }

    public func makeDriver(
        transport: any ByteTransport,
        transportKind: TransportKind = .rfcomm,
        callbacks: DriverCallbacks = DriverCallbacks()
    ) -> any HeadphoneDriver {
        factory(transport, transportKind, callbacks)
    }
}

/// Result of resolving a discovered set of Bluetooth service UUIDs against `DriverRegistry`.
public struct DriverResolution: Sendable {
    public let registration: DriverRegistration
    public let requirement: DriverTransportRequirement
    public let matchedServiceUUID: String

    public init(registration: DriverRegistration, requirement: DriverTransportRequirement, matchedServiceUUID: String) {
        self.registration = registration
        self.requirement = requirement
        self.matchedServiceUUID = matchedServiceUUID
    }
}

/// Central driver matcher. Selects drivers strictly by discovered Bluetooth service UUIDs
/// (never by device brand or name alone), prioritizing vendor-unique RFCOMM over BLE GATT,
/// and gating generic standard SPP (`00001101-...`) on a matching brand hint so unrelated
/// serial devices are never mis-attached.
public struct DriverRegistry: Sendable {
    public static let genericSPPUUID = "00001101-0000-1000-8000-00805F9B34FB"

    public let registrations: [DriverRegistration]

    public init(registrations: [DriverRegistration] = []) {
        self.registrations = registrations
    }

    /// All RFCOMM service UUIDs declared by registered drivers (uppercase canonical form).
    public var knownRFCOMMServiceUUIDs: Set<String> {
        Set(registrations.flatMap(\.descriptor.rfcommServiceUUIDs))
    }

    /// All BLE GATT service UUIDs declared by registered drivers (uppercase canonical form).
    public var knownBLEServiceUUIDs: Set<String> {
        Set(registrations.flatMap { $0.descriptor.bleEndpoints.map(\.serviceUUID) })
    }

    /// Returns BLE GATT service UUIDs worth probing ONLY when `brand` matches a registered driver
    /// that declares a BLE transport. Prevents unrelated headsets (e.g. AirPods, Sony RFCOMM-only)
    /// from incurring a CoreBluetooth scan timeout when no Classic RFCOMM control service exists.
    public func bleCandidateServiceUUIDs(for brand: HeadphoneBrand) -> Set<String> {
        guard brand != .unknown && brand != .other else { return [] }
        return Set(
            registrations
                .filter { $0.descriptor.brands.contains(brand) }
                .flatMap { $0.descriptor.bleEndpoints.map(\.serviceUUID) }
        )
    }

    public var registeredDriverIDs: [String] {
        registrations.map(\.descriptor.id).sorted()
    }

    /// Resolves the best driver registration using discovered RFCOMM/BLE service UUIDs.
    /// Order:
    /// 1. Vendor-unique Classic RFCOMM control service UUID (preferred on macOS).
    /// 2. Vendor-unique BLE GATT service UUID.
    /// 3. Generic standard SPP (`00001101-...`), ONLY when `brandHint` matches the driver's brand.
    public func resolve(
        rfcommServiceUUIDs: Set<String>,
        bleServiceUUIDs: Set<String> = [],
        brandHint: HeadphoneBrand? = nil
    ) -> DriverResolution? {
        let normalizedRFCOMM = Set(rfcommServiceUUIDs.map { $0.uppercased() })
        let normalizedBLE = Set(bleServiceUUIDs.map { $0.uppercased() })

        // Pass 1: Vendor-unique Classic RFCOMM control service match.
        for reg in registrations {
            for req in reg.descriptor.transportRequirements {
                guard case .rfcomm(let uuids) = req else { continue }
                for uuid in uuids {
                    let upper = uuid.uppercased()
                    guard upper != Self.genericSPPUUID else { continue }
                    if normalizedRFCOMM.contains(upper) {
                        return DriverResolution(registration: reg, requirement: req, matchedServiceUUID: upper)
                    }
                }
            }
        }

        // Pass 2: Vendor-unique BLE GATT service match.
        for reg in registrations {
            for req in reg.descriptor.transportRequirements {
                guard case .bleGatt(let endpoint) = req else { continue }
                let upper = endpoint.serviceUUID.uppercased()
                if normalizedBLE.contains(upper) {
                    return DriverResolution(registration: reg, requirement: req, matchedServiceUUID: upper)
                }
            }
        }

        // Pass 3: Generic standard SPP (`00001101-...`), strictly disambiguated by brandHint.
        if let brandHint, brandHint != .unknown, brandHint != .other,
           normalizedRFCOMM.contains(Self.genericSPPUUID) {
            for reg in registrations where reg.descriptor.brands.contains(brandHint) {
                for req in reg.descriptor.transportRequirements {
                    guard case .rfcomm(let uuids) = req else { continue }
                    if uuids.contains(where: { $0.uppercased() == Self.genericSPPUUID }) {
                        return DriverResolution(registration: reg, requirement: req, matchedServiceUUID: Self.genericSPPUUID)
                    }
                }
            }
        }

        return nil
    }

    /// Standard built-in driver registry for all implemented drivers.
    public static func defaultRegistry() -> DriverRegistry {
        DriverRegistry(registrations: [
            SonyMDRDriver.registration(),
            NothingNTLinkDriver.registration(),
            RealmeTLDriver.registration(),
            BoseBMAPDriver.registration(),
            SennheiserGAIADriver.registration(),
            JBLHarmanDriver.registration(),
            SamsungBudsDriver.registration(),
        ])
    }
}
