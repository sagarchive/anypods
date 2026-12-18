#if os(macOS)
import Foundation
import AnyPodsCore

/// Demo fixture data for `ANYPODS_DEMO=1` so Sound, Buttons, Multipoint, and Diagnostics
/// can be exercised and snapshotted in light & dark mode without physical hardware.
enum DemoFixtures {
    struct State {
        let devices: [PairedAudioDevice]
        let activeID: String
        let activeName: String
        let driverName: String
        let rfcommChannel: UInt8
        let battery: BatterySnapshot
        let capabilities: HeadphoneCapabilities
        let ultMode: UltMode
        let ultSlots: [SoundEffectSlot]
        let eqPreset: String
        let eqBands: [Int]
        let buttonBindings: [ButtonBinding]
        let multipoint: MultipointState
        let bassBoost: Int
        let services: [DiscoveredSDPService]
    }

    static func make() -> State {
        let ultID = "aa-bb-cc-dd-ee-01"
        let podsID = "aa-bb-cc-dd-ee-02"
        let nothingID = "aa-bb-cc-dd-ee-03"
        let speakerID = "aa-bb-cc-dd-ee-04"

        let ultBattery = BatterySnapshot(device: 78, isCharging: false)
        let podsBattery = BatterySnapshot(left: 92, right: 88, caseLevel: 64, isCaseCharging: true)

        let devices = [
            PairedAudioDevice(id: ultID, name: "ULT WEAR", address: ultID, brand: .sony, formFactor: .overEar,
                              isConnected: true, rssi: -52, battery: ultBattery, batterySource: "Sony MDR v2",
                              isActiveOutput: true, audioSampleRate: 48_000),
            PairedAudioDevice(id: podsID, name: "AirPods Pro", address: podsID, brand: .apple, formFactor: .earbuds,
                              isConnected: false, battery: podsBattery, batterySource: "macOS Bluetooth"),
            PairedAudioDevice(id: nothingID, name: "Nothing Ear (a)", address: nothingID, brand: .nothing, formFactor: .earbuds,
                              isConnected: false),
            PairedAudioDevice(id: speakerID, name: "Xiaomi Sound Outdoor", address: speakerID, brand: .other, formFactor: .speaker,
                              isConnected: false),
        ]

        let demoF103: [UInt8] = [
            0xF1, 0x03, 0x02,
            // Key 0: Left Button (NC/AMB)
            0x00, 0x01, 0x00, 0x02,
                0x00, 0x01, 0x00, 0x00, 0x01,
                0x30, 0x01, 0x00, 0x10, 0x30,
            // Key 1: Right Touch Surface (Playback / Custom 1)
            0x01, 0x00, 0x20, 0x02,
                0x20, 0x02, 0x00, 0x00, 0x20, 0x01, 0x21,
                0x71, 0x00, 0x02,
                    0x00, 0x20, 0x03, 0x20, 0x21, 0x22,
                    0x10, 0x30, 0x03, 0x00, 0x30, 0x43,
        ]
        let demoButtons = SonyButtons.parseCapability(demoF103).map(SonyButtons.toButtonCapabilities) ?? []
        let demoBindings: [ButtonBinding] = [
            ButtonBinding(side: .right, input: .touchSurface, gesture: .singleTap, action: .playPause),
            ButtonBinding(side: .right, input: .touchSurface, gesture: .hold, action: .quickAccess),
        ]

        let demoMultipoint = MultipointState(
            enabled: true,
            maxConnected: 2,
            devices: [
                MultipointDevice(id: "11:22:33:44:55:01", name: "MacBook Pro", connected: true, isCurrentSource: true),
                MultipointDevice(id: "11:22:33:44:55:02", name: "Pixel 9 Pro", connected: true, isCurrentSource: false),
                MultipointDevice(id: "11:22:33:44:55:03", name: "iPad Air", connected: false, isCurrentSource: false),
            ]
        )

        let presets = SonyV2.eqPresetTable
            .filter { !SonyV2.eqHiddenPresetIds.contains($0.id) }
            .map { EqualizerPreset(id: $0.id, title: $0.title) }

        let caps = HeadphoneCapabilities(
            features: [
                FeatureSupport(.battery, confidence: .protocolKnown),
                FeatureSupport(.noiseControl, confidence: .protocolKnown),
                FeatureSupport(.transparency, confidence: .protocolKnown),
                FeatureSupport(.ambientLevel, confidence: .protocolKnown),
                FeatureSupport(.ambientVoiceFocus, confidence: .protocolKnown),
                FeatureSupport(.equalizerPresets, confidence: .protocolKnown),
                FeatureSupport(.customEqualizer, confidence: .protocolKnown),
                FeatureSupport(.ultMode, confidence: .protocolKnown),
                FeatureSupport(.buttonSoundEffects, confidence: .protocolKnown),
                FeatureSupport(.gestureConfiguration, confidence: .protocolKnown),
                FeatureSupport(.multipoint, confidence: .protocolKnown),
                FeatureSupport(.bassBoost, confidence: .protocolKnown),
            ],
            noiseModes: [.off, .noiseCancellation, .transparency],
            ambientLevelRange: IntegerRange(minimum: 0, maximum: 20),
            equalizerBandCount: 6,
            equalizerPresets: presets,
            equalizerBandLabels: ["Clear Bass", "400 Hz", "1 kHz", "2.5 kHz", "6.3 kHz", "16 kHz"],
            equalizerRange: IntegerRange(minimum: -10, maximum: 10),
            equalizerConfiguration: .graphic(
                bandLabels: SonyV2.eqBandLabels,
                range: IntegerRange(minimum: -10, maximum: 10),
                step: 1.0,
                presets: presets
            ),
            buttonCapabilities: demoButtons,
            supportsMultipointList: true,
            bassBoostRange: IntegerRange(minimum: 0, maximum: 5)
        )

        return State(
            devices: devices,
            activeID: ultID,
            activeName: "ULT WEAR",
            driverName: "Sony (MDR v2)",
            rfcommChannel: 18,
            battery: ultBattery,
            capabilities: caps,
            ultMode: .ult1,
            ultSlots: [
                SoundEffectSlot(id: "ult", title: "ULT", enabled: true),
                SoundEffectSlot(id: "ult1", title: "ULT 1", enabled: true),
                SoundEffectSlot(id: "ult2", title: "ULT 2", enabled: false),
                SoundEffectSlot(id: "flat", title: "Flat", enabled: true),
            ],
            eqPreset: "custom",
            eqBands: [5, 3, 0, -2, 1, 4],
            buttonBindings: demoBindings,
            multipoint: demoMultipoint,
            bassBoost: 2,
            services: [
                DiscoveredSDPService(name: "Sony MDR v2 Control", uuids: [SonyFrameCodec.serviceUUIDv2], rfcommChannel: 18, l2capPSM: nil),
                DiscoveredSDPService(name: "Advanced Audio Distribution", uuids: ["0000110b-0000-1000-8000-00805f9b34fb"], rfcommChannel: nil, l2capPSM: 0x19),
                DiscoveredSDPService(name: "Hands-Free Audio", uuids: ["0000111e-0000-1000-8000-00805f9b34fb"], rfcommChannel: 2, l2capPSM: nil),
            ]
        )
    }
}
#endif
