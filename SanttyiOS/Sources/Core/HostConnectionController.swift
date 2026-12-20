import Foundation
import Observation
import SanttyAgentClient

@MainActor
@Observable
final class HostConnectionController: Identifiable {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case error(String)

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        var label: String {
            switch self {
            case .disconnected: "Disconnected"
            case .connecting: "Connecting…"
            case .connected: "Connected"
            case let .error(msg): msg
            }
        }
    }

    let id: UUID
    var host: SavedMobileHost
    private(set) var state: ConnectionState = .disconnected
    private(set) var daemonInfo: AgentDaemonInfo?
    private(set) var workspaceSnapshot = MobileWorkspaceSnapshot(available: false)
    private(set) var herdrStatus: HerdrBridgeStatusResult?
    private(set) var terminals: [HerdrBridgeTerminal] = []
    private(set) var machines: [HerdrBridgeMachine] = []
    private(set) var runtimeSessions: [AgentRuntimeSessionSummary] = []
    private(set) var availableProviders: [AgentProviderAvailability] = []
    private(set) var modelCatalog = AgentModelCatalogSnapshot()
    private(set) var probingProviders: Set<NativeAgentProviderID> = []
    private(set) var modelProbeErrors: [NativeAgentProviderID: String] = [:]
    private(set) var connectionGeneration: Int = 0

    private(set) var client: SanttyDaemonClient?
    private var connectTask: Task<Void, Never>?
    private var sessionsTask: Task<Void, Never>?
    private var herdrTask: Task<Void, Never>?
    private var workspaceTask: Task<Void, Never>?
    private var modelCatalogTask: Task<Void, Never>?

    init(host: SavedMobileHost) {
        self.id = host.id
        self.host = host
    }

    func connect() {
        connectTask?.cancel()
        connectTask = Task { [weak self] in
            await self?.performConnect()
        }
    }

    func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        sessionsTask?.cancel()
        sessionsTask = nil
        herdrTask?.cancel()
        herdrTask = nil
        workspaceTask?.cancel()
        workspaceTask = nil
        modelCatalogTask?.cancel()
        modelCatalogTask = nil
        probingProviders.removeAll()
        modelProbeErrors.removeAll()
        let existing = client
        client = nil
        if let existing {
            Task { await existing.disconnect() }
        }
        state = .disconnected
    }

    func reconnect() {
        disconnect()
        connect()
    }

    private func performConnect() async {
        guard let token = KeychainTokenStore.loadToken(forHostID: host.id), !token.isEmpty else {
            state = .error("Missing saved token; pair this host again.")
            return
        }
        state = .connecting

        // Try primary host first, then alternate addresses (e.g., LAN IP vs Tailscale IP).
        var candidates = [host.host] + host.alternateHosts.filter { $0 != host.host }
        candidates = candidates.filter { !$0.isEmpty }

        var lastError: Error = AgentTransportError("No host address configured", kind: .closed)
        for address in candidates {
            if Task.isCancelled { return }
            guard let url = SanttyMobilePairingClient.webSocketURL(
                host: address,
                port: host.port,
                useTLS: host.useTLS
            ) else { continue }

            let candidateClient = SanttyDaemonClient(
                webSocketURL: url,
                bearerToken: token,
                displayName: host.name
            )
            do {
                let info = try await candidateClient.daemonInfo()
                if Task.isCancelled {
                    await candidateClient.disconnect()
                    return
                }
                if address != host.host {
                    host.host = address
                }
                host.lastConnectedAt = Date()
                self.client = candidateClient
                self.daemonInfo = info
                self.connectionGeneration &+= 1
                self.state = .connected
                startSubscriptions(client: candidateClient)
                return
            } catch {
                await candidateClient.disconnect()
                lastError = error
            }
        }
        state = .error(lastError.localizedDescription)
    }

    private func startSubscriptions(client: SanttyDaemonClient) {
        sessionsTask?.cancel()
        sessionsTask = Task { [weak self] in
            guard let self else { return }
            if let providers = try? await client.listAvailableProviders() {
                self.availableProviders = providers
            }
            let stream = await client.subscribeRuntimeSessions()
            for await summaries in stream {
                if Task.isCancelled { break }
                self.runtimeSessions = summaries
            }
        }

        workspaceTask?.cancel()
        workspaceTask = Task { [weak self] in
            guard let self else { return }
            let stream = await client.subscribeWorkspaceSnapshot()
            for await snapshot in stream {
                if Task.isCancelled { break }
                self.workspaceSnapshot = snapshot
            }
        }

        modelCatalogTask?.cancel()
        modelCatalogTask = Task { [weak self] in
            guard let self else { return }
            let stream = await client.subscribeModelCatalog()
            for await snapshot in stream {
                if Task.isCancelled { break }
                self.modelCatalog = snapshot
            }
        }

        herdrTask?.cancel()
        herdrTask = Task { [weak self] in
            guard let self else { return }
            self.herdrStatus = try? await client.herdrStatus()
            if let status = self.herdrStatus {
                self.machines = status.machines
            }
            let stream = await client.subscribeHerdrEvents()
            for await event in stream {
                if Task.isCancelled { break }
                self.applyHerdrEvent(event)
            }
        }
    }

    private func applyHerdrEvent(_ event: HerdrBridgeEventPayload) {
        switch event.kind {
        case .snapshot:
            if let list = event.terminals {
                terminals = list.sorted { $0.routedAddress < $1.routedAddress }
            }
            if let list = event.machines {
                machines = list
            }
            if let coreID = event.coreID {
                herdrStatus = HerdrBridgeStatusResult(
                    available: true,
                    coreID: coreID,
                    coreName: event.coreName,
                    version: herdrStatus?.version,
                    error: nil,
                    machines: machines
                )
            }
        case .terminalUpdated:
            guard let updated = event.terminal else { return }
            if let idx = terminals.firstIndex(where: { $0.routedAddress == updated.routedAddress }) {
                terminals[idx] = updated
            } else {
                terminals.append(updated)
                terminals.sort { $0.routedAddress < $1.routedAddress }
            }
        case .terminalRemoved:
            guard let addr = event.removedRoutedAddress else { return }
            terminals.removeAll { $0.routedAddress == addr }
        case .machinesUpdated:
            if let list = event.machines {
                machines = list
            }
        case .disconnected:
            herdrStatus = HerdrBridgeStatusResult(
                available: false,
                coreID: nil,
                coreName: nil,
                version: nil,
                error: event.error,
                machines: []
            )
        }
    }

    func terminal(for binding: MobileWorkspaceHerdrBinding) -> HerdrBridgeTerminal? {
        terminals.first { $0.routedAddress == binding.routedAddress }
    }

    func createTerminal(workingDirectory: String? = nil, remoteCoreID: String? = nil) async throws -> HerdrBridgeTerminal {
        guard let client else {
            throw AgentTransportError("Not connected to \(host.name)", kind: .closed)
        }
        let result = try await client.herdrTerminalRun(
            workingDirectory: workingDirectory,
            remoteCoreID: remoteCoreID
        )
        applyHerdrEvent(.init(kind: .terminalUpdated, terminal: result.terminal))
        return result.terminal
    }

    func killTerminal(_ terminal: HerdrBridgeTerminal) async throws {
        guard let client else { return }
        try await client.herdrTerminalKill(
            coreID: terminal.coreID,
            address: terminal.address,
            remote: terminal.remote
        )
        terminals.removeAll { $0.routedAddress == terminal.routedAddress }
    }

    func probeProviderModels(_ providerID: NativeAgentProviderID) async {
        guard let client, !probingProviders.contains(providerID) else { return }
        probingProviders.insert(providerID)
        modelProbeErrors.removeValue(forKey: providerID)
        defer { probingProviders.remove(providerID) }
        do {
            let updated = try await client.probeProviderModels(providerID: providerID)
            modelCatalog = updated
        } catch {
            modelProbeErrors[providerID] = error.localizedDescription
        }
    }

    func setModelFavorite(providerID: NativeAgentProviderID, modelID: String, isFavorite: Bool) async {
        // Optimistic update so star toggling feels instantaneous, then reconcile with server.
        let target = AgentModelFavorite(providerID: providerID, modelID: modelID)
        var nextFavorites = modelCatalog.favorites
        if isFavorite {
            if !nextFavorites.contains(target) { nextFavorites.append(target) }
        } else {
            nextFavorites.removeAll { $0 == target }
        }
        modelCatalog = AgentModelCatalogSnapshot(
            revision: modelCatalog.revision,
            modelsByProvider: modelCatalog.modelsByProvider,
            favorites: nextFavorites
        )

        guard let client else { return }
        if let updated = try? await client.setModelFavorite(
            providerID: providerID,
            modelID: modelID,
            isFavorite: isFavorite
        ) {
            modelCatalog = updated
        }
    }

    #if DEBUG
    func applyPreviewStateForTesting(
        state: ConnectionState,
        workspaceSnapshot: MobileWorkspaceSnapshot = MobileWorkspaceSnapshot(available: false),
        terminals: [HerdrBridgeTerminal] = [],
        runtimeSessions: [AgentRuntimeSessionSummary] = [],
        modelCatalog: AgentModelCatalogSnapshot = AgentModelCatalogSnapshot()
    ) {
        self.state = state
        self.workspaceSnapshot = workspaceSnapshot
        self.terminals = terminals
        self.runtimeSessions = runtimeSessions
        self.modelCatalog = modelCatalog
    }
    #endif
}
