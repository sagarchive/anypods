import Foundation

/// One paired host device reported in a headset's multipoint table.
public struct MultipointDevice: Codable, Hashable, Sendable, Identifiable {
    /// Canonical identifier (typically Bluetooth MAC or slot index). Redact before logging.
    public let id: String
    public let name: String
    public let connected: Bool
    public let isCurrentSource: Bool

    public init(id: String, name: String, connected: Bool, isCurrentSource: Bool) {
        self.id = id
        self.name = name
        self.connected = connected
        self.isCurrentSource = isCurrentSource
    }
}

/// Multipoint toggle and paired-host table reported by a headset.
public struct MultipointState: Codable, Hashable, Sendable {
    public let enabled: Bool
    public let maxConnected: Int?
    public let devices: [MultipointDevice]

    public init(enabled: Bool, maxConnected: Int? = nil, devices: [MultipointDevice] = []) {
        self.enabled = enabled
        self.maxConnected = maxConnected
        self.devices = devices
    }
}

/// Action performed on a specific host entry in a headset's multipoint list.
public enum MultipointAction: String, Codable, Hashable, Sendable {
    case connect
    case disconnect
    case forget
    case switchSource
}
