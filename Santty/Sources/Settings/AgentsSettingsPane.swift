import AppKit
import SwiftUI

@MainActor
struct AgentsSettingsPane: View {
    @ObservedObject var store: NativeAgentSettingsStore = .shared

    @State private var registryQuery = ""
    @State private var customName = ""
    @State private var customExecutable = ""
    @State private var customArgs = ""
    @State private var overrideDrafts: [String: String] = [:]

    private var filteredRegistry: [ACPRegistryEntry] {
        let trimmed = registryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return store.registryEntries }
        let lower = trimmed.lowercased()
        return store.registryEntries.filter { entry in
            entry.name.lowercased().contains(lower)
                || entry.id.lowercased().contains(lower)
                || (entry.description?.lowercased().contains(lower) == true)
        }
    }

    var body: some View {
        Form {
            Section {
                ForEach(NativeAgentProviderDescriptor.builtInDefaults, id: \.id) { descriptor in
                    builtInRow(descriptor)
                }
            } header: {
                Text("Built-in Native Agents")
            } footer: {
                Text("Leave path empty for automatic detection via login shell PATH. Built-in agents connect directly to your local CLI without external wrappers.")
            }

            Section {
                if store.installedManagedAdapters.isEmpty {
                    Text("No managed ACP adapters installed yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.installedManagedAdapters) { adapter in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(adapter.name)
                                    .fontWeight(.medium)
                                Text("\(adapter.id) · v\(adapter.version) · \(adapter.installKind == .binary ? "Binary" : "Isolated npm")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Uninstall", role: .destructive) {
                                Task { await store.uninstallManagedAdapter(id: adapter.id) }
                            }
                        }
                    }
                }
            } header: {
                Text("Installed ACP Adapters")
            } footer: {
                Text("Managed adapters are stored inside ~/Library/Application Support/Santty/agent-adapters/ and appear automatically when creating a new Agent Chat Pane.")
            }

            Section {
                HStack {
                    TextField("Search ACP Registry…", text: $registryQuery)
                        .textFieldStyle(.roundedBorder)
                    Button("Refresh") {
                        Task { await store.refreshRegistry() }
                    }
                    .disabled(store.isLoadingRegistry)
                    if store.isLoadingRegistry {
                        ProgressView().controlSize(.small)
                    }
                }

                if let error = store.lastErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                if store.registryEntries.isEmpty && !store.isLoadingRegistry {
                    Text("Click Refresh to browse adapters from the official ACP Registry (Claude Code, OpenCode, Gemini CLI, Copilot CLI, and more).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredRegistry.prefix(25)) { entry in
                        registryRow(entry)
                    }
                }
            } header: {
                Text("ACP Registry")
            }

            Section {
                if !store.customAgents.isEmpty {
                    ForEach(store.customAgents) { agent in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(agent.name).fontWeight(.medium)
                                Text(([agent.executablePath] + agent.arguments).joined(separator: " "))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Remove", role: .destructive) {
                                store.removeCustomAgent(id: agent.id)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    TextField("Display Name", text: $customName, prompt: Text("e.g. OpenCode"))
                        .textFieldStyle(.roundedBorder)
                    TextField("Executable", text: $customExecutable, prompt: Text("e.g. opencode or /opt/homebrew/bin/opencode"))
                        .textFieldStyle(.roundedBorder)
                    TextField("Arguments (space-separated)", text: $customArgs, prompt: Text("e.g. acp"))
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Spacer()
                        Button("Add Custom ACP Agent") {
                            addCustomAgent()
                        }
                        .disabled(
                            customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || customExecutable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Custom ACP Commands")
            } footer: {
                Text("Register any local ACP-compatible CLI directly (for example: `opencode acp`, `copilot --acp --stdio`, `gemini --acp`).")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            for descriptor in NativeAgentProviderDescriptor.builtInDefaults {
                overrideDrafts[descriptor.id.rawValue] = store.executableOverride(for: descriptor.id) ?? ""
            }
            Task { await store.refreshInstalledAdapters() }
        }
    }

    @ViewBuilder
    private func builtInRow(_ descriptor: NativeAgentProviderDescriptor) -> some View {
        let key = descriptor.id.rawValue
        let binding = Binding<String>(
            get: { overrideDrafts[key] ?? store.executableOverride(for: descriptor.id) ?? "" },
            set: { newValue in
                overrideDrafts[key] = newValue
                store.setExecutableOverride(newValue, for: descriptor.id)
            }
        )
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(descriptor.displayName)
                    .fontWeight(.medium)
                Spacer()
                Text(protocolBadge(for: descriptor.protocolKind))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            HStack {
                TextField(
                    "\(descriptor.executableName) Path",
                    text: binding,
                    prompt: Text("Automatic (\(descriptor.executableName))")
                )
                .textFieldStyle(.roundedBorder)
                if !binding.wrappedValue.isEmpty {
                    Button("Auto") { binding.wrappedValue = "" }
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func registryRow(_ entry: ACPRegistryEntry) -> some View {
        let isInstalled = store.installedManagedAdapters.contains { $0.id == entry.id }
        let isInstalling = store.installingAdapterIDs.contains(entry.id)
        let channelLabel: String = {
            switch entry.distribution.preferredChannel() {
            case .binary: return "Binary"
            case .npx: return "npm"
            case .uvx: return "uvx"
            case nil: return "Unsupported"
            }
        }()

        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.name).fontWeight(.medium)
                    Text("v\(entry.version) · \(channelLabel)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let desc = entry.description, !desc.isEmpty {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            if isInstalling {
                ProgressView().controlSize(.small)
            } else if isInstalled {
                Text("Installed")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Button("Install") {
                    Task { await store.installRegistryAdapter(entry) }
                }
                .disabled(entry.distribution.preferredChannel() == nil)
            }
        }
        .padding(.vertical, 2)
    }

    private func addCustomAgent() {
        let name = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        let exec = customExecutable.trimmingCharacters(in: .whitespacesAndNewlines)
        let args = customArgs.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !name.isEmpty, !exec.isEmpty else { return }
        store.addCustomAgent(CustomACPAgentConfig(name: name, executablePath: exec, arguments: args))
        customName = ""
        customExecutable = ""
        customArgs = ""
    }

    private func protocolBadge(for kind: NativeAgentProtocolKind) -> String {
        switch kind {
        case .acp: "ACP"
        case .codexAppServer: "App Server"
        case .piRPC: "RPC"
        }
    }
}
