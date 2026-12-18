import Foundation

public struct DriverMatch: Sendable {
    public let driver: any HeadphoneDriver
    public let confidence: SupportConfidence

    public init(driver: any HeadphoneDriver, confidence: SupportConfidence) {
        self.driver = driver
        self.confidence = confidence
    }
}

public struct DriverRegistry: Sendable {
    private let drivers: [any HeadphoneDriver]

    public init(drivers: [any HeadphoneDriver] = []) {
        self.drivers = drivers
    }

    public func matchingDriver(identity: DeviceIdentity, serviceUUIDs: Set<String>) -> (any HeadphoneDriver)? {
        drivers.first { $0.canHandle(identity: identity, serviceUUIDs: serviceUUIDs) }
    }

    public var registeredDriverIDs: [String] { drivers.map(\.id).sorted() }
}
