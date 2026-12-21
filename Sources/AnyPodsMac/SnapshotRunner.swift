#if os(macOS)
import SwiftUI
import AppKit
import AnyPodsCore
@preconcurrency import IOBluetooth

/// Developer aid: `ANYPODS_DEMO=1 ANYPODS_SNAPSHOT=/some/dir` renders the real views with demo data to PNGs
/// (light and dark) and exits, so a screen can be inspected without clicking through the app.
@MainActor
enum SnapshotRunner {
    static func runIfRequested(store: HeadphoneStore) {
        guard let path = ProcessInfo.processInfo.environment["ANYPODS_SNAPSHOT"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            render(into: URL(fileURLWithPath: path, isDirectory: true), store: store)
            exit(0)
        }
    }

    private static func render(into dir: URL, store: HeadphoneStore) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Every noise state of the page: the layout must not change between them.
        for mode in [NoiseControlMode.off, .noiseCancellation, .transparency] {
            store.select(mode)
            save(DashboardView().environment(store), "state-\(mode.rawValue)", .light, CGSize(width: 880, height: 612), dir)
        }
        store.select(.noiseCancellation)   // the panel with ANC strength showing
        save(MenuBarPanel().environment(store), "panel-anc", .light, CGSize(width: 336, height: 640), dir)
        store.select(.transparency)
        for scheme in [ColorScheme.light, .dark] {
            store.deviceControls.activeSection = "sound"
            save(DashboardView().environment(store), "control-centre", scheme, CGSize(width: 880, height: 660), dir)
            if scheme == .light {   // stress: the Sound page at the tallest it can be, to read every row
                save(DashboardView().environment(store), "control-centre-tall", scheme, CGSize(width: 880, height: 1040), dir)
            }
            store.deviceControls.activeSection = "buttons"
            save(DashboardView().environment(store), "buttons", scheme, CGSize(width: 880, height: 640), dir)
            store.deviceControls.activeSection = "multipoint"
            save(DashboardView().environment(store), "multipoint", scheme, CGSize(width: 880, height: 560), dir)
            store.deviceControls.activeSection = "sound"
            UserDefaults.standard.set(false, forKey: "hh.panel.controlsExpanded")
            UserDefaults.standard.set(false, forKey: "hh.panel.othersExpanded")
            save(MenuBarPanel().environment(store), "panel-collapsed", scheme, CGSize(width: 336, height: 330), dir)
            UserDefaults.standard.set(true, forKey: "hh.panel.controlsExpanded")
            UserDefaults.standard.set(true, forKey: "hh.panel.othersExpanded")
            save(MenuBarPanel().environment(store), "panel-expanded", scheme, CGSize(width: 336, height: 724), dir)
            UserDefaults.standard.set(false, forKey: "hh.panel.controlsExpanded")
            UserDefaults.standard.set(false, forKey: "hh.panel.othersExpanded")
            save(Card { EqualizerCard() }.padding(20).environment(store), "equalizer", scheme, CGSize(width: 440, height: 440), dir)
            save(Card { UltCard() }.padding(20).environment(store), "ult", scheme, CGSize(width: 440, height: 330), dir)
            save(Card { EqualizerCard(compact: true) }.padding(14).environment(store), "equalizer-compact", scheme, CGSize(width: 336, height: 330), dir)
        }
        let pill: [(String, ConnectionMonitor.HUDReason, Bool)] = [
            ("pill-connected", .connected(name: "ULT WEAR", formFactor: .overEar), false),
            ("pill-expanded", .manual, true),
            ("pill-mode", .modeChanged(.transparency), false),
            ("pill-nc", .modeChanged(.noiseCancellation), false),
            ("pill-ult", .ultChanged(.ult2), false),
            ("pill-lowbattery", .lowBattery(unit: .left, level: 12, isCritical: false), false),
            // Named after a paired, disconnected device (if there is one) so the Connect button is rendered.
            ("pill-caseopen", .caseOpened(name: store.devices.first(where: { !$0.isConnected })?.name ?? "Nothing Ear (a)", battery: BatterySnapshot(left: 90, right: 85, caseLevel: 60)), true),
            ("pill-caseopen-partial", .caseOpened(name: "realme Buds Air 5 Pro", battery: BatterySnapshot(left: 100, right: nil, caseLevel: 100, isLeftCharging: true)), true),
            ("pill-caseopen-unknown", .caseOpened(name: "Unknown Buds", battery: BatterySnapshot(left: 90, right: 85, caseLevel: 60)), true),
        ] + (IOBluetoothDevice(addressString: "00-11-22-33-44-55").map { device in
            [("pill-nearby", ConnectionMonitor.HUDReason.nearby(NearbyHeadset(id: "001122334455", name: "realme Buds Air 5 Pro", device: device)), true)]
        } ?? [])
        for (name, reason, expanded) in pill {
            // The pill's real height (band + caption or expanded card), on a grey stand-in for the desktop, with a margin all round.
            let height: CGFloat = expanded ? 34 + 124 + (name == "pill-caseopen" || name == "pill-nearby" ? 44 : 0) + (name.hasPrefix("pill-caseopen") ? ConnectionMonitor.partsExtra : 0) : (reason.hasCaption ? 34 + 36 : 34)
            // A black strip the height of the notch band stands in for the menu bar, which is what the pill grows out of.
            let pillView = ZStack(alignment: .top) {
                Color.black.frame(height: 34)
                ConnectionMonitor.previewPill(store: store, reason: reason, expanded: expanded).frame(width: 342)
            }
            save(pillView, name, .dark, CGSize(width: 390, height: height + 24), dir, backdrop: NSColor(white: 0.22, alpha: 1))
        }
    }

    /// Captures the real AppKit-hosted view (not ImageRenderer, which cannot draw scroll views, lists or native controls).
    private static func save<V: View>(_ view: V, _ name: String, _ scheme: ColorScheme, _ size: CGSize, _ dir: URL,
                                      backdrop: NSColor? = nil) {
        let fill = backdrop ?? (scheme == .dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.95, alpha: 1))
        let content = view
            .frame(width: size.width, height: size.height, alignment: .top)
            .background(Color(nsColor: fill))
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: content)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35)) // let lazy content (lists, scroll views) lay out
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: dir.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }
}
#endif

#if os(macOS)
/// Developer aid: `ANYPODS_ICON=/path/AppIcon-1024.png` renders the app icon and exits.
@MainActor
enum IconRenderer {
    static func runIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["ANYPODS_ICON"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let renderer = ImageRenderer(content: AppIconArtwork().frame(width: 1024, height: 1024))
            renderer.scale = 1
            if let tiff = renderer.nsImage?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
            exit(0)
        }
    }
}

/// Graphite squircle, white headphones, and a dot-matrix equalizer curve underneath: Apple's proportions, Nothing's restraint.
struct AppIconArtwork: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 230, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.20), Color(white: 0.05)], startPoint: .top, endPoint: .bottom))
                .padding(48)
            RoundedRectangle(cornerRadius: 230, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.02)], startPoint: .top, endPoint: .bottom), lineWidth: 3)
                .padding(48)
            Image(systemName: "headphones")
                .font(.system(size: 430, weight: .regular))
                .foregroundStyle(LinearGradient(colors: [.white, Color(white: 0.78)], startPoint: .top, endPoint: .bottom))
                .offset(y: -105)
            Canvas { context, size in
                let columns = 15, rows = 3
                let heights = [1, 1, 2, 2, 3, 3, 2, 2, 3, 3, 2, 2, 1, 1, 1]
                for c in 0..<columns {
                    for r in 0..<rows {
                        let lit = r < heights[c]
                        let x = size.width / 2 + CGFloat(c - columns / 2) * 36
                        let y = size.height - 232 - CGFloat(r) * 36
                        let radius: CGFloat = lit ? 10 : 6
                        context.fill(Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)),
                                     with: .color(lit ? Color(red: 0.35, green: 0.68, blue: 1.0) : .white.opacity(0.18)))
                    }
                }
            }
        }
    }
}
#endif
