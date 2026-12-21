import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Read-only observer of `~/.santty/workspace/workspace.json` (v10).
/// Never acquires `workspace.json.lock` and never writes to the workspace file.
public actor WorkspaceSnapshotReader {
    private static let supportedVersion = 10
    private static let maximumBytes = 4 * 1024 * 1024
    private static let sidebarWorkspaceID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let defaultMainWorkspaceID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    private struct RawHerdrBinding: Decodable {
        let coreID: String
        let address: String
        let remote: Bool?
    }

    private struct RawHerdrRemote: Decodable {
        let id: String
        let name: String
    }

    private struct RawAgentSession: Decodable {
        let providerID: String
        let threadID: UUID?
        let sessionID: String?
        let modelID: String?
        let reasoningEffort: String?
        let permissionMode: String?
    }

    private struct RawPane: Decodable {
        let id: UUID
        let kind: String
        let name: String?
        let title: String
        let cwd: String?
        let browserURL: String?
        let herdr: RawHerdrBinding?
        let herdrViewer: Bool?
        let agentSession: RawAgentSession?
    }

    private indirect enum RawLayoutNode: Decodable {
        case panel(UUID)
        case split(axis: MobileWorkspaceSplitAxis, children: [RawLayoutNode], fractions: [Double])

        private enum CodingKeys: String, CodingKey {
            case panel
            case split
            // Legacy/alternate keys tolerated defensively
            case pane
            case paneID
            case axis
            case children
            case fractions
        }

        private enum PanelPayloadKeys: String, CodingKey {
            case _0
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Swift synthesized Codable for `case panel(UUID)` -> {"panel": {"_0": "<UUID>"}}
            if container.contains(.panel) {
                if let nested = try? container.nestedContainer(keyedBy: PanelPayloadKeys.self, forKey: .panel),
                   let id = try? nested.decode(UUID.self, forKey: ._0) {
                    self = .panel(id)
                    return
                }
                if let id = try? container.decode(UUID.self, forKey: .panel) {
                    self = .panel(id)
                    return
                }
            }
            // Swift synthesized Codable for `case split(axis:children:fractions:)` -> {"split": {"axis":..., "children":..., "fractions":...}}
            if container.contains(.split),
               let nested = try? container.nestedContainer(keyedBy: CodingKeys.self, forKey: .split) {
                let axis = (try? nested.decode(MobileWorkspaceSplitAxis.self, forKey: .axis)) ?? .horizontal
                let children = (try? nested.decode([RawLayoutNode].self, forKey: .children)) ?? []
                let fractions = (try? nested.decode([Double].self, forKey: .fractions)) ?? []
                self = .split(axis: axis, children: children, fractions: fractions)
                return
            }
            if let id = try? container.decode(UUID.self, forKey: .pane) {
                self = .panel(id)
                return
            }
            if let id = try? container.decode(UUID.self, forKey: .paneID) {
                self = .panel(id)
                return
            }
            if let children = try? container.decode([RawLayoutNode].self, forKey: .children) {
                let axis = (try? container.decode(MobileWorkspaceSplitAxis.self, forKey: .axis)) ?? .horizontal
                let fractions = (try? container.decode([Double].self, forKey: .fractions)) ?? []
                self = .split(axis: axis, children: children, fractions: fractions)
                return
            }
            self = .split(axis: .horizontal, children: [], fractions: [])
        }

        func orderedPaneIDs() -> [UUID] {
            switch self {
            case let .panel(id):
                return [id]
            case let .split(_, children, _):
                return children.flatMap { $0.orderedPaneIDs() }
            }
        }

        func toMobileLayout(validPaneIDs: Set<UUID>) -> MobileWorkspaceLayoutNode? {
            switch self {
            case let .panel(id):
                return validPaneIDs.contains(id) ? .panel(id) : nil
            case let .split(axis, children, fractions):
                var keptChildren: [MobileWorkspaceLayoutNode] = []
                var keptFractions: [Double] = []
                for (index, child) in children.enumerated() {
                    guard let projected = child.toMobileLayout(validPaneIDs: validPaneIDs) else { continue }
                    keptChildren.append(projected)
                    let frac = index < fractions.count && fractions[index].isFinite && fractions[index] > 0
                        ? fractions[index]
                        : 1.0
                    keptFractions.append(frac)
                }
                guard !keptChildren.isEmpty else { return nil }
                if keptChildren.count == 1 {
                    return keptChildren[0]
                }
                let total = keptFractions.reduce(0, +)
                let normalized = total > 0
                    ? keptFractions.map { $0 / total }
                    : Array(repeating: 1.0 / Double(keptChildren.count), count: keptChildren.count)
                return .split(axis: axis, children: keptChildren, fractions: normalized)
            }
        }
    }

    private struct RawTab: Decodable {
        let id: UUID
        let layout: RawLayoutNode?
        let panes: [RawPane]
        let focusedPaneID: UUID?
        let customTitle: String?
    }

    private struct RawSidebar: Decodable {
        let tab: RawTab
    }

    private struct RawOtherWorkspace: Decodable {
        let id: UUID
        let name: String
        let kind: String?
        let herdrRemote: RawHerdrRemote?
        let selectedTabID: UUID?
        let tabs: [RawTab]
    }

    private struct RawSavedWorkspace: Decodable {
        let version: Int
        let sidebar: RawSidebar?
        let selectedTabID: UUID?
        let tabs: [RawTab]
        let localWorkspaceID: UUID?
        let localWorkspaceName: String?
        let workspaceKind: String?
        let herdrRemote: RawHerdrRemote?
        let otherLocalWorkspaces: [RawOtherWorkspace]?
    }

    public let fileURL: URL
    private var lastRawHash: [UInt8]?
    private var revision: UInt64 = 0
    private var latestSnapshot: MobileWorkspaceSnapshot
    private var subscribers: [UUID: AsyncStream<MobileWorkspaceSnapshot>.Continuation] = [:]
    private var pollTask: Task<Void, Never>?
    #if canImport(Darwin)
    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    #endif

    public init(fileURL: URL = SanttyHomePaths.workspaceFileURL()) {
        self.fileURL = fileURL
        self.latestSnapshot = MobileWorkspaceSnapshot(available: false)
    }

    public func start() {
        _ = reloadIfChanged()
        #if canImport(Darwin)
        startDirectoryWatcher()
        #endif
        if pollTask == nil {
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, !Task.isCancelled else { break }
                    await self.reloadAndBroadcastIfChanged()
                }
            }
        }
    }

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        #if canImport(Darwin)
        dirSource?.cancel()
        dirSource = nil
        if dirFD >= 0 {
            _ = PlatformPOSIX.close(fd: dirFD)
            dirFD = -1
        }
        #endif
        for cont in subscribers.values {
            cont.finish()
        }
        subscribers.removeAll()
    }

    public func currentSnapshot() -> MobileWorkspaceSnapshot {
        _ = reloadIfChanged()
        return latestSnapshot
    }

    public func subscribe() -> (snapshot: MobileWorkspaceSnapshot, stream: AsyncStream<MobileWorkspaceSnapshot>) {
        let snap = currentSnapshot()
        let id = UUID()
        let (stream, cont) = AsyncStream<MobileWorkspaceSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(16))
        subscribers[id] = cont
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return (snap, stream)
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    #if canImport(Darwin)
    private func startDirectoryWatcher() {
        guard dirSource == nil else { return }
        let dirPath = fileURL.deletingLastPathComponent().path
        let fd = open(dirPath, O_EVTONLY)
        guard fd >= 0 else { return }
        dirFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { await self?.reloadAndBroadcastIfChanged() }
        }
        source.resume()
        dirSource = source
    }
    #endif

    private func reloadAndBroadcastIfChanged() {
        if reloadIfChanged() {
            let snap = latestSnapshot
            for cont in subscribers.values {
                cont.yield(snap)
            }
        }
    }

    @discardableResult
    private func reloadIfChanged() -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= Self.maximumBytes,
              let data = try? Data(contentsOf: fileURL) else {
            if latestSnapshot.available {
                lastRawHash = nil
                revision &+= 1
                latestSnapshot = MobileWorkspaceSnapshot(
                    available: false,
                    revision: revision,
                    updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                    selectedWorkspaceID: nil,
                    workspaces: []
                )
                return true
            }
            return false
        }

        let hash = PlatformSHA256.digest(data)
        if hash == lastRawHash {
            return false
        }

        guard let raw = try? JSONDecoder().decode(RawSavedWorkspace.self, from: data),
              raw.version == Self.supportedVersion else {
            return false
        }

        lastRawHash = hash
        revision &+= 1
        latestSnapshot = project(raw, revision: revision)
        return true
    }

    private func project(_ raw: RawSavedWorkspace, revision: UInt64) -> MobileWorkspaceSnapshot {
        var items: [MobileWorkspaceItem] = []

        let primaryID = raw.localWorkspaceID ?? Self.defaultMainWorkspaceID
        let primaryName = (raw.localWorkspaceName?.isEmpty == false)
            ? raw.localWorkspaceName!
            : (raw.herdrRemote?.name ?? "Workspace")
        let primaryKind: MobileWorkspaceKind = raw.workspaceKind == "herdr" ? .herdr : .local

        items.append(
            MobileWorkspaceItem(
                id: primaryID,
                name: primaryName,
                kind: primaryKind,
                isSidebar: false,
                remoteCoreID: raw.herdrRemote?.id,
                remoteCoreName: raw.herdrRemote?.name,
                selectedTabID: raw.selectedTabID,
                tabs: raw.tabs.map(projectTab)
            )
        )

        for other in raw.otherLocalWorkspaces ?? [] {
            let kind: MobileWorkspaceKind = other.kind == "herdr" ? .herdr : .local
            items.append(
                MobileWorkspaceItem(
                    id: other.id,
                    name: other.name,
                    kind: kind,
                    isSidebar: false,
                    remoteCoreID: other.herdrRemote?.id,
                    remoteCoreName: other.herdrRemote?.name,
                    selectedTabID: other.selectedTabID,
                    tabs: other.tabs.map(projectTab)
                )
            )
        }

        if let sidebar = raw.sidebar, !sidebar.tab.panes.isEmpty {
            items.append(
                MobileWorkspaceItem(
                    id: Self.sidebarWorkspaceID,
                    name: "Sidebar",
                    kind: .herdr,
                    isSidebar: true,
                    remoteCoreID: nil,
                    remoteCoreName: nil,
                    selectedTabID: sidebar.tab.id,
                    tabs: [projectTab(sidebar.tab)]
                )
            )
        }

        return MobileWorkspaceSnapshot(
            available: true,
            revision: revision,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            selectedWorkspaceID: primaryID,
            workspaces: items
        )
    }

    private func projectTab(_ raw: RawTab) -> MobileWorkspaceTab {
        let orderedIDs = raw.layout?.orderedPaneIDs() ?? []
        let byID = Dictionary(uniqueKeysWithValues: raw.panes.map { ($0.id, $0) })
        var ordered: [RawPane] = []
        var seen = Set<UUID>()
        for id in orderedIDs {
            if let pane = byID[id], seen.insert(id).inserted {
                ordered.append(pane)
            }
        }
        for pane in raw.panes where seen.insert(pane.id).inserted {
            ordered.append(pane)
        }

        let projectedPanes = ordered.map(projectPane)
        let title: String
        if let custom = raw.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            title = custom
        } else if let focusedID = raw.focusedPaneID,
                  let focused = projectedPanes.first(where: { $0.id == focusedID }) {
            title = focused.displayTitle
        } else {
            title = projectedPanes.first?.displayTitle ?? "Tab"
        }

        let validPaneIDs = Set(projectedPanes.map(\.id))
        let projectedLayout = raw.layout?.toMobileLayout(validPaneIDs: validPaneIDs)

        return MobileWorkspaceTab(
            id: raw.id,
            title: title,
            focusedPaneID: raw.focusedPaneID,
            panes: projectedPanes,
            layout: projectedLayout
        )
    }

    private func projectPane(_ raw: RawPane) -> MobileWorkspacePane {
        let kind = MobileWorkspacePaneKind(rawValue: raw.kind) ?? .localTerminal
        let herdr = raw.herdr.map {
            MobileWorkspaceHerdrBinding(
                coreID: $0.coreID,
                address: $0.address,
                remote: $0.remote == true,
                viewerOnly: raw.herdrViewer == true
            )
        }
        let agentSession = raw.agentSession.map {
            MobileWorkspaceAgentSession(
                providerID: $0.providerID,
                threadID: $0.threadID,
                sessionID: $0.sessionID,
                modelID: $0.modelID,
                reasoningEffort: $0.reasoningEffort,
                permissionMode: $0.permissionMode
            )
        }
        return MobileWorkspacePane(
            id: raw.id,
            kind: kind,
            name: raw.name,
            title: raw.title,
            cwd: raw.cwd,
            browserURL: raw.browserURL,
            herdr: herdr,
            agentSession: agentSession
        )
    }
}
