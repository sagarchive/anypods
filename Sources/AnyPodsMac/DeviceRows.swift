#if os(macOS)
import SwiftUI
import AnyPodsCore

/// Native-looking device glyphs. Any headphone gets the closest Apple symbol: an AirPods Max-shaped glyph for AirPods
/// Max, Beats glyphs for Beats, and the standard headphones/earbuds/speaker glyphs for everything else.
enum DeviceGlyph {
    static func symbol(name: String, formFactor: DeviceFormFactor) -> String {
        let n = name.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods pro") { return "airpodspro" }
        if n.contains("airpods") { return "airpods" }
        if n.contains("studio buds") { return "beats.studiobuds" }
        if n.contains("beats") { return formFactor == .earbuds ? "beats.earphones" : "beats.headphones" }
        if n.contains("homepod") { return "homepod.fill" }
        return formFactor.symbolName
    }

    static func symbol(for device: PairedAudioDevice) -> String { symbol(name: device.name, formFactor: device.formFactor) }

    /// SF battery glyph matching a level, as in Apple's own device lists.
    static func battery(_ level: Int, charging: Bool) -> String {
        let step = level >= 88 ? "100" : level >= 63 ? "75" : level >= 38 ? "50" : level >= 13 ? "25" : "0"
        return "battery.\(step)percent" + (charging ? ".bolt" : "")
    }
}

/// "78%" with a battery glyph, plus "Case: 64%" when there is a case, the way Apple lists AirPods.
struct BatteryReadout: View {
    let battery: BatterySnapshot
    var font: Font = .hhMicro

    var body: some View {
        HStack(spacing: Space.sm - 2) {
            if let level = battery.primaryLevel {
                HStack(spacing: 3) {
                    Image(systemName: DeviceGlyph.battery(level, charging: battery.anyCharging))
                    Text("\(level)%").monospacedDigit()
                }
            }
            if let caseLevel = battery.caseLevel {
                Text("Case: \(caseLevel)%").monospacedDigit()
            }
        }
        .font(font)
    }
}

/// One row of the device list, modelled on Apple's audio-output picker: a glyph, a name, a battery line, and a
/// checkmark badge on the device that is playing. The playing device gets the bright frosted fill. Tapping connects
/// or switches; Disconnect is in the context menu. Colour carries state only through the fill and badge, never text.
struct AppleDeviceRow: View {
    let device: PairedAudioDevice
    let onTap: () -> Void
    let onDisconnect: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var selected: Bool { device.isConnected && device.isActiveOutput }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: Space.md) {
                Image(systemName: DeviceGlyph.symbol(for: device))
                    .font(.system(size: 18))
                    .frame(width: 28)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.hhBody)
                        .lineLimit(1)
                    subtitle
                        .foregroundStyle(selected ? Theme.onInk.opacity(0.65) : Color.secondary)
                }

                Spacer(minLength: Space.sm)
                trailing
            }
            .foregroundStyle(selected ? Theme.onInk : Color.primary)
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.sm)
            .frame(minHeight: 48)
            .background(fill, in: RoundedRectangle(cornerRadius: Radius.group, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Radius.group, style: .continuous))
        }
        .buttonStyle(PressScaleStyle())
        .contextMenu {
            if device.isConnected { Button("Disconnect", action: onDisconnect) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(device.isConnected ? "Use for audio" : "Connect")
    }

    private var fill: Color {
        if selected { return Theme.ink.opacity(scheme == .dark ? 0.90 : 0.92) }
        return Theme.well
    }

    @ViewBuilder private var subtitle: some View {
        if device.isConnecting {
            Text("Connecting…").font(.hhMicro)
        } else if let battery = device.battery, !battery.isEmpty, device.isConnected {
            BatteryReadout(battery: battery)
        } else {
            Text(device.isConnected ? "Connected" : "Not connected").font(.hhMicro)
        }
    }

    @ViewBuilder private var trailing: some View {
        if device.isConnecting {
            ProgressView().controlSize(.small)
        } else if selected {
            Image(systemName: "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.white, Color.black.opacity(0.85))
                .font(.system(size: 22))
                .accessibilityHidden(true)
        }
    }
}

/// The device switcher's list: every paired headphone with its glyph, state and battery, the selected one ticked.
/// Replaces a plain text menu so you can tell devices apart at a glance.
struct DeviceSwitcherList: View {
    @Environment(HeadphoneStore.self) private var store
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            group("Connected", store.connectedDevices)
            group("Paired", store.disconnectedDevices)
            if store.devices.isEmpty {
                Text("No paired headphones").font(.hhCaption).foregroundStyle(.secondary).padding(Space.md)
            }
            Divider().padding(.vertical, Space.xs)
            Button { store.refreshDeviceList() } label: {
                Label("Refresh", systemImage: "arrow.clockwise").font(.hhCaption).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(QuietButtonStyle())
        }
        .padding(Space.sm)
        .frame(width: 292)
    }

    @ViewBuilder private func group(_ title: String, _ devices: [PairedAudioDevice]) -> some View {
        if !devices.isEmpty {
            Text(title).font(.hhMicro).foregroundStyle(.secondary).padding(.horizontal, Space.md).padding(.top, Space.xs)
            ForEach(devices) { device in
                SwitcherRow(device: device, selected: device.id == store.selectedDeviceID) {
                    store.selectedDeviceID = device.id
                    store.activeSidebarTab = "device"
                    dismiss()
                }
            }
        }
    }
}

private struct SwitcherRow: View {
    let device: PairedAudioDevice
    let selected: Bool
    let action: () -> Void
    @StateObject private var hover = HoverBox()

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                Image(systemName: DeviceGlyph.symbol(for: device))
                    .font(.system(size: 13))
                    .foregroundStyle(device.isConnected ? Theme.onInk : Color.secondary)
                    .frame(width: 28, height: 28)
                    .background(device.isConnected ? Theme.ink : Theme.well, in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).font(.hhBody).lineLimit(1)
                    subtitle.foregroundStyle(.secondary)
                }
                Spacer(minLength: Space.sm)
                if selected { Image(systemName: "checkmark").font(.hhCaption.weight(.semibold)) }
            }
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.sm)   // 28 glyph + 2x8 = 44, the list-row height
            .background(hover.on ? Theme.well : .clear, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.on = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var subtitle: some View {
        if device.isConnecting {
            Text("Connecting…").font(.hhMicro)
        } else if device.isConnected, let battery = device.battery, !battery.isEmpty {
            BatteryReadout(battery: battery)
        } else {
            Text(device.isConnected ? (device.isActiveOutput ? "Active output" : "Connected") : "Not connected").font(.hhMicro)
        }
    }
}
#endif
