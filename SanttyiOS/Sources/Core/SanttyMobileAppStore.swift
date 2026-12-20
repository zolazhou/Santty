import Foundation
import Observation
import SanttyAgentClient

enum MobileNavigationTarget: Equatable {
    case terminal(hostID: UUID, binding: MobileWorkspaceHerdrBinding, title: String)
    case agentThread(hostID: UUID, threadID: UUID, providerID: String?, workingDirectory: String?)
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
    private static let savedHostsKey = "ios.savedMobileHosts.v1"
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

    let terminalSettings = MobileTerminalSettingsStore()
    let bonjourBrowser = BonjourHostBrowser()

    enum AppTab: Hashable {
        case workspaces
        case inbox
        case hosts
    }

    init() {
        loadSavedHosts()
        for host in hosts {
            let controller = HostConnectionController(host: host)
            controllers[host.id] = controller
            controller.connect()
        }
    }

    var activeController: HostConnectionController? {
        if let selectedHostID, let controller = controllers[selectedHostID] {
            return controller
        }
        return hosts.first.flatMap { controllers[$0.id] }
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
        primaryAddress: String,
        alternateAddresses: [String],
        port: UInt16,
        useTLS: Bool = false
    ) throws {
        // Update existing entry for same daemonID if re-pairing.
        let hostID: UUID
        if let existing = hosts.first(where: { $0.daemonID == response.daemonID }) {
            hostID = existing.id
            controllers[hostID]?.disconnect()
            hosts.removeAll { $0.id == hostID }
        } else {
            hostID = UUID()
        }

        try KeychainTokenStore.save(token: response.token, forHostID: hostID)
        let saved = SavedMobileHost(
            id: hostID,
            name: response.hostName,
            daemonID: response.daemonID,
            deviceID: response.deviceID,
            host: primaryAddress,
            alternateHosts: alternateAddresses.filter { $0 != primaryAddress },
            port: port,
            useTLS: useTLS,
            lastConnectedAt: Date()
        )
        hosts.append(saved)
        persistHosts()
        selectedHostID = hostID

        let controller = HostConnectionController(host: saved)
        controllers[hostID] = controller
        controller.connect()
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

            // 2. OSC 7501 terminal agents from HerdrBridge
            for terminal in controller.terminals where terminal.isLive {
                guard let status = terminal.status else { continue }
                let lower = status.state.lowercased()
                let (priority, badge): (MobileInboxItem.Priority, String) = {
                    switch lower {
                    case "blocked", "waiting", "input", "approval": return (.needsAttention, status.state.capitalized)
                    case "working", "running", "thinking": return (.running, status.state.capitalized)
                    case "done", "completed": return (.recent, "Done")
                    default: return (.recent, status.state.capitalized)
                    }
                }()
                let binding = MobileWorkspaceHerdrBinding(
                    coreID: terminal.coreID,
                    address: terminal.address,
                    remote: terminal.remote
                )
                let appLabel = status.app ?? "Terminal Agent"
                let title = status.title ?? (terminal.title.isEmpty ? terminal.address : terminal.title)
                let detail = status.msg ?? terminal.cwd
                items.append(
                    MobileInboxItem(
                        id: "herdr:\(host.id.uuidString):\(terminal.routedAddress)",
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
        return items.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    var attentionBadgeCount: Int {
        unifiedInboxItems.filter { $0.priority == .needsAttention }.count
    }

    private func loadSavedHosts() {
        if let data = UserDefaults.standard.data(forKey: Self.savedHostsKey),
           let decoded = try? JSONDecoder().decode([SavedMobileHost].self, from: data) {
            hosts = decoded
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
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: Self.savedHostsKey)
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
        _ = skipPersistence
    }
    #endif
}
