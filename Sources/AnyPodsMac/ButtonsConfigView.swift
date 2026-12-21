#if os(macOS)
import SwiftUI
import AnyPodsCore

/// Inline status pill for hardware writes that wait on read-back confirmation.
struct WriteStateBadge: View {
    let state: ControlWriteState

    var body: some View {
        if let label = state.label {
            HStack(spacing: Space.xs) {
                if case .applying = state {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle().fill(tint).frame(width: 6, height: 6)
                }
                Text(label)
                    .font(.hhTick)
                    .foregroundStyle(tint)
            }
            .padding(.horizontal, Space.sm)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .help(tooltip)
        }
    }

    private var tint: Color {
        switch state {
        case .idle: .secondary
        case .applying: .orange
        case .confirmed: .green
        case .rejected: .red
        }
    }

    private var tooltip: String {
        switch state {
        case .rejected(let reason): reason
        case .applying: "Waiting for headset read-back confirmation"
        case .confirmed: "Confirmed by headset"
        case .idle: ""
        }
    }
}

/// Generic capability-gated Buttons & Touch configuration view.
/// Supports both:
/// - **Preset-per-key headsets** (Sony `F1 03`): a preset picker limited to `capability.presets`, a read-only list of
///   the fixed gestures that preset implies, and editable gesture rows only for custom presets (`CUSTOM1`/`CUSTOM2`).
/// - **Flat gesture-to-action headsets** (Nothing, realme, Bose, Sennheiser, JBL): per-gesture pickers limited to
///   `allowedActions` with inline status and per-row reset.
struct ButtonsConfigView: View {
    @Environment(HeadphoneStore.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                if store.deviceControls.remappableButtonCapabilities.isEmpty {
                    Card(padding: Space.lg) {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            TileTitle(text: "Buttons & touch")
                            Text("This headset did not report any configurable buttons or touch gestures.")
                                .font(.hhCaption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ForEach(store.deviceControls.remappableButtonCapabilities) { capability in
                        ButtonCapabilityCard(capability: capability)
                    }
                }
            }
            .padding(.bottom, Space.sm)
        }
        .scrollIndicators(.hidden)
    }
}

private struct ButtonCapabilityCard: View {
    @Environment(HeadphoneStore.self) private var store
    let capability: ButtonCapability

    var body: some View {
        Card(padding: Space.lg) {
            VStack(alignment: .leading, spacing: Space.md) {
                TileTitle(
                    text: "\(capability.side.title) · \(capability.input.title)",
                    trailing: capability.isFromDevice ? "From headset" : "Model profile"
                )

                if let presets = capability.presets, let keyID = capability.keyID {
                    PresetKeySection(capability: capability, keyID: keyID, presets: presets)
                } else {
                    VStack(spacing: Space.sm) {
                        ForEach(Array(capability.gestures.enumerated()), id: \.element) { index, gesture in
                            if index > 0 { Divider().opacity(0.45) }
                            GestureBindingRow(
                                capability: capability,
                                gesture: gesture,
                                allowedActions: capability.allowedActions,
                                defaultAction: capability.defaultAction(for: gesture)
                            )
                        }
                    }
                    .groupSurface(vertical: Space.sm)
                }
            }
        }
    }
}

private struct PresetKeySection: View {
    @Environment(HeadphoneStore.self) private var store
    let capability: ButtonCapability
    let keyID: String
    let presets: [ButtonPresetOption]

    private var activePresetID: String { store.currentPresetID(for: capability) }
    private var activePreset: ButtonPresetOption? { presets.first { $0.id == activePresetID } }
    private var writeState: ControlWriteState { store.presetWriteState(for: keyID) }
    private var canReset: Bool {
        guard let def = capability.defaultPresetID else { return false }
        return def != activePresetID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.md) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Space.sm) {
                        Text("Function").font(.hhBody)
                        WriteStateBadge(state: writeState)
                    }
                    if case .rejected(let reason) = writeState {
                        Text(reason).font(.hhTick).foregroundStyle(.red).lineLimit(1)
                    }
                }

                Spacer(minLength: Space.md)

                if canReset, let def = capability.defaultPresetID {
                    Button("Reset") { store.setButtonPreset(def, for: capability) }
                        .buttonStyle(QuietButtonStyle())
                        .font(.hhMicro)
                        .foregroundStyle(.secondary)
                        .disabled(writeState == .applying)
                }

                Picker(
                    "Function",
                    selection: Binding(
                        get: { activePresetID },
                        set: { store.setButtonPreset($0, for: capability) }
                    )
                ) {
                    ForEach(presets) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 210)
                .disabled(writeState == .applying)
            }
            .frame(minHeight: Theme.pillCompact)

            if let preset = activePreset {
                let fixedSorted = preset.fixedBindings.sorted { $0.key.rawValue < $1.key.rawValue }
                if !fixedSorted.isEmpty {
                    Divider().opacity(0.45)
                    ForEach(fixedSorted, id: \.key) { gesture, action in
                        HStack {
                            Text(gesture.title(on: capability.input)).font(.hhCaption).foregroundStyle(.secondary)
                            Spacer()
                            Text(action.title).font(.hhCaption).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: Theme.pillCompact - 4)
                    }
                }

                if !preset.customizableGestures.isEmpty {
                    Divider().opacity(0.45)
                    ForEach(Array(preset.customizableGestures.enumerated()), id: \.element.id) { idx, constraint in
                        if idx > 0 { Divider().opacity(0.45) }
                        GestureBindingRow(
                            capability: capability,
                            gesture: constraint.gesture,
                            allowedActions: constraint.allowedActions,
                            defaultAction: constraint.defaultAction
                        )
                    }
                }
            }
        }
        .groupSurface(vertical: Space.sm)
    }
}

private struct GestureBindingRow: View {
    @Environment(HeadphoneStore.self) private var store
    let capability: ButtonCapability
    let gesture: ControlGesture
    let allowedActions: [ButtonAction]
    let defaultAction: ButtonAction?

    private var currentAction: ButtonAction {
        store.currentAction(for: capability.side, input: capability.input, gesture: gesture)
    }

    private var writeState: ControlWriteState {
        store.buttonWriteState(for: capability.side, input: capability.input, gesture: gesture)
    }

    private var canReset: Bool {
        guard let defaultAction else { return false }
        return defaultAction != currentAction
    }

    var body: some View {
        HStack(spacing: Space.md) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Space.sm) {
                    Text(gesture.title(on: capability.input)).font(.hhBody)
                    WriteStateBadge(state: writeState)
                }
                if case .rejected(let reason) = writeState {
                    Text(reason)
                        .font(.hhTick)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: Space.md)

            if canReset {
                Button("Reset") {
                    store.resetButtonBinding(side: capability.side, input: capability.input, gesture: gesture)
                }
                .buttonStyle(QuietButtonStyle())
                .font(.hhMicro)
                .foregroundStyle(.secondary)
                .disabled(writeState == .applying)
                .accessibilityLabel("Reset \(gesture.title(on: capability.input)) to default")
            }

            Picker(
                gesture.title(on: capability.input),
                selection: Binding(
                    get: { currentAction },
                    set: { store.setButtonAction($0, side: capability.side, input: capability.input, gesture: gesture) }
                )
            ) {
                ForEach(allowedActions) { action in
                    Text(action.title).tag(action)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 196)
            .disabled(writeState == .applying)
            .accessibilityLabel("\(capability.side.title) \(gesture.title(on: capability.input)) action")
        }
        .frame(minHeight: Theme.pillCompact)
    }
}
#endif
