import SanttyAgentClient
import SwiftUI

enum WorkspaceRoute: Hashable {
    case workspaceTabs(hostID: UUID, workspaceID: UUID)
    case hostAllPanes(hostID: UUID)
    case workspacePane(hostID: UUID, workspaceID: UUID, tabID: UUID, paneID: UUID)
    case directTerminal(hostID: UUID, binding: MobileWorkspaceHerdrBinding, title: String, subtitle: String)
    case directAgent(hostID: UUID, threadID: UUID, providerID: String?, workingDirectory: String?, title: String?, subtitle: String)

    var hidesBottomTabBar: Bool {
        switch self {
        case .workspacePane, .directTerminal, .directAgent:
            true
        case .workspaceTabs, .hostAllPanes:
            false
        }
    }
}

/// Screen 01: Workspaces root grouped by paired Host, with live connection
/// status dots, inline Reconnect for offline hosts, and `+ Add Host` sheet.
struct WorkspacesRootView: View {
    @Environment(SanttyMobileAppStore.self) private var store

    @State private var path: [WorkspaceRoute] = []
    @State private var showAddHost = false
    @State private var newTerminalHostID: UUID?
    @State private var newAgentHostID: UUID?

    private var hidesBottomTabBar: Bool {
        store.selectedTab == .workspaces && (path.last?.hidesBottomTabBar == true)
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.hosts.isEmpty {
                    emptyHostsView
                } else {
                    hostsWorkspacesList
                }
            }
            .navigationTitle("Workspaces")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAddHost = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                            Text("Add Host")
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }
            }
            .navigationDestination(for: WorkspaceRoute.self) { route in
                destinationView(for: route)
            }
            .sheet(isPresented: $showAddHost) {
                AddHostSheet()
            }
            .sheet(isPresented: Binding(
                get: { newTerminalHostID != nil },
                set: { if !$0 { newTerminalHostID = nil } }
            )) {
                if let hostID = newTerminalHostID, let controller = store.controllers[hostID] {
                    NewMobileTerminalSheet(hostController: controller) { terminal in
                        let binding = MobileWorkspaceHerdrBinding(
                            coreID: terminal.coreID,
                            address: terminal.address,
                            remote: terminal.remote
                        )
                        path.append(
                            .directTerminal(
                                hostID: controller.id,
                                binding: binding,
                                title: terminal.title.isEmpty ? terminal.address : terminal.title,
                                subtitle: controller.host.name
                            )
                        )
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { newAgentHostID != nil },
                set: { if !$0 { newAgentHostID = nil } }
            )) {
                if let hostID = newAgentHostID, let controller = store.controllers[hostID] {
                    AgentThreadsSheet(
                        hostController: controller,
                        workingDirectory: "~",
                        onSelectThread: { summary in
                            path.append(
                                .directAgent(
                                    hostID: controller.id,
                                    threadID: summary.id,
                                    providerID: summary.activeProviderID.rawValue,
                                    workingDirectory: summary.workingDirectory,
                                    title: summary.title.isEmpty ? summary.activeProviderID.rawValue.capitalized : summary.title,
                                    subtitle: controller.host.name
                                )
                            )
                        },
                        onCreateThread: { providerID, cwd in
                            path.append(
                                .directAgent(
                                    hostID: controller.id,
                                    threadID: UUID(),
                                    providerID: providerID.rawValue,
                                    workingDirectory: cwd,
                                    title: providerID.rawValue.capitalized,
                                    subtitle: controller.host.name
                                )
                            )
                        }
                    )
                }
            }
            .onChange(of: store.pendingNavigationTarget) { _, target in
                guard let target else { return }
                handlePendingTarget(target)
                store.pendingNavigationTarget = nil
            }
            .onAppear {
                if let target = store.pendingNavigationTarget {
                    handlePendingTarget(target)
                    store.pendingNavigationTarget = nil
                }
            }
        }
        .hidesBottomTabBar(hidesBottomTabBar)
    }

    private var emptyHostsView: some View {
        ContentUnavailableView {
            Label("No Hosts Paired", systemImage: "square.grid.2x2")
        } description: {
            Text("Connect to your Mac (LAN / Bonjour) or Linux host (Tailscale) running santtyd to browse Workspaces, Terminals, and NativeAgents.")
        } actions: {
            Button {
                showAddHost = true
            } label: {
                Label("Add Host", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
        }
    }

    private var hostsWorkspacesList: some View {
        List {
            ForEach(store.hosts) { host in
                if let controller = store.controllers[host.id] {
                    hostSection(host: host, controller: controller)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            store.reconnectAllOnForeground()
        }
    }

    @ViewBuilder
    private func hostSection(host: SavedMobileHost, controller: HostConnectionController) -> some View {
        Section {
            switch controller.state {
            case .connected:
                if controller.workspaceSnapshot.available && !controller.workspaceSnapshot.workspaces.isEmpty {
                    ForEach(Array(controller.workspaceSnapshot.workspaces.enumerated()), id: \.element.id) { index, workspace in
                        NavigationLink(
                            value: WorkspaceRoute.workspaceTabs(hostID: host.id, workspaceID: workspace.id)
                        ) {
                            HStack(spacing: 12) {
                                Image(systemName: workspace.isSidebar ? "sidebar.left" : (workspace.remoteCoreID != nil ? "folder.fill.badge.gearshape" : "folder.fill"))
                                    .font(.title3)
                                    .foregroundStyle(MobileSystemPresentation.workspaceColor(for: workspace, index: index))
                                    .frame(width: 26)
                                Text(workspace.name)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text(MobileSystemPresentation.tabCountLabel(workspace.tabs.count))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                } else {
                    NavigationLink(value: WorkspaceRoute.hostAllPanes(hostID: host.id)) {
                        HStack(spacing: 12) {
                            Image(systemName: "apple.terminal")
                                .font(.title3)
                                .foregroundStyle(.blue)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Terminals & Agents")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("\(controller.terminals.count) terminals · \(controller.runtimeSessions.count) active agents")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 3)
                    }
                }

            case .connecting:
                HStack(spacing: 10) {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text("Connecting…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 6)

            case .disconnected, .error:
                Button {
                    controller.connect()
                } label: {
                    HStack(spacing: 8) {
                        Spacer()
                        Image(systemName: "arrow.clockwise")
                            .font(.body.weight(.semibold))
                        Text("Reconnect")
                            .font(.body.weight(.semibold))
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }
                .tint(.accentColor)
            }
        } header: {
            HStack(spacing: 8) {
                Image(systemName: MobileSystemPresentation.hostSymbol(for: host.name))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(host.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                HStack(spacing: 6) {
                    Text(statusShortText(for: controller.state))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Circle()
                        .fill(statusDotColor(for: controller.state))
                        .frame(width: 8, height: 8)
                }
            }
            .textCase(nil)
            .padding(.bottom, 4)
        } footer: {
            if case let .error(message) = controller.state, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private func statusShortText(for state: HostConnectionController.ConnectionState) -> String {
        switch state {
        case .connected: "Connected"
        case .connecting: "Connecting"
        case .disconnected, .error: "Offline"
        }
    }

    private func statusDotColor(for state: HostConnectionController.ConnectionState) -> Color {
        switch state {
        case .connected: .green
        case .connecting: .orange
        case .disconnected, .error: .red
        }
    }

    // MARK: - Navigation Destinations

    @ViewBuilder
    private func destinationView(for route: WorkspaceRoute) -> some View {
        switch route {
        case let .workspaceTabs(hostID, workspaceID):
            if let controller = store.controllers[hostID] {
                WorkspaceTabsView(
                    hostController: controller,
                    workspaceID: workspaceID,
                    onSelectPane: { workspace, tab, pane in
                        store.selectedHostID = hostID
                        path.append(
                            .workspacePane(
                                hostID: hostID,
                                workspaceID: workspace.id,
                                tabID: tab.id,
                                paneID: pane.id
                            )
                        )
                    },
                    onOpenNewTerminal: { newTerminalHostID = hostID },
                    onOpenNewAgent: { newAgentHostID = hostID },
                    onBrowseAllPanes: { path.append(.hostAllPanes(hostID: hostID)) }
                )
            } else {
                ContentUnavailableView("Host Not Found", systemImage: "server.rack")
            }

        case let .hostAllPanes(hostID):
            if let controller = store.controllers[hostID] {
                HostAllPanesView(
                    hostController: controller,
                    onOpenTerminal: { terminal in
                        let binding = MobileWorkspaceHerdrBinding(
                            coreID: terminal.coreID,
                            address: terminal.address,
                            remote: terminal.remote
                        )
                        path.append(
                            .directTerminal(
                                hostID: hostID,
                                binding: binding,
                                title: terminal.title.isEmpty ? terminal.address : terminal.title,
                                subtitle: controller.host.name
                            )
                        )
                    },
                    onOpenAgent: { session in
                        path.append(
                            .directAgent(
                                hostID: hostID,
                                threadID: session.threadID,
                                providerID: session.providerID.rawValue,
                                workingDirectory: session.workingDirectory,
                                title: session.title.isEmpty ? session.providerDisplayName : session.title,
                                subtitle: controller.host.name
                            )
                        )
                    },
                    onNewTerminal: { newTerminalHostID = hostID },
                    onNewAgent: { newAgentHostID = hostID }
                )
            } else {
                ContentUnavailableView("Host Not Found", systemImage: "server.rack")
            }

        case let .workspacePane(hostID, workspaceID, tabID, paneID):
            if let controller = store.controllers[hostID],
               let workspace = controller.workspaceSnapshot.workspaces.first(where: { $0.id == workspaceID }),
               let tab = workspace.tabs.first(where: { $0.id == tabID }),
               let pane = tab.panes.first(where: { $0.id == paneID }) {
                renderWorkspacePane(
                    pane,
                    workspace: workspace,
                    tab: tab,
                    controller: controller
                )
            } else {
                ContentUnavailableView(
                    "Pane Closed",
                    systemImage: "rectangle.slash",
                    description: Text("This pane is no longer in the workspace.")
                )
            }

        case let .directTerminal(hostID, binding, title, subtitle):
            if let controller = store.controllers[hostID] {
                MobileTerminalPaneView(
                    hostController: controller,
                    binding: binding,
                    title: title,
                    breadcrumb: subtitle,
                    observeByDefault: store.terminalSettings.observeByDefault
                )
                .id("direct-term:\(hostID.uuidString):\(binding.routedAddress)")
            } else {
                ContentUnavailableView("Host Not Found", systemImage: "server.rack")
            }

        case let .directAgent(hostID, threadID, providerID, workingDirectory, title, subtitle):
            if let controller = store.controllers[hostID] {
                MobileAgentPaneView(
                    hostController: controller,
                    threadID: threadID,
                    providerID: NativeAgentProviderID(rawValue: providerID ?? "codex"),
                    workingDirectory: workingDirectory ?? "~",
                    displayTitle: title,
                    breadcrumb: subtitle
                )
                .id("direct-agent:\(hostID.uuidString):\(threadID.uuidString)")
            } else {
                ContentUnavailableView("Host Not Found", systemImage: "server.rack")
            }
        }
    }

    @ViewBuilder
    private func renderWorkspacePane(
        _ pane: MobileWorkspacePane,
        workspace: MobileWorkspaceItem,
        tab: MobileWorkspaceTab,
        controller: HostConnectionController
    ) -> some View {
        let breadcrumb = "\(workspace.name) · \(tab.title)"
        switch pane.kind {
        case .herdrTerminal:
            if let binding = pane.herdr {
                MobileTerminalPaneView(
                    hostController: controller,
                    binding: binding,
                    title: pane.displayTitle,
                    breadcrumb: breadcrumb,
                    observeByDefault: store.terminalSettings.observeByDefault
                )
                .id("ws-term:\(controller.id.uuidString):\(pane.id.uuidString):\(binding.routedAddress)")
            } else {
                ContentUnavailableView(
                    "Terminal Not Attached",
                    systemImage: "apple.terminal",
                    description: Text("This terminal pane does not have a saved herdr-core binding yet.")
                )
                .navigationTitle(pane.displayTitle)
            }

        case .agentSession:
            let sessionMeta = pane.agentSession
            let provider = NativeAgentProviderID(rawValue: sessionMeta?.providerID ?? "codex")
            let threadID = sessionMeta?.threadID ?? pane.id
            let cwd = pane.cwd ?? "~"
            if let remoteCoreID = workspace.remoteCoreID {
                if let directHost = store.directController(
                    forRemoteCoreID: remoteCoreID,
                    remoteName: workspace.remoteCoreName
                ) {
                    MobileAgentPaneView(
                        hostController: directHost,
                        threadID: threadID,
                        providerID: provider,
                        workingDirectory: cwd,
                        displayTitle: pane.displayTitle,
                        breadcrumb: breadcrumb
                    )
                    .id("ws-remote-agent:\(directHost.id.uuidString):\(threadID.uuidString)")
                } else {
                    ContentUnavailableView {
                        Label("Linux Host Not Paired", systemImage: "network.slash")
                    } description: {
                        Text("This agent runs on \(workspace.remoteCoreName ?? remoteCoreID). Add that Linux host directly via Tailscale to open its agent panes.")
                    } actions: {
                        Button("Add Linux Host") {
                            showAddHost = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .navigationTitle(pane.displayTitle)
                }
            } else {
                MobileAgentPaneView(
                    hostController: controller,
                    threadID: threadID,
                    providerID: provider,
                    workingDirectory: cwd,
                    displayTitle: pane.displayTitle,
                    breadcrumb: breadcrumb
                )
                .id("ws-agent:\(controller.id.uuidString):\(threadID.uuidString)")
            }

        case .localTerminal:
            ContentUnavailableView {
                Label("Desktop-Only Local Terminal", systemImage: "laptopcomputer")
            } description: {
                Text("“\(pane.displayTitle)” runs locally inside macOS Santty and is not hosted by herdr-core. Use a Herdr Workspace for terminals shared with iOS.")
            } actions: {
                Button("New Herdr Terminal") {
                    newTerminalHostID = controller.id
                }
                .buttonStyle(.bordered)
            }
            .navigationTitle(pane.displayTitle)

        case .agents:
            MobileInboxView()

        case .browser:
            ContentUnavailableView {
                Label(pane.displayTitle, systemImage: "globe")
            } description: {
                Text(pane.browserURL ?? "No URL saved.")
            } actions: {
                if let raw = pane.browserURL, let url = URL(string: raw) {
                    Link("Open in Safari", destination: url)
                        .buttonStyle(.borderedProminent)
                }
            }
            .navigationTitle(pane.displayTitle)

        case .workspaces:
            HostAllPanesView(
                hostController: controller,
                onOpenTerminal: { terminal in
                    let binding = MobileWorkspaceHerdrBinding(
                        coreID: terminal.coreID,
                        address: terminal.address,
                        remote: terminal.remote
                    )
                    path.append(
                        .directTerminal(
                            hostID: controller.id,
                            binding: binding,
                            title: terminal.title.isEmpty ? terminal.address : terminal.title,
                            subtitle: controller.host.name
                        )
                    )
                },
                onOpenAgent: { session in
                    path.append(
                        .directAgent(
                            hostID: controller.id,
                            threadID: session.threadID,
                            providerID: session.providerID.rawValue,
                            workingDirectory: session.workingDirectory,
                            title: session.title.isEmpty ? session.providerDisplayName : session.title,
                            subtitle: controller.host.name
                        )
                    )
                },
                onNewTerminal: { newTerminalHostID = controller.id },
                onNewAgent: { newAgentHostID = controller.id }
            )
        }
    }

    private func handlePendingTarget(_ target: MobileNavigationTarget) {
        switch target {
        case let .terminal(hostID, binding, title):
            let hostName = store.controllers[hostID]?.host.name ?? "Host"
            if let match = findWorkspaceMatch(hostID: hostID, herdrBinding: binding) {
                path = [
                    .workspaceTabs(hostID: hostID, workspaceID: match.workspace.id),
                    .workspacePane(hostID: hostID, workspaceID: match.workspace.id, tabID: match.tab.id, paneID: match.pane.id),
                ]
            } else {
                path = [.directTerminal(hostID: hostID, binding: binding, title: title, subtitle: hostName)]
            }

        case let .agentThread(hostID, threadID, providerID, workingDirectory):
            let hostName = store.controllers[hostID]?.host.name ?? "Host"
            if let match = findWorkspaceMatch(hostID: hostID, threadID: threadID) {
                path = [
                    .workspaceTabs(hostID: hostID, workspaceID: match.workspace.id),
                    .workspacePane(hostID: hostID, workspaceID: match.workspace.id, tabID: match.tab.id, paneID: match.pane.id),
                ]
            } else {
                path = [
                    .directAgent(
                        hostID: hostID,
                        threadID: threadID,
                        providerID: providerID,
                        workingDirectory: workingDirectory,
                        title: nil,
                        subtitle: hostName
                    )
                ]
            }
        }
    }

    private func findWorkspaceMatch(
        hostID: UUID,
        herdrBinding: MobileWorkspaceHerdrBinding
    ) -> (workspace: MobileWorkspaceItem, tab: MobileWorkspaceTab, pane: MobileWorkspacePane)? {
        guard let controller = store.controllers[hostID] else { return nil }
        for ws in controller.workspaceSnapshot.workspaces {
            for tab in ws.tabs {
                if let pane = tab.panes.first(where: { $0.herdr?.routedAddress == herdrBinding.routedAddress }) {
                    return (ws, tab, pane)
                }
            }
        }
        return nil
    }

    private func findWorkspaceMatch(
        hostID: UUID,
        threadID: UUID
    ) -> (workspace: MobileWorkspaceItem, tab: MobileWorkspaceTab, pane: MobileWorkspacePane)? {
        guard let controller = store.controllers[hostID] else { return nil }
        for ws in controller.workspaceSnapshot.workspaces {
            for tab in ws.tabs {
                if let pane = tab.panes.first(where: { $0.agentSession?.threadID == threadID }) {
                    return (ws, tab, pane)
                }
            }
        }
        return nil
    }
}

/// Fallback browser for Linux hosts without `workspace.json` or when exploring all terminals/threads.
private struct HostAllPanesView: View {
    let hostController: HostConnectionController
    let onOpenTerminal: (HerdrBridgeTerminal) -> Void
    let onOpenAgent: (AgentRuntimeSessionSummary) -> Void
    let onNewTerminal: () -> Void
    let onNewAgent: () -> Void

    var body: some View {
        List {
            Section("Live Herdr Terminals") {
                if hostController.terminals.isEmpty {
                    Text(hostController.herdrStatus?.available == false
                         ? (hostController.herdrStatus?.error ?? "herdr-core is not available on this host.")
                         : "No live terminals.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(hostController.terminals) { terminal in
                        Button {
                            onOpenTerminal(terminal)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "apple.terminal")
                                    .foregroundStyle(terminal.isLive ? .green : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(terminal.title.isEmpty ? terminal.routedAddress : terminal.title)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(terminal.routedAddress) · \(terminal.cwd)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text("\(terminal.cols)×\(terminal.rows)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Button(action: onNewTerminal) {
                    Label("New Terminal", systemImage: "plus.circle")
                }
            }

            Section("Active NativeAgent Sessions") {
                if hostController.runtimeSessions.isEmpty {
                    Text("No active agent sessions.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(hostController.runtimeSessions) { session in
                        Button {
                            onOpenAgent(session)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(session.hasPendingApproval ? .orange : .purple)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(session.title.isEmpty ? session.providerDisplayName : session.title)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(session.providerDisplayName) · \(session.workingDirectory)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if session.hasPendingApproval {
                                    Text("Approval")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.2), in: Capsule())
                                        .foregroundStyle(.orange)
                                } else if session.isBusy {
                                    ProgressView().controlSize(.mini)
                                }
                            }
                        }
                    }
                }
                Button(action: onNewAgent) {
                    Label("Browse or Start Agent Thread", systemImage: "plus.bubble")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(hostController.host.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NewMobileTerminalSheet: View {
    let hostController: HostConnectionController
    let onCreated: (HerdrBridgeTerminal) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var workingDirectory = ""
    @State private var selectedRemoteCoreID = ""
    @State private var isCreating = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if !hostController.machines.isEmpty {
                    Section("Target Machine") {
                        Picker("Machine", selection: $selectedRemoteCoreID) {
                            Text("\(hostController.host.name) (Local)").tag("")
                            ForEach(hostController.machines) { machine in
                                Text("\(machine.name) (\(machine.state))").tag(machine.id)
                            }
                        }
                    }
                }

                Section("Working Directory") {
                    TextField("Leave empty for home directory", text: $workingDirectory)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).font(.footnote).foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task { await create() }
                    } label: {
                        HStack {
                            Spacer()
                            Text(isCreating ? "Creating…" : "Create Terminal").font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(isCreating)
                }
            }
            .navigationTitle("New Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func create() async {
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }
        do {
            let cwd = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            let remote = selectedRemoteCoreID.isEmpty ? nil : selectedRemoteCoreID
            let created = try await hostController.createTerminal(
                workingDirectory: cwd.isEmpty ? nil : cwd,
                remoteCoreID: remote
            )
            onCreated(created)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
