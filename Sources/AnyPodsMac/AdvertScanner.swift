#if os(macOS)
import Foundation
import CoreBluetooth
import AnyPodsCore

/// Passive BLE scan for Google Fast Pair service data (UUID 0xFE2C). Never connects to anything.
///
/// Only the radio and the timer live here; `AdvertTracker` decides what a packet means and how to listen next.
/// All state is confined to `queue`.
final class AdvertScanner: NSObject, @unchecked Sendable {
    private static let fastPair = CBUUID(string: "FE2C")

    private let queue = DispatchQueue(label: "hh.nearby.scan", qos: .userInitiated)
    private let onCard: @Sendable (AdvertTracker.Card, String?) -> Void
    private var central: CBCentralManager?
    private var tracker = AdvertTracker()
    private var wanted = false
    private var everyPacket = false
    private var review: DispatchWorkItem?
    private var reviewAt = Double.infinity
    private var closeLookActivity: NSObjectProtocol?

    /// `onCard` is called on the scan queue with the card to show and the name in the advert, if it had one.
    init(onCard: @escaping @Sendable (AdvertTracker.Card, String?) -> Void) {
        self.onCard = onCard
    }

    func setActive(_ on: Bool) {
        queue.async {
            guard on != self.wanted else { return }
            self.wanted = on
            if !on {
                self.stop()
            } else if self.central != nil {
                self.listen(restart: true)
            } else {
                // Created on first need, so the Bluetooth permission prompt is not shown until it is useful.
                self.central = CBCentralManager(delegate: self, queue: self.queue)
            }
        }
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private func stop() {
        review?.cancel()
        review = nil
        reviewAt = .infinity
        holdAwake(false)
        if central?.state == .poweredOn { central?.stopScan() }
    }

    /// Brings the scan in line with what the tracker wants. A restart makes macOS report known headsets once more.
    private func listen(restart: Bool) {
        guard wanted, let central, central.state == .poweredOn else { return }
        let next = tracker.listening(at: now)
        if restart || next.everyPacket != everyPacket {
            everyPacket = next.everyPacket
            holdAwake(everyPacket)
            central.stopScan()
            central.scanForPeripherals(withServices: [Self.fastPair],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: everyPacket])
            review?.cancel()
            reviewAt = .infinity
        }
        guard let wait = next.reviewAfter, now + wait < reviewAt else { return }
        review?.cancel()
        reviewAt = now + wait
        let item = DispatchWorkItem { [weak self] in
            self?.reviewAt = .infinity
            self?.listen(restart: true)
        }
        review = item
        queue.asyncAfter(deadline: .now() + wait, execute: item)
    }

    /// App Nap stretches the timers of an app with no window. That is fine for a review in 15 s, not for a 5 s close look.
    private func holdAwake(_ on: Bool) {
        if on, closeLookActivity == nil {
            closeLookActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                      reason: "Checking whether headphones are close")
        } else if !on, let activity = closeLookActivity {
            ProcessInfo.processInfo.endActivity(activity)
            closeLookActivity = nil
        }
    }
}

extension AdvertScanner: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { listen(restart: true) }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard wanted,
              let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
              let payload = serviceData[Self.fastPair],
              let advert = FastPairAdvert.parse([UInt8](payload)) else { return }
        let tx = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue
        let card = tracker.receive(advert, from: peripheral.identifier, rssi: RSSI.intValue, txPower: tx, at: now)
        if let card {
            trace("nearby: \(card), rssi \(RSSI) tx \(tx.map(String.init) ?? "-")")
            onCard(card, (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name)
        }
        listen(restart: false)
    }
}
#endif
