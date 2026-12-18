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
        case lowBattery(level: Int)
        case manual
        case nearby(NearbyHeadset)

        /// A change is told in a caption under the notch (name + detail): the wings beside the notch are too narrow for words.
        var hasCaption: Bool {
            switch self {
            case .modeChanged, .ultChanged: true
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

    func showHUD(store: HeadphoneStore, reason: HUDReason) {
        topRight = store.settings.hudPosition == .topRight
        guard let geo = NotchGeometry.current(useNotch: !topRight) else { return }
        geometry = geo
        current = reason
        dismissTask?.cancel()

        model.expanded = false
        model.appeared = false

        let view = NotchPillView(
            store: store, reason: reason, model: model, geo: geo, wing: Self.wing,
            onHover: { [weak self] hovering in self?.setExpanded(hovering) },
            onClose: { [weak self] in self?.dismiss() },
            onOpen: { [weak self] in ControlCentre.open(); self?.dismiss() }
        )
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.contentView = FirstMouseHostingView(rootView: view)
        panel.setFrame(frame(expanded: false), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        announce(reason, store: store)
        Task { @MainActor in
            withAnimation(self.motion(.spring(response: 0.42, dampingFraction: 0.78))) { self.model.appeared = true }
            switch reason {
            case .nearby, .manual, .connected: self.setExpanded(true, userInitiated: false) // the name has to be readable: open straight away
            default: break
            }
        }

        let lifetime: Double = switch reason {
        case .modeChanged, .ultChanged: 2.4
        case .lowBattery: 5.0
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
        case .lowBattery(let level): "Battery low, \(level) percent"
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
            await self?.closeWhenCursorIsAway()
        }
    }

    /// Waits while the cursor is on the card, then closes. A card nobody is looking at does not stay on screen.
    private func closeWhenCursorIsAway() async {
        while hovering, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(250)) }
        guard !Task.isCancelled else { return }
        dismiss()
    }

    private func scheduleDismiss(after seconds: Double) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            await self?.closeWhenCursorIsAway()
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
        return AnyView(NotchPillView(store: store, reason: reason, model: model, geo: geo, wing: wing,
                                     onHover: { _ in }, onClose: { }, onOpen: { }))
    }

    private func frame(expanded: Bool) -> NSRect {
        guard let g = geometry else { return .zero }
        let compactWidth = g.hasNotch ? g.notchWidth + 2 * Self.wing : 236
        let width = expanded ? max(compactWidth, 330) : compactWidth
        let height = g.bandHeight + (expanded ? Self.expandedExtra : current.hasCaption ? Self.captionHeight : 0)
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
}

// MARK: - View

private struct NotchPillView: View {
    let store: HeadphoneStore
    let reason: ConnectionMonitor.HUDReason
    let model: NotchModel
    let geo: NotchGeometry
    let wing: CGFloat
    let onHover: (Bool) -> Void
    let onClose: () -> Void
    let onOpen: () -> Void

    private var formFactor: DeviceFormFactor {
        if case .connected(_, let ff) = reason { return ff }
        return store.activeDevice?.formFactor ?? store.selectedDevice?.formFactor ?? .overEar
    }

    private var deviceName: String {
        if case .connected(let name, _) = reason { return name }
        if case .nearby(let headset) = reason { return headset.name }
        return store.name.isEmpty ? (store.selectedDevice?.name ?? "Headphones") : store.name
    }

    private var leftSymbol: String {
        if case .modeChanged(let mode) = reason { return mode.symbol }
        if case .ultChanged = reason { return "speaker.wave.3.fill" }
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
        case .lowBattery(let level): return "\(level)%"
        case .nearby:
            switch store.nearby.status {
            case .pairing: return "…"
            case .paired: return "Paired"
            case .failed: return "Retry"
            default: return "Pair"
            }
        case .connected, .manual, .modeChanged, .ultChanged:
            if let level = store.battery?.primaryLevel { return "\(level)%" }
            return "On"
        }
    }

    private var charging: Bool { store.battery?.anyCharging ?? false }

    private var subtitle: String {
        switch reason {
        case .lowBattery(let level): return "Low battery · \(level)%"
        case .modeChanged(let mode): return "Noise Control · \(mode.title)"
        case .ultChanged(let mode): return "ULT Power Sound · \(mode.title)"
        case .nearby:
            switch store.nearby.status {
            case .pairing: return "Pairing…"
            case .paired: return "Paired · connecting"
            case .failed(let why): return why
            default: return "Ready to pair"
            }
        case .connected, .manual:
            return store.activeDevice?.isActiveOutput == true ? "Connected · Active Output" : "Connected"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            band.frame(height: geo.bandHeight)
            if model.expanded {
                expandedBody.transition(.opacity.combined(with: .move(edge: .top)))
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
        case .connected, .manual, .modeChanged, .ultChanged: return store.battery?.primaryLevel != nil
        case .lowBattery: return true
        default: return false
        }
    }

    private var trailing: some View {
        HStack(spacing: Space.xs) {
            if showsBatteryGlyph, let level = store.battery?.primaryLevel {
                Image(systemName: DeviceGlyph.battery(level, charging: charging))
                    .font(.system(size: 13))
                    .foregroundStyle(alertTint)
            }
            Text(rightText)
                .font(.hhCaption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(alertTint)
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
                    Text(subtitle)
                        .font(.hhMicro)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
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
                Button { store.nearby.pair(headset) } label: {
                    Text(store.nearby.isPairing ? "Pairing…" : "Pair").frame(maxWidth: .infinity)
                }
                .buttonStyle(ProminentPillStyle(compact: true))
                .disabled(store.nearby.isPairing)
            } else if store.phase == .ready, !store.noiseModes.isEmpty {
                ModePicker(modes: store.noiseModes, selection: store.noiseMode, compact: true) { store.select($0) }
            } else if let active = store.activeDevice, !active.isActiveOutput {
                Button { store.routeAudioTo(active) } label: {
                    Label("Use for audio", systemImage: "speaker.wave.2.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(ProminentPillStyle(compact: true))
            } else if let level = store.battery?.primaryLevel {
                HStack(spacing: Space.md) {
                    DotMeter(fraction: Double(level) / 100, count: 24, tint: charging ? .green : .white)
                    Text("\(level)%").font(.hhCaption.weight(.semibold)).monospacedDigit()
                }
                .frame(minHeight: Theme.pillCompact)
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
