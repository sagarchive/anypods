#if os(macOS)
import Foundation
import IOKit
import AnyPodsCore

/// Universal macOS Bluetooth battery reader using IOKit (`AppleDeviceManagementHIDEventService` and
/// Bluetooth registry entries). Works for AirPods, Beats, and any headset whose HFP/HID battery
/// macOS tracks in IORegistry — even without a vendor RFCOMM driver.
enum SystemBatteryReader {
    /// macOS fallback reading. A case level of 0 is unknown here (macOS has no case reading), so it is dropped.
    static func readBattery(forAddress address: String?, name: String) -> BatterySnapshot? {
        guard let raw = readRawBattery(forAddress: address, name: name) else { return nil }
        let normalized = raw.treatingZeroCaseAsUnknown()
        return normalized.isEmpty ? nil : normalized
    }

    private static func readRawBattery(forAddress address: String?, name: String) -> BatterySnapshot? {
        let normalizedTarget = address.map { normalize($0) }
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Search HID device management services first (AirPods, Beats, HFP/HID battery devices).
        if let snap = scanIOKitClass("AppleDeviceManagementHIDEventService", targetAddress: normalizedTarget, targetName: normalizedName) {
            return snap
        }
        if let snap = scanIOKitClass("IOBluetoothHIDDriver", targetAddress: normalizedTarget, targetName: normalizedName) {
            return snap
        }
        // Fallback: Bluetooth preferences cache (macOS stores AirPods/Beats per-bud & case levels here).
        if let snap = readBluetoothPreferencesCache(targetAddress: normalizedTarget, targetName: normalizedName) {
            return snap
        }
        return nil
    }

    private static func scanIOKitClass(_ className: String, targetAddress: String?, targetName: String) -> BatterySnapshot? {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching(className),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = propsRef?.takeRetainedValue() as? [String: Any] else { continue }

            if matches(dict: dict, targetAddress: targetAddress, targetName: targetName),
               let snap = extractBattery(from: dict), !snap.isEmpty {
                return snap
            }
        }
        return nil
    }

    private static func readBluetoothPreferencesCache(targetAddress: String?, targetName: String) -> BatterySnapshot? {
        guard let raw = CFPreferencesCopyAppValue("DeviceCache" as CFString, "com.apple.Bluetooth" as CFString) as? [String: [String: Any]] else {
            return nil
        }
        for (addrKey, info) in raw {
            let keyNorm = normalize(addrKey)
            let nameMatch = (info["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetName
            let addrMatch = targetAddress != nil && keyNorm == targetAddress
            guard addrMatch || nameMatch else { continue }
            if let snap = extractBattery(from: info), !snap.isEmpty {
                return snap
            }
        }
        return nil
    }

    private static func matches(dict: [String: Any], targetAddress: String?, targetName: String) -> Bool {
        if let targetAddress {
            for key in ["DeviceAddress", "BD_ADDR", "BluetoothAddress"] {
                if let addr = dict[key] as? String, normalize(addr) == targetAddress {
                    return true
                }
            }
        }
        if !targetName.isEmpty {
            for key in ["Product", "Name", "DeviceName"] {
                if let val = dict[key] as? String,
                   val.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetName {
                    return true
                }
            }
        }
        return false
    }

    private static func extractBattery(from dict: [String: Any]) -> BatterySnapshot? {
        func intValue(_ keys: [String]) -> Int? {
            for k in keys {
                if let n = dict[k] as? Int, n >= 0, n <= 100 { return n }
                if let n = dict[k] as? NSNumber {
                    let v = n.intValue
                    if v >= 0, v <= 100 { return v }
                }
            }
            return nil
        }
        func boolValue(_ keys: [String]) -> Bool? {
            for k in keys {
                if let b = dict[k] as? Bool { return b }
                if let n = dict[k] as? NSNumber { return n.boolValue }
            }
            return nil
        }

        let left = intValue(["BatteryPercentLeft", "BatteryPercentL"])
        let right = intValue(["BatteryPercentRight", "BatteryPercentR"])
        let caseLevel = intValue(["BatteryPercentCase"])
        let single = intValue(["BatteryPercent", "BatteryPercentSingle", "BatteryPercentCombined", "BatteryPercentMain"])

        // Ignore 0/0/0 empty cache placeholders from disconnected AirPods.
        let validLeft = left.flatMap { $0 > 0 ? $0 : nil }
        let validRight = right.flatMap { $0 > 0 ? $0 : nil }
        let validCase = caseLevel.flatMap { $0 > 0 ? $0 : nil }
        let validSingle = single.flatMap { $0 > 0 ? $0 : nil }

        let snap = BatterySnapshot(
            left: validLeft,
            right: validRight,
            caseLevel: validCase,
            device: (validLeft == nil && validRight == nil) ? validSingle : nil,
            isCharging: boolValue(["BatteryCharging", "IsCharging"]),
            isLeftCharging: boolValue(["BatteryChargingLeft"]),
            isRightCharging: boolValue(["BatteryChargingRight"]),
            isCaseCharging: boolValue(["BatteryChargingCase"])
        )
        return snap.isEmpty ? nil : snap
    }

    private static func normalize(_ address: String) -> String {
        address.lowercased().replacingOccurrences(of: ":", with: "-")
    }
}
#endif
