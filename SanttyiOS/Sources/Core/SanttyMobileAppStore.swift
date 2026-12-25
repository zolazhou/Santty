import Foundation
import Observation
import SanttyAgentClient

enum MobileNavigationTarget: Equatable {
    case terminal(hostID: UUID, binding: MobileWorkspaceHerdrBinding, title: String)
    case agentThread(hostID: UUID, threadID: UUID, providerID: String?, workingDirectory: String?)
}

enum MobileGlobalAction: Equatable {
    case newTerminal(hostID: UUID)
    case newAgent(hostID: UUID)
    case addHost
}

struct MobileInboxItem: Identifiable, Equatable {
    enum Priority: Int, Comparable {
        case needsAttention = 0
        case running = 1
        case recent = 2
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let id: String
    let hostID: UUID
    let hostName: String
    let title: String
    let subtitle: String
    let badgeText: String
    let priority: Priority
    let isTerminalAgent: Bool
    let target: MobileNavigationTarget
}

@MainActor
@Observable
final class SanttyMobileAppStore {
    static let savedHostsV1Key = "ios.savedMobileHosts.v1"
    static let savedHostsV2Key = "ios.savedMobileHosts.v2"
    private static let selectedHostKey = "ios.selectedMobileHostID"

    private(set) var hosts: [SavedMobileHost] = []
    private(set) var controllers: [UUID: HostConnectionController] = [:]
    var selectedHostID: UUID? {
        didSet {
            if let selectedHostID {
                UserDefaults.standard.set(selectedHostID.uuidString, forKey: Self.selectedHostKey)
            }
        }
    }
    var selectedTab: AppTab = .workspaces
    var pendingNavigationTarget: MobileNavigationTarget?
    var pendingGlobalAction: MobileGlobalAction?

    let terminalSettings = MobileTerminalSettingsStore()
    let composerSettings = MobileComposerSettingsStore()
    let bonjourBrowser = BonjourHostBrowser()
    let networkMonitor = MobileNetworkPathMonitor()

    private let skipPersistence: Bool

    enum AppTab: Hashable {
        case workspaces
        case inbox
        case hosts
    }

    init() {
        self.skipPersistence = false
        loadSavedHosts()
        configureDiscoveryCallbacks()
        networkMonitor.start()
        bonjourBrowser.start()
        for host in hosts {
            let controller = makeController(for: host)
            controllers[host.id] = controller
            controller.connect()
        }
    }

    private func configureDiscoveryCallbacks() {
        bonjourBrowser.onHostsChanged = { [weak self] discovered in
            guard let self else { return }
            let discoveredIDs = Set(discovered.compactMap(\.hostID))
            guard !discoveredIDs.isEmpty else { return }
            for host in self.hosts {
                guard host.bonjourEnabled,
                      let hid = host.hostID,
                      discoveredIDs.contains(hid),
                      let controller = self.controllers[host.id],
                      !controller.state.isConnected,
                      !controller.needsRepair else { continue }
                controller.connect()
            }
        }

        networkMonitor.onPathChanged = { [weak self] in
            guard let self, self.networkMonitor.isSatisfied else { return }
            for controller in self.controllers.values {
                if !controller.state.isConnected && !controller.needsRepair {
                    controller.connect()
                }
            }
        }
    }

    private func makeController(for host: SavedMobileHost) -> HostConnectionController {
        let controller = HostConnectionController(
            host: host,
            bonjourBrowser: bonjourBrowser,
            networkMonitor: networkMonitor
        )
        controller.onHostUpdated = { [weak self] updated in
            self?.syncHostFromController(updated)
        }
        return controller
    }

    private func syncHostFromController(_ updated: SavedMobileHost) {
        guard let idx = hosts.firstIndex(where: { $0.id == updated.id }) else { return }
        if hosts[idx] != updated {
            hosts[idx] = updated
            persistHosts()
        }
    }

    var activeController: HostConnectionController? {
        if let selectedHostID, let controller = controllers[selectedHostID] {
            return controller
        }
        return hosts.first.flatMap { controllers[$0.id] }
    }

    func host(for id: UUID) -> SavedMobileHost? {
        hosts.first { $0.id == id }
    }

    /// Resolves a direct Linux `HostConnectionController` by its `herdr-core` coreID or host name
    /// so Remote Herdr Workspace agent panes route directly over Tailscale when that Linux host is paired.
    func directController(forRemoteCoreID coreID: String?, remoteName: String?) -> HostConnectionController? {
        if let coreID {
            if let match = controllers.values.first(where: { $0.herdrStatus?.coreID == coreID }) {
                return match
            }
        }
        if let remoteName {
            if let match = controllers.values.first(where: {
                $0.host.name.caseInsensitiveCompare(remoteName) == .orderedSame
            }) {
                return match
            }
        }
        return nil
    }

    func addPairedHost(
        response: MobilePairResponse,
        primaryAddress: String? = nil,
        primaryEndpoint explicitPrimary: HostEndpoint? = nil,
        alternateAddresses: [String] = [],
        port: UInt16 = 47821,
        useTLS: Bool = false,
        path: String = "/ws",
        updatingExistingHostID: UUID? = nil
    ) throws {
        // Match existing virtual device by explicit re-pair target, persistent hostID, or legacy daemonID.
        let existing: SavedMobileHost? = {
            if let updatingExistingHostID,
               let match = hosts.first(where: { $0.id == updatingExistingHostID }) {
                return match
            }
            if let responseHostID = response.hostID, !responseHostID.isEmpty,
               let match = hosts.first(where: { $0.hostID == responseHostID }) {
                return match
            }
            return hosts.first(where: { $0.daemonID == response.daemonID })
        }()

        let hostID = existing?.id ?? UUID()
        if let existing {
            controllers[existing.id]?.disconnect()
        }

        try KeychainTokenStore.save(token: response.token, forHostID: hostID)

        let primaryEndpoint: HostEndpoint? = {
            if let explicitPrimary { return explicitPrimary }
            if let primaryAddress, !primaryAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return HostEndpoint.webSocket(
                    host: primaryAddress,
                    port: port,
                    useTLS: useTLS,
                    path: path,
                    source: .manual,
                    lastSucceededAt: Date()
                )
            }
            return nil
        }()

        var saved: SavedMobileHost
        if var existing {
            existing.hostID = response.hostID ?? existing.hostID
            existing.hostPubKey = response.hostPubKey ?? existing.hostPubKey
            existing.relayHostID = response.relayHostID ?? existing.relayHostID
            existing.daemonID = response.daemonID
            existing.deviceID = response.deviceID
            existing.lastConnectedAt = Date()
            if let primaryEndpoint {
                existing.upsertManualEndpoint(primaryEndpoint)
            }
            if let hints = response.endpoints, !hints.isEmpty {
                existing.mergeDiscoveredHints(hints)
            } else if !alternateAddresses.isEmpty {
                let fallbackHints = alternateAddresses.map { addr in
                    MobileEndpointHint(
                        kind: HostEndpoint.classifyKind(forHost: addr),
                        host: addr,
                        port: port,
                        useTLS: useTLS,
                        path: path
                    )
                }
                existing.mergeDiscoveredHints(fallbackHints)
            }
            saved = existing
        } else {
            saved = SavedMobileHost(
                id: hostID,
                name: response.hostName,
                hostID: response.hostID,
                hostPubKey: response.hostPubKey,
                relayHostID: response.relayHostID,
                daemonID: response.daemonID,
                deviceID: response.deviceID,
                bonjourEnabled: true,
                autoSyncEndpoints: true,
                routingPolicy: .auto,
                endpoints: primaryEndpoint.map { [$0] } ?? [],
                lastConnectedEndpointID: primaryEndpoint?.id,
                lastConnectedAt: Date()
            )
            if let hints = response.endpoints, !hints.isEmpty {
                saved.mergeDiscoveredHints(hints)
            } else if !alternateAddresses.isEmpty {
                let fallbackHints = alternateAddresses.map { addr in
                    MobileEndpointHint(
                        kind: HostEndpoint.classifyKind(forHost: addr),
                        host: addr,
                        port: port,
                        useTLS: useTLS,
                        path: path
                    )
                }
                saved.mergeDiscoveredHints(fallbackHints)
            }
        }

        if let idx = hosts.firstIndex(where: { $0.id == hostID }) {
            hosts[idx] = saved
        } else {
            hosts.append(saved)
        }
        persistHosts()
        selectedHostID = hostID

        let controller = makeController(for: saved)
        controllers[hostID] = controller
        controller.connect()
    }

    func updateHost(_ updated: SavedMobileHost, reconnect: Bool = false) {
        guard let idx = hosts.firstIndex(where: { $0.id == updated.id }) else { return }
        hosts[idx] = updated
        persistHosts()
        if let controller = controllers[updated.id] {
            controller.host = updated
            if reconnect {
                controller.reconnect()
            }
        }
    }

    func renameHost(_ hostID: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var target = host(for: hostID) else { return }
        target.name = trimmed
        updateHost(target, reconnect: false)
    }

    func upsertEndpoint(_ endpoint: HostEndpoint, inHostID hostID: UUID, reconnectIfDisconnected: Bool = true) {
        guard var target = host(for: hostID) else { return }
        target.upsertManualEndpoint(endpoint)
        let shouldReconnect = reconnectIfDisconnected && (controllers[hostID]?.state.isConnected != true)
        updateHost(target, reconnect: shouldReconnect)
    }

    func removeEndpoint(_ endpointID: UUID, fromHostID hostID: UUID) {
        guard var target = host(for: hostID) else { return }
        target.endpoints.removeAll { $0.id == endpointID }
        if case let .pinned(pinnedID) = target.routingPolicy, pinnedID == endpointID {
            target.routingPolicy = .auto
        }
        if target.lastConnectedEndpointID == endpointID {
            target.lastConnectedEndpointID = nil
        }
        let wasActive = controllers[hostID]?.activeRoute?.endpointID == endpointID
        updateHost(target, reconnect: wasActive)
    }

    func setEndpointEnabled(_ endpointID: UUID, enabled: Bool, inHostID hostID: UUID) {
        guard var target = host(for: hostID),
              let idx = target.endpoints.firstIndex(where: { $0.id == endpointID }) else { return }
        target.endpoints[idx].isEnabled = enabled
        if !enabled, case let .pinned(pinnedID) = target.routingPolicy, pinnedID == endpointID {
            target.routingPolicy = .auto
        }
        let wasActive = !enabled && controllers[hostID]?.activeRoute?.endpointID == endpointID
        let shouldConnect = enabled && (controllers[hostID]?.state.isConnected != true)
        updateHost(target, reconnect: wasActive || shouldConnect)
    }

    func setRoutingPolicy(_ policy: HostRoutingPolicy, forHostID hostID: UUID) {
        guard var target = host(for: hostID), target.routingPolicy != policy else { return }
        target.routingPolicy = policy
        updateHost(target, reconnect: true)
    }

    func setBonjourEnabled(_ enabled: Bool, forHostID hostID: UUID) {
        guard var target = host(for: hostID), target.bonjourEnabled != enabled else { return }
        target.bonjourEnabled = enabled
        let wasBonjourActive = !enabled && (controllers[hostID]?.activeRoute?.isBonjour == true)
        let shouldConnect = enabled && (controllers[hostID]?.state.isConnected != true)
        updateHost(target, reconnect: wasBonjourActive || shouldConnect)
    }

    func setAutoSyncEndpoints(_ enabled: Bool, forHostID hostID: UUID) {
        guard var target = host(for: hostID), target.autoSyncEndpoints != enabled else { return }
        target.autoSyncEndpoints = enabled
        updateHost(target, reconnect: false)
    }

    func removeHost(_ id: UUID) {
        controllers[id]?.disconnect()
        controllers.removeValue(forKey: id)
        KeychainTokenStore.deleteToken(forHostID: id)
        hosts.removeAll { $0.id == id }
        if selectedHostID == id {
            selectedHostID = hosts.first?.id
        }
        persistHosts()
    }

    func handleScenePhaseChanged(isActive: Bool) {
        if isActive {
            bonjourBrowser.start()
            reconnectAllOnForeground()
        } else {
            bonjourBrowser.stop()
        }
    }

    func reconnectAllOnForeground() {
        for controller in controllers.values {
            if !controller.state.isConnected {
                controller.connect()
            }
        }
    }

    func openTarget(_ target: MobileNavigationTarget) {
        switch target {
        case let .terminal(hostID, _, _), let .agentThread(hostID, _, _, _):
            selectedHostID = hostID
        }
        pendingNavigationTarget = target
        selectedTab = .workspaces
    }

    var unifiedInboxItems: [MobileInboxItem] {
        var items: [MobileInboxItem] = []
        for host in hosts {
            guard let controller = controllers[host.id] else { continue }

            // 1. NativeAgent runtime sessions from santtyd
            for session in controller.runtimeSessions {
                let (priority, badge): (MobileInboxItem.Priority, String) = {
                    if session.hasPendingApproval { return (.needsAttention, "Approval") }
                    if session.hasPendingQuestion { return (.needsAttention, "Question") }
                    if session.isBusy { return (.running, "Running") }
                    return (.recent, "Idle")
                }()
                let cwdLeaf = (session.workingDirectory as NSString).lastPathComponent
                items.append(
                    MobileInboxItem(
                        id: "agent:\(host.id.uuidString):\(session.threadID.uuidString)",
                        hostID: host.id,
                        hostName: host.name,
                        title: session.title.isEmpty ? session.providerID.rawValue.capitalized : session.title,
                        subtitle: "\(session.providerID.rawValue) · \(cwdLeaf.isEmpty ? session.workingDirectory : cwdLeaf)",
                        badgeText: badge,
                        priority: priority,
                        isTerminalAgent: false,
                        target: .agentThread(
                            hostID: host.id,
                            threadID: session.threadID,
                            providerID: session.providerID.rawValue,
                            workingDirectory: session.workingDirectory
                        )
                    )
                )
            }

            // 2. OSC 7501 terminal agents from HerdrBridge (matching macOS Agents Pane:
            //    only live terminals with `reason == nil`, including both root `status` and child `records`).
            for terminal in controller.terminals where terminal.isLive {
                var reports = terminal.records ?? [:]
                if let status = terminal.status {
                    reports[""] = status
                }
                guard !reports.isEmpty else { continue }

                let binding = MobileWorkspaceHerdrBinding(
                    coreID: terminal.coreID,
                    address: terminal.address,
                    remote: terminal.remote
                )
                for (reportID, status) in reports {
                    let lower = status.state.lowercased()
                    let (priority, badge): (MobileInboxItem.Priority, String) = {
                        switch lower {
                        case "blocked", "waiting", "input", "approval": return (.needsAttention, status.state.capitalized)
                        case "error": return (.needsAttention, "Error")
                        case "working", "running", "thinking": return (.running, status.state.capitalized)
                        case "done", "completed": return (.recent, "Done")
                        case "idle": return (.recent, "Idle")
                        default: return (.recent, status.state.capitalized)
                        }
                    }()
                    let appLabel = status.app?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? status.app!
                        : "Terminal Agent"
                    let baseTitle = status.title ?? (terminal.title.isEmpty ? terminal.address : terminal.title)
                    let title = reportID.isEmpty ? baseTitle : "\(baseTitle) · \(reportID)"
                    let detail = status.msg ?? terminal.foreground?.cwd ?? terminal.cwd
                    items.append(
                        MobileInboxItem(
                            id: "herdr:\(host.id.uuidString):\(terminal.routedAddress):\(reportID)",
                            hostID: host.id,
                            hostName: host.name,
                            title: title,
                            subtitle: "\(appLabel) · \(detail)",
                            badgeText: badge,
                            priority: priority,
                            isTerminalAgent: true,
                            target: .terminal(hostID: host.id, binding: binding, title: title)
                        )
                    )
                }
            }
        }
        return items.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    var attentionBadgeCount: Int {
        unifiedInboxItems.filter { $0.priority == .needsAttention }.count
    }

    static func decodeSavedHosts(from defaults: UserDefaults = .standard) -> (hosts: [SavedMobileHost], migratedFromV1: Bool) {
        if let v2Data = defaults.data(forKey: savedHostsV2Key),
           let decoded = try? JSONDecoder().decode([SavedMobileHost].self, from: v2Data) {
            return (decoded, false)
        }
        if let v1Data = defaults.data(forKey: savedHostsV1Key),
           let legacy = try? JSONDecoder().decode([LegacySavedMobileHostV1].self, from: v1Data) {
            return (legacy.map { $0.migratedToV2() }, true)
        }
        return ([], false)
    }

    private func loadSavedHosts() {
        let (decoded, migrated) = Self.decodeSavedHosts(from: .standard)
        hosts = decoded
        if migrated {
            persistHosts()
        }
        if let rawSelected = UserDefaults.standard.string(forKey: Self.selectedHostKey),
           let uuid = UUID(uuidString: rawSelected),
           hosts.contains(where: { $0.id == uuid }) {
            selectedHostID = uuid
        } else {
            selectedHostID = hosts.first?.id
        }
    }

    private func persistHosts() {
        guard !skipPersistence else { return }
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: Self.savedHostsV2Key)
        }
    }

    #if DEBUG
    static func makeForTesting(hosts: [(SavedMobileHost, HostConnectionController)]) -> SanttyMobileAppStore {
        let store = SanttyMobileAppStore(skipPersistence: true)
        for (host, controller) in hosts {
            store.hosts.append(host)
            store.controllers[host.id] = controller
        }
        store.selectedHostID = hosts.first?.0.id
        return store
    }

    private init(skipPersistence: Bool) {
        self.skipPersistence = skipPersistence
    }
    #endif
}
