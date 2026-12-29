import Foundation
import Testing
@testable import AnyPodsCore

struct DriverRegistryTests {
    private let registry = DriverRegistry.defaultRegistry()

    @Test func defaultRegistryContainsAllSevenImplementedDrivers() {
        #expect(Set(registry.registeredDriverIDs) == [
            "sony.mdr.v2",
            "nothing.ntlink",
            "realme.tl",
            "bose.bmap",
            "sennheiser.gaiav3",
            "jbl.harman",
            "samsung.buds",
        ])
    }

    @Test func genericSPPNeverMatchesWithoutMatchingBrandHint() {
        let sppOnly: Set<String> = [DriverRegistry.genericSPPUUID]
        #expect(registry.resolve(rfcommServiceUUIDs: sppOnly) == nil)
        #expect(registry.resolve(rfcommServiceUUIDs: sppOnly, brandHint: .unknown) == nil)
        #expect(registry.resolve(rfcommServiceUUIDs: sppOnly, brandHint: .sony) == nil)

        #expect(registry.resolve(rfcommServiceUUIDs: sppOnly, brandHint: .bose)?.registration.descriptor.id == "bose.bmap")
        #expect(registry.resolve(rfcommServiceUUIDs: sppOnly, brandHint: .jbl)?.registration.descriptor.id == "jbl.harman")
    }

    @Test func vendorUniqueUUIDsResolveUnconditionallyAndPreferRFCOMM() {
        #expect(registry.resolve(rfcommServiceUUIDs: [SennheiserGAIACodec.rfcommServiceUUID])?.registration.descriptor.id == "sennheiser.gaiav3")
        #expect(registry.resolve(rfcommServiceUUIDs: [], bleServiceUUIDs: [BoseBMAPCodec.bleEndpoint.serviceUUID])?.registration.descriptor.id == "bose.bmap")
        #expect(registry.resolve(rfcommServiceUUIDs: [], bleServiceUUIDs: [JBLHarmanCodec.bleEndpoint.serviceUUID])?.registration.descriptor.id == "jbl.harman")
        #expect(registry.resolve(rfcommServiceUUIDs: [], bleServiceUUIDs: [SennheiserGAIACodec.bleEndpointFCFE.serviceUUID])?.registration.descriptor.id == "sennheiser.gaiav3")

        // When both RFCOMM and BLE GATT match Sennheiser, RFCOMM wins.
        let both = registry.resolve(
            rfcommServiceUUIDs: [SennheiserGAIACodec.rfcommServiceUUID],
            bleServiceUUIDs: [SennheiserGAIACodec.bleEndpointFDCE.serviceUUID]
        )
        #expect(both?.requirement.kind == .rfcomm)
    }
}
