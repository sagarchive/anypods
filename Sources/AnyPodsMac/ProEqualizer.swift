#if os(macOS)
import SwiftUI
import AnyPodsCore

/// One band as the graph sees it. Built from either a fixed-band (graphic) or a parametric device.
struct ProEQBand: Equatable {
    var frequencyHz: Double
    var gainDb: Double
    var q: Double
    var type: PEQFilterType = .peaking
    var label: String
}

/// The equalizer for every headphone: a response curve with one draggable node per band (see `references/eq.md`).
/// Fixed-band devices move nodes vertically only; parametric devices also move frequency and edit Q and filter type.
struct ProEqualizerGraph: View {
    @Binding var bands: [ProEQBand]
    let gainRange: ClosedRange<Double>
    let freqRange: ClosedRange<Double>
    let frequencyEditable: Bool
    let qEditable: Bool
    let gainStep: Double
    let curveIsEstimate: Bool
    var compact = false
    let onCommit: () -> Void

    // `@State` needs the SwiftUI macro plugin, which this command-line toolchain lacks; a tiny observable box does the same job.
    private final class Pick: ObservableObject { @Published var index = 0 }
    @StateObject private var pick = Pick()
    private var selected: Int { get { pick.index } nonmutating set { pick.index = newValue } }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let gutterLeft: CGFloat = 34, gutterRight: CGFloat = 12, gutterTop: CGFloat = 10, gutterBottom: CGFloat = 22
    private static let axisMinHz = 20.0, axisMaxHz = 20_000.0

    private var mathBands: [EqualizerMath.Band] {
        bands.map { EqualizerMath.Band(frequencyHz: $0.frequencyHz, gainDb: $0.gainDb, q: $0.q, type: $0.type) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if compact {
                plot.frame(maxWidth: .infinity).frame(height: 132)   // the panel: same graph, smaller, drag only
            } else {
                // A frequency response is wide and short. It used to take the card's spare height (up to 420 pt) and came out
                // square, with the axis cramped and its labels pushed off the card. Fixed height; spare room stays blank.
                plot.frame(maxWidth: .infinity).frame(height: 240)
                if bands.indices.contains(selected) {
                    bandFields
                }
                footer
            }
        }
    }

    // MARK: Plot

    private var plot: some View {
        GeometryReader { geo in
            let rect = CGRect(x: Self.gutterLeft, y: Self.gutterTop,
                              width: max(geo.size.width - Self.gutterLeft - Self.gutterRight, 1),
                              height: max(geo.size.height - Self.gutterTop - Self.gutterBottom, 1))
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in draw(&context, in: rect) }
                    .accessibilityHidden(true)
                // Taps on empty plot select the nearest band.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(coordinateSpace: .named("plot")) { point in selectNearest(to: point, in: rect) }
                ForEach(bands.indices, id: \.self) { i in
                    node(i, in: rect)
                }
            }
            .coordinateSpace(name: "plot")
            .focusable()
            .onKeyPress(.upArrow) { nudge(+gainStep); return .handled }
            .onKeyPress(.downArrow) { nudge(-gainStep); return .handled }
            .onKeyPress(.leftArrow) { selected = max(selected - 1, 0); return .handled }
            .onKeyPress(.rightArrow) { selected = min(selected + 1, bands.count - 1); return .handled }
        }
    }

    private func x(_ hz: Double, _ r: CGRect) -> CGFloat {
        r.minX + r.width * EqualizerMath.fraction(forFrequency: hz, minHz: Self.axisMinHz, maxHz: Self.axisMaxHz)
    }

    private func y(_ db: Double, _ r: CGRect) -> CGFloat {
        let span = gainRange.upperBound - gainRange.lowerBound
        return r.maxY - r.height * CGFloat((min(max(db, gainRange.lowerBound), gainRange.upperBound) - gainRange.lowerBound) / span)
    }

    private func draw(_ context: inout GraphicsContext, in r: CGRect) {
        let grid = Color.primary.opacity(0.08), strong = Color.primary.opacity(0.22), text = Color.secondary
        context.fill(Path(roundedRect: r, cornerRadius: Radius.control, style: .continuous), with: .color(Theme.well))

        // Vertical frequency lines. Fewer labels on a narrow plot so they never collide.
        let lines: [Double] = [50, 100, 200, 500, 1000, 2000, 5000, 10_000]
        let labelled: Set<Double> = r.width < 360 ? [100, 1000, 10_000] : Set(lines)
        for hz in lines {
            let px = x(hz, r)
            var p = Path(); p.move(to: CGPoint(x: px, y: r.minY)); p.addLine(to: CGPoint(x: px, y: r.maxY))
            context.stroke(p, with: .color(grid), lineWidth: 0.75)
            if labelled.contains(hz) {
                let label = hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))"
                context.draw(Text(label).font(.hhTick).foregroundStyle(text), at: CGPoint(x: px, y: r.maxY + 11), anchor: .center)
            }
        }
        // Horizontal gain lines: zero is strong, others at a round step.
        let span = gainRange.upperBound - gainRange.lowerBound
        let step = span <= 14 ? 2.0 : (span <= 30 ? 5.0 : 10.0)
        var g = (gainRange.lowerBound / step).rounded(.up) * step
        while g <= gainRange.upperBound + 0.001 {
            let py = y(g, r)
            var p = Path(); p.move(to: CGPoint(x: r.minX, y: py)); p.addLine(to: CGPoint(x: r.maxX, y: py))
            context.stroke(p, with: .color(g == 0 ? strong : grid), lineWidth: g == 0 ? 1 : 0.75)
            let label = g == 0 ? "0" : String(format: "%+.0f", g)
            context.draw(Text(label).font(.hhTick).foregroundStyle(text), at: CGPoint(x: r.minX - 6, y: py), anchor: .trailing)
            g += step
        }

        // Response curve, filled toward the zero line.
        // Fixed bands: a smooth line through each dot (their filter widths are unknown). Parametric: the real filter sum.
        let samples = curveIsEstimate
            ? EqualizerMath.curve(through: bands.map { ($0.frequencyHz, $0.gainDb) }, minHz: Self.axisMinHz, maxHz: Self.axisMaxHz, points: Int(max(r.width / 2, 60)))
            : EqualizerMath.curve(bands: mathBands, minHz: Self.axisMinHz, maxHz: Self.axisMaxHz, points: Int(max(r.width / 2, 60)))
        guard let first = samples.first else { return }
        var line = Path()
        line.move(to: CGPoint(x: x(first.hz, r), y: y(first.db, r)))
        for s in samples.dropFirst() { line.addLine(to: CGPoint(x: x(s.hz, r), y: y(s.db, r))) }
        var fill = line
        fill.addLine(to: CGPoint(x: r.maxX, y: y(0, r)))
        fill.addLine(to: CGPoint(x: r.minX, y: y(0, r)))
        fill.closeSubpath()
        context.drawLayer { layer in
            layer.clip(to: Path(roundedRect: r, cornerRadius: Radius.control, style: .continuous))
            layer.fill(fill, with: .color(Color.accentColor.opacity(0.12)))
            layer.stroke(line, with: .color(Color.accentColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }

    private func node(_ i: Int, in r: CGRect) -> some View {
        let band = bands[i]
        let isSelected = i == selected
        return Circle()
            .fill(isSelected ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
            .overlay(Circle().stroke(Color.accentColor, lineWidth: isSelected ? 3 : 2))
            .frame(width: isSelected ? 16 : 13, height: isSelected ? 16 : 13)
            .frame(width: 28, height: 28)   // hit target
            .contentShape(Circle())
            .position(x: x(band.frequencyHz, r), y: y(band.gainDb, r))
            .animation(reduceMotion ? nil : .smooth(duration: 0.12), value: isSelected)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named("plot"))
                    .onChanged { value in selected = i; move(i, to: value.location, in: r) }
                    .onEnded { _ in onCommit() }
            )
            .help("\(band.label)  \(Self.gainText(band.gainDb))")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(band.label) band")
            .accessibilityValue(Self.gainText(band.gainDb))
            .accessibilityAdjustableAction { direction in
                selected = i
                nudge(direction == .increment ? gainStep : -gainStep)
            }
    }

    private func move(_ i: Int, to point: CGPoint, in r: CGRect) {
        guard bands.indices.contains(i) else { return }
        let span = gainRange.upperBound - gainRange.lowerBound
        let raw = gainRange.lowerBound + Double((r.maxY - point.y) / r.height) * span
        bands[i].gainDb = quantize(raw)
        if frequencyEditable {
            let hz = EqualizerMath.frequency(atFraction: Double((point.x - r.minX) / r.width), minHz: Self.axisMinHz, maxHz: Self.axisMaxHz)
            bands[i].frequencyHz = min(max(hz.rounded(), freqRange.lowerBound), freqRange.upperBound)
        }
    }

    private func quantize(_ db: Double) -> Double {
        let stepped = (db / gainStep).rounded() * gainStep
        return min(max(stepped, gainRange.lowerBound), gainRange.upperBound)
    }

    private func nudge(_ delta: Double) {
        guard bands.indices.contains(selected) else { return }
        bands[selected].gainDb = quantize(bands[selected].gainDb + delta)
        onCommit()
    }

    private func selectNearest(to point: CGPoint, in r: CGRect) {
        guard let nearest = bands.indices.min(by: { abs(x(bands[$0].frequencyHz, r) - point.x) < abs(x(bands[$1].frequencyHz, r) - point.x) }) else { return }
        selected = nearest
    }

    // MARK: Selected band (exact values)

    private var bandFields: some View {
        let band = bands[selected]
        return VStack(alignment: .leading, spacing: Space.sm) {
            Text("\(band.label) · band \(selected + 1) of \(bands.count)")
                .font(.hhCaption).foregroundStyle(.secondary).lineLimit(1)
            // Two equal columns that fill the card: Gain | Frequency, then Q | Type. Never a ragged row with a blank right side.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Space.md, alignment: .top), count: 2), alignment: .leading, spacing: Space.sm) {
                field("Gain", unit: "dB") {
                    TextField("", value: Binding(get: { bands[selected].gainDb }, set: { bands[selected].gainDb = quantize($0); onCommit() }),
                              format: .number.precision(.fractionLength(0...1)))
                }
                field("Frequency", unit: "Hz") {
                    if frequencyEditable {
                        TextField("", value: Binding(get: { bands[selected].frequencyHz },
                                                     set: { bands[selected].frequencyHz = min(max($0, freqRange.lowerBound), freqRange.upperBound); onCommit() }),
                                  format: .number.precision(.fractionLength(0)))
                    } else {
                        Text(band.frequencyHz.formatted(.number.precision(.fractionLength(0))))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.horizontal, Space.sm)
                            .frame(height: 24)
                            .background(Theme.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                if qEditable {
                    field("Q", unit: nil) {
                        TextField("", value: Binding(get: { bands[selected].q }, set: { bands[selected].q = min(max($0, 0.1), 20); onCommit() }),
                                  format: .number.precision(.fractionLength(0...2)))
                    }
                    field("Type", unit: nil) {
                        Picker("Filter type", selection: Binding(get: { bands[selected].type }, set: { bands[selected].type = $0; onCommit() })) {
                            ForEach([PEQFilterType.peaking, .lowShelf, .highShelf], id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.menu)
                    }
                }
            }
        }
    }

    private func field<Content: View>(_ title: String, unit: String?, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.hhMicro).foregroundStyle(.secondary)
            HStack(spacing: Space.xs) {
                content()
                    .textFieldStyle(.roundedBorder)
                    .font(.hhBody).monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: .infinity)
                if let unit { Text(unit).font(.hhMicro).foregroundStyle(.secondary).frame(width: 20, alignment: .leading) }
            }
            .frame(height: 28)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: Footer: headroom and honesty about the curve

    private var footer: some View {
        let peak = curveIsEstimate ? max(0, bands.map(\.gainDb).max() ?? 0) : EqualizerMath.peakBoostDb(bands: mathBands)
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                Text(peak >= 0.5 ? "Peak boost +\(peak.formatted(.number.precision(.fractionLength(1)))) dB" : "No boost: cuts only or flat")
                    .font(.hhMicro).monospacedDigit().foregroundStyle(.secondary)
                if curveIsEstimate {
                    Text("· Estimated curve").font(.hhMicro).foregroundStyle(.secondary)
                        .help("This earphone has fixed bands and does not report their width, so the curve is drawn from the band spacing.")
                }
                Spacer(minLength: 0)
            }
            if peak >= 3 {
                Label("Boosts this large can distort loud tracks. Lower the other bands or the volume.", systemImage: "exclamationmark.triangle.fill")
                    .font(.hhMicro).symbolRenderingMode(.multicolor).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static func gainText(_ db: Double) -> String {
        "\(db >= 0 ? "+" : "")\(db.formatted(.number.precision(.fractionLength(0...1)))) dB"
    }
}

// MARK: - Store-connected card

/// The curve part of `EqualizerCard`: picks the data source for the connected device (fixed bands or parametric).
struct ProEqualizerCard: View {
    @Environment(HeadphoneStore.self) private var store
    var compact = false

    /// `true` when this card can draw the connected device's equalizer (otherwise the caller keeps the older views).
    static func canShow(in store: HeadphoneStore) -> Bool {
        switch store.deviceControls.equalizerConfiguration {
        case .parametric: !store.deviceControls.parametricBands.isEmpty
        case .graphic: !store.eqBands.isEmpty && store.eqBands.count == store.eqBandLabels.count
        default: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? Space.sm : Space.md) {
            switch store.deviceControls.equalizerConfiguration {
            case .parametric(_, let gainRange, let freqRange, let qRange, _):
                parametric(gain: gainRange, freq: freqRange, q: qRange)
            default:
                graphic
            }
        }
    }

    // Fixed-band earphones: nodes slide vertically on their own frequencies.
    @ViewBuilder private var graphic: some View {
        // A built-in preset is applied inside the earbuds and its curve is never reported, so the bands below are the saved
        // custom profile, not this preset. Say so instead of drawing a flat line under "Deep Bass".
        let builtIn = store.eqPreset.flatMap { id in id == "custom" ? nil : store.eqPresets.first { $0.id == id } }
        if let builtIn {
            Label("\(builtIn.title) is built into the earbuds, so its curve is not shown. Move a band to start your own curve.",
                  systemImage: "info.circle")
                .font(.hhMicro).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        let labels = store.eqBandLabels
        let freqs = Self.frequencies(for: labels)
        let q = EqualizerMath.estimatedQ(forFrequencies: freqs)
        ProEqualizerGraph(
            bands: Binding(
                get: { zip(store.eqBands.indices, store.eqBands).map { i, gain in
                    ProEQBand(frequencyHz: freqs[i], gainDb: Double(gain), q: q, label: labels[i]) } },
                set: { new in for (i, band) in new.enumerated() { store.setEqBand(i, to: Int(band.gainDb.rounded())) } }
            ),
            gainRange: Double(store.eqRange.lowerBound)...Double(store.eqRange.upperBound),
            freqRange: 20...20_000,
            frequencyEditable: false, qEditable: false, gainStep: 1, curveIsEstimate: true, compact: compact,
            onCommit: { store.commitEqBands(); store.rememberCustomCurveIfNeeded() }
        )
        .opacity(builtIn == nil ? 1 : 0.4)
        .animation(.smooth(duration: 0.25), value: builtIn?.id)
    }

    private func parametric(gain: DoubleRange, freq: DoubleRange, q: DoubleRange) -> some View {
        ProEqualizerGraph(
            bands: Binding(
                get: { store.deviceControls.parametricBands.enumerated().map { i, b in
                    ProEQBand(frequencyHz: b.frequencyHz, gainDb: b.gainDb, q: b.qFactor, type: b.filterType,
                              label: Self.hzText(b.frequencyHz)) } },
                set: { new in store.deviceControls.parametricBands = new.map {
                    PEQBand(filterType: $0.type, frequencyHz: $0.frequencyHz, gainDb: $0.gainDb, qFactor: $0.q) } }
            ),
            gainRange: gain.minimum...gain.maximum,
            freqRange: freq.minimum...freq.maximum,
            frequencyEditable: true, qEditable: true, gainStep: 0.1, curveIsEstimate: false, compact: compact,
            onCommit: { store.commitParametricBands(store.deviceControls.parametricBands); store.rememberCustomCurveIfNeeded() }
        )
    }

    /// Frequencies for fixed bands. A label with no number ("Clear Bass") borrows a spot below the next band.
    static func frequencies(for labels: [String]) -> [Double] {
        var out: [Double] = []
        for (i, label) in labels.enumerated() {
            if let hz = EqualizerMath.frequency(fromLabel: label) { out.append(hz) }
            else {
                let next = labels.dropFirst(i + 1).compactMap(EqualizerMath.frequency(fromLabel:)).first ?? 1000
                out.append(max(next / 4, 40))
            }
        }
        return out
    }

    private static func hzText(_ hz: Double) -> String {
        hz >= 1000 ? "\((hz / 1000).formatted(.number.precision(.fractionLength(0...1)))) kHz" : "\(Int(hz.rounded())) Hz"
    }
}
#endif
