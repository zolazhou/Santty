import SanttyAgentClient
import SwiftUI

/// Screen 02: Shows all tabs of a selected Workspace vertically, each rendered
/// as a real split-pane layout thumbnail with a blue focus border.
struct WorkspaceTabsView: View {
    let hostController: HostConnectionController
    let workspaceID: UUID
    let onSelectPane: (MobileWorkspaceItem, MobileWorkspaceTab, MobileWorkspacePane) -> Void
    let onOpenNewTerminal: () -> Void
    let onOpenNewAgent: () -> Void
    let onBrowseAllPanes: () -> Void

    private var workspace: MobileWorkspaceItem? {
        hostController.workspaceSnapshot.workspaces.first { $0.id == workspaceID }
    }

    var body: some View {
        Group {
            if let workspace {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if workspace.tabs.isEmpty {
                            ContentUnavailableView(
                                "No Tabs",
                                systemImage: "rectangle.stack",
                                description: Text("This workspace currently has no open tabs.")
                            )
                            .padding(.top, 40)
                        } else {
                            ForEach(workspace.tabs) { tab in
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(tab.title)
                                            .font(.title3.bold())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(MobileSystemPresentation.paneCountLabel(tab.panes.count))
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }

                                    TabLayoutThumbnailView(
                                        tab: tab,
                                        hostController: hostController
                                    ) { pane in
                                        onSelectPane(workspace, tab, pane)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
                .background(Color(.systemGroupedBackground))
            } else {
                ContentUnavailableView(
                    "Workspace Unavailable",
                    systemImage: "folder.badge.questionmark",
                    description: Text("This workspace is no longer present on \(hostController.host.name).")
                )
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(workspace?.name ?? "Workspace")
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(hostController.state.isConnected ? Color.green : (hostController.state == .connecting ? Color.orange : Color.red))
                            .frame(width: 6, height: 6)
                        Text(hostController.host.name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        onOpenNewTerminal()
                    } label: {
                        Label("New Terminal", systemImage: "apple.terminal")
                    }
                    Button {
                        onOpenNewAgent()
                    } label: {
                        Label("New Agent Thread", systemImage: "sparkles")
                    }
                    Divider()
                    Button {
                        onBrowseAllPanes()
                    } label: {
                        Label("All Terminals & Threads", systemImage: "list.bullet")
                    }
                    Button {
                        hostController.reconnect()
                    } label: {
                        Label("Reconnect Host", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Workspace Options")
            }
        }
    }
}
