import SanttyAgentClient
import SwiftUI

enum MobileInboxRoute: Hashable {
    case terminal(hostID: UUID, binding: MobileWorkspaceHerdrBinding, title: String, breadcrumb: String)
    case agentThread(
        hostID: UUID,
        threadID: UUID,
        providerID: String?,
        workingDirectory: String?,
        title: String,
        breadcrumb: String
    )
}

struct MobileInboxView: View {
    @Environment(SanttyMobileAppStore.self) private var store
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var compactPath: [MobileInboxRoute] = []
    @State private var selectedRoute: MobileInboxRoute?
    @State private var selectedItemID: String?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    /// When `true` (e.g. embedded inside a workspace `.agents` pane that already lives in a `NavigationStack`),
    /// renders the list directly without nesting a second `NavigationStack`.
    var embeddedInNavigationStack = false

    private var layoutMode: MobileLayoutMode {
        MobileLayoutMode.resolve(horizontalSizeClass: horizontalSizeClass)
    }

    private var isRegularLayout: Bool {
        layoutMode == .regular
    }

    private var hidesBottomTabBar: Bool {
        guard !embeddedInNavigationStack, store.selectedTab == .inbox else { return false }
        if isRegularLayout {
            return columnVisibility == .detailOnly
        }
        return !compactPath.isEmpty
    }

    var body: some View {
        Group {
            if embeddedInNavigationStack {
                inboxContent
                    .navigationTitle("Inbox")
            } else if isRegularLayout {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    inboxContent
                        .navigationTitle("Inbox")
                        .navigationBarTitleDisplayMode(.inline)
                        .navigationSplitViewColumnWidth(
                            min: MobileLayoutMode.sidebarMinWidth,
                            ideal: MobileLayoutMode.sidebarIdealWidth,
                            max: MobileLayoutMode.sidebarMaxWidth
                        )
                } detail: {
                    NavigationStack {
                        if let route = selectedRoute {
                            destinationView(for: route)
                        } else {
                            emptySelectionView
                        }
                    }
                }
                .navigationSplitViewStyle(.balanced)
                .mobileUnifiedCanvasBackground()
                .hidesBottomTabBar(hidesBottomTabBar)
            } else {
                NavigationStack(path: $compactPath) {
                    inboxContent
                        .navigationTitle("Inbox")
                        .navigationDestination(for: MobileInboxRoute.self) { route in
                            destinationView(for: route)
                        }
                }
                .hidesBottomTabBar(hidesBottomTabBar)
            }
        }
        .onChange(of: horizontalSizeClass) { _, nextSizeClass in
            guard !embeddedInNavigationStack else { return }
            switch MobileLayoutMode.resolve(horizontalSizeClass: nextSizeClass) {
            case .regular:
                if let active = MobileInboxSplitNavigationState.splitCompactPath(compactPath) {
                    selectedRoute = active
                }
                compactPath.removeAll()
            case .compact:
                if compactPath.isEmpty {
                    compactPath = MobileInboxSplitNavigationState.mergeRegularSelection(selectedRoute)
                }
            }
        }
    }

    private var emptySelectionView: some View {
        ContentUnavailableView(
            "Select a Session",
            systemImage: "tray",
            description: Text("Choose a Native Agent or terminal from Inbox to inspect and interact side by side.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .mobileUnifiedCanvasBackground()
    }

    private var inboxContent: some View {
        Group {
            let items = store.unifiedInboxItems
            if items.isEmpty {
                ContentUnavailableView(
                    "All Quiet",
                    systemImage: "tray",
                    description: Text("Active NativeAgents, pending approvals, and OSC 7501 terminal agents across your connected hosts appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .mobileUnifiedCanvasBackground()
            } else {
                List {
                    let attention = items.filter { $0.priority == .needsAttention }
                    let running = items.filter { $0.priority == .running }
                    let recent = items.filter { $0.priority == .recent }

                    if !attention.isEmpty {
                        Section("Needs Attention") {
                            ForEach(attention) { item in inboxRow(item) }
                        }
                    }
                    if !running.isEmpty {
                        Section("Running") {
                            ForEach(running) { item in inboxRow(item) }
                        }
                    }
                    if !recent.isEmpty {
                        Section("Idle & Completed") {
                            ForEach(recent) { item in inboxRow(item) }
                        }
                    }
                }
                .mobileUnifiedListSurface()
            }
        }
        .refreshable {
            store.reconnectAllOnForeground()
        }
    }

    private func inboxRow(_ item: MobileInboxItem) -> some View {
        let isSelected = isRegularLayout && selectedItemID == item.id
        return Button {
            openInboxItem(item)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.isTerminalAgent ? "terminal.fill" : "sparkles")
                    .font(.title3)
                    .foregroundStyle(badgeColor(for: item.priority))
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Text(item.hostName)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                Text(item.badgeText)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(badgeColor(for: item.priority).opacity(0.18), in: Capsule())
                    .foregroundStyle(badgeColor(for: item.priority))
            }
            .padding(.vertical, 2)
        }
        .listRowBackground(isSelected ? MobileSurfaceStyle.selectedCardBackground : MobileSurfaceStyle.cardBackground)
    }

    private func openInboxItem(_ item: MobileInboxItem) {
        if embeddedInNavigationStack {
            store.openTarget(item.target)
            return
        }

        let route: MobileInboxRoute
        switch item.target {
        case let .terminal(hostID, binding, title):
            store.selectedHostID = hostID
            let breadcrumb = workspaceBreadcrumb(hostID: hostID, herdrBinding: binding) ?? item.hostName
            route = .terminal(
                hostID: hostID,
                binding: binding,
                title: title,
                breadcrumb: breadcrumb
            )

        case let .agentThread(hostID, threadID, providerID, workingDirectory):
            store.selectedHostID = hostID
            route = resolveAgentDestination(
                hostID: hostID,
                threadID: threadID,
                providerID: providerID,
                workingDirectory: workingDirectory,
                fallbackTitle: item.title,
                fallbackHostName: item.hostName
            )
        }

        selectedItemID = item.id
        selectedRoute = route
        if !isRegularLayout {
            compactPath.append(route)
        }
    }

    @ViewBuilder
    private func destinationView(for route: MobileInboxRoute) -> some View {
        switch route {
        case let .terminal(hostID, binding, title, breadcrumb):
            if let controller = store.controllers[hostID] {
                MobileTerminalPaneView(
                    hostController: controller,
                    binding: binding,
                    title: title,
                    breadcrumb: breadcrumb,
                    observeByDefault: store.terminalSettings.observeByDefault
                )
                .id("inbox-term:\(hostID.uuidString):\(binding.routedAddress)")
            } else {
                ContentUnavailableView("Host Not Found", systemImage: "server.rack")
            }

        case let .agentThread(hostID, threadID, providerID, workingDirectory, title, breadcrumb):
            if let controller = store.controllers[hostID] {
                MobileAgentPaneView(
                    hostController: controller,
                    threadID: threadID,
                    providerID: NativeAgentProviderID(rawValue: providerID ?? "codex"),
                    workingDirectory: workingDirectory ?? "~",
                    displayTitle: title,
                    breadcrumb: breadcrumb,
                    onClosed: {
                        if selectedRoute == route {
                            selectedRoute = nil
                            selectedItemID = nil
                        }
                        if compactPath.last == route { compactPath.removeLast() }
                    }
                )
                .id("inbox-agent:\(hostID.uuidString):\(threadID.uuidString)")
            } else {
                ContentUnavailableView("Host Not Found", systemImage: "server.rack")
            }
        }
    }

    private func workspaceBreadcrumb(
        hostID: UUID,
        herdrBinding: MobileWorkspaceHerdrBinding
    ) -> String? {
        guard let controller = store.controllers[hostID] else { return nil }
        for ws in controller.workspaceSnapshot.workspaces {
            for tab in ws.tabs {
                if tab.panes.contains(where: { $0.herdr?.routedAddress == herdrBinding.routedAddress }) {
                    return "\(ws.name) · \(tab.title)"
                }
            }
        }
        return nil
    }

    private func resolveAgentDestination(
        hostID: UUID,
        threadID: UUID,
        providerID: String?,
        workingDirectory: String?,
        fallbackTitle: String,
        fallbackHostName: String
    ) -> MobileInboxRoute {
        if let controller = store.controllers[hostID] {
            for ws in controller.workspaceSnapshot.workspaces {
                for tab in ws.tabs {
                    if let pane = tab.panes.first(where: { $0.agentSession?.threadID == threadID }) {
                        let resolvedHostID: UUID
                        if let remoteCoreID = ws.remoteCoreID,
                           let directHost = store.directController(
                               forRemoteCoreID: remoteCoreID,
                               remoteName: ws.remoteCoreName
                           ) {
                            resolvedHostID = directHost.id
                        } else {
                            resolvedHostID = hostID
                        }
                        return .agentThread(
                            hostID: resolvedHostID,
                            threadID: threadID,
                            providerID: pane.agentSession?.providerID ?? providerID,
                            workingDirectory: pane.cwd ?? workingDirectory,
                            title: pane.displayTitle,
                            breadcrumb: "\(ws.name) · \(tab.title)"
                        )
                    }
                }
            }
        }
        return .agentThread(
            hostID: hostID,
            threadID: threadID,
            providerID: providerID,
            workingDirectory: workingDirectory,
            title: fallbackTitle,
            breadcrumb: fallbackHostName
        )
    }

    private func badgeColor(for priority: MobileInboxItem.Priority) -> Color {
        switch priority {
        case .needsAttention: .orange
        case .running: .blue
        case .recent: .secondary
        }
    }
}
