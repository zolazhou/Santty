import SanttyAgentClient
import SwiftUI

struct AgentThreadsSheet: View {
    let hostController: HostConnectionController
    let allowsCreation: Bool
    let onSelectThread: (AgentThreadSummary) -> Void
    let onCreateThread: (NativeAgentProviderID, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var threads: [AgentThreadSummary] = []
    @State private var isLoading = false
    @State private var selectedProvider: NativeAgentProviderID = .codex
    @State private var newCwd: String

    init(
        hostController: HostConnectionController,
        workingDirectory: String,
        allowsCreation: Bool,
        onSelectThread: @escaping (AgentThreadSummary) -> Void,
        onCreateThread: @escaping (NativeAgentProviderID, String) -> Void
    ) {
        self.hostController = hostController
        self.allowsCreation = allowsCreation
        self.onSelectThread = onSelectThread
        self.onCreateThread = onCreateThread
        self._newCwd = State(initialValue: workingDirectory.isEmpty ? "~" : workingDirectory)
    }

    var body: some View {
        NavigationStack {
            List {
                if allowsCreation {
                    Section("New Agent Session") {
                        Picker("Provider", selection: $selectedProvider) {
                            let providers = hostController.availableProviders.filter(\.installed)
                            if providers.isEmpty {
                                Text("Codex").tag(NativeAgentProviderID.codex)
                                Text("Claude Code").tag(NativeAgentProviderID.claudeCode)
                                Text("Antigravity").tag(NativeAgentProviderID.antigravity)
                                Text("Pi").tag(NativeAgentProviderID.pi)
                            } else {
                                ForEach(providers, id: \.providerID) { p in
                                    Text(p.displayName).tag(p.providerID)
                                }
                            }
                        }
                        TextField("Working Directory", text: $newCwd)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                        Button {
                            onCreateThread(selectedProvider, newCwd)
                            dismiss()
                        } label: {
                            Label("Start New Thread", systemImage: "plus.bubble.fill")
                        }
                    }
                }

                Section("Saved Threads") {
                    if isLoading {
                        ProgressView()
                    } else if threads.isEmpty {
                        Text("No matching threads.").foregroundStyle(.secondary)
                    } else {
                        ForEach(threads) { thread in
                            Button {
                                onSelectThread(thread)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(thread.title.isEmpty ? "Untitled Thread" : thread.title)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        Text(thread.activeProviderID.rawValue)
                                            .font(.caption2.weight(.semibold))
                                        Text("·")
                                        Text((thread.workingDirectory as NSString).lastPathComponent)
                                            .font(.caption2)
                                        Spacer()
                                        Text(thread.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                            .font(.caption2)
                                    }
                                    .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search threads…")
            .navigationTitle("Agent Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task(id: query) {
                await reload()
            }
        }
    }

    private func reload() async {
        guard let client = hostController.client else { return }
        isLoading = true
        defer { isLoading = false }
        threads = (try? await client.listThreads(
            workingDirectory: nil,
            includeAllDirectories: true,
            query: query
        )) ?? []
    }
}
