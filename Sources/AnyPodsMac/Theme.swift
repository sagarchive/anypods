#if os(macOS)
import SwiftUI
import AppKit

/// The look of the app in one place. Quiet and monochrome: one flat surface, selection by inversion (ink on paper),
/// colour only for what is live (the EQ curve, charging, low battery). The dot grid is the one ornament, and it is
/// also how values are read: battery, ambient level, volume and the equalizer all share it.
enum Theme {
    /// Every pill, chip and round button is one of two heights, so a row of them always lines up.
    static let pill: CGFloat = 32
    static let pillCompact: CGFloat = 28

    /// Selected fills and lit dots. Adapts: white on dark, black on light.
    static let ink = Color(nsColor: .labelColor)
    /// Text on an `ink` fill.
    static let onInk = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.07, alpha: 1) : NSColor(white: 1, alpha: 1)
    })
    static let dim = Color.primary.opacity(0.16)

    /// The window itself: near-black / off-white, flat. No gradients.
    static let canvas = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.055, alpha: 1) : NSColor(white: 0.945, alpha: 1)
    })
    static let tile = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.065) : NSColor(white: 1, alpha: 0.9)
    })
    static let hairline = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.07)
    })
    /// A control sitting inside a tile.
    static let well = Color.primary.opacity(0.07)

    /// Battery colour, one rule everywhere: green charging, red ≤15, orange ≤30, otherwise ink.
    static func batteryTint(_ level: Int, charging: Bool) -> Color {
        charging ? .green : (level <= 15 ? .red : (level <= 30 ? .orange : ink))
    }
}

/// Spacing on a 4pt grid. Nothing else is used for padding or gaps.
enum Space {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
}

/// Concentric radii: a shape inside another is the outer radius minus the gap between them.
enum Radius {
    static let tile: CGFloat = 20     // cards in the window
    static let group: CGFloat = 14    // grouped controls and rows
    static let control: CGFloat = 10  // chips, small wells
}

/// The type scale: Apple's own macOS text styles, so sizes stay on the system ramp (22 / 15 / 13 / 12 / 11 / 10).
extension Font {
    static let hhTitle = Font.title.weight(.bold)
    static let hhHeadline = Font.title3.weight(.semibold)
    static let hhBody = Font.body.weight(.medium)
    static let hhCaption = Font.callout
    static let hhMicro = Font.subheadline.weight(.medium)
    static let hhTick = Font.footnote.weight(.medium)
}

extension View {
    /// The one surface: flat fill and a hairline. No material, no shadow.
    func tileSurface(radius: CGFloat = Radius.tile) -> some View {
        background(Theme.tile, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    /// A group of controls inside a panel: one fill, one radius, one padding.
    func groupSurface(vertical: CGFloat = Space.md) -> some View {
        self.padding(.horizontal, Space.md)
            .padding(.vertical, vertical)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.well, in: RoundedRectangle(cornerRadius: Radius.group, style: .continuous))
    }
}

/// A row of dots, lit from the left: a reading, not a control.
struct DotMeter: View {
    let fraction: Double
    var count = 22
    var tint: Color = Theme.ink
    var height: CGFloat = 10

    var body: some View {
        Canvas { context, size in
            let pitch = size.width / CGFloat(count)
            let radius = min(pitch * 0.3, size.height / 2)
            let lit = Int((min(max(fraction, 0), 1) * Double(count)).rounded())
            for i in 0..<count {
                let centre = CGPoint(x: pitch * (CGFloat(i) + 0.5), y: size.height / 2)
                context.fill(Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)),
                             with: .color(i < lit ? tint : Theme.dim))
            }
        }
        .frame(height: height)
        .animation(.smooth(duration: 0.4), value: fraction)
        .accessibilityHidden(true)
    }
}

/// A dot-grid slider: dots up to the value are lit and a thin marker shows where you are. Drag anywhere on it.
/// `onCommit` fires once when the finger lifts, so the headset gets one write, not one per dot.
struct DotSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var tint: Color = Theme.ink
    let label: String
    var valueText: (Double) -> String = { "\(Int($0))" }
    var onCommit: () -> Void = {}

    private let pitch: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in draw(&context, size: size) }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { set(x: $0.location.x, width: geo.size.width) }
                        .onEnded { _ in onCommit() }
                )
        }
        .frame(height: 28)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(valueText(value))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(value + step, range.upperBound)
            case .decrement: value = max(value - step, range.lowerBound)
            @unknown default: break
            }
            onCommit()
        }
    }

    private var fraction: Double {
        range.upperBound > range.lowerBound ? (value - range.lowerBound) / (range.upperBound - range.lowerBound) : 0
    }

    private func set(x: CGFloat, width: CGFloat) {
        let t = min(max(Double((x - 4) / max(width - 8, 1)), 0), 1)
        let raw = range.lowerBound + t * (range.upperBound - range.lowerBound)
        value = min(max((raw / step).rounded() * step, range.lowerBound), range.upperBound)
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize) {
        let usable = size.width - 8
        let count = max(Int(usable / pitch), 6)
        let markerX = 4 + CGFloat(fraction) * usable
        for i in 0..<count {
            let x = 4 + usable * CGFloat(i) / CGFloat(count - 1)
            let lit = x <= markerX + 0.5
            let r: CGFloat = lit ? 2.1 : 1.6
            context.fill(Path(ellipseIn: CGRect(x: x - r, y: size.height / 2 - r, width: r * 2, height: r * 2)),
                         with: .color(lit ? tint : Theme.dim))
        }
        let marker = CGRect(x: markerX - 2, y: size.height / 2 - 11, width: 4, height: 22)
        context.fill(Path(roundedRect: marker, cornerRadius: 2), with: .color(tint))
    }
}

/// Section heading inside a tile: sentence case, quiet.
struct TileTitle: View {
    let text: String
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.hhBody).foregroundStyle(.secondary)
            Spacer(minLength: Space.sm)
            if let trailing {
                Text(trailing).font(.hhMicro).foregroundStyle(.tertiary)
            }
        }
    }
}
#endif
