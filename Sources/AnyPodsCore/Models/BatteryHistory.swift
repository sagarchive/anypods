import Foundation

/// Identifies an individual battery-bearing unit of a headset.
public enum BatteryUnit: String, Codable, Hashable, Sendable, CaseIterable {
    case left
    case right
    case caseUnit
    case device

    public var title: String {
        switch self {
        case .left: "Left earbud"
        case .right: "Right earbud"
        case .caseUnit: "Charging case"
        case .device: "Headphones"
        }
    }
}

/// Timestamped battery sample recorded for history & drain-rate estimation.
public struct BatterySample: Codable, Hashable, Sendable {
    public let timestamp: Date
    public let left: Int?
    public let right: Int?
    public let caseLevel: Int?
    public let device: Int?
    public let anyCharging: Bool

    public init(timestamp: Date, snapshot: BatterySnapshot) {
        self.timestamp = timestamp
        self.left = snapshot.left
        self.right = snapshot.right
        self.caseLevel = snapshot.caseLevel
        self.device = snapshot.device
        self.anyCharging = snapshot.anyCharging
    }

    public func level(for unit: BatteryUnit) -> Int? {
        switch unit {
        case .left: left
        case .right: right
        case .caseUnit: caseLevel
        case .device: device
        }
    }
}

/// Actionable low-battery alert for a single unit (left bud, right bud, case, or headband).
public struct LowBatteryAlert: Codable, Hashable, Sendable {
    public let unit: BatteryUnit
    public let percent: Int
    public let threshold: Int
    public let isCritical: Bool

    public init(unit: BatteryUnit, percent: Int, threshold: Int, isCritical: Bool) {
        self.unit = unit
        self.percent = percent
        self.threshold = threshold
        self.isCritical = isCritical
    }
}

/// Tracks bounded per-device battery history, drain rate, and hysteresis-gated per-bud low-battery alerts.
public struct BatteryHistoryTracker: Codable, Equatable, Sendable {
    public let maxSamples: Int
    public let lowThreshold: Int
    public let criticalThreshold: Int
    /// Level must recover above `threshold + hysteresis` before re-alerting, preventing oscillation spam.
    public let hysteresis: Int

    public private(set) var samples: [BatterySample] = []
    private var alertedLow: Set<BatteryUnit> = []
    private var alertedCritical: Set<BatteryUnit> = []

    public init(
        maxSamples: Int = 288,
        lowThreshold: Int = 20,
        criticalThreshold: Int = 10,
        hysteresis: Int = 5
    ) {
        self.maxSamples = max(2, maxSamples)
        self.lowThreshold = lowThreshold
        self.criticalThreshold = min(criticalThreshold, lowThreshold)
        self.hysteresis = max(1, hysteresis)
    }

    /// Records a new battery snapshot and returns any newly-triggered per-unit low/critical alerts.
    @discardableResult
    public mutating func record(_ snapshot: BatterySnapshot, at timestamp: Date = .now) -> [LowBatteryAlert] {
        guard !snapshot.isEmpty else { return [] }

        let sample = BatterySample(timestamp: timestamp, snapshot: snapshot)
        samples.append(sample)
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }

        var alerts: [LowBatteryAlert] = []
        let checks: [(BatteryUnit, Int?, Bool)] = [
            (.left, snapshot.left, snapshot.isLeftCharging ?? snapshot.isCharging ?? false),
            (.right, snapshot.right, snapshot.isRightCharging ?? snapshot.isCharging ?? false),
            (.caseUnit, snapshot.caseLevel, snapshot.isCaseCharging ?? false),
            (.device, snapshot.device, snapshot.isCharging ?? false),
        ]

        for (unit, maybeLevel, charging) in checks {
            guard let level = maybeLevel else { continue }
            if charging {
                // Charging suppresses new alerts and resets latch once above recovery mark.
                if level >= lowThreshold + hysteresis { alertedLow.remove(unit) }
                if level >= criticalThreshold + hysteresis { alertedCritical.remove(unit) }
                continue
            }

            if level <= criticalThreshold {
                if alertedCritical.insert(unit).inserted {
                    alertedLow.insert(unit)
                    alerts.append(LowBatteryAlert(unit: unit, percent: level, threshold: criticalThreshold, isCritical: true))
                }
            } else if level <= lowThreshold {
                if level >= criticalThreshold + hysteresis { alertedCritical.remove(unit) }
                if alertedLow.insert(unit).inserted {
                    alerts.append(LowBatteryAlert(unit: unit, percent: level, threshold: lowThreshold, isCritical: false))
                }
            } else {
                if level >= lowThreshold + hysteresis { alertedLow.remove(unit) }
                if level >= criticalThreshold + hysteresis { alertedCritical.remove(unit) }
            }
        }
        return alerts
    }

    /// Computes recent discharging drain rate in percentage points per hour for `unit`.
    /// Returns `nil` if fewer than 2 discharging samples exist or elapsed time < 60 seconds.
    public func drainRatePercentPerHour(for unit: BatteryUnit) -> Double? {
        let discharging = samples.filter { !$0.anyCharging && $0.level(for: unit) != nil }
        guard let first = discharging.first, let last = discharging.last,
              let startLevel = first.level(for: unit), let endLevel = last.level(for: unit) else {
            return nil
        }
        let dt = last.timestamp.timeIntervalSince(first.timestamp)
        guard dt >= 60, startLevel > endLevel else { return nil }
        let hours = dt / 3600.0
        return Double(startLevel - endLevel) / hours
    }

    /// Estimated remaining listening time in minutes for `unit`, based on current level and drain rate.
    public func estimatedRemainingMinutes(for unit: BatteryUnit) -> Int? {
        guard let rate = drainRatePercentPerHour(for: unit), rate > 0,
              let latest = samples.last?.level(for: unit) else {
            return nil
        }
        let hoursRemaining = Double(latest) / rate
        return Int((hoursRemaining * 60.0).rounded())
    }
}
