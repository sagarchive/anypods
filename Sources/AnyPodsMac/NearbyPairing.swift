#if os(macOS)
import Foundation
import CoreBluetooth
@preconcurrency import IOBluetooth
import Observation
import AnyPodsCore

/// A headset sitting in pairing mode within reach.
struct NearbyHeadset: Identifiable, Equatable {
    let id: String // normalized Bluetooth address
    var name: String
    let device: IOBluetoothDevice

    static func == (a: NearbyHeadset, b: NearbyHeadset) -> Bool { a.id == b.id && a.name == b.name }
}

/// "Pop up when a headset enters pairing mode", the way AirPods do, built from what a Mac is allowed to see:
///
/// 1. Passive BLE scan for Google Fast Pair service data (UUID 0xFE2C). While a headset is discoverable it advertises a
///    3-byte model ID there; most earbuds sold outside Apple's ecosystem do this. We never connect to it, and never
///    try to complete Fast Pair (that needs per-model keys Google gives only to manufacturers). It is only a hint.
/// 2. A short classic Bluetooth inquiry finds the discoverable audio device and its real address.
/// 3. Pairing uses macOS's standard Secure Simple Pairing, and only when you press Pair.
@MainActor
@Observable
final class NearbyPairing: NSObject {
    enum Status: Equatable { case idle, scanning, pairing(String), paired(String), failed(String) }

    private(set) var candidates: [NearbyHeadset] = []
    private(set) var status: Status = .idle

    @ObservationIgnored var onCandidate: ((NearbyHeadset) -> Void)?
    @ObservationIgnored var onPaired: ((IOBluetoothDevice) -> Void)?
    /// Fires when an already-paired Fast Pair earbud case opens nearby with plain L/R/Case battery bytes (`showUI == true`).
    @ObservationIgnored var onCaseOpened: ((String?, BatterySnapshot) -> Void)?

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var inquiry: IOBluetoothDeviceInquiry?
    @ObservationIgnored private var pairing: IOBluetoothDevicePair?
    @ObservationIgnored private var lastInquiry = Date.distantPast
    @ObservationIgnored private var inquiryGap = 25.0
    @ObservationIgnored private var lastCaseHUD = Date.distantPast
    @ObservationIgnored private var announced: Set<String> = []
    @ObservationIgnored nonisolated(unsafe) private var wantsScan = false
    @ObservationIgnored private var resumeTask: Task<Void, Never>?

    nonisolated private static let fastPair = CBUUID(string: "FE2C")

    /// The BLE listener runs only while a card could show (`EnergyPolicy`): off once a headphone is connected, across
    /// sleep, in Low Power Mode and with pop-ups turned off.
    /// Classic Bluetooth inquiry (finding a headset in pairing mode) disturbs audio that is streaming, so it only runs
    /// while nothing is connected.
    @ObservationIgnored var allowsInquiry = true

    func setActive(_ on: Bool) {
        guard on != wantsScan else { return }
        wantsScan = on
        if !on {
            resumeTask?.cancel()
            central?.stopScan()
        } else if let central {
            if central.state == .poweredOn { Self.beginScan(central) }
        } else {
            // Created on first need, so the Bluetooth permission prompt is not shown until it is useful.
            central = CBCentralManager(delegate: self, queue: DispatchQueue(label: "hh.nearby.scan", qos: .utility))
        }
    }

    nonisolated private static func beginScan(_ central: CBCentralManager) {
        // AllowDuplicates = false lets macOS's Bluetooth controller hardware-filter repeated adverts
        // instead of waking the CPU several times a second while idle.
        central.scanForPeripherals(withServices: [fastPair], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    /// An open case (or a headset in pairing mode) advertises about ten times a second for as long as it stays open.
    /// One advert is enough to act on, so the radio listener is switched off for a while and back on with a coalescable
    /// timer. Cost of an open case: a handful of wakeups instead of hundreds. Adverts that need no action pause it briefly.
    nonisolated private func pauseScan(_ central: CBCentralManager, for seconds: Double) {
        central.stopScan()
        Task { @MainActor in
            self.resumeTask?.cancel()
            self.resumeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(seconds / 2))
                guard !Task.isCancelled, let self, self.wantsScan, let central = self.central, central.state == .poweredOn else { return }
                Self.beginScan(central)
            }
        }
    }

    /// User-initiated scan (works for any headset in pairing mode, with or without a Fast Pair advert).
    func scanNow() {
        guard status != .scanning, !isPairing else { return }
        lastInquiry = Date()
        status = .scanning
        announced.removeAll()
        candidates.removeAll() // a headset that left range must not stay offered
        let inquiry = IOBluetoothDeviceInquiry(delegate: self)
        inquiry?.inquiryLength = 8
        inquiry?.updateNewDeviceNames = true
        self.inquiry = inquiry
        let result = inquiry?.start()
        if result != kIOReturnSuccess { status = .failed("Couldn't start scanning") }
        trace("nearby: inquiry started, start()=\(result.map { String(format: "0x%08x", $0) } ?? "nil")")
    }

    func pair(_ headset: NearbyHeadset) {
        guard !isPairing else { return }
        status = .pairing(headset.id)
        let pair = IOBluetoothDevicePair(device: headset.device)
        pair?.delegate = self
        pairing = pair
        if pair?.start() != kIOReturnSuccess { status = .failed("Pairing couldn't start") }
        trace("nearby: pairing \(headset.name)")
    }

    var isPairing: Bool { if case .pairing = status { return true }; return false }

    private func finishScan(error: IOReturn = kIOReturnSuccess, aborted: Bool = false) {
        trace("nearby: inquiry finished error=\(String(format: "0x%08x", error)) aborted=\(aborted)")
        inquiry = nil
        if case .scanning = status { status = .idle }
    }
}

// MARK: - BLE hint (Fast Pair, passive)

extension NearbyPairing: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn, wantsScan else { return }
        Self.beginScan(central)
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
              let payload = serviceData[Self.fastPair],
              let advert = FastPairAdvert.parse([UInt8](payload)) else { return }
        // Same test an Android phone applies: signal strength against the TX power the earbuds advertise.
        let tx = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue
        guard FastPairAdvert.isClose(rssi: RSSI.intValue, txPower: tx) else { pauseScan(central, for: 5); return }   // someone else's earbuds across the room
        switch advert {
        case .pairingMode:
            pauseScan(central, for: 30)
            Task { @MainActor in
                guard self.allowsInquiry, !self.isPairing else { return }
                let step = EnergyPolicy.inquiryGap(current: self.inquiryGap, sinceLast: Date().timeIntervalSince(self.lastInquiry))
                self.inquiryGap = step.nextGap
                guard step.mayStart else { return }
                trace("nearby: Fast Pair pairing-mode advert, rssi \(RSSI) tx \(tx.map(String.init) ?? "-")")
                self.scanNow()
            }
        case .accountData(let showUI, let battery):
            pauseScan(central, for: showUI ? 30 : 8)
            let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
            trace("nearby: Fast Pair case advert showUI=\(showUI) L\(battery?.left.map(String.init) ?? "-") R\(battery?.right.map(String.init) ?? "-") C\(battery?.caseLevel.map(String.init) ?? "-")")
            if showUI, let battery, !battery.isEmpty {
                Task { @MainActor in
                    guard Date().timeIntervalSince(self.lastCaseHUD) > 20, !self.isPairing else { return }
                    self.lastCaseHUD = Date()
                    self.onCaseOpened?(name, battery)
                }
            }
        }
    }
}

// MARK: - Classic inquiry

extension NearbyPairing: IOBluetoothDeviceInquiryDelegate {
    nonisolated func deviceInquiryDeviceFound(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!) {
        Task { @MainActor in self.consider(device) }
    }

    nonisolated func deviceInquiryDeviceNameUpdated(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!, devicesRemaining: UInt32) {
        Task { @MainActor in self.consider(device) }
    }

    nonisolated func deviceInquiryComplete(_ sender: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool) {
        Task { @MainActor in self.finishScan(error: error, aborted: aborted) }
    }

    private func consider(_ device: IOBluetoothDevice) {
        trace("nearby: inquiry saw '\(device.name ?? "?")' class=0x\(String(device.deviceClassMajor, radix: 16)) paired=\(device.isPaired())")
        guard !device.isPaired(), device.deviceClassMajor == 0x04, let address = device.addressString else { return }
        let id = HeadphoneStore.normalize(address)
        let name = device.name ?? "Bluetooth headphones"
        if let index = candidates.firstIndex(where: { $0.id == id }) {
            candidates[index].name = name
        } else {
            candidates.append(NearbyHeadset(id: id, name: name, device: device))
        }
        if announced.insert(id).inserted, let found = candidates.first(where: { $0.id == id }) {
            trace("nearby: found \(name)")
            onCandidate?(found)
        }
    }
}

// MARK: - Pairing

extension NearbyPairing: IOBluetoothDevicePairDelegate {
    nonisolated func devicePairingFinished(_ sender: Any!, error: IOReturn) {
        Task { @MainActor in
            let device = (sender as? IOBluetoothDevicePair)?.device()
            self.pairing = nil
            guard error == kIOReturnSuccess, let device else {
                self.status = .failed("Pairing didn't complete")
                return
            }
            self.status = .paired(HeadphoneStore.normalize(device.addressString ?? ""))
            self.candidates.removeAll { $0.id == HeadphoneStore.normalize(device.addressString ?? "") }
            DispatchQueue.global().async { _ = device.openConnection() } // blocks until the link is up
            self.onPaired?(device)
        }
    }

    /// Numeric-comparison pairing asks you to confirm a code shown on both devices. We can't show it faithfully
    /// here, and silently accepting would defeat its purpose, so decline and point to System Settings.
    nonisolated func devicePairingUserConfirmationRequest(_ sender: Any!, numericValue: BluetoothNumericValue) {
        Task { @MainActor in
            (sender as? IOBluetoothDevicePair)?.replyUserConfirmation(false)
            self.status = .failed("This headset needs a confirmation code. Pair it in System Settings → Bluetooth.")
        }
    }
}
#endif
