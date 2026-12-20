import SwiftUI

struct MobileInboxView: View {
    @Environment(SanttyMobileAppStore.self) private var store

    var body: some View {
        NavigationStack {
            Group {
                let items = store.unifiedInboxItems
                if items.isEmpty {
                    ContentUnavailableView(
                        "All Quiet",
                        systemImage: "tray",
                        description: Text("Active NativeAgents, pending approvals, and OSC 7501 terminal agents across your connected hosts appear here.")
                    )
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
                }
            }
            .navigationTitle("Inbox")
            .refreshable {
                store.reconnectAllOnForeground()
            }
        }
    }

    private func inboxRow(_ item: MobileInboxItem) -> some View {
        Button {
            store.openTarget(item.target)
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
    }

    private func badgeColor(for priority: MobileInboxItem.Priority) -> Color {
        switch priority {
        case .needsAttention: .orange
        case .running: .blue
        case .recent: .secondary
        }
    }
}
