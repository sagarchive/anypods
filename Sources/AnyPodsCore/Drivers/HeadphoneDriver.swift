import Foundation

/// Brand/model adapter. Implementations must report only capabilities they can prove.
public protocol HeadphoneDriver: Sendable {
    var id: String { get }
    var displayName: String { get }

    func canHandle(identity: DeviceIdentity, serviceUUIDs: Set<String>) -> Bool
    func connect(to identity: DeviceIdentity) async throws
    func readCapabilities() async throws -> HeadphoneCapabilities
    func readSnapshot() async throws -> HeadphoneSnapshot
    func perform(_ command: HeadphoneCommand) async throws
    func disconnect() async
}
