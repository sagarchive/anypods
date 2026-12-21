#if os(macOS)
import Foundation
import Observation
import AnyPodsCore

/// Event-driven per-device battery history and hysteresis-gated per-bud low-battery evaluator.
/// Zero timers or background polling — runs strictly when a new `BatterySnapshot` arrives.
@MainActor
@Observable
final class BatteryAlertMonitor {
    private var trackers: [String: BatteryHistoryTracker] = [:]

    /// Records a battery reading for `deviceKey` and returns any newly triggered per-unit alerts.
    func record(
        _ snapshot: BatterySnapshot,
        for deviceKey: String,
        lowThreshold: Int,
        at timestamp: Date = .now
    ) -> [LowBatteryAlert] {
        let key = HeadphoneStore.normalize(deviceKey)
        let critical = max(5, min(10, lowThreshold / 2))
        var tracker = trackers[key] ?? BatteryHistoryTracker(
            maxSamples: 288,
            lowThreshold: lowThreshold,
            criticalThreshold: critical,
            hysteresis: 5
        )
        if tracker.lowThreshold != lowThreshold {
            // Rebuild with updated user threshold while preserving recorded samples.
            var updated = BatteryHistoryTracker(
                maxSamples: 288,
                lowThreshold: lowThreshold,
                criticalThreshold: critical,
                hysteresis: 5
            )
            for s in tracker.samples {
                _ = updated.record(
                    BatterySnapshot(left: s.left, right: s.right, caseLevel: s.caseLevel, device: s.device, isCharging: s.anyCharging),
                    at: s.timestamp
                )
            }
            tracker = updated
        }
        let alerts = tracker.record(snapshot, at: timestamp)
        trackers[key] = tracker
        return alerts
    }

    /// Formatted remaining listening estimate (e.g. `"~5h 20m left"`) when enough drain samples exist.
    func estimatedRemainingText(for deviceKey: String, snapshot: BatterySnapshot?) -> String? {
        guard let snapshot, !snapshot.anyCharging else { return nil }
        let key = HeadphoneStore.normalize(deviceKey)
        guard let tracker = trackers[key] else { return nil }

        let units: [BatteryUnit] = snapshot.hasPerEarbudLevels ? [.left, .right] : [.device]
        let estimates = units.compactMap { tracker.estimatedRemainingMinutes(for: $0) }.filter { $0 >= 10 && $0 <= 72 * 60 }
        guard let mins = estimates.min() else { return nil }
        let hours = mins / 60
        let rem = mins % 60
        if hours > 0 {
            return rem > 0 ? "~\(hours)h \(rem)m left" : "~\(hours)h left"
        }
        return "~\(mins)m left"
    }

    func reset(for deviceKey: String) {
        trackers.removeValue(forKey: HeadphoneStore.normalize(deviceKey))
    }
}
#endif
