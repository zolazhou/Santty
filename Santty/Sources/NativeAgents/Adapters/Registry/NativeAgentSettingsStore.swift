import Combine
import Foundation

struct NativeAgentModelSelection: Codable, Sendable, Equatable {
    let modelID: String
    let reasoningEffort: String?
}

/// Central `@MainActor` settings & catalog store for native agents, built-in path overrides,
/// managed ACP Registry adapters, and user-defined Custom ACP commands.
@MainActor
final class NativeAgentSettingsStore: ObservableObject {
    static let shared = NativeAgentSettingsStore()

    private let defaults: UserDefaults
    let installer: ManagedAdapterInstaller

    private let overridesKey = "nativeAgents.executableOverrides.v1"
    private let customAgentsKey = "nativeAgents.customACPAgents.v1"
    private let lastUsedProviderKey = "nativeAgents.lastUsedProviderID.v1"
    private let lastUsedModelsKey = "nativeAgents.lastUsedModelsByProvider.v1"
    private let lastUsedPermissionModeKey = "nativeAgents.lastUsedPermissionMode.v1"
    private let lastUsedPermissionModesKey = "nativeAgents.lastUsedPermissionModesByProvider.v1"
    private let cachedModelsKey = "nativeAgents.cachedModelsByProvider.v1"

    @Published private(set) var executableOverrides: [String: String] = [:]
    @Published private(set) var customAgents: [CustomACPAgentConfig] = []
    @Published private(set) var lastUsedProviderID: NativeAgentProviderID?
    @Published private(set) var lastUsedModelsByProvider: [String: NativeAgentModelSelection] = [:]
    @Published private(set) var lastUsedPermissionMode: NativeAgentPermissionMode?
    @Published private(set) var lastUsedPermissionModesByProvider: [String: NativeAgentPermissionMode] = [:]
    @Published private(set) var cachedModelsByProvider: [String: [NativeAgentModelInfo]] = [:]
    @Published private(set) var installedManagedAdapters: [InstalledManagedAdapter] = []
    @Published private(set) var registryEntries: [ACPRegistryEntry] = []
    @Published private(set) var isLoadingRegistry = false
    @Published private(set) var installingAdapterIDs: Set<String> = []
    @Published private(set) var lastErrorMessage: String?

    init(
        defaults: UserDefaults = .standard,
        installer: ManagedAdapterInstaller = ManagedAdapterInstaller()
    ) {
        self.defaults = defaults
        self.installer = installer
        loadPersistedSettings()
        Task { await refreshInstalledAdapters() }
    }

    private func loadPersistedSettings() {
        if let saved = defaults.dictionary(forKey: overridesKey) as? [String: String] {
            executableOverrides = saved
        }
        if let data = defaults.data(forKey: customAgentsKey),
           let decoded = try? JSONDecoder().decode([CustomACPAgentConfig].self, from: data) {
            customAgents = decoded
        }
        if let rawLastUsed = defaults.string(forKey: lastUsedProviderKey),
           !rawLastUsed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lastUsedProviderID = NativeAgentProviderID(rawValue: rawLastUsed)
        }
        if let data = defaults.data(forKey: lastUsedModelsKey),
           let decoded = try? JSONDecoder().decode([String: NativeAgentModelSelection].self, from: data) {
            lastUsedModelsByProvider = decoded
        }
        if let rawMode = defaults.string(forKey: lastUsedPermissionModeKey),
           let decodedMode = NativeAgentPermissionMode(rawValue: rawMode) {
            lastUsedPermissionMode = decodedMode
        }
        if let data = defaults.data(forKey: lastUsedPermissionModesKey),
           let decoded = try? JSONDecoder().decode([String: NativeAgentPermissionMode].self, from: data) {
            lastUsedPermissionModesByProvider = decoded
        }
        if let data = defaults.data(forKey: cachedModelsKey),
           let decoded = try? JSONDecoder().decode([String: [NativeAgentModelInfo]].self, from: data) {
            cachedModelsByProvider = decoded
        }
    }

    func recordLastUsedProvider(_ providerID: NativeAgentProviderID) {
        guard !providerID.rawValue.isEmpty else { return }
        lastUsedProviderID = providerID
        defaults.set(providerID.rawValue, forKey: lastUsedProviderKey)
    }

    func lastUsedModelSelection(for providerID: NativeAgentProviderID) -> NativeAgentModelSelection? {
        lastUsedModelsByProvider[providerID.rawValue]
    }

    func recordLastUsedModel(
        _ modelID: String,
        reasoningEffort: String?,
        for providerID: NativeAgentProviderID
    ) {
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerID.rawValue.isEmpty, !trimmedModel.isEmpty else { return }
        let trimmedEffort = reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEffort = (trimmedEffort?.isEmpty == false) ? trimmedEffort : nil
        lastUsedModelsByProvider[providerID.rawValue] = NativeAgentModelSelection(
            modelID: trimmedModel,
            reasoningEffort: normalizedEffort
        )
        persistLastUsedModels()
    }

    func lastUsedPermissionMode(for providerID: NativeAgentProviderID) -> NativeAgentPermissionMode? {
        lastUsedPermissionModesByProvider[providerID.rawValue]
    }

    func resolvedDefaultPermissionMode(for providerID: NativeAgentProviderID) -> NativeAgentPermissionMode {
        lastUsedPermissionModesByProvider[providerID.rawValue]
            ?? lastUsedPermissionMode
            ?? .ask
    }

    func recordLastUsedPermissionMode(
        _ mode: NativeAgentPermissionMode,
        for providerID: NativeAgentProviderID
    ) {
        lastUsedPermissionMode = mode
        defaults.set(mode.rawValue, forKey: lastUsedPermissionModeKey)
        guard !providerID.rawValue.isEmpty else { return }
        lastUsedPermissionModesByProvider[providerID.rawValue] = mode
        persistLastUsedPermissionModes()
    }

    func cachedModels(for providerID: NativeAgentProviderID) -> [NativeAgentModelInfo] {
        cachedModelsByProvider[providerID.rawValue] ?? []
    }

    func cacheModels(
        _ models: [NativeAgentModelInfo],
        for providerID: NativeAgentProviderID
    ) {
        guard !providerID.rawValue.isEmpty, !models.isEmpty else { return }
        guard cachedModelsByProvider[providerID.rawValue] != models else { return }
        cachedModelsByProvider[providerID.rawValue] = models
        persistCachedModels()
    }

    /// Returns the last used available agent, or the first available agent if none is recorded.
    func resolvedDefaultProviderID() -> NativeAgentProviderID {
        let descriptors = allAvailableDescriptors()
        if let lastUsedProviderID, descriptors.contains(where: { $0.id == lastUsedProviderID }) {
            return lastUsedProviderID
        }
        return descriptors.first?.id ?? .antigravity
    }

    func executableOverride(for providerID: NativeAgentProviderID) -> String? {
        executableOverrides[providerID.rawValue]
    }

    func setExecutableOverride(_ path: String?, for providerID: NativeAgentProviderID) {
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            executableOverrides[providerID.rawValue] = trimmed
        } else {
            executableOverrides.removeValue(forKey: providerID.rawValue)
        }
        defaults.set(executableOverrides, forKey: overridesKey)
    }

    func addCustomAgent(_ config: CustomACPAgentConfig) {
        customAgents.removeAll { $0.id == config.id }
        customAgents.append(config)
        persistCustomAgents()
    }

    func removeCustomAgent(id: String) {
        customAgents.removeAll { $0.id == id }
        persistCustomAgents()
        if lastUsedModelsByProvider.removeValue(forKey: id) != nil {
            persistLastUsedModels()
        }
        if lastUsedPermissionModesByProvider.removeValue(forKey: id) != nil {
            persistLastUsedPermissionModes()
        }
        if cachedModelsByProvider.removeValue(forKey: id) != nil {
            persistCachedModels()
        }
    }

    private func persistCustomAgents() {
        if let data = try? JSONEncoder().encode(customAgents) {
            defaults.set(data, forKey: customAgentsKey)
        }
    }

    private func persistLastUsedModels() {
        if let data = try? JSONEncoder().encode(lastUsedModelsByProvider) {
            defaults.set(data, forKey: lastUsedModelsKey)
        }
    }

    private func persistLastUsedPermissionModes() {
        if let data = try? JSONEncoder().encode(lastUsedPermissionModesByProvider) {
            defaults.set(data, forKey: lastUsedPermissionModesKey)
        }
    }

    private func persistCachedModels() {
        if let data = try? JSONEncoder().encode(cachedModelsByProvider) {
            defaults.set(data, forKey: cachedModelsKey)
        }
    }

    func refreshInstalledAdapters() async {
        let list = await installer.listInstalled()
        installedManagedAdapters = list
    }

    func refreshRegistry() async {
        guard !isLoadingRegistry else { return }
        isLoadingRegistry = true
        lastErrorMessage = nil
        defer { isLoadingRegistry = false }
        do {
            let catalog = try await installer.fetchRegistry()
            registryEntries = catalog.agents
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func installRegistryAdapter(_ entry: ACPRegistryEntry) async {
        guard !installingAdapterIDs.contains(entry.id) else { return }
        installingAdapterIDs.insert(entry.id)
        lastErrorMessage = nil
        defer { installingAdapterIDs.remove(entry.id) }
        do {
            _ = try await installer.install(entry)
            await refreshInstalledAdapters()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func uninstallManagedAdapter(id: String) async {
        lastErrorMessage = nil
        do {
            try await installer.uninstall(id: id)
            await refreshInstalledAdapters()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Complete ordered list shown in the keyboard Agent Picker when creating a new Agent Chat Pane:
    /// Built-in native agents (`Antigravity`, `Codex`, `pi`) + Installed Managed ACP Adapters + Custom ACP Agents.
    func allAvailableDescriptors() -> [NativeAgentProviderDescriptor] {
        var result = NativeAgentProviderDescriptor.builtInDefaults
        let existingIDs = Set(result.map(\.id))

        for managed in installedManagedAdapters {
            let id = NativeAgentProviderID(rawValue: managed.id)
            guard !existingIDs.contains(id) else { continue }
            result.append(NativeAgentProviderDescriptor(
                id: id,
                displayName: managed.name,
                brandIcon: brandIcon(forRegistryID: managed.id),
                executableName: managed.executablePath,
                defaultArguments: managed.arguments,
                protocolKind: .acp
            ))
        }

        for custom in customAgents {
            let id = NativeAgentProviderID(rawValue: custom.id)
            result.append(NativeAgentProviderDescriptor(
                id: id,
                displayName: custom.name,
                brandIcon: nil,
                executableName: custom.executablePath,
                defaultArguments: custom.arguments,
                protocolKind: .acp
            ))
        }
        return result
    }

    func descriptor(for providerID: NativeAgentProviderID) -> NativeAgentProviderDescriptor? {
        allAvailableDescriptors().first { $0.id == providerID }
            ?? NativeAgentProviderDescriptor.builtIn(for: providerID)
    }

    func makeAdapter(for providerID: NativeAgentProviderID) -> (any AgentProviderAdapter)? {
        let overridePath = executableOverride(for: providerID)
        switch providerID {
        case .antigravity:
            return ACPAdapter.localProcess(descriptor: .antigravity, executableOverridePath: overridePath)
        case .codex:
            return CodexAppServerAdapter.localProcess(executableOverridePath: overridePath)
        case .pi:
            return PiRPCAdapter.localProcess(executableOverridePath: overridePath)
        default:
            if let managed = installedManagedAdapters.first(where: { NativeAgentProviderID(rawValue: $0.id) == providerID }) {
                let descriptor = NativeAgentProviderDescriptor(
                    id: providerID,
                    displayName: managed.name,
                    brandIcon: brandIcon(forRegistryID: managed.id),
                    executableName: managed.executablePath,
                    defaultArguments: managed.arguments,
                    protocolKind: .acp
                )
                return ACPAdapter.localProcess(
                    descriptor: descriptor,
                    executableOverridePath: managed.executablePath,
                    extraEnvironment: managed.environment
                )
            }
            if let custom = customAgents.first(where: { NativeAgentProviderID(rawValue: $0.id) == providerID }) {
                let descriptor = NativeAgentProviderDescriptor(
                    id: providerID,
                    displayName: custom.name,
                    brandIcon: nil,
                    executableName: custom.executablePath,
                    defaultArguments: custom.arguments,
                    protocolKind: .acp
                )
                return ACPAdapter.localProcess(
                    descriptor: descriptor,
                    executableOverridePath: custom.executablePath.hasPrefix("/") ? custom.executablePath : nil
                )
            }
            return nil
        }
    }

    private func brandIcon(forRegistryID id: String) -> BrandIcon? {
        let lower = id.lowercased()
        if lower.contains("claude") { return .claudeCode }
        if lower.contains("codex") { return .codex }
        if lower.contains("opencode") || lower.contains("open-code") { return .opencode }
        if lower.contains("copilot") { return .copilot }
        if lower.contains("antigravity") { return .antigravity }
        if lower == "pi" || lower.hasPrefix("pi-") { return .pi }
        return nil
    }
}
