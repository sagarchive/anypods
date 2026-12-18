#if os(macOS)
import SwiftUI
import AnyPodsCore

/// Generic capability-gated Sound section: Noise Control, ULT / Bass Boost, Graphic or Parametric EQ, and Output.
struct SoundControlsView: View {
    @Environment(HeadphoneStore.self) private var store
    let controlsReady: Bool

    private var hasNoise: Bool { controlsReady && !store.noiseModes.isEmpty }
    private var hasUlt: Bool { controlsReady && (store.supportsUltMode || store.supportsUltButton) }
    private var hasGenericBass: Bool { controlsReady && !hasUlt && store.deviceControls.bassBoostRange != nil }
    private var hasEq: Bool { controlsReady && store.supportsEqualizer }

    var body: some View {
        HStack(alignment: .top, spacing: Space.lg) {
            VStack(spacing: Space.lg) {
                if hasNoise { GenericNoiseTile() }
                if hasUlt { Card(padding: Space.lg) { UltCard() } }
                if hasGenericBass { GenericBassBoostTile() }
                GenericOutputTile()
            }
            .frame(width: hasEq ? 404 : nil)
            .frame(maxWidth: hasEq ? 404 : .infinity)

            if hasEq {
                Card(padding: Space.lg, stretch: true) {
                    GenericEqualizerView()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct GenericNoiseTile: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        Card(padding: Space.lg) {
            VStack(alignment: .leading, spacing: Space.md) {
                TileTitle(text: "Noise control")

                ModePicker(modes: store.noiseModes, selection: store.noiseMode) { store.select($0) }
                    .help("Cycle modes from anywhere with ⌃⌥N")

                if store.noiseModes.contains(.transparency), store.supportsAmbientLevel {
                    let applies = store.noiseMode == .transparency
                    VStack(alignment: .leading, spacing: Space.sm) {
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
                        if store.supportsVoiceFocus {
                            SwitchRow(title: "Focus on voice", isOn: Binding(get: { store.voiceFocus }, set: { store.setVoiceFocus($0) }))
                        }
                    }
                    .groupSurface()
                    .opacity(applies ? 1 : 0.45)
                    .disabled(!applies)
                    .animation(.smooth(duration: 0.2), value: applies)
                }

                if let ncAmb = store.deviceControls.ncAmbToggleCapability, let keyID = ncAmb.keyID,
                   let presets = ncAmb.presets, !presets.isEmpty {
                    let writeState = store.presetWriteState(for: keyID)
                    HStack(spacing: Space.sm) {
                        Text("NC/AMB button")
                            .font(.hhBody)
                        WriteStateBadge(state: writeState)
                        Spacer(minLength: Space.sm)
                        Picker("NC/AMB button", selection: Binding(
                            get: { store.currentPresetID(for: ncAmb) },
                            set: { store.setButtonPreset($0, for: ncAmb) }
                        )) {
                            ForEach(presets) { preset in
                                Text(preset.title).tag(preset.id)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .disabled(writeState == .applying)
                    }
                }

                if store.supportsLowLatency {
                    SwitchRow(title: "Low latency", isOn: Binding(get: { store.lowLatency }, set: { store.setLowLatency($0) }))
                }
            }
        }
    }
}

private struct GenericBassBoostTile: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        if let range = store.deviceControls.bassBoostRange {
            let level = store.deviceControls.bassBoostLevel ?? range.lowerBound
            Card(padding: Space.lg) {
                VStack(alignment: .leading, spacing: Space.sm) {
                    TileTitle(text: "Bass boost", trailing: "\(level) / \(range.upperBound)")
                    DotSlider(
                        value: Binding(
                            get: { Double(store.deviceControls.bassBoostLevel ?? range.lowerBound) },
                            set: { store.deviceControls.bassBoostLevel = Int($0.rounded()) }
                        ),
                        range: Double(range.lowerBound)...Double(range.upperBound),
                        label: "Bass boost",
                        onCommit: { store.setBassBoostLevel(store.deviceControls.bassBoostLevel ?? range.lowerBound) }
                    )
                }
            }
        }
    }
}

private struct GenericEqualizerView: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        switch store.deviceControls.equalizerConfiguration {
        case .parametric(_, let gainRange, _, _, _):
            ParametricEqualizerCard(gainRange: gainRange)
        case .graphic, .presetOnly, .none:
            EqualizerCard(graphHeight: 236)
        }
    }
}

/// Parametric EQ view for headsets exposing floating-point `[filterType, freqHz, gainDb, Q]` bands (Nothing 8-band, JBL 10-band).
private struct ParametricEqualizerCard: View {
    @Environment(HeadphoneStore.self) private var store
    let gainRange: DoubleRange

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            HStack {
                TileTitle(text: "Parametric equalizer", trailing: "\(store.deviceControls.parametricBands.count) bands")
                Spacer()
                if !store.deviceControls.parametricBands.isEmpty {
                    Button("Reset") {
                        let flat = store.deviceControls.parametricBands.map {
                            PEQBand(filterType: $0.filterType, frequencyHz: $0.frequencyHz, gainDb: 0, qFactor: $0.qFactor)
                        }
                        store.commitParametricBands(flat)
                    }
                    .buttonStyle(NeutralPillStyle(compact: true))
                }
            }

            if store.deviceControls.parametricBands.isEmpty {
                EqualizerCard(graphHeight: 200)
            } else {
                VStack(spacing: Space.sm) {
                    ForEach(Array(store.deviceControls.parametricBands.enumerated()), id: \.offset) { idx, band in
                        HStack(spacing: Space.md) {
                            Text("\(Int(band.frequencyHz.rounded())) Hz")
                                .font(.hhCaption)
                                .monospacedDigit()
                                .frame(width: 64, alignment: .leading)
                            Text(band.filterType.title)
                                .font(.hhMicro)
                                .foregroundStyle(.secondary)
                                .frame(width: 72, alignment: .leading)
                            DotSlider(
                                value: Binding(
                                    get: { store.deviceControls.parametricBands[idx].gainDb },
                                    set: { newVal in
                                        var updated = store.deviceControls.parametricBands
                                        updated[idx] = PEQBand(
                                            filterType: band.filterType,
                                            frequencyHz: band.frequencyHz,
                                            gainDb: gainRange.clamp(newVal),
                                            qFactor: band.qFactor
                                        )
                                        store.deviceControls.parametricBands = updated
                                    }
                                ),
                                range: gainRange.minimum...gainRange.maximum,
                                step: 0.5,
                                label: "Band \(idx + 1) gain",
                                onCommit: { store.commitParametricBands(store.deviceControls.parametricBands) }
                            )
                            Text(String(format: "%+.1f dB", band.gainDb))
                                .font(.hhMicro)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 54, alignment: .trailing)
                        }
                    }
                }
                .groupSurface(vertical: Space.sm)
            }
        }
    }
}

private struct GenericOutputTile: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        Card(padding: Space.lg) {
            VStack(alignment: .leading, spacing: Space.md) {
                SwitchRow(
                    title: "Stereo audio lock",
                    detail: "Keeps full stereo while your Mac's microphone is in use.",
                    isOn: Binding(get: { store.settings.preserveStereoAudio }, set: { _ in store.toggleStereoProtection() })
                )
            }
        }
    }
}
#endif
