#if os(macOS)
import SwiftUI
import AnyPodsCore

/// A row that opens and closes a group: glyph, title, optional value, chevron. Used wherever the panel folds something away.
private struct DisclosureRow: View {
    let symbol: String
    let title: String
    var value: String? = nil
    let expanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                Image(systemName: symbol)
                    .font(.hhBody)
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                Text(title).font(.hhBody)
                Spacer(minLength: Space.sm)
                if let value {
                    Text(value).font(.hhCaption).monospacedDigit().foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.hhTick.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
            .frame(minHeight: Theme.pillCompact)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? "expanded" : "collapsed")
    }
}

/// The equalizer inside the panel: one row (name + current preset) that opens the presets and the curve.
private struct EqualizerModule: View {
    @Environment(HeadphoneStore.self) private var store
    @AppStorage("hh.panel.eqExpanded") private var expanded = false

    private var presetTitle: String {
        store.eqPresets.first { $0.id == store.eqPreset }?.title ?? "Custom"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            DisclosureRow(symbol: "slider.vertical.3", title: "Equalizer", value: presetTitle, expanded: expanded) {
                withAnimation(.smooth(duration: 0.3)) { expanded.toggle() }
            }
            if expanded { EqualizerCard(compact: true).transition(.opacity) }
        }
    }
}

/// The menu bar panel, in the order you reach for things: which headset and how full → noise mode → sound (ULT, EQ) →
/// volume and routing → other devices → footer.
struct MenuBarPanel: View {
    @Environment(HeadphoneStore.self) private var store

    @AppStorage("hh.panel.controlsOpen") private var controlsExpanded = true
    @AppStorage("hh.panel.othersExpanded") private var othersExpanded = false

    private var active: PairedAudioDevice? { store.activeDevice }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            header

            if controlsExpanded, let active {
                controls(for: active)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            otherDevices

            Divider()
            footer
        }
        .padding(Space.lg)
        .frame(width: 336)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { store.refreshDeviceList() }
    }

    // MARK: Header: tap to fold the controls away (a plain row when nothing is connected)

    private var header: some View {
        Button {
            withAnimation(.smooth(duration: 0.3)) { controlsExpanded.toggle() }
        } label: {
            // Identity on top, the earbuds drawn underneath: Left, Case, Right (owner's order). No radio signal strength:
            // it is not something anyone acts on. Over-ear headphones keep one ring on the right.
            VStack(alignment: .leading, spacing: Space.md) {
                HStack(spacing: Space.md) {
                    Image(systemName: active.map(DeviceGlyph.symbol(for:)) ?? "headphones")
                        .font(.system(size: 17))
                        .foregroundStyle(active != nil ? Color.primary : Color.secondary)
                        .symbolEffect(.pulse, isActive: store.phase == .connecting)
                        .frame(width: 38, height: 38)
                        .background(Color.primary.opacity(active != nil ? 0.09 : 0.05), in: Circle())

                    VStack(alignment: .leading, spacing: 2) {
                        Text(active?.name ?? "No headphones connected")
                            .font(.hhHeadline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        HStack(spacing: Space.xs + 2) {
                            Circle().fill(statusColor).frame(width: 6, height: 6)
                            Text(subtitle)
                                .font(.hhMicro)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    // The text column takes every point the glyph and chevron leave, so the name is cut only when it truly cannot fit.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)

                    if let bat = store.battery ?? active?.battery, !bat.hasPerEarbudLevels, let level = bat.primaryLevel {
                        BatteryRing(level: level, charging: bat.anyCharging, diameter: 32)
                    }

                    if active != nil {
                        Image(systemName: "chevron.right")
                            .font(.hhTick.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(controlsExpanded ? 90 : 0))
                            .padding(.trailing, Space.xs)
                            .accessibilityHidden(true)
                    }
                }

                if let bat = store.battery ?? active?.battery, bat.hasPerEarbudLevels {
                    EarbudPartsRow(battery: bat, ink: .primary, glyphSize: 20, dividers: true)
                        .groupSurface(vertical: Space.sm)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(active == nil)
        .accessibilityHint(active == nil ? "" : (controlsExpanded ? "Hide controls" : "Show controls"))
    }

    // MARK: Controls (capability-gated; the order is the priority)

    private func controls(for active: PairedAudioDevice) -> some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if store.phase == .ready, !store.noiseModes.isEmpty {
                VStack(alignment: .leading, spacing: Space.xs) {
                    ModePicker(modes: store.noiseModes, selection: store.noiseMode, compact: true) { store.select($0) }
                    if store.deviceControls.wearStatus == .inCase {
                        Text("Take the earbuds out of the case to change noise control.")
                            .font(.hhMicro)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)   // wraps at panel width, never truncates
                    }
                }
            }

            if store.phase == .ready, store.noiseMode == .noiseCancellation, let range = store.deviceControls.ancLevelRange {
                AncStrengthRow(range: range)
                    .groupSurface()
                    .transition(.opacity)
            }

            // Only what the headphone reported: realme has no transparency level, so it gets no slider (was shown anyway).
            if store.phase == .ready, store.noiseMode == .transparency, store.supportsAmbientLevel || store.supportsVoiceFocus {
                VStack(alignment: .leading, spacing: Space.sm) {
                    if store.supportsAmbientLevel {
                    HStack {
                        Text("Transparency level").font(.hhBody)
                        Spacer()
                        Text("\(store.ambientLevel) of \(store.ambientRange.upperBound)")
                            .font(.hhCaption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    DotSlider(
                        value: Binding(get: { Double(store.ambientLevel) }, set: { store.ambientLevel = Int($0.rounded()) }),
                        range: Double(store.ambientRange.lowerBound)...Double(store.ambientRange.upperBound),
                        label: "Transparency level",
                        onCommit: { store.commitAmbientLevel() }
                    )
                    }
                    if store.supportsVoiceFocus {
                        SwitchRow(title: "Focus on voice", isOn: Binding(get: { store.voiceFocus }, set: { store.setVoiceFocus($0) }))
                    }
                }
                .groupSurface()
                .transition(.opacity)
            }

            soundGroup

            if store.phase == .ready, !store.activeScenes.isEmpty {
                ScenesStrip(compact: true)
            }

            output(for: active)
        }
        .animation(.smooth(duration: 0.28), value: store.noiseMode)
    }

    /// ULT, equalizer and low latency share one surface with hairlines between, instead of three stacked cards.
    @ViewBuilder private var soundGroup: some View {
        let rows: [AnyView] = store.phase != .ready ? [] : [
            store.supportsUltMode ? AnyView(UltQuickRow()) : nil,
            store.supportsEqualizer ? AnyView(EqualizerModule()) : nil,
            store.deviceControls.supportsSpatialAudio ? AnyView(SwitchRow(title: "Spatial audio", symbol: "move.3d",
                isOn: Binding(get: { store.deviceControls.spatialAudioOn ?? false }, set: { store.setSpatialAudio($0) }))) : nil,
            store.supportsLowLatency ? AnyView(SwitchRow(title: "Low latency", symbol: "bolt.horizontal.fill",
                isOn: Binding(get: { store.lowLatency }, set: { store.setLowLatency($0) }))) : nil,
        ].compactMap { $0 }
        if !rows.isEmpty {
            VStack(spacing: Space.sm) {
                ForEach(rows.indices, id: \.self) { i in
                    if i > 0 { Divider() }
                    rows[i]
                }
            }
            .groupSurface(vertical: Space.sm)
        }
    }

    /// Works for every headphone: stereo lock and where the audio goes.
    private func output(for active: PairedAudioDevice) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            SwitchRow(title: "Stereo audio lock", symbol: "lock.shield",
                      isOn: Binding(get: { store.settings.preserveStereoAudio }, set: { _ in store.toggleStereoProtection() }))
                .help("Uses your Mac's microphone so sound stays full stereo instead of call quality.")

            if active.isLowBandwidthHFP || store.audio.isBluetoothMicActive {
                Label("Bluetooth mic is on, so audio drops to mono. Turn on Stereo audio lock.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.hhMicro)
                    .symbolRenderingMode(.multicolor)
                    .foregroundStyle(.secondary)
                    .padding(Space.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            }

            if !active.isActiveOutput {
                Button { store.routeAudioTo(active) } label: {
                    Label("Use for audio", systemImage: "speaker.wave.2.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(ProminentPillStyle(compact: true))
            }
        }
        .groupSurface(vertical: Space.sm)
    }

    // MARK: Other devices: folded by default; open on their own when nothing is connected, so you can connect one

    @ViewBuilder private var otherDevices: some View {
        let others = store.devices.filter { $0.id != active?.id }
        if !others.isEmpty {
            let showOthers = othersExpanded || active == nil
            VStack(alignment: .leading, spacing: Space.sm) {
                if active != nil {
                    DisclosureRow(symbol: "antenna.radiowaves.left.and.right", title: "Paired devices",
                                  value: "\(others.count)", expanded: othersExpanded) {
                        withAnimation(.smooth(duration: 0.3)) { othersExpanded.toggle() }
                    }
                    .groupSurface(vertical: Space.sm)
                }

                ForEach(showOthers ? others : []) { dev in
                    AppleDeviceRow(device: dev) {
                        if dev.isConnected {
                            store.selectedDeviceID = dev.id
                            store.routeAudioTo(dev)
                        } else {
                            store.connectDevice(dev)
                        }
                    } onDisconnect: {
                        store.disconnectDevice(dev)
                    }
                }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: Space.xs) {
            Button { ControlCentre.open() } label: {
                Label("Settings & EQ", systemImage: "slider.horizontal.3")
            }
            .help("Open settings and equalizer")

            if let active {
                Button { store.disconnectDevice(active) } label: {
                    Label("Disconnect", systemImage: "eject.fill")
                }
                .help("Disconnect \(active.name)")
            }

            Spacer()

            Button { NSApp.terminate(nil) } label: {
                Label("Quit", systemImage: "power")
            }
            .help("Quit AnyPods (⌘Q)")
            .keyboardShortcut("q", modifiers: .command)
        }
        .buttonStyle(QuietButtonStyle())
        .font(.hhCaption.weight(.medium))
        .padding(.horizontal, -Space.sm) // quiet buttons carry their own inset; keep their text on the 16pt edge
    }

    /// "L 100%  ·  Case 100%  ·  R 90%": one quiet line. A part that did not report is left out, never shown as 0.
    private var statusColor: Color {
        switch store.phase {
        case .ready: .green
        case .connecting: .orange
        case .audioOnly: .blue
        case .none: .secondary
        }
    }

    private var subtitle: String {
        switch store.phase {
        case .none:
            return "Choose a device below to connect"
        case .connecting:
            return "Opening control channel…"
        case .audioOnly:
            return active?.isActiveOutput == true ? "Active output · audio only" : "Connected · audio only"
        case .ready:
            return active?.isActiveOutput == true ? "Active output" : "Connected"
        }
    }
}

/// One earbud (or the case): label over level, on one quiet well.
struct BudBadge: View {
    let side: String
    let level: Int
    /// Share the row's width equally with sibling badges (the case-open card). Off = hug the content (the panel header).
    var fill = false

    var body: some View {
        VStack(spacing: 1) {
            Text(side).font(.hhTick).foregroundStyle(.secondary)
            Text("\(level)%")
                .font(.hhMicro.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, Space.sm - 2)
        .padding(.vertical, Space.xs)
        .frame(maxWidth: fill ? .infinity : nil)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: Radius.control - 2, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(side == "L" ? "Left" : side == "R" ? "Right" : "Case") \(level) percent")
    }
}
#endif
