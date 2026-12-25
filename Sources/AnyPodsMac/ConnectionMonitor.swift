#if os(macOS)
import AppKit
import SwiftUI
import AnyPodsCore

/// Dynamic-Island-style status pill. On a notched MacBook it lives in the menu-bar band around the notch:
/// headphone icon on the left wing, battery on the right, nothing covering your apps. Hover to expand
/// into controls. On Macs without a notch it is a small capsule just under the menu bar.
/// Never takes focus.
@MainActor
final class ConnectionMonitor: NSObject {
    static let shared = ConnectionMonitor()

    enum HUDReason: Equatable {
        case connected(name: String, formFactor: DeviceFormFactor)
        case modeChanged(NoiseControlMode)
        case ultChanged(UltMode)
        case sceneApplied(name: String)
        case lowBattery(unit: BatteryUnit, level: Int, isCritical: Bool)
        case caseOpened(name: String?, battery: BatterySnapshot)
        case manual
        case nearby(NearbyHeadset)

        /// A change is told in a caption under the notch (name + detail): the wings beside the notch are too narrow for words.
        var hasCaption: Bool {
            switch self {
            case .modeChanged, .ultChanged, .sceneApplied, .lowBattery: true
            default: false
            }
        }
    }

    private static let captionHeight: CGFloat = 36

    private static let wing: CGFloat = 76
    /// Room for the tallest expanded content (name row + noise-control picker). The black pill wraps its content, so
    /// shorter variants (Pair, Use for audio) do not leave empty black below them.
    private static let expandedExtra: CGFloat = 124

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private func motion(_ animation: Animation) -> Animation { reduceMotion ? .easeInOut(duration: 0.12) : animation }

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var hoverTask: Task<Void, Never>?
    private var hovering = false
    /// How long the card lingers after the cursor leaves it (or if the cursor was never on it).
    private static let idleClose: Double = 2.5
    private let model = NotchModel()
    private var geometry: NotchGeometry?
    private var topRight = false
    private var current: HUDReason = .manual
    private weak var shownStore: HeadphoneStore?
    /// Cards with a Connect / Pair button are taller by one button row (32) plus its gap (12).
    private static let actionExtra: CGFloat = 44
    /// The drawn bud / case / bud row is taller than the text tiles it replaced.
    static let partsExtra: CGFloat = 24
    private var actionExtra: CGFloat {
        switch current {
        case .nearby: Self.actionExtra
        case .caseOpened(let name, _): Self.partsExtra + (shownStore?.pairedDevice(matching: name) != nil ? Self.actionExtra : 0)
        default: 0
        }
    }

    private var cardVisible: Bool { (panel?.isVisible ?? false) && model.appeared }

    private static func kind(_ r: HUDReason) -> (PopupKind, String?) {
        switch r {
        case .connected(let name, _): (.connected, name)
        case .caseOpened(let name, _): (.caseOpened, name)
        case .nearby(let h): (.nearby, h.name)
        case .modeChanged: (.modeChanged, nil)
        case .ultChanged: (.ultChanged, nil)
        case .sceneApplied: (.sceneApplied, nil)
        case .lowBattery: (.lowBattery, nil)
        case .manual: (.manual, nil)
        }
    }

    private func admit(_ reason: HUDReason, userInitiated: Bool) -> PopupAdmission {
        var shown = cardVisible ? Self.kind(current) : nil
        // The headset's own name can replace the one from its advert while the card is up; the connect event uses that one.
        if case .nearby(let headset) = current, shown != nil { shown?.1 = shownStore?.nearby.latest(headset).name ?? headset.name }
        let incoming = Self.kind(reason)
        return PopupPolicy.admit(visible: shown?.0, visibleDevice: shown?.1, incoming: incoming.0, incomingDevice: incoming.1,
                                 userInitiated: userInitiated)
    }

    /// `userInitiated`: the person asked for this (hotkey, scene, preview), so it always shows.
    func showHUD(store: HeadphoneStore, reason: HUDReason, userInitiated: Bool = false) {
        // Nothing to show for a headset that isn't there: the manual card (hotkey) is about the connected headphones.
        if case .manual = reason, !store.devices.contains(where: \.isConnected) { return }
        topRight = store.settings.hudPosition == .topRight
        guard let geo = NotchGeometry.current(useNotch: !topRight) else { return }

        let admission = admit(reason, userInitiated: userInitiated)
        trace("hud: \(admission) \(Self.kind(reason).0)\(userInitiated ? " (user)" : "")")
        if admission == .drop { return }
        geometry = geo
        current = reason
        shownStore = store
        dismissTask?.cancel()
        announce(reason, store: store)

        if admission == .morph, let panel {
            // Same window, same hosting view: only the content changes, and SwiftUI animates the height change.
            var r = frame(expanded: true)
            let h = max(r.height, panel.frame.height)   // never shrink the window mid-morph; the black pill hugs its content
            r = NSRect(x: r.minX, y: r.maxY - h, width: r.width, height: h)
            panel.setFrame(r, display: true)
            withAnimation(motion(.smooth(duration: 0.35))) { model.reason = reason }
            scheduleEnd(of: reason, store: store)
            return
        }

        // Cards that carry an action open fully expanded in ONE motion (no compact band that then grows).
        let opensExpanded: Bool = switch reason {
        case .nearby, .manual, .connected, .caseOpened: true
        default: false
        }
        model.reason = reason
        model.expanded = opensExpanded
        model.appeared = false

        let view = NotchPillView(
            store: store, model: model, geo: geo, wing: Self.wing,
            onHover: { [weak self] hovering in self?.setExpanded(hovering) },
            onClose: { [weak self] in self?.dismiss() },
            onOpen: { [weak self] in ControlCentre.open(); self?.dismiss() }
        )
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.contentView = FirstMouseHostingView(rootView: view)
        panel.setFrame(frame(expanded: opensExpanded), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        Task { @MainActor in
            withAnimation(self.motion(.spring(response: 0.4, dampingFraction: 0.86))) { self.model.appeared = true }
        }
        scheduleEnd(of: reason, store: store)
    }

    private func scheduleEnd(of reason: HUDReason, store: HeadphoneStore) {
        let lifetime: Double = switch reason {
        case .modeChanged, .ultChanged, .sceneApplied: 2.4
        case .lowBattery: 5.5
        case .caseOpened: 8.5   // up to 2.6 s of it may pass waiting for the earbuds to connect by themselves
        case .connected: 3.6
        case .manual: 7.0
        case .nearby: 14.0
        }
        if case .connected = reason {
            scheduleConnectedDismiss(store)
        } else {
            scheduleDismiss(after: lifetime)
        }
    }

    /// Takes a pairing card down, and leaves any other card alone.
    func dismissNearby() {
        if cardVisible, case .nearby = current { dismiss() }
    }

    func dismiss() {
        dismissTask?.cancel()
        hoverTask?.cancel()
        hovering = false
        guard let panel else { return }
        withAnimation(motion(.easeIn(duration: 0.22))) {
            model.appeared = false
            model.expanded = false
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            if !self.model.appeared { panel.orderOut(nil) }
        }
    }

    /// The pill never takes focus, so VoiceOver would never hear it. Say it instead.
    private func announce(_ reason: HUDReason, store: HeadphoneStore) {
        let level = store.battery?.primaryLevel.map { ", battery \($0) percent" } ?? ""
        let text: String = switch reason {
        case .connected(let name, _): "\(name) connected\(level)"
        case .modeChanged(let mode): "\(mode.title)"
        case .ultChanged(let mode): "ULT Power Sound, \(mode.title)"
        case .sceneApplied(let name): "Scene \(name) applied"
        case .lowBattery(let unit, let level, let critical):
            critical ? "Critical battery, \(unit.title) \(level) percent" : "Low battery, \(unit.title) \(level) percent"
        case .caseOpened(_, let battery):
            "Earbuds case opened, battery \(battery.primaryLevel ?? 0) percent"
        case .nearby(let headset): "\(headset.name) is ready to pair"
        case .manual: "\(store.name) \(level)"
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    // MARK: Hover

    /// Hover is debounced and the window never animates its own frame: resizing a window under the cursor makes
    /// AppKit fire exit/enter pairs, which re-triggered this and made the pill open and close repeatedly.
    /// Expand = grow the window at once and let SwiftUI animate inside it; collapse = wait, animate, then shrink.
    private func setExpanded(_ on: Bool, userInitiated: Bool = true) {
        if userInitiated { hovering = on }
        guard let panel, model.appeared else { return }
        hoverTask?.cancel()
        if on {
            if userInitiated { dismissTask?.cancel() } // hovering keeps it open; opening on its own must not cancel its timer
            guard !model.expanded else { return }
            panel.setFrame(frame(expanded: true), display: true)
            withAnimation(motion(.spring(response: 0.38, dampingFraction: 0.82))) { model.expanded = true }
        } else {
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(280))
                guard let self, !Task.isCancelled, self.model.expanded else { return }
                self.scheduleDismiss(after: Self.idleClose)
                withAnimation(self.motion(.spring(response: 0.38, dampingFraction: 0.82))) { self.model.expanded = false }
                try? await Task.sleep(for: .milliseconds(420))
                guard !Task.isCancelled, !self.model.expanded else { return }
                panel.setFrame(self.frame(expanded: false), display: true)
            }
        }
    }

    /// The link comes up before the battery and controls do. Hold the notification until they arrive (at most ~7 s),
    /// then keep it a moment so the name and battery are readable together.
    private func scheduleConnectedDismiss(_ store: HeadphoneStore) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            for _ in 0..<28 where store.phase == .connecting || store.phase == .none {
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .milliseconds(2600))
            self?.closeWhenCursorIsAway()
        }
    }

    /// Closes unless the cursor is on the card. Leaving the card restarts the close timer (see `setExpanded`), so nothing
    /// has to keep checking where the cursor is.
    private func closeWhenCursorIsAway() {
        guard !Task.isCancelled, !hovering else { return }
        dismiss()
    }

    private func scheduleDismiss(after seconds: Double) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.closeWhenCursorIsAway()
        }
    }

    // MARK: Panel

    private func makePanel() -> NSPanel {
        let p = PillPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3) // above the menu bar, so it can share the notch band
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isMovableByWindowBackground = false
        return p
    }

    /// For the snapshot tool: the pill as it would be drawn, without a window.
    static func previewPill(store: HeadphoneStore, reason: HUDReason, expanded: Bool) -> AnyView {
        let model = NotchModel()
        model.appeared = true
        model.expanded = expanded
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let geo = NotchGeometry(screen: screen, hasNotch: true, notchWidth: 190, bandHeight: 34)
        model.reason = reason
        return AnyView(NotchPillView(store: store, model: model, geo: geo, wing: wing,
                                     onHover: { _ in }, onClose: { }, onOpen: { }))
    }

    private func frame(expanded: Bool) -> NSRect {
        guard let g = geometry else { return .zero }
        let compactWidth = g.hasNotch ? g.notchWidth + 2 * Self.wing : 236
        let width = expanded ? max(compactWidth, 330) : compactWidth
        let height = g.bandHeight + (expanded ? Self.expandedExtra + actionExtra : current.hasCaption ? Self.captionHeight : 0)
        let screen = g.screen.frame
        let top = g.hasNotch ? screen.maxY : g.screen.visibleFrame.maxY - 6
        let x = topRight ? g.screen.visibleFrame.maxX - width - 14 : screen.midX - width / 2
        return NSRect(x: x, y: top - height, width: width, height: height)
    }
}

// MARK: - Geometry

private struct NotchGeometry {
    let screen: NSScreen
    let hasNotch: Bool
    let notchWidth: CGFloat
    /// Height of the always-visible strip: the notch band, or a fixed capsule height without a notch.
    let bandHeight: CGFloat

    static func current(useNotch: Bool) -> NotchGeometry? {
        guard let screen = (useNotch ? NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) : nil)
            ?? NSScreen.main ?? NSScreen.screens.first else { return nil }
        if useNotch, screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            return NotchGeometry(screen: screen, hasNotch: true,
                                 notchWidth: screen.frame.width - left.width - right.width,
                                 bandHeight: screen.safeAreaInsets.top)
        }
        return NotchGeometry(screen: screen, hasNotch: false, notchWidth: 0, bandHeight: 34)
    }
}

@MainActor
@Observable
private final class NotchModel {
    var appeared = false
    var expanded = false
    var reason: ConnectionMonitor.HUDReason = .manual
}

// MARK: - View

private struct NotchPillView: View {
    let store: HeadphoneStore
    let model: NotchModel
    let geo: NotchGeometry
    let wing: CGFloat
    let onHover: (Bool) -> Void
    let onClose: () -> Void
    let onOpen: () -> Void

    private var reason: ConnectionMonitor.HUDReason { model.reason }

    private var formFactor: DeviceFormFactor {
        if case .connected(_, let ff) = reason { return ff }
        if case .caseOpened = reason { return .earbuds }
        return store.activeDevice?.formFactor ?? store.selectedDevice?.formFactor ?? .overEar
    }

    private var deviceName: String {
        if case .connected(let name, _) = reason { return name }
        if case .nearby(let headset) = reason { return store.nearby.latest(headset).name }
        if case .caseOpened(let name, _) = reason { return name ?? "Nearby earbuds" }   // the earbuds that sent the advert, never the app's selected device
        return store.name.isEmpty ? (store.selectedDevice?.name ?? "Headphones") : store.name
    }

    private var leftSymbol: String {
        if case .modeChanged(let mode) = reason { return mode.symbol }
        if case .ultChanged = reason { return "speaker.wave.3.fill" }
        if case .sceneApplied = reason { return "slider.horizontal.3" }
        return DeviceGlyph.symbol(name: deviceName, formFactor: formFactor)
    }

    /// White like Apple's own notifications; colour only for states that need attention.
    private var tint: Color {
        if case .lowBattery = reason { return .red }
        if case .nearby = reason { return Color(red: 0.35, green: 0.68, blue: 1.0) }
        return .white
    }

    private var rightText: String {
        switch reason {
        case .lowBattery(_, let level, _): return "\(level)%"
        case .caseOpened(_, let battery):
            return battery.primaryLevel.map { "\($0)%" } ?? "Open"
        case .nearby:
            switch store.nearby.status {
            case .pairing: return "…"
            case .paired: return "Paired"
            case .failed: return "Retry"
            default: return "Pair"
            }
        case .connected, .manual, .modeChanged, .ultChanged, .sceneApplied:
            if let level = store.battery?.primaryLevel { return "\(level)%" }
            return "On"
        }
    }

    private var charging: Bool {
        if case .caseOpened(_, let bat) = reason { return bat.anyCharging }
        return store.battery?.anyCharging ?? false
    }

    private var subtitle: String {
        switch reason {
        case .lowBattery(let unit, let level, let critical):
            return "\(critical ? "Critical" : "Low battery") · \(unit.title) \(level)%"
        case .modeChanged(let mode): return "Noise Control · \(mode.title)"
        case .ultChanged(let mode): return "ULT Power Sound · \(mode.title)"
        case .sceneApplied(let name): return "Scene · \(name)"
        case .caseOpened(let name, _):
            guard let target = store.pairedDevice(matching: name) else { return "Case open nearby" }
            return store.isWaitingForAutoConnect(target) ? "Connecting…" : "Ready to connect"
        case .nearby:
            switch store.nearby.status {
            case .pairing: return "Pairing…"
            case .paired: return "Paired · connecting"
            case .failed(let why): return why
            default: return "Ready to pair"
            }
        case .connected, .manual:
            var parts = [store.activeDevice?.isActiveOutput == true ? "Connected · Active Output" : "Connected"]
            if let eta = store.estimatedBatteryRemainingText { parts.append(eta) }
            return parts.joined(separator: " · ")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            band.frame(height: geo.bandHeight)
            if model.expanded {
                expandedBody.transition(.opacity)
            } else if let caption {
                captionRow(caption).transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            UnevenRoundedRectangle(topLeadingRadius: geo.hasNotch ? 0 : 17, bottomLeadingRadius: 17,
                                   bottomTrailingRadius: 17, topTrailingRadius: geo.hasNotch ? 0 : 17,
                                   style: .continuous)
                .fill(.black)
        }
        .scaleEffect(x: model.appeared || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0.5, y: 1, anchor: .top)
        .opacity(model.appeared ? 1 : 0)
        .contentShape(Rectangle())
        .onHover(perform: onHover) // only the arrow button opens the window: a missed tap must not pop it open
        .frame(maxHeight: .infinity, alignment: .top) // the window can be taller than the pill; the pill hugs its content
        .environment(\.colorScheme, .dark)
    }

    /// What just changed, in words, under the notch.
    private var caption: (title: String, detail: String)? {
        switch reason {
        case .modeChanged(let mode):
            guard mode == .transparency else { return (mode.title, "Noise control") }
            var detail = "Level \(store.ambientLevel) of \(store.ambientRange.upperBound)"
            if store.voiceFocus { detail += " · Voice" }
            return (mode.title, detail)
        case .ultChanged(let mode):
            return (mode == .off ? "ULT off" : mode.title, "Power Sound")
        case .sceneApplied(let name):
            return (name, "Scene applied")
        case .lowBattery(let unit, let level, let critical):
            return (critical ? "Critical battery" : "Low battery", "\(unit.title) · \(level)%")
        default:
            return nil
        }
    }

    private func captionRow(_ caption: (title: String, detail: String)) -> some View {
        HStack(spacing: Space.sm) {
            Text(caption.title).font(.hhHeadline)
            Text(caption.detail).font(.hhCaption).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .padding(.horizontal, Space.lg)
        .frame(maxWidth: .infinity, minHeight: 30)
        .padding(.bottom, Space.sm)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var band: some View {
        if geo.hasNotch {
            // Each wing hugs its outer edge at the same inset, so the icon and the number sit equally far from the
            // pill's ends and neither crowds the notch.
            HStack(spacing: 0) {
                icon.padding(.leading, Space.lg).frame(width: wing, alignment: .leading)
                Color.clear.frame(width: geo.notchWidth)
                trailing.padding(.trailing, Space.lg).frame(width: wing, alignment: .trailing)
            }
        } else {
            HStack(spacing: Space.sm) {
                icon
                Text(deviceName).font(.hhCaption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                trailing
            }
            .padding(.horizontal, Space.lg)
        }
    }

    /// Red for a low battery, white otherwise.
    private var alertTint: Color {
        if case .lowBattery = reason { return .red }
        return .white
    }

    private var icon: some View {
        Image(systemName: leftSymbol)
            .font(.system(size: 14, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
    }

    private var showsBatteryGlyph: Bool {
        switch reason {
        case .connected, .manual, .modeChanged, .ultChanged, .sceneApplied: return store.battery?.primaryLevel != nil
        case .lowBattery, .caseOpened: return true
        default: return false
        }
    }

    private var glyphLevel: Int? {
        switch reason {
        case .lowBattery(_, let level, _): return level
        case .caseOpened(_, let bat): return bat.primaryLevel
        default: return store.battery?.primaryLevel
        }
    }

    private var trailing: some View {
        HStack(spacing: Space.xs) {
            if showsBatteryGlyph, let level = glyphLevel {
                Image(systemName: DeviceGlyph.battery(level, charging: charging))
                    .font(.system(size: 13))
                    .foregroundStyle(alertTint)
            }
            Text(rightText)
                .font(.hhCaption.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(alertTint)
        }
    }

    /// What the card shows for a connected headset: the noise-control picker, at once. Until the headset answers it shows
    /// what this device offered and had selected last time (same size, so nothing moves when the real reading arrives).
    @ViewBuilder private var liveSlot: some View {
        let live = store.phase == .ready && !store.noiseModes.isEmpty
        let known = live ? nil : store.rememberedNoise(forName: deviceName)
        if live || known != nil {
            // One picker whether the data is live or remembered: the selection moves, the view does not change.
            ModePicker(modes: live ? store.noiseModes : (known?.modes ?? []),
                       selection: live ? store.noiseMode : known?.mode, compact: true, oneRow: true) { mode in
                if live { store.select(mode) }
            }
            .allowsHitTesting(live)
            .animation(.smooth(duration: 0.25), value: store.noiseMode)
        } else if let active = store.activeDevice, !active.isActiveOutput {
            Button { store.routeAudioTo(active) } label: {
                Label("Use for audio", systemImage: "speaker.wave.2.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(ProminentPillStyle(compact: true))
        }
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            HStack(spacing: Space.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(deviceName)
                        .font(.hhHeadline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .truncationMode(.tail)
                    Text(store.notice ?? subtitle)   // a refused change says why here, where it was made
                        .font(.hhMicro)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .animation(.smooth(duration: 0.2), value: store.notice)
                }
                Spacer(minLength: Space.sm)
                Button(action: onOpen) {
                    Image(systemName: "arrow.up.forward.app").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(IconButtonStyle(size: Theme.pillCompact))
                .help("Open Settings & EQ")
                .accessibilityLabel("Open Settings & EQ")
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(IconButtonStyle(size: Theme.pillCompact))
                .help("Close")
                .accessibilityLabel("Close")
            }

            if case .nearby(let headset) = reason {
                let pairable = store.nearby.latest(headset).isPairable
                Button { store.nearby.pair(headset) } label: {
                    Text(store.nearby.isPairing ? "Pairing…" : pairable ? "Pair" : "Looking…").frame(maxWidth: .infinity)
                }
                .buttonStyle(ProminentPillStyle(compact: true))
                .disabled(store.nearby.isPairing || !pairable)
            } else if case .caseOpened(let advertised, let bat) = reason {
                // Left bud, case, right bud: drawn, in that order, each with its level underneath.
                EarbudPartsRow(battery: bat)
                if let target = store.pairedDevice(matching: advertised), !target.isConnected {
                    let connecting = target.isConnecting || store.isWaitingForAutoConnect(target)
                    Button { store.connectDevice(target) } label: {
                        Text(connecting ? "Connecting…" : "Connect").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(ProminentPillStyle(compact: true))
                    .disabled(connecting)
                }
            } else {
                liveSlot
            }
        }
        .padding(.horizontal, Space.lg)
        .padding(.top, Space.xs)
        .padding(.bottom, Space.lg)
    }
}

/// A borderless panel never becomes key, and a SwiftUI button in a window that is not key needs a first click just to
/// focus it. Let the pill take key status (it is non-activating, so the frontmost app is unaffected).
private final class PillPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The first click on the pill is a real click, not a window-activation click.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
#endif
