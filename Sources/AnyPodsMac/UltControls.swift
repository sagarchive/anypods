#if os(macOS)
import SwiftUI
import AnyPodsCore

/// Three-way (or n-way) selector with the same gliding highlight as the noise-control picker.
struct SegmentedChoice<Value: Hashable>: View {
    let values: [Value]
    let selection: Value?
    var compact = false
    let title: (Value) -> String
    let onSelect: (Value) -> Void
    @Namespace private var glide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let radius: CGFloat = compact ? Radius.control + 2 : Radius.group
        HStack(spacing: 3) {
            ForEach(values, id: \.self) { value in
                let selected = value == selection
                Button { onSelect(value) } label: {
                    Text(title(value))
                        .font((compact ? Font.hhCaption : .hhBody).weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, Space.sm)   // text never touches the segment's edge
                        .foregroundStyle(selected ? Theme.onInk : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: compact ? Theme.pillCompact : Theme.pill)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: radius - 3, style: .continuous)
                                    .fill(Theme.ink)
                                    .matchedGeometryEffect(id: "glide", in: glide)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel(title(value))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .animation(reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.86), value: selection)
    }
}

/// ULT Power Sound: the mode, and which sound effects the ULT button cycles through.
struct UltCard: View {
    @Environment(HeadphoneStore.self) private var store

    private var enabledCount: Int { store.ultSlots.filter(\.enabled).count }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            HStack {
                TileTitle(text: "ULT Power Sound")
                Spacer(minLength: Space.md)
                if store.supportsUltMode {
                    SegmentedChoice(values: UltMode.allCases, selection: store.ultMode, compact: true, title: \.title) { store.setUlt($0) }
                        .frame(width: 190)
                }
            }

            if store.supportsUltButton, !store.ultSlots.isEmpty {
                VStack(alignment: .leading, spacing: Space.sm) {
                    Text("ULT button cycles through")
                        .font(.hhMicro)
                        .foregroundStyle(.secondary)
                    EvenRows(items: store.ultSlots, maxPerRow: 4) { slot in
                            let locked = slot.enabled && enabledCount == 1 // the button needs at least one effect
                            Button { store.setUltSlot(slot.id, enabled: !slot.enabled) } label: {
                                Text(slot.title)
                                    .font(Font.hhCaption.weight(slot.enabled ? .semibold : .medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: Theme.pillCompact)
                                    .foregroundStyle(slot.enabled ? Theme.onInk : Color.secondary)
                                    .background(slot.enabled ? Theme.ink : Theme.well, in: Capsule())
                            }
                            .buttonStyle(PressScaleStyle())
                            .disabled(locked)
                            .accessibilityLabel(slot.title)
                            .accessibilityValue(slot.enabled ? "in the cycle" : "not in the cycle")
                    }
                }
            }
        }
    }
}

/// One line for the menu panel: the ULT mode, nothing else.
struct UltQuickRow: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        HStack(spacing: Space.md) {
            Image(systemName: "speaker.wave.3.fill").font(.hhBody).foregroundStyle(.secondary).frame(width: 20)
            Text("ULT").font(.hhBody)
            SegmentedChoice(values: UltMode.allCases, selection: store.ultMode, compact: true, title: \.title) { store.setUlt($0) }
        }
    }
}
#endif
