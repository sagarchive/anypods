#if os(macOS)
import SwiftUI
import AnyPodsCore

/// The one equalizer, used everywhere (Settings and the menu-bar panel; see `references/eq.md`). Same parts on every
/// headphone: the universal sound profiles, the brand's built-in presets in one menu, the draggable curve. `compact` only
/// makes it smaller (no band fields, shorter graph), never different.
struct EqualizerCard: View {
    @Environment(HeadphoneStore.self) private var store
    var compact = false

    var body: some View {
        let shapeable = ProEqualizerCard.canShow(in: store)
        VStack(alignment: .leading, spacing: compact ? Space.sm : Space.md) {
            if !compact {   // in the panel the disclosure row above already says "Equalizer"
                HStack(spacing: Space.sm) {
                    TileTitle(text: "Equalizer")
                    Spacer(minLength: Space.sm)
                    if shapeable, !builtIns.isEmpty { BuiltInMenu(presets: builtIns) }
                }
            }
            if shapeable {
                ProfileChips(compact: compact)
                // Compact: a full-width row, never one button hugging one side of an empty line.
                if compact, !builtIns.isEmpty { BuiltInMenu(presets: builtIns, fullWidth: true) }
                ProEqualizerCard(compact: compact)
            } else {
                PresetChips(compact: compact)   // a device with presets only: its own presets are the whole EQ
            }
        }
    }

    private var builtIns: [EqualizerPreset] { store.eqPresets.filter { $0.id != "custom" } }
}

/// The universal profiles: same names, same order, same meaning on every device.
struct ProfileChips: View {
    @Environment(HeadphoneStore.self) private var store
    let compact: Bool

    var body: some View {
        let active = store.activeProfile()
        let custom = store.usesOwnCurve && active == nil
        let canRestore = store.savedCustomCurve != nil
        // Six chips, 3x2 on every surface (a row of six truncated "Custom" in a narrow card). Editing a profile lands on Custom.
        EvenRows(items: SoundProfile.all.map(Optional.some) + [nil], maxPerRow: 3) { item in
            if let profile = item {
                chip(profile.title, selected: active?.id == profile.id, help: profile.help) { store.applyProfile(profile) }
            } else {
                chip("Custom", selected: custom, help: canRestore ? "Your own curve for this headphone" : "Drag a band to make your own curve") {
                    store.applySavedCustomCurve()
                }
                .disabled(!custom && !canRestore)
            }
        }
        .animation(.smooth(duration: 0.25), value: active?.id)
        .animation(.smooth(duration: 0.25), value: custom)
    }

    private func chip(_ title: String, selected: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font((compact ? Font.hhMicro : .hhCaption).weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, Space.sm)
                .frame(maxWidth: .infinity)
                .frame(height: compact ? Theme.pillCompact : Theme.pill)
                .foregroundStyle(selected ? Theme.onInk : Color.primary.opacity(0.85))
                .background(selected ? Theme.ink : Theme.well, in: Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .help(help)
        .accessibilityLabel(title)
        .accessibilityHint(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Title then a small trailing glyph (a menu's chevron), 4 pt apart.
private struct TrailingIconLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Space.xs) {
            configuration.title
            configuration.icon.font(.hhTick.weight(.semibold)).foregroundStyle(.secondary)
        }
    }
}

/// The brand's own presets (applied inside the headphone), kept out of the chip grid so it looks the same on every device.
private struct BuiltInMenu: View {
    @Environment(HeadphoneStore.self) private var store
    let presets: [EqualizerPreset]
    var fullWidth = false

    var body: some View {
        let current = presets.first { $0.id == store.eqPreset }
        Menu {
            ForEach(presets) { preset in
                Toggle(preset.title, isOn: Binding(get: { preset.id == store.eqPreset }, set: { _ in store.selectEqPreset(preset.id) }))
            }
        } label: {
            Label(current.map { "Built-in: \($0.title)" } ?? "Built-in presets", systemImage: "chevron.up.chevron.down")
                .labelStyle(TrailingIconLabel())
                .frame(maxWidth: fullWidth ? .infinity : nil)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(NeutralPillStyle(compact: true))
        .fixedSize(horizontal: !fullWidth, vertical: true)
        .help("Presets built into the headphone")
    }
}

// MARK: - Presets

struct PresetChips: View {
    @Environment(HeadphoneStore.self) private var store
    let compact: Bool

    var body: some View {
        // One row, or equal rows (4 = 2x2 in the card, 10 = 5x2 in Settings): never a ragged last row.
        let perRow = compact ? 3 : 5
        let columns = ButtonGrid.rows(store.eqPresets.count, maxPerRow: perRow).first?.count ?? 0
        EvenRows(items: store.eqPresets, maxPerRow: perRow) { preset in
                let selected = store.eqPreset == preset.id
                Button { store.selectEqPreset(preset.id) } label: {
                    Text(columns == 5 ? preset.title.replacingOccurrences(of: " Boost", with: "") : preset.title) // narrow chips drop "Boost"
                        .font((compact ? Font.hhMicro : .hhCaption).weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, Space.sm)
                        .frame(maxWidth: .infinity)
                        .frame(height: compact ? Theme.pillCompact : Theme.pill)
                        .foregroundStyle(selected ? Theme.onInk : Color.primary.opacity(0.85))
                        .background(selected ? Theme.ink : Theme.well, in: Capsule())
                }
                .buttonStyle(PressScaleStyle())
                .help(preset.title)
                .accessibilityLabel(preset.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .animation(.smooth(duration: 0.25), value: store.eqPreset)
    }
}

#endif
