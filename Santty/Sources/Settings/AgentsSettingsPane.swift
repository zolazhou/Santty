import AppKit
import SwiftUI

@MainActor
struct AgentsSettingsPane: View {
    @ObservedObject var store: NativeAgentSettingsStore = .shared
    @ObservedObject var gitStore: GitWritingSettingsStore = .shared
    @ObservedObject var herdrClient: HerdrCoreClient = .shared

    @State private var bodyFontFamily: String? = NativeAgentFontSettings.bodyFontFamily
    @State private var codeFontFamily: String? = NativeAgentFontSettings.codeFontFamily
    @State private var baseFontSize: Double = Double(NativeAgentFontSettings.baseFontSize)
    @State private var fontPanelTarget = FontPanelTarget()

    @State private var registryQuery = ""
    @State private var customName = ""
    @State private var customExecutable = ""
    @State private var customArgs = ""
    @State private var overrideDrafts: [String: String] = [:]
    @State private var daemonInfo: AgentDaemonInfo?
    @State private var daemonError: String?
    @State private var isCheckingDaemon = false
    @State private var remoteDaemonInfos: [String: AgentDaemonInfo] = [:]
    @State private var remoteDaemonErrors: [String: String] = [:]
    @State private var remoteProvidersByID: [String: [AgentProviderAvailability]] = [:]
    @State private var checkingRemoteIDs: Set<String> = []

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
                LabeledContent("Body Font") {
                    HStack {
                        Text(bodyFontFamily ?? NativeAgentFontSettings.defaultBodyFontLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button("Choose...") {
                            let initialFont = NativeAgentFontResolver.bodyFont(
                                family: bodyFontFamily,
                                size: CGFloat(baseFontSize),
                                weight: .regular
                            )
                            fontPanelTarget.showFontPanel(initialFont: initialFont) { selectedFont in
                                let nextFamily = NativeAgentFontSettings.normalizedFontFamily(
                                    selectedFont.familyName ?? selectedFont.fontName
                                )
                                bodyFontFamily = nextFamily
                                NativeAgentFontSettings.bodyFontFamily = nextFamily

                                let selectedSize = selectedFont.pointSize.rounded()
                                if abs(selectedSize - baseFontSize) >= 0.5 {
                                    baseFontSize = Double(NativeAgentFontSettings.clampedFontSize(selectedSize))
                                    NativeAgentFontSettings.baseFontSize = CGFloat(baseFontSize)
                                }
                            }
                        }

                        Button("Reset") {
                            NativeAgentFontSettings.resetBodyFontFamily()
                            bodyFontFamily = NativeAgentFontSettings.bodyFontFamily
                        }
                    }
                }

                LabeledContent("Code Font") {
                    HStack {
                        Text(codeFontFamily ?? NativeAgentFontSettings.defaultCodeFontLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button("Choose...") {
                            let codeSize = AgentPaneTypography(baseFontSize: CGFloat(baseFontSize)).codeFontSize
                            let initialFont = NativeAgentFontResolver.codeFont(
                                family: codeFontFamily,
                                size: codeSize,
                                weight: .regular
                            )
                            fontPanelTarget.showFontPanel(initialFont: initialFont) { selectedFont in
                                let nextFamily = NativeAgentFontSettings.normalizedFontFamily(
                                    selectedFont.familyName ?? selectedFont.fontName
                                )
                                codeFontFamily = nextFamily
                                NativeAgentFontSettings.codeFontFamily = nextFamily
                            }
                        }

                        Button("Reset") {
                            NativeAgentFontSettings.resetCodeFontFamily()
                            codeFontFamily = NativeAgentFontSettings.codeFontFamily
                        }
                    }
                }

                LabeledContent("Font Size") {
                    HStack {
                        Slider(
                            value: Binding(
                                get: { baseFontSize },
                                set: { newValue in
                                    let rounded = newValue.rounded()
                                    baseFontSize = rounded
                                    NativeAgentFontSettings.baseFontSize = CGFloat(rounded)
                                }
                            ),
                            in: Double(NativeAgentFontSettings.fontSizeRange.lowerBound)...Double(
                                NativeAgentFontSettings.fontSizeRange.upperBound
                            ),
                            step: 1
                        )

                        Text("\(Int(baseFontSize)) pt")
                            .monospacedDigit()
                            .frame(width: 48, alignment: .trailing)

                        Button("Reset") {
                            NativeAgentFontSettings.resetBaseFontSize()
                            baseFontSize = Double(NativeAgentFontSettings.baseFontSize)
                        }
                    }
                }
            } header: {
                Text("Fonts")
            } footer: {
                Text("Applies immediately to all Native Agent panes. Per-pane zoom (⌘+, ⌘−, ⌘0) scales relative to the base font size.")
            }

            Section {
                Picker("Writer CLI", selection: $gitStore.writerCLI) {
                    ForEach(GitTextGeneratorCLI.allCases, id: \.self) { cli in
                        Text(cli.displayName).tag(cli)
                    }
                }

                TextField("Model Override (optional)", text: $gitStore.modelOverride, prompt: Text("Use CLI default"))

                Picker("Writing Style", selection: $gitStore.styleMode) {
                    ForEach(GitWritingStyleMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                if gitStore.styleMode == .custom {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Custom Instructions")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $gitStore.customInstructions)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 72, maxHeight: 140)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                            )
                    }
                }

                Toggle("Follow Repository PR Templates", isOn: $gitStore.followChangeRequestTemplates)

                Picker("Default Action", selection: $gitStore.defaultAction) {
                    ForEach(GitStackedAction.allCases, id: \.self) { action in
                        Text(action.displayTitle).tag(action)
                    }
                }
            } header: {
                Text("Git & Commit Writing")
            } footer: {
                Text("Reuses installed CLIs (claude, codex, or pi) in tool-disabled structured JSON mode to draft commit messages, branch names, and PR descriptions on local and remote hosts.")
            }

            Section {
                LabeledContent("Status") {
                    if let daemonInfo {
                        Text(daemonInfo.isInProcess ? "In-Process Fallback" : "Running (PID \(daemonInfo.pid))")
                            .foregroundStyle(daemonInfo.isInProcess ? Color.secondary : Color.green)
                    } else if let daemonError {
                        Text(daemonError)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    } else {
                        Text("Not connected yet")
                            .foregroundStyle(.secondary)
                    }
                }
                if let daemonInfo {
                    LabeledContent("Active Sessions") {
                        Text("\(daemonInfo.activeSessionCount) (\(daemonInfo.runningTurnCount) running)")
                            .monospacedDigit()
                    }
                    LabeledContent("Protocol / Version") {
                        Text("v\(daemonInfo.protocolVersion) · \(daemonInfo.binaryVersion)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Spacer()
                    Button(isCheckingDaemon ? "Checking…" : "Check Daemon") {
                        Task { await refreshDaemonStatus() }
                    }
                    .disabled(isCheckingDaemon)
                }

                if !herdrClient.machines.isEmpty {
                    Divider()
                    ForEach(herdrClient.machines, id: \.id) { machine in
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(machine.name) (\(machine.destination))")
                                    .fontWeight(.medium)
                                if let info = remoteDaemonInfos[machine.id] {
                                    Text("Running (PID \(info.pid)) · \(info.activeSessionCount) sessions (\(info.runningTurnCount) running) · v\(info.binaryVersion)")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                    if let providers = remoteProvidersByID[machine.id] {
                                        let installed = providers.filter(\.installed).map(\.displayName)
                                        Text(installed.isEmpty ? "Installed agents: none found on PATH" : "Installed agents: \(installed.joined(separator: ", "))")
                                            .font(.caption)
                                            .foregroundStyle(installed.isEmpty ? .orange : .secondary)
                                    }
                                } else if let err = remoteDaemonErrors[machine.id] {
                                    Text(err)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                        .lineLimit(2)
                                } else {
                                    Text("Remote Linux santtyd over SSH (`~/.santty/bin/santtyd`)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button(checkingRemoteIDs.contains(machine.id) ? "Checking…" : "Check") {
                                Task { await refreshRemoteDaemonStatus(for: machine) }
                            }
                            .disabled(checkingRemoteIDs.contains(machine.id))
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("Background Daemon (santtyd)")
            } footer: {
                Text("santtyd keeps Native Agent sessions running across window closes, Santty restarts, and remote Linux SSH disconnects. Deploy static Linux binaries with `Scripts/build-santtyd-linux.sh` and `Scripts/deploy-santtyd-linux.sh <host>`.")
            }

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
                Text("Managed adapters are stored inside ~/.santty/adapters/ and appear automatically when creating a new Agent Chat Pane.")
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
            syncFontSettings()
            for descriptor in NativeAgentProviderDescriptor.builtInDefaults {
                overrideDrafts[descriptor.id.rawValue] = store.executableOverride(for: descriptor.id) ?? ""
            }
            Task { await store.refreshInstalledAdapters() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NativeAgentFontSettings.didChangeNotification)) { _ in
            syncFontSettings()
        }
    }

    private func syncFontSettings() {
        bodyFontFamily = NativeAgentFontSettings.bodyFontFamily
        codeFontFamily = NativeAgentFontSettings.codeFontFamily
        baseFontSize = Double(NativeAgentFontSettings.baseFontSize)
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

    private func refreshDaemonStatus() async {
        guard !isCheckingDaemon else { return }
        isCheckingDaemon = true
        defer { isCheckingDaemon = false }
        let registry = SanttyAgentServiceRegistry.shared
        if let info = await registry.refreshDaemonStatus() {
            daemonInfo = info
            daemonError = nil
        } else {
            daemonInfo = nil
            daemonError = registry.lastDaemonError ?? "Daemon unavailable"
        }
    }

    private func refreshRemoteDaemonStatus(for machine: HerdrMachine) async {
        guard !checkingRemoteIDs.contains(machine.id) else { return }
        checkingRemoteIDs.insert(machine.id)
        defer { checkingRemoteIDs.remove(machine.id) }
        let registry = SanttyAgentServiceRegistry.shared
        if let info = await registry.refreshRemoteDaemonStatus(for: machine) {
            remoteDaemonInfos[machine.id] = info
            remoteDaemonErrors.removeValue(forKey: machine.id)
            if let providers = registry.cachedRemoteProviders(for: machine.id) {
                remoteProvidersByID[machine.id] = providers
            }
        } else {
            remoteDaemonInfos.removeValue(forKey: machine.id)
            remoteDaemonErrors[machine.id] = registry.remoteDaemonErrors[machine.id] ?? "Remote daemon unavailable"
        }
    }
}
