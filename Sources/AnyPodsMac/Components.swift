#if os(macOS)
import SwiftUI
import AnyPodsCore

extension NoiseControlMode {
    var title: String {
        switch self {
        case .off: "Off"
        case .noiseCancellation: "Noise Cancellation"
        case .transparency: "Transparency"
        case .adaptive: "Adaptive"
        case .windReduction: "Wind"
        }
    }

    var shortTitle: String {
        switch self {
        case .off: "Off"
        case .noiseCancellation: "Noise Cancel"
        case .transparency: "Transparency"
        case .adaptive: "Adaptive"
        case .windReduction: "Wind"
        }
    }

    var symbol: String {
        switch self {
        case .off: "speaker.wave.2"
        case .noiseCancellation: "waveform.slash"
        case .transparency: "ear.and.waveform"
        case .adaptive: "sparkles"
        case .windReduction: "wind"
        }
    }
}

/// The one surface of the app: flat, with a hairline. See `Theme`.
struct Card<Content: View>: View {
    var padding: CGFloat = Space.lg
    /// Fill the height a row gives it, so tiles side by side end on the same line.
    var stretch = false
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: stretch ? .infinity : nil, alignment: .topLeading)
            .tileSurface()
    }
}

struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.hhBody)
            .foregroundStyle(.secondary)
    }
}

struct BatteryRing: View {
    let level: Int
    let charging: Bool
    var diameter: CGFloat = 72
    var label: String? = nil

    private var strokeWidth: CGFloat { max(3.5, diameter * 0.095) }

    private var tint: Color { Theme.batteryTint(level, charging: charging) }

    var body: some View {
        VStack(spacing: Space.xs) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: strokeWidth)
                Circle()
                    .trim(from: 0, to: CGFloat(level) / 100)
                    .stroke(tint, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 0.5) {
                        Text("\(level)")
                            .font(.system(size: max(12, diameter * 0.30), weight: .semibold))
                            .monospacedDigit()
                        if diameter >= 56 { // a % sign under ~8pt is noise; small rings show digits only
                            Text("%")
                                .font(.system(size: diameter * 0.15, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if charging && diameter >= 56 {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: max(8, diameter * 0.13)))
                            .foregroundStyle(.green)
                    }
                }
            }
            .frame(width: diameter, height: diameter)
            .animation(.smooth, value: level)

            if let label {
                Text(label)
                    .font(.hhMicro)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label ?? "Battery") \(level) percent\(charging ? ", charging" : "")")
    }
}

/// Gliding segmented control for Noise Control modes. Only displays modes the headset actually reported.
/// Every group of buttons uses this: one row, or equal rows (2x2, 3x2, 3x3), each cell the same width. See `ButtonGrid`.
struct EvenRows<Item, Content: View>: View {
    let items: [Item]
    let maxPerRow: Int
    var spacing: CGFloat = Space.sm
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        VStack(spacing: spacing) {
            ForEach(ButtonGrid.rows(items.count, maxPerRow: maxPerRow), id: \.lowerBound) { row in
                HStack(spacing: spacing) {
                    ForEach(row, id: \.self) { content(items[$0]).frame(maxWidth: .infinity) }
                }
            }
        }
    }
}

struct ModePicker: View {
    let modes: [NoiseControlMode]
    let selection: NoiseControlMode?
    var compact = false
    /// The notch card: its height is fixed, so the picker must stay one row (icons only if names do not fit).
    var oneRow = false
    let onSelect: (NoiseControlMode) -> Void
    @Namespace private var glide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    private final class Width: ObservableObject { @Published var value: CGFloat = 0 }
    @StateObject private var width = Width()

    private func bounceTrigger(_ selected: Bool) -> Bool { selected && !compact && !reduceMotion }

    /// Every label keeps 8 pt inside its tile (owner rule: text never touches a button's edge). First layout that allows it:
    /// one row with full names, one row with short names, then 2x2 with full names. Never shrink-to-fit text. The notch card
    /// has a fixed height, so `oneRow` stays one row and drops to icons (with tooltips) when even short names do not fit.
    private var layout: (perRow: Int, short: Bool, iconsOnly: Bool) {
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .medium)
        func fits(_ perRow: Int, short: Bool) -> Bool {
            guard width.value > 0 else { return perRow == modes.count && short == compact }
            let tile = (width.value - 8 - CGFloat(perRow - 1) * 4) / CGFloat(perRow)
            let widest = modes.map { ((short ? $0.shortTitle : $0.title) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            return widest + 2 * Space.sm <= tile
        }
        if !compact, fits(modes.count, short: false) { return (modes.count, false, false) }
        if fits(modes.count, short: true) { return (modes.count, true, false) }
        if oneRow { return (modes.count, true, true) }
        if modes.count % 2 == 0, modes.count > 2, fits(2, short: false) { return (2, false, false) }
        return (modes.count, true, false)
    }

    var body: some View {
        let radius: CGFloat = compact ? 12 : Radius.group
        let layout = layout
        // Equal columns: an HStack sizes tiles by their label, so "Noise Cancellation" came out wider than "Off".
        EvenRows(items: modes, maxPerRow: layout.perRow, spacing: 4) { mode in
                let selected = mode == selection
                Button { onSelect(mode) } label: {
                    VStack(spacing: compact ? 3 : 6) {
                        Image(systemName: mode.symbol)
                            .font(.system(size: compact ? 14 : 18, weight: .medium))
                            .symbolVariant(selected ? .fill : .none)
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.bounce, options: .speed(1.4), value: bounceTrigger(selected))
                            .frame(height: compact ? 18 : 24) // glyphs differ in height; one slot keeps the labels on one line
                        if !layout.iconsOnly {
                            Text(layout.short ? mode.shortTitle : mode.title)
                                .font(Font.hhMicro)
                                .lineLimit(1)
                                .padding(.horizontal, Space.sm)
                                .frame(height: 16)
                        }
                    }
                    .foregroundStyle(selected ? Theme.onInk : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, compact ? Space.sm : Space.md)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: radius - 4, style: .continuous)
                                .fill(Theme.ink)
                                .matchedGeometryEffect(id: "glide", in: glide)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .help(mode.title)
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Noise control")
        // One spring for every change of selection, whether you tapped or the headset reported it,
        // so it always moves the same way. (Settled spring, no overshoot: how Apple's own controls move.)
        .animation(reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.86), value: selection)
        .padding(4)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .background(GeometryReader { geo in
            Color.clear.onAppear { width.value = geo.size.width }.onChange(of: geo.size.width) { _, w in width.value = w }
        })
    }
}

/// Ink on paper: the one prominent-button look. White on black in dark mode, black on white in light mode, so its
/// contrast never depends on the accent colour or on what is behind it.
struct ProminentPillStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font((compact ? Font.hhCaption : .hhBody).weight(.semibold))
            .foregroundStyle(Theme.onInk)
            .padding(.horizontal, compact ? Space.md : Space.lg)
            .frame(minHeight: compact ? Theme.pillCompact : Theme.pill)
            .background(Theme.ink.opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.35), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Neutral pill for secondary actions: label colour on a subtle fill, so contrast never depends on the accent colour.
struct NeutralPillStyle: ButtonStyle {
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font((compact ? Font.hhCaption : .hhBody).weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, compact ? Space.md : Space.lg)
            .frame(minHeight: compact ? Theme.pillCompact : Theme.pill)
            .background(Color.primary.opacity(configuration.isPressed ? 0.16 : 0.08), in: Capsule())
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Apple-style press feedback for tiles and chips that draw their own fill: a hover lift (a Mac pointer hovers before it
/// presses), a dip on touch-down, a spring back on release, dimmed when disabled.
struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { PressBody(configuration: configuration) }

    private struct PressBody: View {
        let configuration: ButtonStyleConfiguration
        @StateObject private var hover = HoverBox()
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            configuration.label
                .brightness(hover.on && isEnabled ? (scheme == .dark ? 0.06 : -0.04) : 0)
                .opacity(isEnabled ? 1 : 0.4)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
                .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hover.on)
                .onHover { hover.on = $0 }
        }
    }
}

/// Hover state holder. `@State` needs a macro plugin this toolchain does not ship; an observable box does the same job.
final class HoverBox: ObservableObject { @Published var on = false }

/// Round icon button, one size family (`Theme.pill` / `Theme.pillCompact`): neutral well, ink when selected, a hover
/// tint because a Mac pointer hovers before it presses.
struct IconButtonStyle: ButtonStyle {
    var selected = false
    var size: CGFloat = Theme.pill

    func makeBody(configuration: Configuration) -> some View {
        IconBody(configuration: configuration, selected: selected, size: size)
    }

    private struct IconBody: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        let size: CGFloat
        @StateObject private var hover = HoverBox()
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(selected ? Theme.onInk : Color.primary)
                .frame(width: size, height: size)
                .background(selected ? Theme.ink : Color.primary.opacity(configuration.isPressed ? 0.16 : (hover.on ? 0.12 : 0.08)), in: Circle())
                .contentShape(Circle())
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
                .opacity(isEnabled ? 1 : 0.4)
                .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
                .onHover { hover.on = $0 }
        }
    }
}

/// Text or icon-and-text with no fill until the pointer arrives: footers, disclosure rows, "Clear".
struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { QuietBody(configuration: configuration) }

    private struct QuietBody: View {
        let configuration: ButtonStyleConfiguration
        @StateObject private var hover = HoverBox()
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .padding(.horizontal, Space.sm)
                .frame(minHeight: Theme.pillCompact)
                .background(Color.primary.opacity(configuration.isPressed ? 0.14 : (hover.on ? 0.08 : 0)), in: Capsule())
                .contentShape(Capsule())
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hover.on = $0 }
        }
    }
}

/// A setting: title (and optional detail) on the left, the switch on the right, so every switch in the app sits in
/// one column. The whole row toggles, not just the switch.
struct SwitchRow: View {
    let title: String
    var detail: String? = nil
    var symbol: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: Space.md) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.hhBody)
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.hhBody)
                if let detail {
                    Text(detail)
                        .font(.hhMicro)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityHidden(true)
            Spacer(minLength: Space.md)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(title)
                .accessibilityHint(detail ?? "")
        }
        .frame(minHeight: Theme.pillCompact)
        .contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
    }
}

struct NoticeBanner: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "info.circle.fill")
            .font(.hhCaption.weight(.medium))
            .symbolRenderingMode(.hierarchical)
            .padding(.horizontal, Space.lg)
            .padding(.vertical, Space.md)
            .background(.thickMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline))
            .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
    }
}
#endif
