#if os(macOS)
// Measures, on a real Mac and headset, what the pop-up and pairing code has to assume. Read-only: never connects or pairs.
//
//   1. Disconnect all headphones. Put the headset in pairing mode, next to the Mac.
//   2. swift run anypods-nearbyprobe        (allow Bluetooth for the terminal if macOS asks; takes about 40 s)
//
// Bluetooth addresses are printed shortened. Look the output over before posting it.
import CoreBluetooth
import Foundation
import IOBluetooth

let started = Date()
func say(_ s: String) { print(String(format: "%6.2f s  ", Date().timeIntervalSince(started)) + s); fflush(stdout) }
func short(_ a: String) -> String { "..." + a.suffix(8) }

final class Probe: NSObject, CBCentralManagerDelegate, IOBluetoothDeviceInquiryDelegate {
    let fastPair = CBUUID(string: "FE2C")
    var central: CBCentralManager!
    var inquiry: IOBluetoothDeviceInquiry?
    var phase = "every packet"
    var times: [UUID: [Double]] = [:], signal: [UUID: [Int]] = [:], bleAddress: [UUID: String] = [:], onceReports: [UUID: Int] = [:]
    var inquiryStart = Date(), stopCalled: Date?, classic: [String: String] = [:]

    func after(_ seconds: Double, _ work: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work) }
    func scan(_ duplicates: Bool) {
        central.stopScan()
        central.scanForPeripherals(withServices: [fastPair], options: [CBCentralManagerScanOptionAllowDuplicatesKey: duplicates])
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard c.state == .poweredOn else { say("Bluetooth state \(c.state.rawValue) (5 is on, 3 is not allowed)"); return }
        say("1/3 listening to every Fast Pair packet for 10 s"); scan(true)
        after(10) { self.phase = "once per scan"; say("2/3 one report per scan, restarted twice, 3 s each"); self.scan(false) }
        after(13) { self.scan(false) }
        after(16) { self.scan(false) }
        after(19) { c.stopScan(); self.search() }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        let id = p.identifier
        guard phase == "every packet" else { onceReports[id, default: 0] += 1; return }
        if times[id] == nil {
            let data = (ad[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data])?[fastPair] ?? Data()
            // Undocumented; Bleak uses the same call. nil if this macOS no longer has it.
            let lookup = NSSelectorFromString("retrieveAddressForPeripheral:")
            if c.responds(to: lookup), let raw = c.perform(lookup, with: p)?.takeUnretainedValue() as? Data {
                bleAddress[id] = raw.map { String(format: "%02x", $0) }.joined(separator: "-")
            }
            let kind = data.count == 3 ? "PAIRING MODE, model \(data.map { String(format: "%02X", $0) }.joined())" : "in use or case, \(data.count) bytes"
            say("  heard \(kind), name '\((ad[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? "none")', tx \(ad[CBAdvertisementDataTxPowerLevelKey] ?? "none"), rssi \(rssi), BLE address \(bleAddress[id].map(short) ?? "not available")")
        }
        times[id, default: []].append(Date().timeIntervalSince(started)); signal[id, default: []].append(rssi.intValue)
    }

    func search() {
        say("3/3 classic search, asked to last 4 s, stopped after 15 s if it does not end by itself")
        inquiry = IOBluetoothDeviceInquiry(delegate: self)
        inquiry?.inquiryLength = 4; inquiry?.updateNewDeviceNames = false; inquiryStart = Date()
        if inquiry?.start() != kIOReturnSuccess { say("  could not start"); report() }
        after(15) { if self.inquiry != nil { self.stopCalled = Date(); _ = self.inquiry?.stop() } }
        after(18) { if self.inquiry != nil { say("  stop() was never confirmed"); self.report() } }
    }
    func deviceInquiryDeviceFound(_ s: IOBluetoothDeviceInquiry!, device d: IOBluetoothDevice!) {
        guard d.deviceClassMajor == 4, let address = d.addressString, classic[address] == nil else { return }
        classic[address] = d.name ?? "no name"
        say(String(format: "  found '%@' %@ after %.2f s, paired=%@", d.name ?? "no name", short(address), Date().timeIntervalSince(inquiryStart), d.isPaired() ? "yes" : "no"))
    }
    func deviceInquiryComplete(_ s: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool) {
        guard inquiry != nil else { return }
        if let stopCalled { say(String(format: "  the 4 s limit was IGNORED; stop() confirmed in %.0f ms", Date().timeIntervalSince(stopCalled) * 1000)) }
        else { say(String(format: "  ended by itself after %.1f s, so the limit works here", Date().timeIntervalSince(inquiryStart))) }
        report()
    }

    func report() {
        inquiry = nil
        print("\nRESULT")
        for (id, t) in times {
            let gaps = zip(t, t.dropFirst()).map { $1 - $0 }.sorted(), s = signal[id]!.filter { $0 < 0 }.sorted()
            let median = gaps.isEmpty ? "-" : String(Int(gaps[gaps.count / 2] * 1000))
            let longest = Int((gaps.last ?? 0) * 1000), middle = s.isEmpty ? 0 : s[s.count / 2]
            print("  \(id.uuidString.prefix(4)): \(t.count) packets in 10 s, median gap \(median) ms, longest \(longest) ms")
            print("        rssi \(s.first ?? 0)...\(s.last ?? 0), median \(middle)")
            print("        reported \(onceReports[id] ?? 0) times over 3 restarted scans (3 expected)")
            if let ble = bleAddress[id] {
                print(classic.keys.contains { $0.lowercased() == ble.lowercased() } ? "        BLE address IS the classic address: pairing needs no search at all" : "        BLE address differs from every classic address found")
            }
        }
        if times.isEmpty { print("  No Fast Pair packets. Is the headset in pairing mode, and does it support Fast Pair?") }
        exit(0)
    }
}

let probe = Probe()
probe.central = CBCentralManager(delegate: probe, queue: .main)
RunLoop.main.run()
#else
print("anypods-nearbyprobe needs macOS (CoreBluetooth and IOBluetooth).")
#endif
