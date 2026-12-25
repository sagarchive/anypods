#if os(macOS)
import Foundation
@preconcurrency import IOBluetooth
import Observation
import AnyPodsCore

/// A headset sitting in pairing mode within reach.
struct NearbyHeadset: Identifiable, Equatable {
    let id: String // normalized Bluetooth address, or "model:F78624" while only its advert has been seen
    var name: String
    var device: IOBluetoothDevice?   // nil until the inquiry has found its address
    /// Set when a bundled profile knows the advertised model: enough to recognise it when the inquiry finds it.
    var modelName: String?

    /// Can be asked to pair: its address is known, or it will be recognised as soon as it is.
    var isPairable: Bool { device != nil || modelName != nil }

    static func == (a: NearbyHeadset, b: NearbyHeadset) -> Bool {
        a.id == b.id && a.name == b.name && (a.device == nil) == (b.device == nil)
    }
}

/// "Pop up when a headset enters pairing mode", the way AirPods do, built from what a Mac is allowed to see:
///
/// 1. `AdvertScanner` hears the headset's Fast Pair advert (most earbuds sold outside Apple's ecosystem send one). It
///    carries a model ID, so the card appears at once with the right name.
/// 2. Behind the card, a short classic Bluetooth inquiry finds the real address, which the advert does not give. It takes
///    seconds, which is why the card does not wait for it. Pressing Pair early is fine: pairing starts when it is found.
/// 3. Pairing uses macOS's standard Secure Simple Pairing, and only when you press Pair.
@MainActor
@Observable
final class NearbyPairing: NSObject {
    enum Status: Equatable { case idle, scanning, pairing(String), paired(String), failed(String) }

    private(set) var candidates: [NearbyHeadset] = []
    private(set) var status: Status = .idle
    /// What the inquiry found for a card that was shown from its advert alone, by the card's id.
    private var found: [String: NearbyHeadset] = [:]

    @ObservationIgnored var onCandidate: ((NearbyHeadset) -> Void)?
    /// The card for a headset with no name turned out to be about one this Mac already knows.
    @ObservationIgnored var onWithdrawn: (() -> Void)?
    @ObservationIgnored var onPaired: ((IOBluetoothDevice) -> Void)?
    /// Fires when a Fast Pair earbud case opens nearby with plain L/R/Case battery bytes (`showUI == true`).
    @ObservationIgnored var onCaseOpened: ((String?, BatterySnapshot) -> Void)?

    /// Classic Bluetooth inquiry (finding a headset in pairing mode) disturbs audio that is streaming, so it only starts
    /// by itself while nothing is connected.
    @ObservationIgnored var allowsInquiry = true

    @ObservationIgnored private var scanner: AdvertScanner?
    @ObservationIgnored private var inquiry: IOBluetoothDeviceInquiry?
    @ObservationIgnored private var inquiryDeadline: Task<Void, Never>?
    @ObservationIgnored private var afterInquiry: (() -> Void)?
    @ObservationIgnored private var inquiries: [UInt32: (last: Date, gap: Double)] = [:]
    @ObservationIgnored private var pairing: IOBluetoothDevicePair?
    @ObservationIgnored private var pairingDeadline: Task<Void, Never>?
    /// The card shown from an advert, and whether Pair was pressed on it before its address was known.
    @ObservationIgnored private var offered: NearbyHeadset?
    @ObservationIgnored private var pairWhenFound = false
    @ObservationIgnored private var announced: Set<String> = []

    /// The advert listener runs only while a card could show (`EnergyPolicy`): off once a headphone is connected, across
    /// sleep, in Low Power Mode and with pop-ups turned off.
    func setActive(_ on: Bool) {
        if on, scanner == nil {
            scanner = AdvertScanner { [weak self] card, name in
                Task { @MainActor [weak self] in self?.receive(card, name: name) }
            }
        }
        scanner?.setActive(on)
    }

    private func receive(_ card: AdvertTracker.Card, name: String?) {
        guard !isPairing else { return }
        switch card {
        case .caseOpen(let battery):
            onCaseOpened?(name, battery)
        case .pairing(let modelID):
            let hexID = String(format: "%06X", modelID)
            let model = ModelProfileLoader.modelName(fastPairID: modelID) ?? name
            trace("nearby: pairing-mode advert, model \(hexID) (\(model ?? "unknown"))")
            // Paired with this Mac already, so it is in pairing mode for some other device.
            if let model, isPairedHere(model) { return }
            // A running search may have found (and shown) this headset already.
            if inquiry != nil, candidates.contains(where: { model == nil || ModelProfileLoader.isSameModel(model, $0.name) }) { return }

            // Per model, so that one headset left in pairing mode does not hold up another.
            let past = inquiries[modelID] ?? (.distantPast, 25)
            let step = EnergyPolicy.inquiryGap(current: past.gap, sinceLast: Date().timeIntervalSince(past.last))
            let search = inquiry == nil && allowsInquiry && step.mayStart

            let headset = NearbyHeadset(id: "model:" + hexID, name: model ?? "New headphones", modelName: model)
            guard headset.isPairable || search || inquiry != nil else { return }   // nothing would ever enable its Pair button
            offered = headset
            found[headset.id] = nil
            status = inquiry == nil ? .idle : .scanning   // not what became of an earlier headset
            onCandidate?(headset)

            guard search else { return }
            inquiries[modelID] = (Date(), step.nextGap)
            startInquiry(seconds: 8)
        }
    }

    private func isPairedHere(_ model: String) -> Bool {
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return paired.contains { ModelProfileLoader.isSameModel(model, $0.name) }
    }

    /// What is known now about the headset on a card, which holds it as it was first seen.
    func latest(_ headset: NearbyHeadset) -> NearbyHeadset {
        found[headset.id] ?? candidates.first { $0.id == headset.id } ?? headset
    }

    var isPairing: Bool { if case .pairing = status { return true }; return false }

    // MARK: Inquiry

    /// User-initiated scan (works for any headset in pairing mode, with or without a Fast Pair advert).
    func scanNow() {
        guard inquiry == nil, !isPairing else { return }
        offered = nil
        startInquiry(seconds: 12)
    }

    private func startInquiry(seconds: Double) {
        announced.removeAll()
        candidates.removeAll() // a headset that left range must not stay offered
        guard let inquiry = IOBluetoothDeviceInquiry(delegate: self) else { pairWhenFound = false; fail("Couldn't start scanning"); return }
        inquiry.inquiryLength = 8
        inquiry.updateNewDeviceNames = true
        self.inquiry = inquiry
        let result = inquiry.start()
        trace("nearby: inquiry started, start()=\(String(format: "0x%08x", result))")
        guard result == kIOReturnSuccess else {
            self.inquiry = nil
            pairWhenFound = false
            fail("Couldn't start scanning")
            return
        }
        if !isPairing { status = .scanning }
        // `inquiryLength` is not reliable: blueutil found it ignored since macOS 12, which would leave the radio searching
        // (and the Find button disabled) for good. So the search is always ended here.
        inquiryDeadline?.cancel()
        inquiryDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.stopInquiry() }
        }
    }

    /// Ends the search, then calls `next`. Pairing must wait for this: a radio that is still searching is slow to connect.
    private func stopInquiry(then next: (() -> Void)? = nil) {
        guard let inquiry else { next?(); return }
        if let next { afterInquiry = next }
        _ = inquiry.stop()
        Task { [weak self] in   // in case macOS never confirms the stop
            try? await Task.sleep(for: .milliseconds(500))
            self?.inquiryEnded(inquiry, error: kIOReturnTimeout, aborted: true)
        }
    }

    private func inquiryEnded(_ sender: IOBluetoothDeviceInquiry?, error: IOReturn, aborted: Bool) {
        guard let current = inquiry, sender === current else { return }
        trace("nearby: inquiry finished error=\(String(format: "0x%08x", error)) aborted=\(aborted)")
        inquiry = nil
        inquiryDeadline?.cancel()
        if case .scanning = status { status = .idle }
        if let next = afterInquiry {
            afterInquiry = nil
            next()
        } else {
            settleOffer()
        }
    }

    /// The search is over and the card's headset was not recognised. One headset found is most likely it under another
    /// name: put that name on the card, but never pair with it unasked.
    private func settleOffer() {
        guard let card = offered, latest(card).device == nil else { return }
        if candidates.count == 1 {
            found[card.id] = candidates[0]
            if pairWhenFound { fail("Check the name, then press Pair") }
        } else if pairWhenFound {
            fail("Couldn't find it. Keep it in pairing mode and try again")
        }
        pairWhenFound = false
    }

    private func consider(_ device: IOBluetoothDevice) {
        trace("nearby: inquiry saw '\(device.name ?? "?")' class=0x\(String(device.deviceClassMajor, radix: 16)) paired=\(device.isPaired())")
        guard device.deviceClassMajor == 0x04, let address = device.addressString else { return }
        guard !device.isPaired() else {
            if let card = offered, card.modelName == nil, latest(card).device == nil {
                offered = nil
                onWithdrawn?()
            }
            return
        }
        let id = HeadphoneStore.normalize(address)
        let headset = NearbyHeadset(id: id, name: device.name ?? "Bluetooth headphones", device: device)
        if let index = candidates.firstIndex(where: { $0.id == id }) {
            candidates[index] = headset
        } else {
            candidates.append(headset)
        }

        if let card = offered, latest(card).device == nil {
            // A card is already up for this headset: complete it instead of showing another one.
            // Without a name yet, wait: it either arrives, or `settleOffer` decides when the search ends.
            guard let name = device.name, card.modelName == nil || ModelProfileLoader.isSameModel(card.modelName, name) else { return }
            trace("nearby: found the headset on the card after its advert: \(headset.name)")
            found[card.id] = headset
            let pairNow = pairWhenFound
            pairWhenFound = false
            stopInquiry { [weak self] in if pairNow { self?.startPairing(device) } }
        } else if announced.insert(id).inserted, offered == nil {
            trace("nearby: found \(headset.name)")
            onCandidate?(headset)
        }
    }

    // MARK: Pairing

    func pair(_ headset: NearbyHeadset) {
        let headset = latest(headset)
        guard !isPairing, headset.isPairable else { return }
        status = .pairing(headset.id)
        pairingDeadline?.cancel()
        pairingDeadline = Task { [weak self] in   // without it, a lost callback would block pairing until relaunch
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, let self, self.isPairing else { return }
            self.pairing?.stop()
            self.pairing = nil
            self.pairWhenFound = false
            self.fail("Pairing took too long. Try again")
        }
        if let device = headset.device {
            stopInquiry { [weak self] in self?.startPairing(device) }
        } else {
            offered = headset
            pairWhenFound = true
            if inquiry == nil { startInquiry(seconds: 12) }
        }
    }

    private func startPairing(_ device: IOBluetoothDevice) {
        guard isPairing, pairing == nil else { return }
        let pair = IOBluetoothDevicePair(device: device)
        pair?.delegate = self
        pairing = pair
        trace("nearby: pairing \(device.name ?? "?")")
        if pair?.start() != kIOReturnSuccess {
            pairing = nil
            fail("Pairing couldn't start")
        }
    }

    private func fail(_ why: String) {
        pairingDeadline?.cancel()
        status = .failed(why)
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
        Task { @MainActor in self.inquiryEnded(sender, error: error, aborted: aborted) }
    }
}

// MARK: - Pairing

extension NearbyPairing: IOBluetoothDevicePairDelegate {
    nonisolated func devicePairingFinished(_ sender: Any!, error: IOReturn) {
        Task { @MainActor in
            let device = (sender as? IOBluetoothDevicePair)?.device()
            self.pairing = nil
            guard error == kIOReturnSuccess, let device else {
                self.fail("Pairing didn't complete")
                return
            }
            self.pairingDeadline?.cancel()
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
            self.fail("This headset needs a confirmation code. Pair it in System Settings → Bluetooth.")
        }
    }
}
#endif
