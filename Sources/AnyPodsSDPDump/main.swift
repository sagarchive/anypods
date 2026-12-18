// Read-only: lists a paired headset's SDP service records (UUIDs, RFCOMM channel, L2CAP PSM).
// Sends no commands. Addresses are never printed.
//   swift run anypods-sdpdump            list paired devices
//   swift run anypods-sdpdump "ULT"      dump services of the device whose name contains "ULT"
#if os(macOS)
import Foundation
import IOBluetooth
import AnyPodsCore

let knownUUIDs: [String: String] = [
    NothingFrameCodec.serviceUUID: "Nothing NT Link",
    "96cc203e-5068-46ad-b32d-e316f5e069ba": "Sony MDR v1 (community-reported, unverified)",
    "956c7b26-d49a-4ba8-b03f-b17d393cb6e2": "Sony MDR v2 (community-reported, unverified)",
]

final class Querier: NSObject {
    var done = false
    var status: IOReturn = 0
    @objc func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        self.status = status
        done = true
    }
}

/// Expands 16/32-bit Bluetooth UUIDs onto the base UUID so every line has the same shape.
func uuidString(_ uuid: IOBluetoothSDPUUID) -> String {
    var b = [UInt8](uuid as Data)
    let base: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
                         0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB]
    if b.count == 2 { b = [0, 0] + b + base[4...] }
    else if b.count == 4 { b += base[4...] }
    guard b.count == 16 else { return b.map { String(format: "%02x", $0) }.joined() }
    let h = b.map { String(format: "%02x", $0) }
    return [h[0..<4], h[4..<6], h[6..<8], h[8..<10], h[10..<16]].map { $0.joined() }.joined(separator: "-")
}

func uuids(in element: IOBluetoothSDPDataElement, depth: Int = 0) -> [String] {
    if let u = element.getUUIDValue() { return [uuidString(u)] }
    guard depth < 6, let children = element.getArrayValue() else { return [] }
    return children.flatMap { child -> [String] in
        if let e = child as? IOBluetoothSDPDataElement { return uuids(in: e, depth: depth + 1) }
        if let u = child as? IOBluetoothSDPUUID { return [uuidString(u)] }
        return []
    }
}

/// Every UUID in the record's attributes, e.g. service class (0x0001) and protocol list (0x0004).
func serviceClassUUIDs(_ record: IOBluetoothSDPServiceRecord) -> [String] {
    var found: [String] = []
    for attribute in record.attributes.values {
        if let a = attribute as? IOBluetoothSDPServiceAttribute, let e = a.getDataElement() { found += uuids(in: e) }
    }
    var seen = Set<String>()
    return found.filter { seen.insert($0).inserted }
}

let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
let query = CommandLine.arguments.dropFirst().first?.lowercased()

guard let query else {
    print("Paired devices (pass a name fragment to dump one):")
    for d in paired { print("  \(d.name ?? "(unnamed)")\(d.isConnected() ? "  [connected]" : "")") }
    exit(0)
}

let matches = paired.filter { ($0.name ?? "").lowercased().contains(query) }
guard matches.count == 1, let device = matches.first else {
    fputs(matches.isEmpty ? "No paired device matches \"\(query)\".\n" : "Ambiguous, \(matches.count) matches:\n", stderr)
    for d in matches { fputs("  \(d.name ?? "(unnamed)")\n", stderr) }
    exit(1)
}

if !device.isConnected() { print("Note: not connected; the SDP query will page the device first.") }
let querier = Querier()
let started = device.performSDPQuery(querier)
guard started == kIOReturnSuccess else { fputs("performSDPQuery failed to start: \(started)\n", stderr); exit(2) }

let deadline = Date().addingTimeInterval(15)
while !querier.done && Date() < deadline { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
guard querier.done else { fputs("Timed out after 15s: the SDP callback never fired (known macOS flake).\n", stderr); exit(3) }
guard querier.status == kIOReturnSuccess else { fputs("SDP query failed, status \(querier.status)\n", stderr); exit(2) }

let records = (device.services as? [IOBluetoothSDPServiceRecord]) ?? []
print("\(device.name ?? "device"): \(records.count) service record(s)\n")
print("Direct lookup of known control services (what the app does):")
for (uuid, label) in knownUUIDs {
    let bytes = UUID(uuidString: uuid).map { u in withUnsafeBytes(of: u.uuid) { Data($0) } } ?? Data()
    let sdp: IOBluetoothSDPUUID? = bytes.withUnsafeBytes { IOBluetoothSDPUUID(bytes: $0.baseAddress, length: 16) }
    var ch: BluetoothRFCOMMChannelID = 0
    var found = false
    if let sdp, let rec = device.getServiceRecord(for: sdp) { found = rec.getRFCOMMChannelID(&ch) == kIOReturnSuccess }
    print("  \(label): \(found ? "FOUND on RFCOMM channel \(ch)" : "not present")")
}
print("")
for r in records {
    var channel: BluetoothRFCOMMChannelID = 0
    var psm: BluetoothL2CAPPSM = 0
    let hasRFCOMM = r.getRFCOMMChannelID(&channel) == kIOReturnSuccess
    let hasL2CAP = r.getL2CAPPSM(&psm) == kIOReturnSuccess
    let ids = serviceClassUUIDs(r)
    print("- \(r.getServiceName() ?? "(no name)")")
    if hasRFCOMM { print("    RFCOMM channel \(channel)") }
    if hasL2CAP { print("    L2CAP PSM 0x\(String(psm, radix: 16))") }
    for u in ids { print("    \(u)\(knownUUIDs[u].map { "  <- \($0)" } ?? "")") }
}
#else
print("anypods-sdpdump needs macOS (IOBluetooth).")
#endif
