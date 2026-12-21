#if os(macOS)
import SwiftUI
import AnyPodsCore

/// The earbuds drawn as they sit in your hands: left bud, case, right bud, each with its level underneath.
/// Always in that order. A part that did not report shows a dimmed glyph and "–", never 0.
struct EarbudPartsRow: View {
    let battery: BatterySnapshot
    /// Text and glyph colour: white on the always-dark notch card, `.primary` in the panel (light and dark).
    var ink: Color = .white
    var glyphSize: CGFloat = 26
    /// A hairline between the parts, like an instrument panel (the panel header).
    var dividers = false

    var body: some View {
        HStack(spacing: 0) {
            part(symbol: "airpodpro.left", name: "Left", level: battery.left, charging: battery.isLeftCharging ?? false)
            if dividers { divider }
            part(symbol: "airpods.chargingcase", name: "Case", level: battery.caseLevel, charging: battery.isCaseCharging ?? false)
            if dividers { divider }
            part(symbol: "airpodpro.right", name: "Right", level: battery.right, charging: battery.isRightCharging ?? false)
        }
        .accessibilityElement(children: .contain)
    }

    private var divider: some View {
        Rectangle().fill(Theme.hairline).frame(width: 0.75, height: glyphSize + Space.md)
    }

    private func part(symbol: String, name: String, level: Int?, charging: Bool) -> some View {
        VStack(spacing: Space.xs) {
            Image(systemName: symbol)
                .font(.system(size: glyphSize))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(level == nil ? ink.opacity(0.3) : ink)
                .frame(height: glyphSize + 4)
            HStack(spacing: 2) {
                if charging { Image(systemName: "bolt.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.green) }
                Text(level.map { "\($0)%" } ?? "–")
                    .font(.hhCaption.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(level.map { $0 <= 15 && !charging ? Color.red : ink } ?? ink.opacity(0.4))
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name) \(level.map { "\($0) percent" } ?? "unknown")\(charging ? ", charging" : "")")
    }
}
#endif
