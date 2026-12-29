#if os(macOS)
import SwiftUI
import AnyPodsCore

/// Observable helper holding inline two-step forget confirmation (avoids `@State` macro on this toolchain).
private final class ForgetConfirmBox: ObservableObject {
    @Published var pendingDeviceID: String?
}

/// Generic capability-gated Multipoint management view.
struct MultipointView: View {
    @Environment(HeadphoneStore.self) private var store
    @StateObject private var forgetBox = ForgetConfirmBox()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                if let mp = store.deviceControls.multipointState {
                    Card(padding: Space.lg) {
                        VStack(alignment: .leading, spacing: Space.md) {
                            HStack(spacing: Space.sm) {
                                TileTitle(
                                    text: "Multipoint",
                                    trailing: mp.maxConnected.map { "Up to \($0) devices" }
                                )
                                WriteStateBadge(state: store.deviceControls.multipointWriteState)
                            }

                            SwitchRow(
                                title: "Connect to two devices at once",
                                detail: "Stay paired to your Mac and phone simultaneously and switch playback between them.",
                                isOn: Binding(
                                    get: { mp.enabled },
                                    set: { store.setMultipointEnabled($0) }
                                )
                            )
                        }
                    }

                    Card(padding: Space.lg) {
                        VStack(alignment: .leading, spacing: Space.md) {
                            TileTitle(text: "Paired devices", trailing: "\(mp.devices.count)")

                            if mp.devices.isEmpty {
                                Text("No paired host devices were reported by this headset.")
                                    .font(.hhCaption)
                                    .foregroundStyle(.secondary)
                            } else {
                                VStack(spacing: Space.sm) {
                                    ForEach(Array(mp.devices.enumerated()), id: \.element.id) { index, host in
                                        if index > 0 { Divider().opacity(0.45) }
                                        MultipointHostRow(
                                            host: host,
                                            actions: store.deviceControls.capabilities?.multipointActions ?? [],
                                            confirmingForget: forgetBox.pendingDeviceID == host.id,
                                            onRequestForget: { forgetBox.pendingDeviceID = host.id },
                                            onCancelForget: { forgetBox.pendingDeviceID = nil },
                                            onConfirmForget: {
                                                forgetBox.pendingDeviceID = nil
                                                store.performMultipoint(.forget, on: host)
                                            }
                                        )
                                    }
                                }
                                .groupSurface(vertical: Space.sm)
                            }
                        }
                    }
                } else {
                    Card(padding: Space.lg) {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            TileTitle(text: "Multipoint")
                            Text("This headset did not report multipoint management.")
                                .font(.hhCaption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.bottom, Space.sm)
        }
        .scrollIndicators(.hidden)
    }
}

private struct MultipointHostRow: View {
    @Environment(HeadphoneStore.self) private var store
    let host: MultipointDevice
    let actions: Set<MultipointAction>
    let confirmingForget: Bool
    let onRequestForget: () -> Void
    let onCancelForget: () -> Void
    let onConfirmForget: () -> Void

    private var statusText: String {
        if host.isCurrentSource { return "Active audio source" }
        return host.connected ? "Connected" : "Paired"
    }

    var body: some View {
        HStack(spacing: Space.md) {
            Image(systemName: host.connected ? "laptopcomputer.and.iphone" : "desktopcomputer")
                .font(.hhBody)
                .foregroundStyle(host.isCurrentSource ? Color.primary : Color.secondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(host.name).font(.hhBody).lineLimit(1)
                Text(statusText).font(.hhMicro).foregroundStyle(.secondary)
            }

            Spacer(minLength: Space.md)

            if confirmingForget {
                HStack(spacing: Space.xs) {
                    Button("Cancel", action: onCancelForget)
                        .buttonStyle(NeutralPillStyle(compact: true))
                    Button("Confirm forget", action: onConfirmForget)
                        .buttonStyle(ProminentPillStyle(compact: true))
                }
            } else {
                HStack(spacing: Space.xs) {
                    if host.connected {
                        if !host.isCurrentSource, actions.contains(.switchSource) {
                            Button { store.performMultipoint(.switchSource, on: host) } label: { Text("Use").frame(minWidth: 40) }
                                .buttonStyle(ProminentPillStyle(compact: true))
                        }
                        // One width for the row's main action, so Connect and Disconnect line up down the list.
                        if actions.contains(.disconnect) {
                            Button { store.performMultipoint(.disconnect, on: host) } label: { Text("Disconnect").frame(minWidth: 64) }
                                .buttonStyle(NeutralPillStyle(compact: true))
                        }
                    } else if actions.contains(.connect) {
                        Button { store.performMultipoint(.connect, on: host) } label: { Text("Connect").frame(minWidth: 64) }
                            .buttonStyle(NeutralPillStyle(compact: true))
                    }

                    if actions.contains(.forget) {
                        Button("Forget", action: onRequestForget)
                            .buttonStyle(QuietButtonStyle())
                            .font(.hhMicro)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Forget \(host.name)")
                    }
                }
            }
        }
        .frame(minHeight: Theme.pill)
    }
}
#endif
