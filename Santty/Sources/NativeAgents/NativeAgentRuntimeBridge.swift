@_exported import SanttyAgentClient
import Foundation

extension NativeAgentProviderDescriptor {
    var brandIcon: BrandIcon? {
        guard let brandIconID else { return nil }
        switch brandIconID.lowercased() {
        case "antigravity": return .antigravity
        case "codex": return .codex
        case "pi": return .pi
        case "claudecode", "claude": return .claudeCode
        case "opencode": return .opencode
        case "hermes": return .hermes
        case "freehand": return .freehand
        case "copilot": return .copilot
        default: return nil
        }
    }

    init(
        id: NativeAgentProviderID,
        displayName: String,
        brandIcon: BrandIcon?,
        executableName: String,
        defaultArguments: [String],
        protocolKind: NativeAgentProtocolKind
    ) {
        let iconID: String? = switch brandIcon {
        case .antigravity: "antigravity"
        case .codex: "codex"
        case .pi: "pi"
        case .claudeCode: "claudecode"
        case .opencode: "opencode"
        case .hermes: "hermes"
        case .freehand: "freehand"
        case .copilot: "copilot"
        case .herdr: "herdr"
        case nil: nil
        }
        self.init(
            id: id,
            displayName: displayName,
            brandIconID: iconID,
            executableName: executableName,
            defaultArguments: defaultArguments,
            protocolKind: protocolKind
        )
    }
}

extension NativeAgentSettingsStore {
    /// Builds a portable `AgentProviderLaunchSpec` for `santtyd`.
    /// When `isRemote == true`, local macOS executable overrides, Mac-local managed adapter paths,
    /// and the local `SANTTY_CONTROL_SOCKET` are strictly excluded so remote Linux hosts resolve
    /// executables cleanly in their own environment.
    func launchSpec(for providerID: NativeAgentProviderID, isRemote: Bool = false) -> AgentProviderLaunchSpec? {
        var extraEnv: [String: String] = [:]
        if !isRemote {
            // A long-lived santtyd may have inherited another terminal's identity.
            extraEnv["TERM_PROGRAM"] = "Santty"
            extraEnv["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            if CLIControlServer.isEnabled {
                extraEnv["SANTTY_CONTROL_SOCKET"] = CLITransport.socketPath
            }
        }
        let overridePath = isRemote ? nil : executableOverride(for: providerID)
        let managed = installedManagedAdapters.first { NativeAgentProviderID(rawValue: $0.id) == providerID }
        let builtIn = AgentProviderLaunchSpec.builtIn(
            for: providerID,
            executableOverridePath: overridePath,
            extraEnvironment: extraEnv
        )
        if let builtIn, isRemote || overridePath != nil || managed == nil || builtIn.protocolKind != .acp {
            return builtIn
        }
        if let managed {
            if isRemote {
                let remoteBinaryName = (managed.executablePath as NSString).lastPathComponent
                return AgentProviderLaunchSpec(
                    providerID: providerID,
                    displayName: builtIn?.displayName ?? managed.name,
                    protocolKind: .acp,
                    executableName: remoteBinaryName.isEmpty ? providerID.rawValue : remoteBinaryName,
                    defaultArguments: managed.arguments,
                    executableOverridePath: nil,
                    extraEnvironment: [:]
                )
            }
            var mergedEnv = managed.environment
            for (k, v) in extraEnv where k != "SANTTY_CONTROL_SOCKET" || mergedEnv[k]?.isEmpty != false {
                mergedEnv[k] = v
            }
            return AgentProviderLaunchSpec(
                providerID: providerID,
                displayName: builtIn?.displayName ?? managed.name,
                protocolKind: .acp,
                executableName: managed.executablePath,
                defaultArguments: managed.arguments,
                executableOverridePath: managed.executablePath,
                extraEnvironment: mergedEnv
            )
        }
        if let custom = customAgents.first(where: { NativeAgentProviderID(rawValue: $0.id) == providerID }) {
            if isRemote {
                let remoteBinaryName = custom.executablePath.hasPrefix("/")
                    ? (custom.executablePath as NSString).lastPathComponent
                    : custom.executablePath
                return AgentProviderLaunchSpec(
                    providerID: providerID,
                    displayName: custom.name,
                    protocolKind: .acp,
                    executableName: remoteBinaryName,
                    defaultArguments: custom.arguments,
                    executableOverridePath: nil,
                    extraEnvironment: [:]
                )
            }
            return AgentProviderLaunchSpec(
                providerID: providerID,
                displayName: custom.name,
                protocolKind: .acp,
                executableName: custom.executablePath,
                defaultArguments: custom.arguments,
                executableOverridePath: custom.executablePath.hasPrefix("/") ? custom.executablePath : nil,
                extraEnvironment: extraEnv
            )
        }
        return nil
    }
}

/// Keeps an unavailable remote workspace isolated from local sessions and files.
final class UnavailableRemoteAgentSessionService: AgentSessionService, Sendable {
    private let remoteName: String
    private let reason: String

    init(remoteName: String, reason: String) {
        self.remoteName = remoteName
        self.reason = reason
    }

    func unavailableError() -> AgentTransportError {
        AgentTransportError("Remote agent on \(remoteName) is unavailable: \(reason)", kind: .closed)
    }

    func daemonInfo() async throws -> AgentDaemonInfo { throw unavailableError() }
    func listAvailableProviders() async throws -> [AgentProviderAvailability] { [] }
    func listThreads(workingDirectory: String?, includeAllDirectories: Bool, query: String) async throws -> [AgentThreadSummary] { [] }
    func loadThread(id: UUID) async throws -> PersistedAgentThread? { nil }
    func forkThread(threadID: UUID, throughTurnID: String) async throws -> AgentThreadSummary { throw unavailableError() }
    func saveThread(_ thread: PersistedAgentThread) async throws { throw unavailableError() }
    func deleteThread(id: UUID) async throws { throw unavailableError() }
    func togglePinThread(id: UUID) async throws { throw unavailableError() }
    func archiveImage(at url: URL) async throws -> URL? { nil }
    func uploadImageAttachment(data: Data, filename: String) async throws -> AgentUploadedAttachment? { throw unavailableError() }
    func fetchImageAttachment(pathOrID: String) async throws -> AgentFetchedAttachment? { nil }
    func listWorkspaceFiles(workingDirectory: String, query: String, limit: Int) async throws -> [String] { [] }
    func readWorkspaceFile(workingDirectory: String, path: String, maxBytes: Int) async throws -> AgentWorkspaceFileContent? { nil }
    func openFileInHostNeovim(
        workingDirectory: String,
        path: String,
        line: Int?,
        column: Int?,
        preferredPIDs: [Int32]
    ) async throws -> AgentNeovimOpenResult {
        AgentNeovimOpenResult(opened: false, resolvedPath: path)
    }
    func listRuntimeSessions() async throws -> [AgentRuntimeSessionSummary] { [] }
    func subscribeRuntimeSessions() async -> AsyncStream<[AgentRuntimeSessionSummary]> {
        AsyncStream { $0.finish() }
    }
    func ensureSession(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse { throw unavailableError() }
    func subscribeSession(threadID: UUID, epoch: UInt64?, afterSeq: UInt64?) async throws -> AgentSessionSubscription { throw unavailableError() }
    func sendTurn(_ request: AgentSessionSendTurnRequest) async throws { throw unavailableError() }
    func refreshSubscriptionUsage(threadID: UUID) async throws { throw unavailableError() }
    func cancelTurn(threadID: UUID) async throws {}
    func respondToApproval(threadID: UUID, requestID: String, decision: AgentApprovalDecision) async throws -> AgentInteractionRespondStatus { .notFound }
    func respondToQuestion(threadID: UUID, requestID: String, resolution: AgentQuestionResolution) async throws -> AgentInteractionRespondStatus { .notFound }
    func setModel(threadID: UUID, modelID: String, reasoningEffort: String?) async throws { throw unavailableError() }
    func setPermissionMode(threadID: UUID, mode: NativeAgentPermissionMode) async throws { throw unavailableError() }
    func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse { throw unavailableError() }
    func stopSession(threadID: UUID) async throws {}
    func gitStatus(workingDirectory: String, includeRemotePRLookup: Bool) async throws -> GitWorkingTreeStatus { throw unavailableError() }
    func gitGenerateCommitMessage(_ request: GitGenerateCommitRequest) async throws -> GitCommitSuggestion { throw unavailableError() }
    func gitRunStackedAction(
        _ request: GitRunStackedActionRequest,
        onProgress: (@Sendable (GitActionProgressEvent) -> Void)?
    ) async throws -> GitStackedActionResult { throw unavailableError() }
    func gitCancelAction(actionID: String) async throws {}
}

/// Application-wide registry owning the local `SanttyDaemonClient` as well as per-remote-machine SSH or Relay `SanttyDaemonClient` instances keyed by
/// permanent `HerdrRemote.id` (`coreID`).
@MainActor
final class SanttyAgentServiceRegistry {
    static let shared = SanttyAgentServiceRegistry()

    let daemonClient: SanttyDaemonClient
    private var remoteClients: [String: (target: String, client: SanttyDaemonClient)] = [:]
    private(set) var lastDaemonInfo: AgentDaemonInfo?
    private(set) var lastDaemonError: String?
    private(set) var remoteProvidersByCoreID: [String: [AgentProviderAvailability]] = [:]

    private init() {
        LoginShellEnvironment.configureLocalCLIContextProvider {
            let enabled = UserDefaults.standard.bool(forKey: "cliAccessEnabled")
            return (enabled, CLITransport.socketPath)
        }
        // A test host must never connect to or drain the user's daemon.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil {
            self.daemonClient = SanttyDaemonClient(socketPath: "/dev/null/santtyd.sock", autoLaunch: false)
        } else {
            self.daemonClient = SanttyDaemonClient()
        }
    }

    var productionService: any AgentSessionService { daemonClient }

    /// Resolves the `AgentSessionService` for a local (`remote == nil`) or remote workspace.
    /// Remote workspaces NEVER fall back to the local macOS daemon or local filesystem.
    func service(
        for remote: HerdrRemote?,
        machines: [HerdrMachine] = HerdrCoreClient.shared.machines
    ) -> any AgentSessionService {
        guard let remote else {
            return productionService
        }
        if remote.pairedID != nil {
            do { return try machineClient(for: remote) }
            catch { return UnavailableRemoteAgentSessionService(remoteName: remote.name, reason: error.localizedDescription) }
        }
        guard let machine = machines.first(where: { $0.id == remote.id }) else {
            return UnavailableRemoteAgentSessionService(
                remoteName: remote.name,
                reason: "Could not find the saved machine profile '\(remote.name)'. Check Settings → Machines."
            )
        }
        if machine.via == true {
            return UnavailableRemoteAgentSessionService(
                remoteName: remote.name,
                reason: "Agent Chat is unavailable for this custom connection. Pair the host in Settings → Machines."
            )
        }
        guard let sshTarget = (machine.target ?? machine.host)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sshTarget.isEmpty
        else {
            return UnavailableRemoteAgentSessionService(
                remoteName: remote.name,
                reason: "No SSH target configured on machine profile '\(machine.name)'."
            )
        }

        if let existing = remoteClients[remote.id], existing.target == sshTarget {
            return existing.client
        }
        if let stale = remoteClients.removeValue(forKey: remote.id) {
            Task { await stale.client.disconnect() }
        }
        let client = SanttyDaemonClient(transport: .sshStdio(
            target: sshTarget,
            remoteDisplayName: machine.name
        ))
        remoteClients[remote.id] = (target: sshTarget, client: client)
        if CLIControlServer.shared.registrations.removeValue(forKey: remote.id) != nil {
            CLIControlServer.shared.refreshAppControl()
        }
        return client
    }

    private var machineClients: [HerdrRemote: SanttyDaemonClient] = [:]

    func connectMachine(_ machine: PairedMachine, home: URL = SanttyHomePaths.homeDirectory()) async throws -> HerdrRemote {
        let client = try machine.makeClient()
        do {
            let core = try await client.machineCoreID()
            // A pending handshake must not reinstall a machine removed or changed in Settings.
            let current = try PairedMachine(name: machine.target, pinnedHostID: machine.id, home: home)
            guard current.retainsConnections(of: machine), current.transports == machine.transports else {
                throw HerdrCoreError("This machine changed while connecting. Select it again.")
            }
            let remote = HerdrRemote(id: core, name: machine.name,
                relayHostID: machine.isManaged ? nil : machine.id, machineID: machine.isManaged ? machine.id : nil)
            if cachedClient(for: remote) == nil { machineClients[remote] = client }
            else { await client.disconnect() }
            return remote
        } catch {
            await client.disconnect()
            throw error
        }
    }

    private func cachedClient(for remote: HerdrRemote) -> SanttyDaemonClient? {
        machineClients.first { key, _ in
            key.id == remote.id && key.pairedID == remote.pairedID && key.pairedTarget == remote.pairedTarget
        }?.value
    }

    func machineClient(for remote: HerdrRemote, home: URL = SanttyHomePaths.homeDirectory()) throws -> SanttyDaemonClient {
        if let client = cachedClient(for: remote) { return client }
        let machine = try PairedMachine(name: remote.pairedTarget, pinnedHostID: remote.pairedID, home: home)
        let client = try machine.makeClient()
        machineClients[remote] = client
        return client
    }

    var onMachineRelayChanged: ((String) -> Void)?

    func saveMachine(_ machine: PairedMachine, home: URL = SanttyHomePaths.homeDirectory()) async throws {
        let previous = try? PairedMachine(name: machine.target, pinnedHostID: machine.id, home: home)
        let routes = try machine.connectors()
        try machine.save(home: home)
        if previous?.firstRelay != machine.firstRelay { onMachineRelayChanged?(machine.target) }
        try await updateMachine(machine, routes: routes, keepConnected: previous.map(machine.retainsConnections) == true)
    }

    func removeMachine(_ machine: PairedMachine, home: URL = SanttyHomePaths.homeDirectory()) async throws {
        try machine.remove(home: home)
        onMachineRelayChanged?(machine.target)
        try await updateMachine(machine, routes: [])
    }

    private func updateMachine(_ machine: PairedMachine, routes: [SanttyDaemonConnector], keepConnected: Bool = false) async throws {
        guard let host = machine.hostID else { return }
        for (remote, client) in machineClients where remote.machineID == machine.id {
            try await client.updateRoutes(routes, hostID: host, keepConnected: keepConnected)
        }
    }

    /// A restored pane can be created before Herdr has published its first machine list.
    func resolveRemoteService(for remote: HerdrRemote, using core: HerdrCoreClient) async -> any AgentSessionService {
        if remote.pairedID == nil, !core.machines.contains(where: { $0.id == remote.id }) {
            // connection() shares the in-flight handshake and installs the initial machine list.
            if core.details == nil {
                _ = try? await core.connection()
            } else {
                _ = try? await core.configuredMachines()
            }
        }
        return service(for: remote, machines: core.machines)
    }

    func sshTarget(
        for remote: HerdrRemote,
        machines: [HerdrMachine] = HerdrCoreClient.shared.machines
    ) -> String? {
        guard remote.pairedID == nil, let machine = machines.first(where: { $0.id == remote.id }),
              machine.via != true,
              let target = (machine.target ?? machine.host)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty
        else {
            return nil
        }
        return target
    }

    func disconnectRemote(coreID: String) async {
        for (remote, client) in machineClients where remote.id == coreID {
            machineClients.removeValue(forKey: remote)
            await client.disconnect()
        }
        if let existing = remoteClients.removeValue(forKey: coreID) {
            await existing.client.disconnect()
        }
        remoteProvidersByCoreID.removeValue(forKey: coreID)
    }

    func recordRemoteProviders(_ providers: [AgentProviderAvailability], for coreID: String) {
        remoteProvidersByCoreID[coreID] = providers
    }

    func cachedRemoteProviders(for coreID: String) -> [AgentProviderAvailability]? {
        remoteProvidersByCoreID[coreID]
    }

    /// Selects the preferred default provider for a new Agent Chat pane.
    /// For remote workspaces with cached provider availability, automatically falls back to
    /// the first installed remote agent when the Mac default isn't installed on that host.
    func preferredProviderID(
        for remote: HerdrRemote?,
        fallback: NativeAgentProviderID
    ) -> NativeAgentProviderID {
        guard let remote, let providers = remoteProvidersByCoreID[remote.id], !providers.isEmpty else {
            return fallback
        }
        if providers.contains(where: { $0.providerID == fallback && $0.installed }) {
            return fallback
        }
        if let firstInstalled = providers.first(where: \.installed) {
            return firstInstalled.providerID
        }
        return fallback
    }

    func refreshDaemonStatus() async -> AgentDaemonInfo? {
        do {
            let info = try await productionService.daemonInfo()
            lastDaemonInfo = info
            lastDaemonError = nil
            return info
        } catch {
            lastDaemonError = error.localizedDescription
            return nil
        }
    }

    /// Local cache directory for remote attachment thumbnails & lightbox previews (`0o700`).
    static func remoteAttachmentCacheDirectory(for coreID: String) -> URL {
        let sanitized = coreID.replacingOccurrences(of: "/", with: "_")
        return SanttyHomePaths.homeDirectory()
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("remote-attachments", isDirectory: true)
            .appendingPathComponent(sanitized, isDirectory: true)
    }
}
