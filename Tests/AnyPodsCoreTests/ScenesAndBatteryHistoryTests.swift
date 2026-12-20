import Foundation
import Testing
@testable import AnyPodsCore

struct ScenesAndBatteryHistoryTests {

    // MARK: - Scenes

    @Test func sceneCapturesSnapshotAndEmitsOnlySupportedCommands() throws {
        let id = DeviceIdentity(displayName: "ULT WEAR", brand: .sony)
        let snap = HeadphoneSnapshot(
            identity: id,
            connected: true,
            noiseMode: .noiseCancellation,
            ambientLevel: 15,
            voiceFocus: true,
            lowLatency: true,
            equalizer: EqualizerState(preset: "excited", bands: [2, 1, 0, 1, 2, 1]),
            ultMode: .ult2,
            speakToChat: true,
            spatialAudio: .headTracking
        )
        let scene = HeadphoneScene.capture(name: "Commute", deviceKey: "AA:BB:CC:DD:EE:FF", from: snap)

        // Capabilities expose noiseControl, equalizerPresets, ultMode — NOT spatialAudio or lowLatencyMode.
        let caps = HeadphoneCapabilities(
            features: [
                FeatureSupport(.noiseControl, confidence: .protocolKnown),
                FeatureSupport(.equalizerPresets, confidence: .protocolKnown),
                FeatureSupport(.ultMode, confidence: .protocolKnown),
                FeatureSupport(.spatialAudio, confidence: .experimental), // hidden from normal UI
            ],
            noiseModes: [.off, .noiseCancellation, .transparency],
            equalizerPresets: [EqualizerPreset(id: "excited", title: "Excited")]
        )

        let cmds = scene.commands(for: caps)
        #expect(cmds == [
            .setNoiseMode(.noiseCancellation),
            .setEqualizerPreset("excited"),
            .setUltMode(.ult2),
        ])

        // JSON persistence round-trip
        let lib = SceneLibrary().saving(scene)
        let data = try JSONEncoder().encode(lib)
        let decoded = try JSONDecoder().decode(SceneLibrary.self, from: data)
        #expect(decoded.scenes(forDevice: "AA:BB:CC:DD:EE:FF") == [scene])
        #expect(decoded.deleting(id: scene.id).scenes.isEmpty)
    }

    // MARK: - Battery History & Per-Bud Alerts

    @Test func batteryTrackerTriggersPerBudAlertsWithHysteresisAndChargingSuppression() {
        var tracker = BatteryHistoryTracker(maxSamples: 10, lowThreshold: 20, criticalThreshold: 10, hysteresis: 5)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Normal levels -> no alerts
        #expect(tracker.record(BatterySnapshot(left: 50, right: 50, caseLevel: 80), at: t0).isEmpty)

        // Left drops to 20% -> low alert for left ONLY
        let a1 = tracker.record(BatterySnapshot(left: 20, right: 45, caseLevel: 80), at: t0.addingTimeInterval(600))
        #expect(a1 == [LowBatteryAlert(unit: .left, percent: 20, threshold: 20, isCritical: false)])

        // Left oscillates 21% -> 19% (within hysteresis 20+5=25%) -> MUST NOT spam
        #expect(tracker.record(BatterySnapshot(left: 21, right: 45, caseLevel: 80), at: t0.addingTimeInterval(700)).isEmpty)
        #expect(tracker.record(BatterySnapshot(left: 19, right: 45, caseLevel: 80), at: t0.addingTimeInterval(800)).isEmpty)

        // Left drops to 10% -> critical alert fires once
        let a2 = tracker.record(BatterySnapshot(left: 10, right: 40, caseLevel: 80), at: t0.addingTimeInterval(1200))
        #expect(a2 == [LowBatteryAlert(unit: .left, percent: 10, threshold: 10, isCritical: true)])
        #expect(tracker.record(BatterySnapshot(left: 9, right: 40, caseLevel: 80), at: t0.addingTimeInterval(1300)).isEmpty)

        // Right drops to 18% while charging -> suppressed
        #expect(tracker.record(BatterySnapshot(left: 10, right: 18, caseLevel: 80, isRightCharging: true), at: t0.addingTimeInterval(1400)).isEmpty)

        // Left charges above recovery (26%), then drops to 20% again -> re-alerts cleanly
        #expect(tracker.record(BatterySnapshot(left: 26, right: 40, caseLevel: 80, isLeftCharging: true), at: t0.addingTimeInterval(2000)).isEmpty)
        let a3 = tracker.record(BatterySnapshot(left: 20, right: 40, caseLevel: 80), at: t0.addingTimeInterval(2400))
        #expect(a3 == [LowBatteryAlert(unit: .left, percent: 20, threshold: 20, isCritical: false)])
    }

    @Test func batteryTrackerComputesDrainRateAndRemainingMinutes() {
        var tracker = BatteryHistoryTracker(maxSamples: 5)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Drop 10% over 1 hour -> 10%/hr, at 80% remaining -> 480 minutes (8 hours)
        tracker.record(BatterySnapshot(device: 90), at: t0)
        tracker.record(BatterySnapshot(device: 80), at: t0.addingTimeInterval(3600))

        #expect(tracker.drainRatePercentPerHour(for: .device) == 10.0)
        #expect(tracker.estimatedRemainingMinutes(for: .device) == 480)

        // Ring buffer caps at maxSamples (5)
        for i in 1...6 {
            tracker.record(BatterySnapshot(device: 80 - i), at: t0.addingTimeInterval(3600 + Double(i * 60)))
        }
        #expect(tracker.samples.count == 5)
    }
}
