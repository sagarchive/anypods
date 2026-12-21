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

        // ANYPODS_DEMO_BUDS=1 swaps the active demo device for earbuds with the longest real name and per-bud levels,
        // to check header layout (name width, battery line) without hardware.
        let budsDemo = ProcessInfo.processInfo.environment["ANYPODS_DEMO_BUDS"] != nil
        let partial = ProcessInfo.processInfo.environment["ANYPODS_DEMO_PARTIAL"] != nil   // buds in the ears: case not reporting
        let ultBattery = budsDemo ? (partial ? BatterySnapshot(left: 70, right: 50, caseLevel: nil) : BatterySnapshot(left: 100, right: 90, caseLevel: 100)) : BatterySnapshot(device: 78, isCharging: false)
        let podsBattery = BatterySnapshot(left: 92, right: 88, caseLevel: 64, isCaseCharging: true)

        let devices = [
            PairedAudioDevice(id: ultID, name: budsDemo ? "realme Buds Air 5 Pro" : "ULT WEAR", address: ultID, brand: budsDemo ? .realme : .sony, formFactor: budsDemo ? .earbuds : .overEar,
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

        let realmeBands = ["62 Hz", "250 Hz", "1 kHz", "4 kHz", "8 kHz", "16 kHz"]
        let realmePresets = RealmeTLProtocol.eqPresets.map(\.preset)
        let caps = HeadphoneCapabilities(
            features: [
                FeatureSupport(.battery, confidence: .protocolKnown),
                FeatureSupport(.noiseControl, confidence: .protocolKnown),
                FeatureSupport(.transparency, confidence: .protocolKnown),
                FeatureSupport(.equalizerPresets, confidence: .protocolKnown),
                FeatureSupport(.customEqualizer, confidence: .protocolKnown),
                FeatureSupport(.ultMode, confidence: .protocolKnown),
                FeatureSupport(.buttonSoundEffects, confidence: .protocolKnown),
                FeatureSupport(.gestureConfiguration, confidence: .protocolKnown),
                FeatureSupport(.multipoint, confidence: .protocolKnown),
                FeatureSupport(.bassBoost, confidence: .protocolKnown),
            ] + (budsDemo ? [] : [
                FeatureSupport(.ambientLevel, confidence: .protocolKnown),
                FeatureSupport(.ambientVoiceFocus, confidence: .protocolKnown),
            ]) + (budsDemo ? [
                FeatureSupport(.spatialAudio, confidence: .protocolKnown),
                FeatureSupport(.codecPriority, confidence: .protocolKnown),
            ] : []),
            // The realme demo mirrors the real Buds Air 5 Pro: four modes, no transparency level, 6 fixed bands at ±6 dB.
            noiseModes: budsDemo ? [.off, .noiseCancellation, .adaptive, .transparency] : [.off, .noiseCancellation, .transparency],
            ambientLevelRange: budsDemo ? nil : IntegerRange(minimum: 0, maximum: 20),
            ancLevelRange: budsDemo ? IntegerRange(minimum: 1, maximum: 3) : nil,
            supportsWindReduction: budsDemo,
            equalizerBandCount: 6,
            equalizerPresets: budsDemo ? realmePresets : presets,
            equalizerBandLabels: budsDemo ? realmeBands : ["Clear Bass", "400 Hz", "1 kHz", "2.5 kHz", "6.3 kHz", "16 kHz"],
            equalizerRange: budsDemo ? IntegerRange(minimum: -6, maximum: 6) : IntegerRange(minimum: -10, maximum: 10),
            equalizerConfiguration: ProcessInfo.processInfo.environment["ANYPODS_DEMO_PEQ"] != nil
                ? .parametric(bandCount: 8, gainRange: DoubleRange(minimum: -12, maximum: 12),
                              frequencyRangeHz: DoubleRange(minimum: 20, maximum: 20_000),
                              qRange: DoubleRange(minimum: 0.1, maximum: 10), presets: presets)
                : .graphic(
                    bandLabels: budsDemo ? realmeBands : SonyV2.eqBandLabels,
                    range: budsDemo ? IntegerRange(minimum: -6, maximum: 6) : IntegerRange(minimum: -10, maximum: 10),
                    step: 1.0,
                    presets: budsDemo ? realmePresets : presets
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
