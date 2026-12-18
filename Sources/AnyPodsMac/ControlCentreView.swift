#if os(macOS)
import SwiftUI
import AnyPodsCore

// MARK: - Top bar

/// One slim bar replaces the sidebar: which headset, how full its battery is, and the few actions around it.
struct TopBar: View {
    @Environment(HeadphoneStore.self) private var store

    private var device: PairedAudioDevice? { store.selectedDevice }
    private var onDevicePage: Bool { store.activeSidebarTab == "device" }

    /// One toolbar row, centred on the traffic lights' line: who (clear of the window buttons), then state and actions.
    var body: some View {
        HStack(spacing: Space.md) {
            deviceMenu
            Spacer(minLength: Space.md)

            if onDevicePage, let device {
                if let battery = (isActive(device) ? store.battery : nil) ?? device.battery, !battery.isEmpty {
                    HeaderBattery(battery: battery)
                }
                if device.isConnected && !device.isActiveOutput {
                    Button { store.routeAudioTo(device) } label: { Label("Use as Output", systemImage: "speaker.wave.2") }
                        .buttonStyle(ProminentPillStyle(compact: true))
                } else if !device.isConnected {
                    Button { store.connectDevice(device) } label: {
                        HStack(spacing: 6) {
                            if device.isConnecting { ProgressView().controlSize(.small) }
                            Text(device.isConnecting ? "Connecting…" : "Connect")
                        }
                    }
                    .buttonStyle(ProminentPillStyle(compact: true))
                    .disabled(device.isConnecting)
                }
            }

            HStack(spacing: Space.sm) {
                roundButton("slider.horizontal.3", "Preferences", tab: "preferences")
                roundButton("waveform.path.ecg", "Diagnostics", tab: "diagnostics")
                moreMenu
            }
        }
        .padding(.leading, 84) // clears the window buttons, which sit on this same line
        .padding(.trailing, Space.lg)
        .frame(height: 52)
    }

    private func isActive(_ device: PairedAudioDevice) -> Bool {
        guard let address = store.activeAddress else { return false }
        return HeadphoneStore.normalize(address) == device.id
    }

    // MARK: Device switcher

    @StateObject private var switcher = HoverBox() // popover open/closed

    private var deviceMenu: some View {
        Button { switcher.on.toggle() } label: {
            HStack(spacing: Space.md) {
                Image(systemName: device.map(DeviceGlyph.symbol(for:)) ?? "headphones")
                    .font(.system(size: 14))
                    .foregroundStyle(device?.isConnected == true ? Theme.onInk : Color.secondary)
                    .frame(width: 32, height: 32)
                    .background(device?.isConnected == true ? Theme.ink : Theme.well, in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(device?.name ?? "AnyPods").font(.hhHeadline).lineLimit(1)
                    Text(status).font(.hhMicro).foregroundStyle(.secondary).lineLimit(1)
                }
                if store.devices.count > 1 {
                    Image(systemName: "chevron.up.chevron.down").font(.hhTick.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $switcher.on, arrowEdge: .bottom) {
            DeviceSwitcherList { switcher.on = false }.environment(store)
        }
        .accessibilityLabel("Choose headphones")
    }

    private var status: String {
        guard let device else { return "No paired headphones" }
        if device.isConnecting { return "Connecting…" }
        guard device.isConnected else { return "Not connected" }
        var parts = ["Connected"]
        if device.isActiveOutput { parts.append("Active output") }
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    private func roundButton(_ symbol: String, _ label: String, tab: String) -> some View {
        let selected = store.activeSidebarTab == tab
        return Button { store.activeSidebarTab = selected ? "device" : tab } label: {
            Image(systemName: symbol)
        }
        .buttonStyle(IconButtonStyle(selected: selected))
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var moreMenu: some View {
        Menu {
            if let device, device.brand == .apple {
                // AirPods keep their own controls in macOS (Spatial Audio, Conversation Awareness, ear detection):
                // the system pane is the real thing, so link to it instead of imitating it.
                Button("Open AirPods Settings in System Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") { NSWorkspace.shared.open(url) }
                }
            }
            if let device, device.isConnected {
                Button("Disconnect \(device.name)") { store.disconnectDevice(device) }
                Button("Preview Notification") { ConnectionMonitor.shared.showHUD(store: store, reason: .manual) }
            }
            if !store.audio.inputDevices.isEmpty {
                Picker("Microphone", selection: Binding(get: { store.audio.defaultInputID }, set: { store.audio.setDefaultInput($0) })) {
                    ForEach(store.audio.inputDevices) { Text($0.name + ($0.isBluetooth ? " (Bluetooth)" : "")).tag($0.id) }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .medium))
                .frame(width: Theme.pill, height: Theme.pill)
                .background(Color.primary.opacity(0.08), in: Circle())
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
        .accessibilityLabel("More")
    }
}

/// Battery in the bar: a short dot meter and the number. Earbuds show each side.
private struct HeaderBattery: View {
    let battery: BatterySnapshot

    var body: some View {
        HStack(spacing: Space.sm) {
            if battery.hasPerEarbudLevels {
                HStack(spacing: Space.md) {
                    if let l = battery.left { part("L", l, battery.isLeftCharging ?? false) }
                    if let r = battery.right { part("R", r, battery.isRightCharging ?? false) }
                    if let c = battery.caseLevel { part("Case", c, battery.isCaseCharging ?? false) }
                }
            } else if let level = battery.primaryLevel {
                HStack(spacing: Space.xs) {
                    Image(systemName: DeviceGlyph.battery(level, charging: battery.anyCharging))
                        .font(.system(size: 15))
                        .foregroundStyle(level <= 20 && !battery.anyCharging ? Color.red : Color.secondary)
                    Text("\(level)%").font(.hhBody).monospacedDigit()
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery \(battery.primaryLevel ?? 0) percent")
    }

    private func part(_ name: String, _ level: Int, _ charging: Bool) -> some View {
        HStack(spacing: 4) {
            Text(name).font(.hhMicro).foregroundStyle(.secondary)
            Text("\(level)%").font(.hhCaption.weight(.semibold)).monospacedDigit()
            if charging { Image(systemName: "bolt.fill").font(.hhTick).foregroundStyle(.green) }
        }
    }

    private func tint(_ level: Int, _ charging: Bool) -> Color { Theme.batteryTint(level, charging: charging) }
}

// MARK: - Device page: everything in one glance

struct DeviceDetailStage: View {
    @Environment(HeadphoneStore.self) private var store
    let device: PairedAudioDevice

    private var isActive: Bool {
        guard let address = store.activeAddress else { return false }
        return HeadphoneStore.normalize(address) == device.id
    }
    private var controls: Bool { isActive && store.phase == .ready }
    private var availableSections: [String] {
        var sections = ["sound"]
        if controls && store.deviceControls.supportsButtons { sections.append("buttons") }
        if controls && store.deviceControls.supportsMultipoint { sections.append("multipoint") }
        return sections
    }
    private var activeSection: String {
        availableSections.contains(store.deviceControls.activeSection) ? store.deviceControls.activeSection : "sound"
    }

    var body: some View {
        if !device.isConnected {
            placeholder(symbol: DeviceGlyph.symbol(for: device), title: device.isConnecting ? "Connecting…" : "Not connected",
                        detail: "Connect \(device.name) to control it from here.")
        } else {
            content
        }
    }

    private var content: some View {
        VStack(spacing: Space.lg) {
            if availableSections.count > 1 {
                SegmentedChoice(
                    values: availableSections,
                    selection: activeSection,
                    compact: true,
                    title: sectionTitle
                ) { store.deviceControls.activeSection = $0 }
                .frame(maxWidth: 320)
            }

            switch activeSection {
            case "buttons":
                ButtonsConfigView()
            case "multipoint":
                MultipointView()
            default:
                SoundControlsView(controlsReady: controls)
            }

            if isActive && store.phase == .audioOnly { audioOnlyNote }
        }
        .padding(Space.lg)
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(.smooth(duration: 0.3), value: controls)
        .animation(.smooth(duration: 0.2), value: activeSection)
    }

    private func sectionTitle(_ id: String) -> String {
        switch id {
        case "sound": "Sound"
        case "buttons": "Buttons"
        case "multipoint": "Multipoint"
        default: id.capitalized
        }
    }

    private func placeholder(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: Space.sm) {
            Image(systemName: symbol).font(.system(size: 40, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.title2.weight(.semibold))
            Text(detail).font(.hhCaption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var audioOnlyNote: some View {
        Card(padding: Space.lg) {
            HStack(alignment: .top, spacing: Space.md) {
                Image(systemName: "waveform").font(.system(size: 18, weight: .light)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("Standard Bluetooth audio").font(.hhBody)
                    Text("Volume, switching and stereo audio lock work with any headphones. No vendor control channel was found on this one.")
                        .font(.hhMicro).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Scan again") { store.retryControlChannel() }.buttonStyle(NeutralPillStyle(compact: true))
            }
        }
    }
}
#endif
