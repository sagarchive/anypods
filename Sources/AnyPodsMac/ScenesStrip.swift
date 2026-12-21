#if os(macOS)
import SwiftUI
import AnyPodsCore

private final class SceneDraftBox: ObservableObject {
    @Published var showingAdd = false
    @Published var newName = ""
}

/// Compact, capability-gated Scenes strip: one-tap saved presets ("Commute", "Focus") + Save current state.
struct ScenesStrip: View {
    @Environment(HeadphoneStore.self) private var store
    var compact: Bool = false

    @StateObject private var draft = SceneDraftBox()

    private var scenes: [HeadphoneScene] { store.activeScenes }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            if !compact {
                HStack(spacing: Space.sm) {
                    TileTitle(text: "Scenes")
                    Spacer(minLength: Space.sm)
                    saveButton
                }
            }

            if scenes.isEmpty {
                if !compact {
                    Text("Save your current noise mode, EQ, and sound settings for one-tap recall.")
                        .font(.hhCaption)
                        .foregroundStyle(.secondary)
                }
            } else {
                // Equal chips in one row or even rows (2x2, 3x2), the Save chip counted as one of them.
                let items: [HeadphoneScene?] = scenes.map(Optional.some) + (compact ? [nil] : [])
                EvenRows(items: items, maxPerRow: compact ? 3 : 4) { item in
                    if let scene = item {
                        SceneChip(scene: scene, compact: compact) {
                            store.applyScene(scene)
                        } onDelete: {
                            store.deleteScene(scene)
                        }
                    } else {
                        saveButton
                    }
                }
            }
        }
    }

    private var saveButton: some View {
        Button {
            draft.newName = ""
            draft.showingAdd = true
        } label: {
            Label(compact ? "Save" : "Save current", systemImage: "plus")
                .font(.hhCaption.weight(.medium))
                .padding(.horizontal, Space.md)
                .frame(maxWidth: compact ? .infinity : nil, minHeight: Theme.pillCompact)
                .background(Theme.well, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Save current settings as a scene")
        .accessibilityLabel("Save current settings as a scene")
        .popover(isPresented: $draft.showingAdd, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Space.md) {
                Text("New scene").font(.hhHeadline)
                TextField("Commute, Focus, Calls…", text: $draft.newName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)
                    .onSubmit { commit() }
                HStack(spacing: Space.sm) {
                    Spacer()
                    Button("Cancel") { draft.showingAdd = false }
                        .buttonStyle(NeutralPillStyle(compact: true))
                    Button("Save") { commit() }
                        .buttonStyle(ProminentPillStyle(compact: true))
                        .disabled(draft.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(Space.lg)
        }
    }

    private func commit() {
        let trimmed = draft.newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.saveCurrentScene(named: trimmed)
        draft.showingAdd = false
    }
}

private struct SceneChip: View {
    let scene: HeadphoneScene
    let compact: Bool
    let onApply: () -> Void
    let onDelete: () -> Void

    @StateObject private var hover = HoverBox()

    var body: some View {
        Button(action: onApply) {
            HStack(spacing: Space.xs) {
                if let mode = scene.noiseMode {
                    Image(systemName: mode.symbol)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(scene.name)
                    .font(compact ? .hhCaption.weight(.medium) : .hhBody)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(.horizontal, Space.md)
            .frame(maxWidth: .infinity, minHeight: Theme.pillCompact)
            .background(hover.on ? Color.primary.opacity(0.14) : Theme.well, in: Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover.on = $0 }
        .help("Apply scene \(scene.name)")
        .accessibilityLabel("Apply scene \(scene.name)")
        .contextMenu {
            Button("Apply \(scene.name)", action: onApply)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}
#endif
