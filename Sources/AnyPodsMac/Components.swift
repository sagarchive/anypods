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
struct ModePicker: View {
    let modes: [NoiseControlMode]
    let selection: NoiseControlMode?
    var compact = false
    let onSelect: (NoiseControlMode) -> Void
    @Namespace private var glide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private func bounceTrigger(_ selected: Bool) -> Bool { selected && !compact && !reduceMotion }

    var body: some View {
        let radius: CGFloat = compact ? 12 : Radius.group
        // Equal columns: an HStack sizes tiles by their label, so "Noise Cancellation" came out wider than "Off".
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: max(modes.count, 1)), spacing: 4) {
            ForEach(modes, id: \.self) { mode in
                let selected = mode == selection
                Button { onSelect(mode) } label: {
                    VStack(spacing: compact ? 3 : 6) {
                        Image(systemName: mode.symbol)
                            .font(.system(size: compact ? 14 : 18, weight: .medium))
                            .symbolVariant(selected ? .fill : .none)
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.bounce, options: .speed(1.4), value: bounceTrigger(selected))
                            .frame(height: compact ? 18 : 24) // glyphs differ in height; one slot keeps the labels on one line
                        Text(compact ? mode.shortTitle : mode.title)
                            .font(compact ? Font.hhMicro : Font.hhMicro.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .padding(.horizontal, compact ? 0 : 6)
                            .frame(height: 16)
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
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Noise control")
        // One spring for every change of selection, whether you tapped or the headset reported it,
        // so it always moves the same way. (Settled spring, no overshoot: how Apple's own controls move.)
        .animation(reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.86), value: selection)
        .padding(4)
        .background(Theme.well, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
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

/// Apple-style press feedback: dips on touch-down, springs back on release.
struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { PressBody(configuration: configuration) }

    private struct PressBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
                .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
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

/// Live macOS CoreAudio volume & mute strip. Works for EVERY headphone.
struct VolumeStrip: View {
    let audio: AudioRouteManager

    private var speakerIcon: String {
        if audio.isMuted || audio.outputVolume <= 0.005 { return "speaker.slash.fill" }
        if audio.outputVolume < 0.33 { return "speaker.wave.1.fill" }
        if audio.outputVolume < 0.66 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var body: some View {
        HStack(spacing: Space.sm) {
            Button {
                audio.setMuted(!audio.isMuted)
            } label: {
                Image(systemName: speakerIcon)
                    .font(.system(size: 12, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(IconButtonStyle(size: Theme.pillCompact))
            .help(audio.isMuted ? "Unmute" : "Mute")
            .accessibilityLabel(audio.isMuted ? "Unmute" : "Mute")

            DotSlider(
                value: Binding(
                    get: { Double(audio.outputVolume) },
                    set: { audio.setVolume(Float($0)) }
                ),
                range: 0...1, step: 0.01, label: "Volume",
                valueText: { "\(Int(($0 * 100).rounded())) percent" }
            )
            .disabled(!audio.canControlVolume)
            .opacity(audio.canControlVolume ? 1 : 0.4)

            Text("\(Int((audio.isMuted ? 0 : audio.outputVolume * 100).rounded()))%")
                .font(.hhMicro)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }
}

/// Bluetooth RSSI signal strength bars.
struct SignalBars: View {
    let rssi: Int

    private var level: Int {
        if rssi >= -55 { return 4 }
        if rssi >= -68 { return 3 }
        if rssi >= -80 { return 2 }
        return 1
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { bar in
                RoundedRectangle(cornerRadius: 1)
                    .fill(bar <= level ? Color.green : Color.secondary.opacity(0.28))
                    .frame(width: 3, height: 4 + CGFloat(bar) * 2.5)
            }
        }
        .help("Bluetooth signal: \(rssi) dBm")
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
