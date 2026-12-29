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
    private(set) var activeRoute: ActiveRouteInfo?
    private(set) var needsRepair = false
    private(set) var daemonInfo: AgentDaemonInfo?
    private(set) var workspaceSnapshot = MobileWorkspaceSnapshot(available: false) {
        didSet { allowsStandaloneThreads = !workspaceSnapshot.available }
    }
    private(set) var allowsStandaloneThreads = false
    private(set) var herdrStatus: HerdrBridgeStatusResult?
    private(set) var terminals: [HerdrBridgeTerminal] = []
    private(set) var machines: [HerdrBridgeMachine] = []
    private(set) var runtimeSessions: [AgentRuntimeSessionSummary] = []
    private(set) var availableProviders: [AgentProviderAvailability] = []
    private(set) var modelCatalog = AgentModelCatalogSnapshot()
    private(set) var probingProviders: Set<NativeAgentProviderID> = []
    private(set) var modelProbeErrors: [NativeAgentProviderID: String] = [:]
    private(set) var connectionGeneration: Int = 0

    var onHostUpdated: ((SavedMobileHost) -> Void)?

    private weak var bonjourBrowser: BonjourHostBrowser?
    private weak var networkMonitor: MobileNetworkPathMonitor?

    private(set) var client: SanttyDaemonClient?
    private var connectTask: Task<Void, Never>?
    private var sessionsTask: Task<Void, Never>?
    private var herdrTask: Task<Void, Never>?
    private var workspaceTask: Task<Void, Never>?
    private var modelCatalogTask: Task<Void, Never>?
    private var endpointSyncTask: Task<Void, Never>?

    init(
        host: SavedMobileHost,
        bonjourBrowser: BonjourHostBrowser? = nil,
        networkMonitor: MobileNetworkPathMonitor? = nil
    ) {
        self.id = host.id
        self.host = host
        self.bonjourBrowser = bonjourBrowser
        self.networkMonitor = networkMonitor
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
        endpointSyncTask?.cancel()
        endpointSyncTask = nil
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
        activeRoute = nil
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
            needsRepair = true
            state = .error("Missing saved token; pair this host again.")
            return
        }
        needsRepair = false
        state = .connecting
        activeRoute = nil

        let isCellularOnly = networkMonitor?.isCellularOnly ?? false
        var resolvedBonjour: (host: String, port: UInt16)?
        if !isCellularOnly,
           host.bonjourEnabled,
           host.routingPolicy.isAuto,
           let matchedBonjour = bonjourBrowser?.discoveredHost(forHostID: host.hostID) {
            resolvedBonjour = await BonjourHostBrowser.resolve(matchedBonjour.endpoint, timeoutSeconds: 2.0)
        }
        if Task.isCancelled { return }

        let plan = HostEndpointRouter.buildPlan(
            for: host,
            resolvedBonjour: resolvedBonjour,
            isCellularOnly: isCellularOnly
        )

        if plan.isEmpty {
            let msg = host.bonjourEnabled
                ? "Waiting for \(host.name) on local network (or add a route)."
                : "No enabled routes configured for \(host.name)."
            state = .error(msg)
            return
        }

        do {
            let winner = try await HostEndpointRouter.race(
                plan: plan,
                token: token,
                hostName: host.name,
                expectedHostID: host.hostID,
                dialer: LiveMobileEndpointDialer(expectedHostPubKey: host.hostPubKey)
            )
            if Task.isCancelled {
                await winner.client.disconnect()
                return
            }

            let now = Date()
            host.daemonID = winner.daemonInfo.daemonID
            if let remoteHostID = winner.daemonInfo.hostID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !remoteHostID.isEmpty {
                host.hostID = remoteHostID
            }
            host.lastConnectedAt = now
            if let winnerEndpointID = winner.candidate.endpointID {
                host.lastConnectedEndpointID = winnerEndpointID
                if let idx = host.endpoints.firstIndex(where: { $0.id == winnerEndpointID }) {
                    host.endpoints[idx].lastSucceededAt = now
                }
            }
            onHostUpdated?(host)

            self.client = winner.client
            self.daemonInfo = winner.daemonInfo
            self.activeRoute = ActiveRouteInfo(
                endpointID: winner.candidate.endpointID,
                isBonjour: winner.candidate.isBonjour,
                kind: winner.candidate.kind,
                label: winner.candidate.label,
                address: winner.candidate.transport.displayAddress,
                latencyMs: winner.latencyMs
            )
            self.needsRepair = false
            self.connectionGeneration &+= 1
            self.state = .connected
            startSubscriptions(client: winner.client)
            startEndpointSyncIfEnabled(client: winner.client)
        } catch is CancellationError {
            return
        } catch let transportError as AgentTransportError where transportError.kind == .unauthorized {
            needsRepair = true
            state = .error("Authorization revoked or expired — tap Re-pair to re-authorize.")
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    private func startEndpointSyncIfEnabled(client: SanttyDaemonClient) {
        endpointSyncTask?.cancel()
        guard host.autoSyncEndpoints else { return }
        endpointSyncTask = Task { [weak self] in
            guard let self else { return }
            guard let snapshot = try? await client.mobileEndpoints() else { return }
            guard !Task.isCancelled, self.client === client else { return }
            var updated = self.host
            if !snapshot.hostID.isEmpty {
                updated.hostID = snapshot.hostID
            }
            if let pubKey = snapshot.hostPubKey, !pubKey.isEmpty {
                updated.hostPubKey = pubKey
            }
            if let rid = snapshot.relayHostID, !rid.isEmpty {
                updated.relayHostID = rid
            }
            updated.mergeDiscoveredHints(snapshot.endpoints)
            if updated != self.host {
                self.host = updated
                self.onHostUpdated?(updated)
            }
        }
    }

    /// Tests a single candidate endpoint (used by Host Detail / Add Route sheet) without disrupting
    /// the live session. Validates both reachability and persistent `hostID` match.
    func testEndpoint(_ endpoint: HostEndpoint) async -> Result<ActiveRouteInfo, Error> {
        guard let token = KeychainTokenStore.loadToken(forHostID: host.id), !token.isEmpty else {
            return .failure(AgentTransportError("Missing saved token; pair this host first.", kind: .unauthorized))
        }
        let candidate = ConnectionCandidate(
            endpointID: endpoint.id,
            isBonjour: false,
            kind: endpoint.kind,
            label: endpoint.label,
            transport: endpoint.transport,
            tier: 0
        )
        let dialer = LiveMobileEndpointDialer(
            helloTimeout: .seconds(6),
            requestTimeout: 6,
            expectedHostPubKey: host.hostPubKey
        )
        do {
            let success = try await dialer.dial(
                candidate: candidate,
                token: token,
                hostName: host.name,
                expectedHostID: host.hostID
            )
            await dialer.close(client: success.client)
            return .success(
                ActiveRouteInfo(
                    endpointID: endpoint.id,
                    isBonjour: false,
                    kind: endpoint.kind,
                    label: endpoint.label,
                    address: endpoint.displayAddress,
                    latencyMs: success.latencyMs
                )
            )
        } catch {
            return .failure(error)
        }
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
        allowsStandaloneThreads = false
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
        activeRoute: ActiveRouteInfo? = nil,
        workspaceSnapshot: MobileWorkspaceSnapshot = MobileWorkspaceSnapshot(available: false),
        terminals: [HerdrBridgeTerminal] = [],
        runtimeSessions: [AgentRuntimeSessionSummary] = [],
        modelCatalog: AgentModelCatalogSnapshot = AgentModelCatalogSnapshot(),
        client: SanttyDaemonClient? = nil
    ) {
        self.state = state
        self.activeRoute = activeRoute
        self.workspaceSnapshot = workspaceSnapshot
        self.terminals = terminals
        self.runtimeSessions = runtimeSessions
        self.modelCatalog = modelCatalog
        if let client {
            self.client = client
            self.connectionGeneration &+= 1
        }
    }
    #endif
}
