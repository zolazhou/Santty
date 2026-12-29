import AppKit
import SwiftUI

@MainActor
struct AgentsSettingsPane: View {
    @ObservedObject var store: NativeAgentSettingsStore = .shared
    @ObservedObject var gitStore: GitWritingSettingsStore = .shared
    @ObservedObject var herdrClient: HerdrCoreClient = .shared
    @Binding var detail: SettingsDetail?
    @State private var removingAdapter: InstalledManagedAdapter?
    @State private var removingCommand: CustomACPAgentConfig?

    @State private var bodyFontFamily: String? = NativeAgentFontSettings.bodyFontFamily
    @State private var codeFontFamily: String? = NativeAgentFontSettings.codeFontFamily
    @State private var baseFontSize = NativeAgentFontSettings.baseFontSize
    @State private var fontPanelTarget = FontPanelTarget()

    @State private var registryQuery = ""
    @State private var customName = ""
    @State private var customExecutable = ""
    @State private var customArgs = ""
    @State private var overrideDrafts: [String: String] = [:]
    @State private var installed: [NativeAgentProviderID: Bool] = [:]
    @State private var daemonInfo = SanttyAgentServiceRegistry.shared.lastDaemonInfo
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
            switch detail {
            case .builtIn:
                ForEach(NativeAgentProviderDescriptor.builtInDefaults, id: \.id) { descriptor in
                    Section { builtInRow(descriptor) }
                }
            case .adapters: adapters
            case .commands: commands
            case .skill: AgentSkillSettingsSection()
            case .composer: ComposerSettingsSection()
            case .git: gitWriting
            case .daemon: daemon
            default: overview
            }
        }
        .id(detail)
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

    private var daemonStatus: String {
        if let daemonInfo { return daemonInfo.isInProcess ? "In-process" : "Running" }
        return daemonError == nil ? "Not checked" : "Unavailable"
    }

    @ViewBuilder
    private var overview: some View {
        Section("Providers") {
            SettingsLink(page: .builtIn, detail: $detail, symbol: "sparkles",
                         value: String(NativeAgentProviderDescriptor.builtInDefaults.count))
            SettingsLink(page: .adapters, detail: $detail, symbol: "shippingbox",
                         value: "\(store.installedManagedAdapters.count) installed")
            SettingsLink(page: .commands, detail: $detail, symbol: "terminal", value: String(store.customAgents.count))
        }
        Section {
            LabeledContent("Body font") {
                HStack {
                    Text(bodyFontFamily ?? NativeAgentFontSettings.defaultBodyFontLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") {
                        let initialFont = NativeAgentFontResolver.bodyFont(
                            family: bodyFontFamily,
                            size: baseFontSize,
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
                                baseFontSize = NativeAgentFontSettings.clampedFontSize(selectedSize)
                                NativeAgentFontSettings.baseFontSize = baseFontSize
                            }
                        }
                    }
                }
            }
            .contextMenu { Button("Reset to Default") { NativeAgentFontSettings.resetBodyFontFamily() } }
            .settingsTarget("Body font")
            LabeledContent("Code font") {
                HStack {
                    Text(codeFontFamily ?? NativeAgentFontSettings.defaultCodeFontLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") {
                        let codeSize = AgentPaneTypography(baseFontSize: baseFontSize).codeFontSize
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
                }
            }
            .contextMenu { Button("Reset to Default") { NativeAgentFontSettings.resetCodeFontFamily() } }
            .settingsTarget("Code font")
            LabeledContent("Font size") {
                Stepper("\(Int(baseFontSize)) pt", value: $baseFontSize, in: NativeAgentFontSettings.fontSizeRange)
                    .monospacedDigit()
                    .onChange(of: baseFontSize) {
                        if baseFontSize != NativeAgentFontSettings.baseFontSize {
                            NativeAgentFontSettings.baseFontSize = baseFontSize
                        }
                    }
            }
            .contextMenu { Button("Reset to Default") { NativeAgentFontSettings.resetBaseFontSize() } }
            .settingsTarget("Font size")
        } header: {
            HStack {
                Text("Chat")
                Spacer()
                Button("Reset Fonts") {
                    NativeAgentFontSettings.resetBodyFontFamily()
                    NativeAgentFontSettings.resetCodeFontFamily()
                    NativeAgentFontSettings.resetBaseFontSize()
                }
            }
        }
        Section("Tools") {
            SettingsLink(page: .skill, detail: $detail, symbol: "wand.and.stars", value: AgentSkillSettingsSection.installedNames)
            SettingsLink(page: .composer, detail: $detail, symbol: "text.cursor")
            SettingsLink(page: .git, detail: $detail, symbol: "arrow.triangle.branch", value: gitStore.styleMode.displayName)
            SettingsLink(page: .daemon, detail: $detail, symbol: "server.rack", value: daemonStatus)
        }
    }

    @ViewBuilder
    private var gitWriting: some View {
        Section("Generator") {
            Picker("Writer CLI", selection: $gitStore.writerCLI) {
                ForEach(GitTextGeneratorCLI.allCases, id: \.self) { cli in
                    Text(cli.displayName).tag(cli)
                }
            }

            TextField("Model", text: $gitStore.modelOverride, prompt: Text("Use CLI default"))
        }
        Section("Commit Messages") {
            Picker("Writing style", selection: $gitStore.styleMode) {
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
        }
        Section("Pull Requests") {
            Toggle("Follow repository templates", isOn: $gitStore.followChangeRequestTemplates)

            Picker("Default Git action", selection: $gitStore.defaultAction) {
                ForEach(GitStackedAction.allCases, id: \.self) { action in
                    Text(action.displayTitle).tag(action)
                }
            }
        }
    }

    @ViewBuilder
    private var daemon: some View {
        Section("This Mac") {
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
                LabeledContent("Protocol version", value: "v\(daemonInfo.protocolVersion)")
                LabeledContent("Binary version", value: daemonInfo.binaryVersion)
            }
            HStack {
                Spacer()
                Button(isCheckingDaemon ? "Checking…" : "Check Daemon") {
                    Task { await refreshDaemonStatus() }
                }
                .disabled(isCheckingDaemon)
            }
        }
        if !herdrClient.machines.isEmpty {
            Section("Remote Machines") {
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
                                Text("Not checked")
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
        }
    }

    @ViewBuilder
    private var adapters: some View {
        Section("Installed") {
            if store.installedManagedAdapters.isEmpty {
                Text("No adapters installed")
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
                        Button("Uninstall…") { removingAdapter = adapter }
                    }
                }
            }
        }
        .alert("Uninstall \(removingAdapter?.name ?? "")?", isPresented: Binding(
            get: { removingAdapter != nil }, set: { if !$0 { removingAdapter = nil } }
        ), presenting: removingAdapter) { adapter in
            Button("Cancel", role: .cancel) {}
            Button("Uninstall", role: .destructive) {
                Task { await store.uninstallManagedAdapter(id: adapter.id) }
            }
        }
        Section {
            HStack {
                TextField("Search adapters", text: $registryQuery, prompt: Text("Search adapters"))
                    .labelsHidden()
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
                Text("Refresh to browse the ACP Registry.")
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
    }

    @ViewBuilder
    private var commands: some View {
        Section("Custom ACP Commands") {
            if store.customAgents.isEmpty {
                Text("No custom commands").foregroundStyle(.secondary)
            } else {
                ForEach(store.customAgents) { agent in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.name).fontWeight(.medium)
                            Text(([agent.executablePath] + agent.arguments).joined(separator: " "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove…") { removingCommand = agent }
                    }
                }
            }
        }
        .alert("Remove \(removingCommand?.name ?? "")?", isPresented: Binding(
            get: { removingCommand != nil }, set: { if !$0 { removingCommand = nil } }
        ), presenting: removingCommand) { agent in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { store.removeCustomAgent(id: agent.id) }
        }
        Section("New Command") {
            TextField("Display name", text: $customName, prompt: Text("OpenCode"))
            TextField("Executable", text: $customExecutable, prompt: Text("opencode"))
            TextField("Arguments", text: $customArgs, prompt: Text("Space-separated"))
            HStack {
                Spacer()
                Button("Cancel") {
                    customName = ""
                    customExecutable = ""
                    customArgs = ""
                }
                Button("Add Command", action: addCustomAgent)
                    .buttonStyle(.borderedProminent)
                    .disabled(customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || customExecutable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func syncFontSettings() {
        bodyFontFamily = NativeAgentFontSettings.bodyFontFamily
        codeFontFamily = NativeAgentFontSettings.codeFontFamily
        baseFontSize = NativeAgentFontSettings.baseFontSize
    }

    @ViewBuilder
    private func builtInRow(_ descriptor: NativeAgentProviderDescriptor) -> some View {
        let key = descriptor.id.rawValue
        let override = store.launchSpec(for: descriptor.id)?.executableOverridePath
        let binding = Binding<String>(
            get: { overrideDrafts[key] ?? store.executableOverride(for: descriptor.id) ?? "" },
            set: { newValue in
                overrideDrafts[key] = newValue
                store.setExecutableOverride(newValue, for: descriptor.id)
            }
        )
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if let icon = descriptor.brandIcon?.image(size: 24) { Image(nsImage: icon) }
                else { Image(systemName: "sparkles") }
                Text(descriptor.displayName)
                    .fontWeight(.medium)
                Spacer()
                if let found = installed[descriptor.id] {
                    Text(found ? "Installed" : "Not found")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(protocolBadge(for: descriptor.protocolKind))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            HStack {
                TextField(
                    "Executable",
                    text: binding,
                    prompt: Text("Automatic (\(descriptor.executableName))")
                )
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Executable for \(descriptor.displayName)")
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = false
                    if panel.runModal() == .OK, let url = panel.url { binding.wrappedValue = url.path }
                }
                if !binding.wrappedValue.isEmpty {
                    Button("Reset") { binding.wrappedValue = "" }
                }
            }
            if descriptor.id == .hermes {
                Text("Install hermes-acp on the agent host. Run hermes-acp --check to verify it or hermes-acp --setup to configure it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if descriptor.id == .claudeCode, installed[descriptor.id] == false, binding.wrappedValue.isEmpty {
                Button("Find Claude Agent in ACP Adapters…") {
                    registryQuery = key
                    detail = .adapters
                    Task { await store.refreshRegistry() }
                }
            }
        }
        .padding(.vertical, 2)
        .task(id: override) {
            let found = await Task.detached(priority: .utility) {
                (try? LoginShellEnvironment.resolveExecutable(named: descriptor.executableName, overridePath: override)) != nil
            }.value
            if !Task.isCancelled { installed[descriptor.id] = found }
        }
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
            if let icon = entry.brandIcon?.image(size: 24) { Image(nsImage: icon) }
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
