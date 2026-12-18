import Foundation

/// Underlying Bluetooth control transport kind.
public enum TransportKind: String, Codable, Hashable, Sendable {
    case rfcomm
    case bleGatt
}

/// BLE GATT endpoint characteristics for a vendor control service (1 write + 1 notify, CCCD `0x2902`).
public struct BLEEndpointDescriptor: Codable, Hashable, Sendable {
    public let serviceUUID: String
    public let writeCharacteristicUUID: String
    public let notifyCharacteristicUUID: String
    public let writeWithoutResponse: Bool

    public init(
        serviceUUID: String,
        writeCharacteristicUUID: String,
        notifyCharacteristicUUID: String,
        writeWithoutResponse: Bool = false
    ) {
        self.serviceUUID = serviceUUID.uppercased()
        self.writeCharacteristicUUID = writeCharacteristicUUID.uppercased()
        self.notifyCharacteristicUUID = notifyCharacteristicUUID.uppercased()
        self.writeWithoutResponse = writeWithoutResponse
    }
}

/// One transport option declared by a driver. Drivers list requirements in priority order (RFCOMM before BLE).
public enum DriverTransportRequirement: Hashable, Sendable {
    case rfcomm(serviceUUIDs: [String])
    case bleGatt(BLEEndpointDescriptor)

    public var kind: TransportKind {
        switch self {
        case .rfcomm: .rfcomm
        case .bleGatt: .bleGatt
        }
    }

    public var normalizedServiceUUIDs: [String] {
        switch self {
        case .rfcomm(let uuids): uuids.map { $0.uppercased() }
        case .bleGatt(let endpoint): [endpoint.serviceUUID.uppercased()]
        }
    }
}

/// Declarative transport & service-UUID manifest published by every `HeadphoneDriver`.
/// `DriverRegistry` matches strictly on declared service UUIDs — never on brand name alone.
public struct DriverDescriptor: Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let brand: HeadphoneBrand
    /// All brands this driver covers (e.g. Nothing driver covers `.nothing` and `.cmf`).
    /// Used ONLY to avoid unnecessary BLE probes on unrelated devices — never to select a driver.
    public let brands: Set<HeadphoneBrand>
    public let transportRequirements: [DriverTransportRequirement]

    public init(
        id: String,
        displayName: String,
        brand: HeadphoneBrand,
        brands: Set<HeadphoneBrand>? = nil,
        transportRequirements: [DriverTransportRequirement]
    ) {
        self.id = id
        self.displayName = displayName
        self.brand = brand
        self.brands = (brands ?? []).union([brand])
        self.transportRequirements = transportRequirements
    }

    public var rfcommServiceUUIDs: [String] {
        transportRequirements.flatMap { req -> [String] in
            if case .rfcomm(let uuids) = req { return uuids.map { $0.uppercased() } }
            return []
        }
    }

    public var bleEndpoints: [BLEEndpointDescriptor] {
        transportRequirements.compactMap { req -> BLEEndpointDescriptor? in
            if case .bleGatt(let endpoint) = req { return endpoint }
            return nil
        }
    }
}

/// Callbacks injected when the host constructs a driver through `DriverRegistry`.
public struct DriverCallbacks: Sendable {
    public let trace: (@Sendable (String) -> Void)?
    public let onUnsolicitedSnapshot: (@Sendable (HeadphoneSnapshot) -> Void)?

    public init(
        trace: (@Sendable (String) -> Void)? = nil,
        onUnsolicitedSnapshot: (@Sendable (HeadphoneSnapshot) -> Void)? = nil
    ) {
        self.trace = trace
        self.onUnsolicitedSnapshot = onUnsolicitedSnapshot
    }
}

/// Brand/model adapter. Implementations must report only capabilities they can prove.
public protocol HeadphoneDriver: Sendable {
    var id: String { get }
    var displayName: String { get }
    var descriptor: DriverDescriptor { get }
    var isConnected: Bool { get async }

    func canHandle(identity: DeviceIdentity, serviceUUIDs: Set<String>) -> Bool
    func connect(to identity: DeviceIdentity) async throws
    func readCapabilities() async throws -> HeadphoneCapabilities
    func readSnapshot() async throws -> HeadphoneSnapshot
    func perform(_ command: HeadphoneCommand) async throws
    func disconnect() async
}
