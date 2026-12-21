#if os(macOS)
import SwiftUI
import AppKit
import Observation
import AnyPodsCore

/// The menu bar item and its panel, built directly on AppKit. SwiftUI's `MenuBarExtra` window kept a stale height
/// (a tall, mostly empty window with the content floating in it), could not be opened from code, and only exposed the
/// "open Control Centre" action after it had been shown once. A native status item with a popover has none of that:
/// the popover sizes itself to the content and animates between sizes, and we own when it opens and closes.
@MainActor
final class StatusItemController: NSObject {
    static var shared: StatusItemController?

    private let store: HeadphoneStore
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()

    init(store: HeadphoneStore) {
        self.store = store
        super.init()

        let host = NSHostingController(rootView: MenuBarPanel().environment(store))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient   // closes on any click outside, like a system menu
        popover.animates = true

        if let button = item.button {
            button.target = self
            button.action = #selector(toggle(_:))
            button.sendAction(on: [.leftMouseUp])   // standard: opens on release (a press-time popover is closed again by the release)
            button.imagePosition = .imageLeading
        }
        render()
        observe()
    }

    var isOpen: Bool { popover.isShown }

    /// Debug: the same path a real click takes.
    func simulateClick() { item.button?.performClick(nil) }

    func show() {
        guard let button = item.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true) // a transient popover only stays open while its app is active
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        DispatchQueue.main.async { self.store.refreshDeviceList(); self.store.refreshIfStale() }
    }

    func close() { if popover.isShown { popover.performClose(nil) } }

    @objc private func toggle(_ sender: Any?) {
        popover.isShown ? close() : show()
    }

    // MARK: Label

    /// Re-render whenever something the label reads changes (Observation tracks exactly what `render` touches).
    private func observe() {
        withObservationTracking { render() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private static func menuBarImage(symbol: String, level: Int?) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular, scale: .medium)
            .applying(.init(paletteColors: [.black]))
        guard let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let text = level.map { "\($0)%" as NSString }
        let textWidth = text.map { $0.size(withAttributes: attributes).width } ?? 0
        let gap: CGFloat = text == nil ? 0 : 4
        let height: CGFloat = 22
        let image = NSImage(size: NSSize(width: ceil(glyph.size.width + gap + textWidth), height: height), flipped: false) { _ in
            glyph.draw(at: NSPoint(x: 0, y: (height - glyph.size.height) / 2 - 0.25), from: .zero, operation: .sourceOver, fraction: 1)
            // Digits are centred on their cap height, which is what the eye lines up with the glyph.
            text?.draw(at: NSPoint(x: glyph.size.width + gap, y: (height - font.capHeight) / 2 + font.descender), withAttributes: attributes)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func render() {
        guard let button = item.button else { return }
        item.isVisible = !store.hidesHeadset
        let symbol = store.activeDevice?.formFactor.symbolName ?? "headphones"
        let level = store.battery?.primaryLevel ?? store.activeDevice?.battery?.primaryLevel
        // Glyph and number are drawn into ONE template image, so the gap and the vertical centring are exact (a button's
        // image + title pair centres them by different rules and sits a point or two off).
        button.title = ""
        button.imagePosition = .imageOnly
        button.image = Self.menuBarImage(symbol: symbol, level: store.settings.showBatteryInMenuBar ? level : nil)
        button.toolTip = [store.activeDevice?.name, level.map { "\($0)%" }].compactMap { $0 }.joined(separator: " · ")
        button.setAccessibilityLabel(level.map { "AnyPods, battery \($0) percent" } ?? "AnyPods")
    }
}

/// The Control Centre window, owned by the app instead of a SwiftUI scene, so it can be opened from anywhere
/// (the notification, the menu panel, the Dock icon) at any time, instantly.
@MainActor
enum ControlCentre {
    static weak var store: HeadphoneStore?
    private static var window: NSWindow?

    static func open(tab: String? = nil) {
        guard let store else { return }
        StatusItemController.shared?.close()
        // Become a regular app first: an accessory app activates slowly.
        NSApp.setActivationPolicy(.regular)
        if let tab { store.activeSidebarTab = tab }

        let window = window ?? makeWindow(store: store)
        self.window = window
        fit()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        store.refreshIfStale()
    }

    private static func makeWindow(store: HeadphoneStore) -> NSWindow {
        // Not resizable: one fixed size, so the green button is disabled (no zoom, no full screen).
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenNone)
        // An empty unified toolbar: AppKit makes the title bar a full toolbar height and centres the traffic lights in
        // it, so the page's header row can share that line instead of floating below it.
        let toolbar = NSToolbar(identifier: "hh.controlcentre")
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        let host = NSHostingView(rootView: DashboardView().environment(store))
        host.sizingOptions = [.intrinsicContentSize] // the page reports its height; it must not pin the window's minimum size to it
        window.contentView = host
        window.setFrameAutosaveName("AnyPodsControlCentre4")
        if !window.setFrameUsingName("AnyPodsControlCentre4") { window.center() }
        observeFit()
        return window
    }

    /// One fixed width; the height is whatever the page needs, so nothing is cut off and nothing is left empty:
    /// 580 pt, plus a row when the headset has an ULT-button cycle to show.
    private static func fit() {
        guard let store, let window, let host = window.contentView, store.activeSidebarTab == "device" else { return }
        // The page's own ideal height, so the window is exactly as tall as what is on it (never scrolls, never empty).
        let titleBar = window.frame.height - window.contentLayoutRect.height // the title bar / toolbar the page draws under
        let ideal = host.fittingSize.height - titleBar
        // Never taller than the screen it is on (minus the menu bar and a little air); a taller page scrolls inside.
        let screenMax = (window.screen?.visibleFrame.height ?? 800) - 24
        let wanted = ideal > 100 ? min(max(ideal, 440), max(screenMax, 440)) : 580
        let delta = wanted - window.frame.height
        guard abs(delta) > 0.5 else { return }
        var frame = window.frame
        frame.size.height += delta
        frame.origin.y -= delta // the top edge stays where it is
        window.setFrame(frame, display: true, animate: window.isVisible)
    }

    /// Debug (ANYPODS_WINSNAP=<png path>): the real window's own pixels, so nothing else on screen is captured.
    static func debugSnapshot(to path: String) {
        guard let window, let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        let close = window.standardWindowButton(.closeButton)
        let lights = close.map { window.frame.height - $0.convert($0.bounds, to: nil).midY } ?? -1
        trace("debug: window \(window.frame.size), page wants \(view.fittingSize.height), traffic lights centre \(lights)pt from the top")
    }

    private static func observeFit() {
        withObservationTracking {
            _ = store?.supportsUltButton
            _ = store?.ultSlots.isEmpty
            _ = store?.supportsEqualizer
            _ = store?.supportsUltMode
            _ = store?.noiseModes.isEmpty
            _ = store?.phase
            _ = store?.activeSidebarTab
            _ = store?.deviceControls.activeSection
            _ = store?.deviceControls.buttonCapabilities.count
            _ = store?.deviceControls.multipointState?.devices.count
            _ = store?.selectedDeviceID
            _ = store?.supportsLowLatency
        } onChange: {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60)) // let SwiftUI lay the new state out before measuring it
                fit(); observeFit()
            }
        }
    }
}
#endif
