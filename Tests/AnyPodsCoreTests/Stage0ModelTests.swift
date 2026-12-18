import Foundation
import Testing
@testable import AnyPodsCore

struct Stage0ModelTests {

    @Test func buttonBindingAndCapabilityCodableRoundTripAndValidation() throws {
        let cap = ButtonCapability(
            side: .right,
            input: .touchSurface,
            gestures: [.doubleTap, .hold],
            allowedActions: [.playPause, .nextTrack, .noiseControlCycle, .custom(id: "spotify_tap", title: "Spotify Tap")],
            defaultActions: [.doubleTap: .playPause, .hold: .noiseControlCycle],
            isFromDevice: true
        )
        let binding = ButtonBinding(side: .right, input: .touchSurface, gesture: .doubleTap, action: .nextTrack)

        #expect(cap.allows(.playPause))
        #expect(cap.allows(.custom(id: "spotify_tap", title: "Spotify Tap")))
        #expect(!cap.allows(.volumeUp))
        #expect(cap.defaultAction(for: .hold) == .noiseControlCycle)

        let decodedCap = try JSONDecoder().decode(ButtonCapability.self, from: JSONEncoder().encode(cap))
        let decodedBinding = try JSONDecoder().decode(ButtonBinding.self, from: JSONEncoder().encode(binding))
        #expect(decodedCap == cap)
        #expect(decodedBinding == binding)
    }

    @Test func multipointStateCodableRoundTrip() throws {
        let state = MultipointState(
            enabled: true,
            maxConnected: 2,
            devices: [
                MultipointDevice(id: "AA:BB:CC:DD:EE:01", name: "MacBook Pro", connected: true, isCurrentSource: true),
                MultipointDevice(id: "AA:BB:CC:DD:EE:02", name: "Phone", connected: true, isCurrentSource: false),
            ]
        )
        let decoded = try JSONDecoder().decode(MultipointState.self, from: JSONEncoder().encode(state))
        #expect(decoded == state)
    }

    @Test func equalizerSumTypeSupportsGraphicParametricAndPresetOnly() throws {
        let presets = [EqualizerPreset(id: "flat", title: "Flat"), EqualizerPreset(id: "custom", title: "Custom")]
        let graphic = EqualizerConfiguration.graphic(
            bandLabels: ["63 Hz", "250 Hz", "1 kHz", "4 kHz", "8 kHz"],
            range: IntegerRange(minimum: -6, maximum: 6),
            step: 0.1,
            presets: presets
        )
        let parametric = EqualizerConfiguration.parametric(
            bandCount: 10,
            gainRange: DoubleRange(minimum: -6, maximum: 6),
            frequencyRangeHz: DoubleRange(minimum: 20, maximum: 20_000),
            qRange: DoubleRange(minimum: 0.1, maximum: 10.0),
            presets: presets
        )
        let presetOnly = EqualizerConfiguration.presetOnly(presets: presets)

        for config in [graphic, parametric, presetOnly] {
            let roundTripped = try JSONDecoder().decode(EqualizerConfiguration.self, from: JSONEncoder().encode(config))
            #expect(roundTripped == config)
            #expect(roundTripped.presets == presets)
        }

        let peq = PEQBand(filterType: .peaking, frequencyHz: 1000, gainDb: 2.5, qFactor: 1.41)
        let eqState = EqualizerState(preset: "custom", bands: [], parametricBands: [peq])
        let decodedState = try JSONDecoder().decode(EqualizerState.self, from: JSONEncoder().encode(eqState))
        #expect(decodedState == eqState)
    }

    @Test func noiseControlStateNormalizesAndConvertsCleanly() throws {
        let states: [(NoiseControlState, NoiseControlMode)] = [
            (.off, .off),
            (.anc(level: 3, adaptive: false, windReduction: false), .noiseCancellation),
            (.anc(level: nil, adaptive: true, windReduction: false), .adaptive),
            (.anc(level: nil, adaptive: false, windReduction: true), .windReduction),
            (.transparency(level: 14, voiceFocus: true), .transparency),
        ]
        for (state, expectedMode) in states {
            #expect(state.primaryMode == expectedMode)
            let roundTripped = try JSONDecoder().decode(NoiseControlState.self, from: JSONEncoder().encode(state))
            #expect(roundTripped == state)
        }
    }

    @Test func destructiveAndExperimentalFeaturesAreNeverAutoExposed() {
        let caps = HeadphoneCapabilities(features: [
            FeatureSupport(.noiseControl, confidence: .protocolKnown),
            FeatureSupport(.gestureConfiguration, confidence: .protocolKnown),
            FeatureSupport(.multipoint, confidence: .experimental),
            FeatureSupport(.safeListening, confidence: .unsupported),
            FeatureSupport(.factoryReset, confidence: .protocolKnown),
            FeatureSupport(.firmwareUpdate, confidence: .hardwareVerified),
        ])
        let visible = Set(caps.userVisibleFeatures)
        #expect(visible == [.noiseControl, .gestureConfiguration])
        #expect(!visible.contains(.multipoint))
        #expect(!visible.contains(.factoryReset))
        #expect(!visible.contains(.firmwareUpdate))
    }

    @Test func registryResolvesStrictlyByServiceUUIDAndPrefersRFCOMMOverBLE() {
        let registry = DriverRegistry.defaultRegistry()

        // Brand name alone must never select a driver (empty UUID sets return nil).
        #expect(registry.resolve(rfcommServiceUUIDs: [], bleServiceUUIDs: []) == nil)
        #expect(registry.resolve(rfcommServiceUUIDs: ["0000110B-0000-1000-8000-00805F9B34FB"]) == nil)

        // Sony MDR v2 RFCOMM match (case-insensitive).
        let sonyMatch = registry.resolve(rfcommServiceUUIDs: [SonyFrameCodec.serviceUUIDv2.lowercased()])
        #expect(sonyMatch?.registration.descriptor.id == "sony.mdr.v2")
        #expect(sonyMatch?.requirement.kind == .rfcomm)

        // Nothing with BOTH RFCOMM and BLE present prefers RFCOMM.
        let nothingBoth = registry.resolve(
            rfcommServiceUUIDs: [NothingFrameCodec.serviceUUID],
            bleServiceUUIDs: [NothingNTLinkDriver.bleEndpoint.serviceUUID]
        )
        #expect(nothingBoth?.registration.descriptor.id == "nothing.ntlink")
        #expect(nothingBoth?.requirement.kind == .rfcomm)

        // Nothing with ONLY BLE GATT present falls back to BLE GATT endpoint.
        let nothingBLE = registry.resolve(
            rfcommServiceUUIDs: [],
            bleServiceUUIDs: [NothingNTLinkDriver.bleEndpoint.serviceUUID.lowercased()]
        )
        #expect(nothingBLE?.registration.descriptor.id == "nothing.ntlink")
        #expect(nothingBLE?.requirement.kind == .bleGatt)
        if case .bleGatt(let ep)? = nothingBLE?.requirement {
            #expect(ep.writeCharacteristicUUID == "68745353-1810-4B13-83A2-C1B21B652C9B")
            #expect(ep.notifyCharacteristicUUID == "CA235943-1810-45E6-8326-FC8CA3BC45CE")
        } else {
            Issue.record("Expected BLE GATT endpoint for BLE-only Nothing match")
        }

        #expect(registry.knownRFCOMMServiceUUIDs.contains(SonyFrameCodec.serviceUUIDv2.uppercased()))
        #expect(registry.knownRFCOMMServiceUUIDs.contains(NothingFrameCodec.serviceUUID.uppercased()))
        #expect(registry.knownBLEServiceUUIDs.contains("0000FD90-0000-1000-8000-00805F9B34FB"))

        // BLE probe gating: unrelated / RFCOMM-only brands must not trigger a BLE probe.
        #expect(registry.bleCandidateServiceUUIDs(for: .apple).isEmpty)
        #expect(registry.bleCandidateServiceUUIDs(for: .sony).isEmpty)
        #expect(registry.bleCandidateServiceUUIDs(for: .unknown).isEmpty)
        #expect(registry.bleCandidateServiceUUIDs(for: .nothing) == ["0000FD90-0000-1000-8000-00805F9B34FB"])
        #expect(registry.bleCandidateServiceUUIDs(for: .cmf) == ["0000FD90-0000-1000-8000-00805F9B34FB"])
    }
}
