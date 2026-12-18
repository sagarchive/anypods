#if os(macOS)
import SwiftUI
import AnyPodsCore

/// Equalizer: presets for one-tap taste, a dot-matrix curve for custom shaping. Both stay: touching the curve
/// switches to Custom, picking a preset shows its curve. Writes are confirmed by the headset before they stick.
struct EqualizerCard: View {
    @Environment(HeadphoneStore.self) private var store
    var compact = false
    var graphHeight: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? Space.sm : Space.md) {
            // In the panel the disclosure row above already says "Equalizer"; only Reset is left to show.
            if !compact || store.eqPreset == "custom" {
                HStack {
                    if !compact { TileTitle(text: "Equalizer") }
                    Spacer()
                    if store.eqPreset == "custom" {
                        Button("Reset") { withAnimation(.smooth) { store.resetEqBands() } }
                            .buttonStyle(NeutralPillStyle(compact: true))
                            .transition(.opacity)
                    }
                }
            }

            PresetChips(compact: compact)

            if !store.eqBands.isEmpty {
                DotMatrixCurve(height: graphHeight ?? (compact ? 96 : 168))
            }
        }
        .animation(.smooth(duration: 0.25), value: store.eqPreset == "custom")
    }
}

// MARK: - Presets

private struct PresetChips: View {
    @Environment(HeadphoneStore.self) private var store
    let compact: Bool

    var body: some View {
        // Equal columns, one height: ten presets read as a grid, not as a ragged row of different pills.
        let columns = compact || store.eqPresets.count % 3 == 0 ? 3 : 5 // nine presets make a 3x3 grid; other counts need five
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Space.sm - 2), count: columns), spacing: Space.sm - 2) {
            ForEach(store.eqPresets) { preset in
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
        }
        .animation(.smooth(duration: 0.25), value: store.eqPreset)
    }
}

// MARK: - Dot-matrix curve

/// A dot display: dots between the 0 dB line and the curve light up, like a dot-matrix level meter. Each band has a
/// knob you can drag; dragging snaps to whole dB and the headset gets one write when you let go.
private struct DotMatrixCurve: View {
    @Environment(HeadphoneStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let height: CGFloat

    private var active: Int? {
        get { store.eqActiveBand }
        nonmutating set { store.eqActiveBand = newValue }
    }

    private let perSegment = 6        // dot columns between two bands
    private let inset: CGFloat = 12
    private let axisWidth: CGFloat = 30   // room for the dB scale on the left
    private let labelZone: CGFloat = 38    // frequency, then the band's dB value

    var body: some View {
        let bands = store.eqBands
        GeometryReader { geo in
            let plot = CGSize(width: geo.size.width, height: max(geo.size.height - labelZone, height)) // `height` is the minimum; spare room goes to the graph
            ZStack(alignment: .topLeading) {
                Canvas { context, size in draw(&context, size: size, bands: bands) }
                    .frame(width: plot.width, height: plot.height)

                ForEach(bands.indices, id: \.self) { i in
                    knob(i, value: bands[i], plot: plot)
                }

                ForEach(Array(store.eqBandLabels.prefix(bands.count).enumerated()), id: \.offset) { i, label in
                    VStack(spacing: 2) {
                        Text(label)
                            .font(Font.hhTick.weight(active == i ? .semibold : .medium))
                        Text(Self.signed(bands[i]))
                            .font(.hhTick.weight(.regular))
                            .monospacedDigit()
                            .opacity(bands[i] == 0 ? 0.55 : 1)
                    }
                    .foregroundStyle(active == i ? Color.accentColor : .secondary)
                    .position(x: x(i, count: bands.count, width: plot.width), y: plot.height + labelZone / 2 + 2)
                }
            }
            .contentShape(Rectangle())
            .gesture(drag(plot: plot, count: bands.count))
        }
        .frame(minHeight: height + labelZone, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: store.eqPreset)
    }

    // MARK: Geometry

    private var lower: Int { store.eqRange.lowerBound }
    private var upper: Int { store.eqRange.upperBound }

    private func x(_ band: Int, count: Int, width: CGFloat) -> CGFloat {
        guard count > 1 else { return (axisWidth + width) / 2 }
        return axisWidth + CGFloat(band) * (width - axisWidth - inset) / CGFloat(count - 1)
    }

    private static func signed(_ db: Int) -> String { db == 0 ? "0" : String(format: "%+d", db).replacingOccurrences(of: "-", with: "−") }

    private func y(_ db: Double, height: CGFloat) -> CGFloat {
        inset + CGFloat((Double(upper) - db) / Double(upper - lower)) * (height - 2 * inset)
    }

    private func dB(atY y: CGFloat, height: CGFloat) -> Int {
        let t = min(max((y - inset) / (height - 2 * inset), 0), 1)
        return Int((Double(upper) - Double(t) * Double(upper - lower)).rounded())
    }

    /// Smooth value between neighbouring bands: a monotone cubic (Fritsch-Butland), so the curve never overshoots a
    /// band setting and a lit dot always reflects a real gain, like a measured response, not a spline artefact.
    private func curve(_ column: Int, bands: [Int]) -> Double {
        Self.monotone(bands.map(Double.init), at: Double(column) / Double(perSegment))
    }

    static func monotone(_ y: [Double], at x: Double) -> Double {
        let n = y.count
        guard n > 1 else { return y.first ?? 0 }
        let i = min(max(Int(x), 0), n - 2)
        let t = x - Double(i)
        func slope(_ k: Int) -> Double {
            if k == 0 { return y[1] - y[0] }
            if k == n - 1 { return y[n - 1] - y[n - 2] }
            let a = y[k] - y[k - 1], b = y[k + 1] - y[k]
            return a * b <= 0 ? 0 : 2 * a * b / (a + b)
        }
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * y[i] + (t3 - 2 * t2 + t) * slope(i)
             + (-2 * t3 + 3 * t2) * y[i + 1] + (t3 - t2) * slope(i + 1)
    }

    // MARK: Drawing

    private func draw(_ context: inout GraphicsContext, size: CGSize, bands: [Int]) {
        guard bands.count > 1 else { return }
        let columns = (bands.count - 1) * perSegment + 1
        let roomPerDB = (size.height - 2 * inset) / CGFloat(upper - lower)
        let rows = stride(from: lower, through: upper, by: roomPerDB >= 6.5 ? 1 : 2).map { $0 }
        let accent = Color.accentColor
        let plotWidth = size.width - axisWidth - inset

        // dB scale: 0 is the reference; the outer values show the range the headset allows.
        for db in [upper, 0, lower] {
            let label = context.resolve(Text(Self.signed(db)).font(.system(size: 9, weight: .medium)).monospacedDigit()
                .foregroundColor(db == 0 ? .secondary : Color.secondary.opacity(0.7)))
            context.draw(label, at: CGPoint(x: axisWidth - 10, y: y(Double(db), height: size.height)), anchor: .trailing)
        }

        for column in 0..<columns {
            let px = axisWidth + CGFloat(column) * plotWidth / CGFloat(columns - 1)
            let value = curve(column, bands: bands)
            for row in rows {
                let lit: Bool = value >= 0 ? (Double(row) >= 0 && Double(row) <= value + 0.5)
                                           : (Double(row) <= 0 && Double(row) >= value - 0.5)
                let py = y(Double(row), height: size.height)
                let isBaseline = row == 0
                let radius: CGFloat = lit ? 2.1 : 1.5
                let color: Color = lit ? accent : Color.primary.opacity(isBaseline ? 0.30 : 0.13)
                context.fill(Path(ellipseIn: CGRect(x: px - radius, y: py - radius, width: radius * 2, height: radius * 2)), with: .color(color))
            }
        }

        // The response itself, as a fine line through the dots.
        var line = Path()
        let steps = (columns - 1) * 4
        for step in 0...steps {
            let position = Double(step) / 4
            let point = CGPoint(x: axisWidth + CGFloat(position) * plotWidth / CGFloat(columns - 1),
                                y: y(Self.monotone(bands.map(Double.init), at: position / Double(perSegment)), height: size.height))
            step == 0 ? line.move(to: point) : line.addLine(to: point)
        }
        context.stroke(line, with: .color(accent.opacity(0.55)), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
    }

    // MARK: Knobs and gesture

    private func knob(_ i: Int, value: Int, plot: CGSize) -> some View {
        let isActive = active == i
        return ZStack {
            Circle().fill(Color.white).frame(width: isActive ? 17 : 13, height: isActive ? 17 : 13)
                .shadow(color: .black.opacity(0.28), radius: isActive ? 5 : 3, y: 1)
            Circle().strokeBorder(Color.accentColor, lineWidth: 2).frame(width: isActive ? 17 : 13, height: isActive ? 17 : 13)
        }
        .overlay(alignment: .top) {
            if isActive {
                Text(String(format: "%+d dB", value))
                    .font(.hhMicro.weight(.semibold))
                    .monospacedDigit()
                    .padding(.horizontal, Space.sm - 1).padding(.vertical, 3)
                    .background(.thickMaterial, in: Capsule())
                    .offset(y: -26)
                    .fixedSize()
            }
        }
        .position(x: x(i, count: store.eqBands.count, width: plot.width), y: y(Double(value), height: plot.height))
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isActive)
        .accessibilityElement()
        .accessibilityLabel(i < store.eqBandLabels.count ? store.eqBandLabels[i] : "Band \(i + 1)")
        .accessibilityValue("\(value) decibels")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: store.setEqBand(i, to: value + 1)
            case .decrement: store.setEqBand(i, to: value - 1)
            @unknown default: break
            }
            store.commitEqBands()
        }
    }

    private func drag(plot: CGSize, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { gesture in
                if active == nil {
                    // Grab the band whose column is nearest to where the touch began.
                    active = (0..<count).min { abs(x($0, count: count, width: plot.width) - gesture.startLocation.x)
                                             < abs(x($1, count: count, width: plot.width) - gesture.startLocation.x) }
                }
                if let band = active { store.setEqBand(band, to: dB(atY: gesture.location.y, height: plot.height)) }
            }
            .onEnded { _ in
                active = nil
                store.commitEqBands()
            }
    }
}
#endif
