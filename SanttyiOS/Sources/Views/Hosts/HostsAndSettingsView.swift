import SanttyAgentClient
import SwiftUI

struct HostsAndSettingsView: View {
    @Environment(SanttyMobileAppStore.self) private var store
    @State private var showAddHost = false

    var body: some View {
        @Bindable var terminalSettings = store.terminalSettings

        NavigationStack {
            List {
                Section("Paired Hosts") {
                    if store.hosts.isEmpty {
                        ContentUnavailableView(
                            "No Hosts Connected",
                            systemImage: "desktopcomputer.trianglebadge.exclamationmark",
                            description: Text("Pair your Mac (LAN / Bonjour) or Linux machine (Tailscale) running santtyd.")
                        )
                    } else {
                        ForEach(store.hosts) { host in
                            hostRow(host)
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                store.removeHost(store.hosts[index].id)
                            }
                        }
                    }

                    Button {
                        showAddHost = true
                    } label: {
                        Label("Add Host (QR / LAN / Tailscale)", systemImage: "plus.circle.fill")
                    }
                }

                Section("Terminal Display") {
                    if let catalog = terminalSettings.catalog {
                        Picker("Theme", selection: $terminalSettings.themeName) {
                            ForEach(catalog.names, id: \.self) { name in
                                Text(name).tag(name)
                            }
                        }
                    }

                    Stepper(value: $terminalSettings.fontSize, in: 8...28, step: 1) {
                        HStack {
                            Text("Font Size")
                            Spacer()
                            Text("\(Int(terminalSettings.fontSize)) pt")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }

                    Picker("Rendering Engine", selection: $terminalSettings.renderingEngine) {
                        ForEach(TerminalSettings.RenderingEngine.allCases) { engine in
                            Text(engine.title).tag(engine)
                        }
                    }

                    Toggle(isOn: $terminalSettings.observeByDefault) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Observe Mode by Default")
                            Text("Attaches without shrinking your Mac terminal's column width until you tap Fit.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("About") {
                    LabeledContent("Protocol", value: "santtyd v\(SanttyDaemonVersion.protocolVersion)")
                    LabeledContent("Terminal Core", value: "Ghostty VT 1.0.0 + SwiftTerm")
                }
            }
            .navigationTitle("Hosts & Settings")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showAddHost = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showAddHost) {
                AddHostSheet()
            }
        }
    }

    @ViewBuilder
    private func hostRow(_ host: SavedMobileHost) -> some View {
        let controller = store.controllers[host.id]
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor(for: controller?.state))
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(host.name).font(.headline)
                    if store.selectedHostID == host.id {
                        Text("Active")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                    }
                }
                Text(host.displayAddress)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if let state = controller?.state, !state.isConnected {
                    Text(state.label)
                        .font(.caption)
                        .foregroundStyle(isError(state) ? .red : .secondary)
                        .lineLimit(2)
                } else if let herdr = controller?.herdrStatus {
                    Text(herdr.available ? "herdr-core: \(herdr.coreName ?? "ready") · \(controller?.terminals.count ?? 0) terminals" : "herdr-core unavailable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                if controller?.state.isConnected == true {
                    controller?.reconnect()
                } else {
                    controller?.connect()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            store.selectedHostID = host.id
            store.selectedTab = .workspaces
        }
    }

    private func statusColor(for state: HostConnectionController.ConnectionState?) -> Color {
        switch state {
        case .connected: .green
        case .connecting: .orange
        case .error: .red
        case .disconnected, nil: .secondary
        }
    }

    private func isError(_ state: HostConnectionController.ConnectionState) -> Bool {
        if case .error = state { return true }
        return false
    }
}
