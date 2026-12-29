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
    private var hasEffects: Bool { controlsReady && (store.deviceControls.supportsSpatialAudio || store.deviceControls.supportsHighQualityAudio) }

    var body: some View {
        // Fits the window when it can; on a short screen the same content scrolls instead of being cut off.
        ViewThatFits(in: .vertical) {
            content
            ScrollView(.vertical, showsIndicators: false) { content }
        }
    }

    private var content: some View {
        HStack(alignment: .top, spacing: Space.lg) {
            VStack(spacing: Space.lg) {
                if hasNoise { GenericNoiseTile() }
                if controlsReady { Card(padding: Space.lg) { ScenesStrip() } }
                if hasUlt { Card(padding: Space.lg) { UltCard() } }
                if hasGenericBass { GenericBassBoostTile() }
                if hasEffects { EffectsTile() }
                GenericOutputTile()
            }
            .frame(width: hasEq ? 404 : nil)
            .frame(maxWidth: hasEq ? 404 : .infinity)

            if hasEq {
                Card(padding: Space.lg, stretch: true) {
                    EqualizerCard()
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

                VStack(alignment: .leading, spacing: Space.xs) {
                    ModePicker(modes: store.noiseModes, selection: store.noiseMode) { store.select($0) }
                        .help("Cycle modes from anywhere with ⌃⌥N")
                    if store.deviceControls.wearStatus == .inCase {
                        Text("Take the earbuds out of the case to change noise control.")
                            .font(.hhMicro)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)   // wraps at panel width, never truncates
                    }
                }

                if store.noiseMode == .noiseCancellation, let range = store.deviceControls.ancLevelRange {
                    AncStrengthRow(range: range)
                }
                if store.noiseMode == .noiseCancellation, store.deviceControls.supportsWindReduction {
                    SwitchRow(title: "Reduce wind noise", isOn: Binding(
                        get: { if case .anc(_, _, let wind)? = store.deviceControls.noiseState { return wind ?? false } else { return false } },
                        set: { store.setWindReduction($0) }))
                }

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

/// Noise cancelling strength, in the shared `SegmentedChoice` look.
struct AncStrengthRow: View {
    @Environment(HeadphoneStore.self) private var store
    let range: ClosedRange<Int>

    private func title(_ level: Int) -> String {
        range == 1...3 ? ["Mild", "Moderate", "Max"][level - 1] : "Level \(level)"
    }

    var body: some View {
        let current: Int? = { if case .anc(let level, _, _)? = store.deviceControls.noiseState { return level } else { return nil } }()
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("Strength").font(.hhBody)
            // The app's own segmented control, like ULT: one look for every n-way choice (was the native one, white on grey).
            SegmentedChoice(values: Array(range), selection: current, compact: true, title: title) { store.setAncLevel($0) }
                .accessibilityLabel("Noise cancelling strength")
        }
    }
}

/// Switches that shape the sound but are not noise control. One row each, shown only when the earbuds have them.
private struct EffectsTile: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        Card(padding: Space.lg) {
            VStack(alignment: .leading, spacing: Space.md) {
                TileTitle(text: "Effects")
                if store.deviceControls.supportsSpatialAudio {
                    SwitchRow(title: "Spatial audio", symbol: "move.3d", isOn: Binding(
                        get: { store.deviceControls.spatialAudioOn ?? false }, set: { store.setSpatialAudio($0) }))
                }
                if store.deviceControls.supportsHighQualityAudio {
                    SwitchRow(title: "High quality audio", detail: "May briefly reconnect the audio.", symbol: "waveform", isOn: Binding(
                        get: { store.deviceControls.highQualityAudio ?? false }, set: { store.setHighQualityAudio($0) }))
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
