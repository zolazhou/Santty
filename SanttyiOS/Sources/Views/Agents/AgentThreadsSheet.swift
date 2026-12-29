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
        let installed = hostController.availableProviders.filter(\.installed)
        if !installed.contains(where: { $0.providerID == .codex }), let first = installed.first {
            _selectedProvider = State(initialValue: first.providerID)
        }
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
                            let providers = hostController.availableProviders
                            if providers.isEmpty {
                                ForEach(NativeAgentProviderDescriptor.builtInDefaults, id: \.id) { provider in
                                    Text(provider.displayName).tag(provider.id)
                                }
                            } else {
                                ForEach(providers, id: \.providerID) { p in
                                    Text(p.installed ? p.displayName : "\(p.displayName) · Not installed").tag(p.providerID)
                                }
                            }
                        }
                        let missing = hostController.availableProviders.first { $0.providerID == selectedProvider && !$0.installed }
                        if let missing {
                            Text(missing.unavailableReason(on: hostController.host.name)).font(.caption)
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
                        .disabled(missing != nil)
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
                                        Text(NativeAgentProviderDescriptor.builtIn(for: thread.activeProviderID)?.displayName ?? thread.activeProviderID.rawValue)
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
