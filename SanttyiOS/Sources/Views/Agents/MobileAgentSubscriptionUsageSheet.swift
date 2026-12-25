import SanttyAgentClient
import SwiftUI

/// Subscription quota details sheet matching macOS `AgentSubscriptionUsageView`.
struct MobileAgentSubscriptionUsageSheet: View {
    let usage: AgentSubscriptionUsage
    let onRefresh: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isRefreshing = false

    private var sheetTitle: String {
        if let plan = usage.plan, !plan.isEmpty {
            let formatted = plan.replacingOccurrences(of: "_", with: " ").capitalized
            return "Quota · \(formatted)"
        }
        return "Remaining Quota"
    }

    var body: some View {
        NavigationStack {
            List {
                if usage.windows.isEmpty {
                    Section {
                        Text("No active quota windows reported.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        ForEach(Array(usage.windows.enumerated()), id: \.offset) { _, window in
                            MobileSubscriptionUsageWindowRow(window: window)
                        }
                    }
                }

                Section {
                    LabeledContent(
                        "Updated",
                        value: usage.checkedAt.formatted(date: .abbreviated, time: .standard)
                    )
                }
            }
            .navigationTitle(sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        guard !isRefreshing else { return }
                        isRefreshing = true
                        Task {
                            await onRefresh()
                            isRefreshing = false
                        }
                    } label: {
                        if isRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(isRefreshing)
                    .accessibilityLabel("Refresh remaining quota")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                await onRefresh()
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct MobileSubscriptionUsageWindowRow: View {
    let window: AgentSubscriptionUsage.Window

    private var remainingPercent: Double {
        max(0, min(100, 100 - window.usedPercent))
    }

    private var usedFraction: Double {
        max(0, min(1, window.usedPercent / 100))
    }

    private var remainingFraction: Double {
        max(0, min(1, remainingPercent / 100))
    }

    private var remainingPercentText: String {
        if remainingPercent > 0 && remainingPercent < 1 { return "<1%" }
        if remainingPercent < 100 && remainingPercent > 99 { return ">99%" }
        return "\(Int(remainingPercent.rounded()))%"
    }

    private var accentColor: Color {
        if usedFraction >= 0.85 { return .red }
        if usedFraction >= 0.70 { return .orange }
        return .primary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(window.pool) · \(window.label)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(remainingPercentText)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(accentColor)
            }

            ProgressView(value: remainingFraction)
                .tint(usedFraction >= 0.85 ? .red : (usedFraction >= 0.70 ? .orange : .accentColor))

            if let resetsAt = window.resetsAt {
                Text("Resets \(resetsAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
