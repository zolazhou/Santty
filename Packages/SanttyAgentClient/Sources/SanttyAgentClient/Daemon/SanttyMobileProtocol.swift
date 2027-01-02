import Foundation

// MARK: - Binary Herdr Frame (wire-compatible with HerdrCoreFrame)

public struct HerdrBridgeFrame: Sendable, Equatable {
    public enum Kind {
        public static let data: UInt8 = 0
        public static let credit: UInt8 = 1
        public static let detach: UInt8 = 2
        public static let resize: UInt8 = 3
        public static let displayFacts: UInt8 = 5
    }

    public static let headerByteCount = 9
    public static let maximumPayload = 16 * 1024 * 1024

    public let channel: UInt32
    public let kind: UInt8
    public let payload: Data

    public init(channel: UInt32, kind: UInt8, payload: Data = Data()) {
        self.channel = channel
        self.kind = kind
        self.payload = payload
    }

    public func encoded() -> Data {
        var out = Data()
        out.reserveCapacity(Self.headerByteCount + payload.count)
        out.append(Self.littleEndianBytes(channel))
        out.append(kind)
        out.append(Self.littleEndianBytes(UInt32(payload.count)))
        out.append(payload)
        return out
    }

    public static func decodeHeader(_ bytes: Data) throws -> (channel: UInt32, kind: UInt8, length: Int) {
        guard bytes.count == headerByteCount else {
            throw AgentTransportError("Invalid Herdr binary frame header", kind: .protocolError)
        }
        let channel = bytes.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
        }
        let kind = bytes[bytes.startIndex + 4]
        let length = bytes.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 5, as: UInt32.self))
        }
        guard length <= maximumPayload else {
            throw AgentTransportError("Oversized Herdr binary frame (\(length) bytes)", kind: .protocolError)
        }
        return (channel, kind, Int(length))
    }

    public static func decode(_ bytes: Data) throws -> HerdrBridgeFrame {
        guard bytes.count >= headerByteCount else {
            throw AgentTransportError("Truncated Herdr binary frame", kind: .protocolError)
        }
        let headerSlice = Data(bytes.prefix(headerByteCount))
        let (channel, kind, length) = try decodeHeader(headerSlice)
        guard bytes.count == headerByteCount + length else {
            throw AgentTransportError("Herdr binary frame length mismatch", kind: .protocolError)
        }
        let payload = length == 0 ? Data() : Data(bytes.dropFirst(headerByteCount))
        return HerdrBridgeFrame(channel: channel, kind: kind, payload: payload)
    }

    public static func creditPayload(bytes: Int) -> Data {
        littleEndianBytes(UInt32(max(0, bytes)))
    }

    public static func resizePayload(columns: UInt16, rows: UInt16) -> Data {
        littleEndianBytes(columns) + littleEndianBytes(rows)
    }

    public static func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Data($0) }
    }
}

// MARK: - Herdr Bridge RPC Models

public struct HerdrBridgeMachine: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let state: String
    public let why: String?
    public let target: String?
    public let host: String?
    public let version: String?

    public init(
        id: String,
        name: String,
        state: String,
        why: String? = nil,
        target: String? = nil,
        host: String? = nil,
        version: String? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.why = why
        self.target = target
        self.host = host
        self.version = version
    }

    public var isConnected: Bool { state == "connected" }
}

public struct HerdrBridgeProgramStatus: Codable, Sendable, Equatable {
    public let state: String
    public let app: String?
    public let title: String?
    public let msg: String?
    public let kind: String?
    public let progress: UInt8?

    public init(
        state: String,
        app: String? = nil,
        title: String? = nil,
        msg: String? = nil,
        kind: String? = nil,
        progress: UInt8? = nil
    ) {
        self.state = state
        self.app = app
        self.title = title
        self.msg = msg
        self.kind = kind
        self.progress = progress
    }
}

public struct HerdrBridgeTerminalForeground: Codable, Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let cwd: String

    public init(pid: Int32, name: String, cwd: String) {
        self.pid = pid
        self.name = name
        self.cwd = cwd
    }
}

public struct HerdrBridgeTerminal: Codable, Sendable, Equatable, Identifiable {
    public let coreID: String
    public let address: String
    public let remote: Bool
    public let pid: Int32?
    public let title: String
    public let cwd: String
    public let state: String
    public let reason: String?
    public let foreground: HerdrBridgeTerminalForeground?
    public let cols: UInt16
    public let rows: UInt16
    public let exitCode: Int32?
    public let status: HerdrBridgeProgramStatus?
    public let records: [String: HerdrBridgeProgramStatus]?
    public let reported: Bool?
    public let turn: UInt64?
    public let statusMs: UInt64?
    public let parent: String?
    public let template: String?

    public var id: String { routedAddress }
    public var routedAddress: String { remote ? "\(coreID)/\(address)" : address }
    public var isLive: Bool { state == "live" && reason == nil }

    public init(
        coreID: String,
        address: String,
        remote: Bool,
        pid: Int32? = nil,
        title: String,
        cwd: String,
        state: String,
        reason: String? = nil,
        foreground: HerdrBridgeTerminalForeground? = nil,
        cols: UInt16,
        rows: UInt16,
        exitCode: Int32? = nil,
        status: HerdrBridgeProgramStatus? = nil,
        records: [String: HerdrBridgeProgramStatus]? = nil,
        reported: Bool? = nil,
        turn: UInt64? = nil,
        statusMs: UInt64? = nil,
        parent: String? = nil,
        template: String? = nil
    ) {
        self.coreID = coreID
        self.address = address
        self.remote = remote
        self.pid = pid
        self.title = title
        self.cwd = cwd
        self.state = state
        self.reason = reason
        self.foreground = foreground
        self.cols = cols
        self.rows = rows
        self.exitCode = exitCode
        self.status = status
        self.records = records
        self.reported = reported
        self.turn = turn
        self.statusMs = statusMs
        self.parent = parent
        self.template = template
    }
}

public struct HerdrBridgeStatusResult: Codable, Sendable, Equatable {
    public let available: Bool
    public let coreID: String?
    public let coreName: String?
    public let version: String?
    public let error: String?
    public let machines: [HerdrBridgeMachine]

    public init(
        available: Bool,
        coreID: String? = nil,
        coreName: String? = nil,
        version: String? = nil,
        error: String? = nil,
        machines: [HerdrBridgeMachine] = []
    ) {
        self.available = available
        self.coreID = coreID
        self.coreName = coreName
        self.version = version
        self.error = error
        self.machines = machines
    }
}

public struct HerdrBridgeTerminalListParams: Codable, Sendable, Equatable {
    public let includeFinished: Bool
    public let coreID: String?
    public let paneID: UUID?

    public init(includeFinished: Bool = false, coreID: String? = nil, paneID: UUID? = nil) {
        self.paneID = paneID
        self.includeFinished = includeFinished
        self.coreID = coreID
    }
}

public struct HerdrBridgeTerminalListResult: Codable, Sendable, Equatable {
    public let coreID: String?
    public let terminals: [HerdrBridgeTerminal]
    public let paneID: UUID?

    public init(coreID: String?, terminals: [HerdrBridgeTerminal], paneID: UUID? = nil) {
        self.paneID = paneID
        self.coreID = coreID
        self.terminals = terminals
    }
}

public struct HerdrBridgeTerminalRunParams: Codable, Sendable, Equatable {
    public let workingDirectory: String?
    public let remoteCoreID: String?
    public let expectedCoreID: String?
    public let paneID: UUID?

    public init(
        workingDirectory: String? = nil,
        remoteCoreID: String? = nil,
        paneID: UUID? = nil,
        expectedCoreID: String? = nil
    ) {
        self.expectedCoreID = expectedCoreID
        self.workingDirectory = workingDirectory
        self.remoteCoreID = remoteCoreID
        self.paneID = paneID
    }
}

public struct HerdrBridgeTerminalRunResult: Codable, Sendable, Equatable {
    public let terminal: HerdrBridgeTerminal

    public init(terminal: HerdrBridgeTerminal) {
        self.terminal = terminal
    }
}

public struct HerdrBridgeTerminalAttachParams: Codable, Sendable, Equatable {
    public let coreID: String
    public let address: String
    public let remote: Bool
    public let cols: UInt16
    public let rows: UInt16
    public let historyLines: Int
    public let observe: Bool
    public let display: [String: AgentJSONValue]?

    public init(
        coreID: String,
        address: String,
        remote: Bool,
        cols: UInt16,
        rows: UInt16,
        historyLines: Int = 2000,
        observe: Bool = false,
        display: [String: AgentJSONValue]? = nil
    ) {
        self.coreID = coreID
        self.address = address
        self.remote = remote
        self.cols = cols
        self.rows = rows
        self.historyLines = historyLines
        self.observe = observe
        self.display = display
    }
}

public struct HerdrBridgeTerminalAttachResult: Codable, Sendable, Equatable {
    public let channel: UInt32
    public let terminal: HerdrBridgeTerminal

    public init(channel: UInt32, terminal: HerdrBridgeTerminal) {
        self.channel = channel
        self.terminal = terminal
    }
}

public struct HerdrBridgeTerminalDetachParams: Codable, Sendable, Equatable {
    public let channel: UInt32

    public init(channel: UInt32) {
        self.channel = channel
    }
}

public struct HerdrBridgeTerminalKillParams: Codable, Sendable, Equatable {
    public let coreID: String
    public let address: String
    public let remote: Bool

    public init(coreID: String, address: String, remote: Bool) {
        self.coreID = coreID
        self.address = address
        self.remote = remote
    }
}

public struct HerdrBridgeEventPayload: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case snapshot
        case terminalUpdated
        case terminalRemoved
        case machinesUpdated
        case disconnected
    }

    public let kind: Kind
    public let coreID: String?
    public let coreName: String?
    public let terminals: [HerdrBridgeTerminal]?
    public let terminal: HerdrBridgeTerminal?
    public let removedRoutedAddress: String?
    public let machines: [HerdrBridgeMachine]?
    public let error: String?

    public init(
        kind: Kind,
        coreID: String? = nil,
        coreName: String? = nil,
        terminals: [HerdrBridgeTerminal]? = nil,
        terminal: HerdrBridgeTerminal? = nil,
        removedRoutedAddress: String? = nil,
        machines: [HerdrBridgeMachine]? = nil,
        error: String? = nil
    ) {
        self.kind = kind
        self.coreID = coreID
        self.coreName = coreName
        self.terminals = terminals
        self.terminal = terminal
        self.removedRoutedAddress = removedRoutedAddress
        self.machines = machines
        self.error = error
    }
}

// MARK: - Mac Workspace Read-Only Projection DTOs

public enum MobileWorkspaceKind: String, Codable, Sendable, Equatable {
    case local
    case herdr
}

public enum MobileWorkspacePaneKind: String, Codable, Sendable, Equatable {
    case localTerminal
    case herdrTerminal
    case browser
    case workspaces
    case agents
    case agentSession
}

public struct MobileWorkspaceHerdrBinding: Codable, Sendable, Equatable, Hashable {
    public let coreID: String
    public let address: String
    public let remote: Bool
    public let viewerOnly: Bool

    public var routedAddress: String { remote ? "\(coreID)/\(address)" : address }

    public init(coreID: String, address: String, remote: Bool, viewerOnly: Bool = false) {
        self.coreID = coreID
        self.address = address
        self.remote = remote
        self.viewerOnly = viewerOnly
    }
}

public struct MobileWorkspaceAgentSession: Codable, Sendable, Equatable, Hashable {
    public let providerID: String
    public let threadID: UUID?
    public let sessionID: String?
    public let modelID: String?
    public let reasoningEffort: String?
    public let permissionMode: String?

    public init(
        providerID: String,
        threadID: UUID? = nil,
        sessionID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: String? = nil
    ) {
        self.providerID = providerID
        self.threadID = threadID
        self.sessionID = sessionID
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.permissionMode = permissionMode
    }
}

public struct MobileWorkspacePane: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let kind: MobileWorkspacePaneKind
    public let name: String?
    public let title: String
    public let cwd: String?
    public let browserURL: String?
    public let herdr: MobileWorkspaceHerdrBinding?
    public let agentSession: MobileWorkspaceAgentSession?

    public var displayTitle: String {
        if let name, !name.isEmpty { return name }
        if !title.isEmpty { return title }
        switch kind {
        case .localTerminal: return "Local Terminal"
        case .herdrTerminal: return herdr?.address ?? "Terminal"
        case .agentSession: return agentSession?.providerID.capitalized ?? "Agent"
        case .agents: return "Agents"
        case .browser: return browserURL ?? "Browser"
        case .workspaces: return "Workspaces"
        }
    }

    public init(
        id: UUID,
        kind: MobileWorkspacePaneKind,
        name: String? = nil,
        title: String,
        cwd: String? = nil,
        browserURL: String? = nil,
        herdr: MobileWorkspaceHerdrBinding? = nil,
        agentSession: MobileWorkspaceAgentSession? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.title = title
        self.cwd = cwd
        self.browserURL = browserURL
        self.herdr = herdr
        self.agentSession = agentSession
    }
}

public enum MobileWorkspaceSplitAxis: String, Codable, Sendable, Equatable, Hashable {
    case horizontal
    case vertical
}

public indirect enum MobileWorkspaceLayoutNode: Codable, Sendable, Equatable, Hashable {
    case panel(UUID)
    case split(axis: MobileWorkspaceSplitAxis, children: [MobileWorkspaceLayoutNode], fractions: [Double])

    public var paneIDsInOrder: [UUID] {
        switch self {
        case let .panel(id):
            return [id]
        case let .split(_, children, _):
            return children.flatMap(\.paneIDsInOrder)
        }
    }

    public func normalizedFractions(for count: Int, raw: [Double]) -> [Double] {
        guard count > 0 else { return [] }
        guard raw.count == count else {
            return Array(repeating: 1.0 / Double(count), count: count)
        }
        let clamped = raw.map { ($0.isFinite && $0 > 0) ? $0 : 0 }
        let sum = clamped.reduce(0, +)
        guard sum > 0 else {
            return Array(repeating: 1.0 / Double(count), count: count)
        }
        return clamped.map { $0 / sum }
    }
}

public struct MobileWorkspaceTab: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let title: String
    public let focusedPaneID: UUID?
    public let panes: [MobileWorkspacePane]
    public let layout: MobileWorkspaceLayoutNode?

    public init(
        id: UUID,
        title: String,
        focusedPaneID: UUID? = nil,
        panes: [MobileWorkspacePane],
        layout: MobileWorkspaceLayoutNode? = nil
    ) {
        self.id = id
        self.title = title
        self.focusedPaneID = focusedPaneID
        self.panes = panes
        self.layout = layout
    }
}

public struct MobileWorkspaceItem: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let kind: MobileWorkspaceKind
    public let isSidebar: Bool
    public let remoteCoreID: String?
    public let remoteCoreName: String?
    public let selectedTabID: UUID?
    public let tabs: [MobileWorkspaceTab]

    public init(
        id: UUID,
        name: String,
        kind: MobileWorkspaceKind,
        isSidebar: Bool = false,
        remoteCoreID: String? = nil,
        remoteCoreName: String? = nil,
        selectedTabID: UUID? = nil,
        tabs: [MobileWorkspaceTab]
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.isSidebar = isSidebar
        self.remoteCoreID = remoteCoreID
        self.remoteCoreName = remoteCoreName
        self.selectedTabID = selectedTabID
        self.tabs = tabs
    }
}

public struct MobileWorkspaceSnapshot: Codable, Sendable, Equatable {
    public let available: Bool
    public let revision: UInt64
    public let updatedAtMs: Int64
    public let selectedWorkspaceID: UUID?
    public let workspaces: [MobileWorkspaceItem]

    public init(
        available: Bool,
        revision: UInt64 = 0,
        updatedAtMs: Int64 = 0,
        selectedWorkspaceID: UUID? = nil,
        workspaces: [MobileWorkspaceItem] = []
    ) {
        self.available = available
        self.revision = revision
        self.updatedAtMs = updatedAtMs
        self.selectedWorkspaceID = selectedWorkspaceID
        self.workspaces = workspaces
    }
}

// MARK: - Mobile Pairing & Endpoint Discovery DTOs

public enum MobileEndpointKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case lan
    case tailscale
    case custom
    case tunnel
    case relay
}

public struct MobileEndpointHint: Codable, Sendable, Equatable, Hashable {
    public let kind: MobileEndpointKind
    public let host: String
    public let port: UInt16
    public let useTLS: Bool
    public let path: String
    public let label: String?
    /// Optional local network interface name on the host (e.g. `en0`, `utun4`, `bridge100`).
    public let interfaceName: String?
    /// For `.relay` endpoints: the normalized relay base URL (e.g. `https://relay.example.com`).
    public let relayURL: String?
    /// For `.relay` endpoints: the self-certifying 32-char lowercase hex `relayHostID`.
    public let relayHostID: String?
    /// Host Ed25519 public key (base64url no-pad) used to verify E2E handshake signatures.
    public let hostPubKey: String?
    /// Optional client relay access token (`X-Santty-Relay-Token`) if required by the relay.
    public let relayToken: String?

    public init(
        kind: MobileEndpointKind,
        host: String,
        port: UInt16,
        useTLS: Bool = false,
        path: String = "/ws",
        label: String? = nil,
        interfaceName: String? = nil,
        relayURL: String? = nil,
        relayHostID: String? = nil,
        hostPubKey: String? = nil,
        relayToken: String? = nil
    ) {
        self.kind = kind
        self.host = host
        self.port = port
        self.useTLS = useTLS
        self.path = path
        self.label = label
        self.interfaceName = interfaceName
        self.relayURL = relayURL
        self.relayHostID = relayHostID
        self.hostPubKey = hostPubKey
        self.relayToken = relayToken
    }
}

public struct MobileRelayConfiguration: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var relayURL: String
    public var hostToken: String
    public var clientToken: String

    public init(
        enabled: Bool = false,
        relayURL: String = "",
        hostToken: String = "",
        clientToken: String = ""
    ) {
        self.enabled = enabled
        self.relayURL = relayURL
        self.hostToken = hostToken
        self.clientToken = clientToken
    }
}

public struct MobileRelayStatus: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let state: String
    public let relayURL: String?
    public let relayHostID: String?
    public let hostPubKey: String?
    public let latencyMs: Int?
    public let activeStreams: Int
    public let lastError: String?
    public let hasHostToken: Bool
    public let hasClientToken: Bool

    public init(
        enabled: Bool = false,
        state: String = "disabled",
        relayURL: String? = nil,
        relayHostID: String? = nil,
        hostPubKey: String? = nil,
        latencyMs: Int? = nil,
        activeStreams: Int = 0,
        lastError: String? = nil,
        hasHostToken: Bool = false,
        hasClientToken: Bool = false
    ) {
        self.enabled = enabled
        self.state = state
        self.relayURL = relayURL
        self.relayHostID = relayHostID
        self.hostPubKey = hostPubKey
        self.latencyMs = latencyMs
        self.activeStreams = activeStreams
        self.lastError = lastError
        self.hasHostToken = hasHostToken
        self.hasClientToken = hasClientToken
    }
}

public struct MobileHostEndpointsResult: Codable, Sendable, Equatable {
    public let hostID: String
    public let hostName: String
    public let port: UInt16
    public let hostPubKey: String?
    public let relayHostID: String?
    public let endpoints: [MobileEndpointHint]

    public init(
        hostID: String,
        hostName: String,
        port: UInt16,
        hostPubKey: String? = nil,
        relayHostID: String? = nil,
        endpoints: [MobileEndpointHint]
    ) {
        self.hostID = hostID
        self.hostName = hostName
        self.port = port
        self.hostPubKey = hostPubKey
        self.relayHostID = relayHostID
        self.endpoints = endpoints
    }
}

public struct MobilePairingQRPayload: Codable, Sendable, Equatable {
    public let version: Int
    public let hostName: String
    public let daemonID: String
    public let hostID: String?
    public let hostPubKey: String?
    public let relayHostID: String?
    public let hosts: [String]
    public let port: UInt16
    public let pairingCode: String
    public let endpoints: [MobileEndpointHint]?

    public init(
        version: Int = 1,
        hostName: String,
        daemonID: String,
        hostID: String? = nil,
        hostPubKey: String? = nil,
        relayHostID: String? = nil,
        hosts: [String],
        port: UInt16,
        pairingCode: String,
        endpoints: [MobileEndpointHint]? = nil
    ) {
        self.version = version
        self.hostName = hostName
        self.daemonID = daemonID
        self.hostID = hostID
        self.hostPubKey = hostPubKey
        self.relayHostID = relayHostID
        self.hosts = hosts
        self.port = port
        self.pairingCode = pairingCode
        self.endpoints = endpoints
    }
}

public struct MobilePairRequest: Codable, Sendable, Equatable {
    public let pairingCode: String
    public let deviceName: String

    public init(pairingCode: String, deviceName: String) {
        self.pairingCode = pairingCode
        self.deviceName = deviceName
    }
}

public struct MobilePairResponse: Codable, Sendable, Equatable {
    public let token: String
    public let deviceID: String
    public let daemonID: String
    public let hostID: String?
    public let hostPubKey: String?
    public let relayHostID: String?
    public let hostName: String
    public let protocolVersion: Int
    public let endpoints: [MobileEndpointHint]?

    public init(
        token: String,
        deviceID: String,
        daemonID: String,
        hostID: String? = nil,
        hostPubKey: String? = nil,
        relayHostID: String? = nil,
        hostName: String,
        protocolVersion: Int,
        endpoints: [MobileEndpointHint]? = nil
    ) {
        self.token = token
        self.deviceID = deviceID
        self.daemonID = daemonID
        self.hostID = hostID
        self.hostPubKey = hostPubKey
        self.relayHostID = relayHostID
        self.hostName = hostName
        self.protocolVersion = protocolVersion
        self.endpoints = endpoints
    }
}

public struct MobileDeviceSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let createdAtMs: Int64
    public let lastSeenAtMs: Int64

    public init(id: String, name: String, createdAtMs: Int64, lastSeenAtMs: Int64) {
        self.id = id
        self.name = name
        self.createdAtMs = createdAtMs
        self.lastSeenAtMs = lastSeenAtMs
    }
}

public struct MobileServerStatus: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let listening: Bool
    public let bindHost: String
    public let port: UInt16
    public let hostName: String
    public let daemonID: String
    public let hostID: String?
    public let hostPubKey: String?
    public let relayHostID: String?
    public let addresses: [String]
    public let endpoints: [MobileEndpointHint]?
    public let devices: [MobileDeviceSummary]
    public let lastError: String?
    public let relay: MobileRelayStatus?

    public init(
        enabled: Bool,
        listening: Bool,
        bindHost: String,
        port: UInt16,
        hostName: String,
        daemonID: String,
        hostID: String? = nil,
        hostPubKey: String? = nil,
        relayHostID: String? = nil,
        addresses: [String],
        endpoints: [MobileEndpointHint]? = nil,
        devices: [MobileDeviceSummary],
        lastError: String? = nil,
        relay: MobileRelayStatus? = nil
    ) {
        self.enabled = enabled
        self.listening = listening
        self.bindHost = bindHost
        self.port = port
        self.hostName = hostName
        self.daemonID = daemonID
        self.hostID = hostID
        self.hostPubKey = hostPubKey
        self.relayHostID = relayHostID
        self.addresses = addresses
        self.endpoints = endpoints
        self.devices = devices
        self.lastError = lastError
        self.relay = relay
    }
}

public struct MobileServerConfigureParams: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let bindHost: String?
    public let port: UInt16?
    public let relayEnabled: Bool?
    public let relayURL: String?
    /// When non-nil, updates the saved relay host token; pass empty string to clear.
    public let relayHostToken: String?
    /// When non-nil, updates the saved optional client relay token; pass empty string to clear.
    public let relayClientToken: String?

    public init(
        enabled: Bool,
        bindHost: String? = nil,
        port: UInt16? = nil,
        relayEnabled: Bool? = nil,
        relayURL: String? = nil,
        relayHostToken: String? = nil,
        relayClientToken: String? = nil
    ) {
        self.enabled = enabled
        self.bindHost = bindHost
        self.port = port
        self.relayEnabled = relayEnabled
        self.relayURL = relayURL
        self.relayHostToken = relayHostToken
        self.relayClientToken = relayClientToken
    }
}

public struct MobilePairCreateResult: Codable, Sendable, Equatable {
    public let payload: MobilePairingQRPayload
    public let expiresAtMs: Int64

    public init(payload: MobilePairingQRPayload, expiresAtMs: Int64) {
        self.payload = payload
        self.expiresAtMs = expiresAtMs
    }
}

struct MobileDevicePorts: Codable, Sendable, Equatable {
    let deviceID: String
    /// Omitted to query. Replacing or clearing the list also revokes self-service.
    let ports: [UInt16]?
    var selfService: Bool? = nil
}

public struct MobileRevokeDeviceParams: Codable, Sendable, Equatable {
    public let deviceID: String

    public init(deviceID: String) {
        self.deviceID = deviceID
    }
}

public extension MobileEndpointKind {
    static let defaultPort: UInt16 = 47821

    private static func isRFC1918PrivateIPv4(_ octets: [Int]) -> Bool {
        (octets[0] == 192 && octets[1] == 168)
            || octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1]))
    }

    static func classify(for host: String) -> MobileEndpointKind {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasSuffix(".ts.net") {
            return .tailscale
        }
        if trimmed.hasSuffix(".local") {
            return .lan
        }
        let octets = trimmed.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return .custom
        }
        if octets[0] == 100, (64...127).contains(octets[1]) {
            return .tailscale
        }
        if Self.isRFC1918PrivateIPv4(octets) {
            return .lan
        }
        return .custom
    }
}
