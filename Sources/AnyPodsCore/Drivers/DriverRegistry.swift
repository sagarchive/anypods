import Foundation

/// A registered driver factory paired with its declarative service-UUID / transport manifest.
public struct DriverRegistration: Sendable {
    public let descriptor: DriverDescriptor
    public let confidence: SupportConfidence
    private let factory: @Sendable (any ByteTransport, DriverCallbacks) -> any HeadphoneDriver

    public init(
        descriptor: DriverDescriptor,
        confidence: SupportConfidence = .protocolKnown,
        factory: @escaping @Sendable (any ByteTransport, DriverCallbacks) -> any HeadphoneDriver
    ) {
        self.descriptor = descriptor
        self.confidence = confidence
        self.factory = factory
    }

    public func makeDriver(transport: any ByteTransport, callbacks: DriverCallbacks = DriverCallbacks()) -> any HeadphoneDriver {
        factory(transport, callbacks)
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
/// (never by device brand or name alone), prioritizing Classic RFCOMM over BLE GATT when both match.
public struct DriverRegistry: Sendable {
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

    /// Resolves the best driver registration using ONLY discovered RFCOMM/BLE service UUIDs.
    /// Always prefers RFCOMM over BLE GATT when both are present.
    public func resolve(
        rfcommServiceUUIDs: Set<String>,
        bleServiceUUIDs: Set<String> = []
    ) -> DriverResolution? {
        let normalizedRFCOMM = Set(rfcommServiceUUIDs.map { $0.uppercased() })
        let normalizedBLE = Set(bleServiceUUIDs.map { $0.uppercased() })

        // Pass 1: Classic RFCOMM control service match (preferred on macOS).
        for reg in registrations {
            for req in reg.descriptor.transportRequirements {
                guard case .rfcomm(let uuids) = req else { continue }
                for uuid in uuids {
                    let upper = uuid.uppercased()
                    if normalizedRFCOMM.contains(upper) {
                        return DriverResolution(registration: reg, requirement: req, matchedServiceUUID: upper)
                    }
                }
            }
        }

        // Pass 2: BLE GATT fallback when no Classic RFCOMM control channel matched.
        for reg in registrations {
            for req in reg.descriptor.transportRequirements {
                guard case .bleGatt(let endpoint) = req else { continue }
                let upper = endpoint.serviceUUID.uppercased()
                if normalizedBLE.contains(upper) {
                    return DriverResolution(registration: reg, requirement: req, matchedServiceUUID: upper)
                }
            }
        }

        return nil
    }

    /// Standard built-in driver registry for currently implemented drivers.
    public static func defaultRegistry() -> DriverRegistry {
        DriverRegistry(registrations: [
            SonyMDRDriver.registration(),
            NothingNTLinkDriver.registration(),
        ])
    }
}
