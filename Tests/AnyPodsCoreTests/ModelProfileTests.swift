import Foundation
import Testing
@testable import AnyPodsCore

struct ModelProfileTests {

    @Test func allSevenBundledBrandProfilesDecodeAndValidate() throws {
        let bundles = try ModelProfileLoader.loadAllBundled()
        #expect(bundles.count == 7)

        let byBrand = Dictionary(uniqueKeysWithValues: bundles.map { ($0.brand, $0) })
        for brand in [HeadphoneBrand.sony, .nothing, .realme, .bose, .sennheiser, .jbl, .samsung] {
            let bundle = try #require(byBrand[brand])
            #expect(bundle.source.hasPrefix("docs/re/"))
            #expect(!bundle.models.isEmpty)
            #expect(!bundle.transports.isEmpty)
        }

        // Spot check key RE-documented entries across brands.
        #expect(byBrand[.nothing]?.models.contains(where: { $0.id == "B171" && $0.fastPairIDs.contains("FEB1C7") }) == true)
        #expect(byBrand[.bose]?.models.contains(where: { $0.id == "0x4066" && $0.name.contains("QC Ultra") }) == true)
        #expect(byBrand[.jbl]?.models.contains(where: { $0.id == "2101" && $0.equalizer?.parametricBandCount == 10 }) == true)
        #expect(byBrand[.sennheiser]?.models.contains(where: { $0.id == "509266" && $0.equalizer?.step == 0.1 }) == true)
        #expect(byBrand[.samsung]?.runtimeDiscovery == false)
    }

    @Test func validatorRejectsMalformedProfiles() throws {
        let missingSource = BrandProfileBundle(
            brand: .sony,
            source: "   ",
            protocolName: "Test",
            runtimeDiscovery: true,
            transports: [],
            models: []
        )
        #expect(throws: ModelProfileError.invalidSource("sony")) {
            try ModelProfileLoader.validate(missingSource)
        }

        let badRange = BrandProfileBundle(
            brand: .jbl,
            source: "docs/re/jbl.md",
            protocolName: "P4",
            runtimeDiscovery: true,
            transports: [],
            models: [
                ModelProfile(
                    id: "bad-eq",
                    name: "Bad EQ Model",
                    formFactor: .earbuds,
                    equalizer: ProfileEQConfig(kind: .graphic, bandLabels: ["100 Hz"], gainMin: 6, gainMax: -6, step: 1)
                )
            ]
        )
        #expect(throws: ModelProfileError.invalidEqualizer(modelID: "bad-eq", reason: "gainMin > gainMax")) {
            try ModelProfileLoader.validate(badRange)
        }

        let badGesture = BrandProfileBundle(
            brand: .realme,
            source: "docs/re/realme.md",
            protocolName: "TL",
            runtimeDiscovery: true,
            transports: [],
            models: [
                ModelProfile(
                    id: "bad-gesture",
                    name: "Bad Gesture Model",
                    formFactor: .earbuds,
                    gestures: [
                        ProfileGestureRule(
                            side: .left,
                            input: .touchSurface,
                            gesture: .doubleTap,
                            defaultActionID: "volumeUp",
                            allowedActionIDs: ["playPause", "nextTrack"]
                        )
                    ]
                )
            ]
        )
        #expect(throws: ModelProfileError.invalidGestureRule(modelID: "bad-gesture", reason: "defaultActionID 'volumeUp' not in allowedActionIDs")) {
            try ModelProfileLoader.validate(badGesture)
        }
    }

    @Test func registeredDriverTransportUUIDsMatchBundledProfileJSONs() throws {
        let bundles = try ModelProfileLoader.loadAllBundled()
        let byBrand = Dictionary(uniqueKeysWithValues: bundles.map { ($0.brand, $0) })

        for reg in DriverRegistry.defaultRegistry().registrations {
            let bundle = try #require(byBrand[reg.descriptor.brand])

            let profileRFCOMM = Set(bundle.transports.filter { $0.kind == "rfcomm" }.map { $0.serviceUUID.uppercased() })
            let driverRFCOMM = Set(reg.descriptor.rfcommServiceUUIDs.map { $0.uppercased() })
            #expect(driverRFCOMM == profileRFCOMM, "RFCOMM UUID drift between \(reg.descriptor.id) and \(bundle.brand).json")

            let profileBLE = Set(bundle.transports.filter { $0.kind == "bleGatt" }.map {
                BLEEndpointDescriptor(
                    serviceUUID: $0.serviceUUID,
                    writeCharacteristicUUID: $0.writeCharacteristicUUID ?? "",
                    notifyCharacteristicUUID: $0.notifyCharacteristicUUID ?? ""
                )
            })
            let driverBLE = Set(reg.descriptor.bleEndpoints)
            #expect(driverBLE == profileBLE, "BLE GATT UUID drift between \(reg.descriptor.id) and \(bundle.brand).json")
        }
    }
}
