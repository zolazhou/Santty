import Foundation
import Network
import Observation
import SanttyAgentClient

// MARK: - Virtual Host & Multi-Endpoint Models

enum HostEndpointSource: String, Codable, Sendable, Equatable, Hashable {
    case manual
    case discovered
}

/// Extensible transport descriptor for a single route to a virtual Santty host.
/// Phase 1 executes `.webSocket` (and `.tunnel` when backed by a `ws://`/`wss://` URL);
/// `.relay` is reserved in the schema and dialer abstraction for future relay servers.
enum HostEndpointTransport: Codable, Sendable, Equatable, Hashable {
    case webSocket(host: String, port: UInt16, useTLS: Bool, path: String = "/ws")
    case tunnel(url: String, provider: String? = nil, headers: [String: String]? = nil)
    case relay(relayURL: String, hostID: String, relayTokenRef: String? = nil)

    var displayAddress: String {
        switch self {
        case let .webSocket(host, port, useTLS, path):
            let normalizedPath = SanttyMobilePairingClient.normalizedWebSocketPath(path)
            let scheme = useTLS ? "wss" : "ws"
            let base = "\(host):\(port)"
            if useTLS || normalizedPath != "/ws" {
                return "\(scheme)://\(base)\(normalizedPath)"
            }
            return base
        case let .tunnel(url, provider, _):
            if let provider, !provider.isEmpty {
                return "\(provider) · \(url)"
            }
            return url
        case let .relay(relayURL, _, _):
            return relayURL
        }
    }

    var webSocketURL: URL? {
        switch self {
        case let .webSocket(host, port, useTLS, path):
            return SanttyMobilePairingClient.webSocketURL(
                host: host,
                port: port,
                useTLS: useTLS,
                path: path
            )
        case let .tunnel(rawURL, _, _):
            let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
                if scheme == "ws" || scheme == "wss" {
                    return url
                }
                if scheme == "https" || scheme == "http" {
                    var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                    comps?.scheme = scheme == "https" ? "wss" : "ws"
                    if comps?.path.isEmpty != false || comps?.path == "/" {
                        comps?.path = "/ws"
                    }
                    return comps?.url
                }
            }
            return nil
        case .relay:
            return nil
        }
    }

    var additionalHeaders: [String: String] {
        switch self {
        case let .tunnel(_, _, headers):
            return headers ?? [:]
        case .webSocket, .relay:
            return [:]
        }
    }

    var normalizedKey: String {
        switch self {
        case let .webSocket(host, port, useTLS, path):
            let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let cleanPath = SanttyMobilePairingClient.normalizedWebSocketPath(path)
            return "ws|\(useTLS ? 1 : 0)|\(cleanHost)|\(port)|\(cleanPath)"
        case let .tunnel(url, provider, _):
            return "tunnel|\((provider ?? "").lowercased())|\(url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        case let .relay(relayURL, hostID, _):
            return "relay|\(relayURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())|\(hostID.lowercased())"
        }
    }

    var isSupportedNow: Bool {
        switch self {
        case .webSocket:
            return true
        case .tunnel:
            return webSocketURL != nil
        case let .relay(relayURL, hostID, _):
            return RelayURLBuilder.clientConnectURL(baseURL: relayURL, relayHostID: hostID) != nil
        }
    }
}

struct HostEndpoint: Codable, Sendable, Equatable, Identifiable, Hashable {
    let id: UUID
    var label: String
    var kind: MobileEndpointKind
    var transport: HostEndpointTransport
    var source: HostEndpointSource
    var isEnabled: Bool
    var lastSucceededAt: Date?

    init(
        id: UUID = UUID(),
        label: String? = nil,
        kind: MobileEndpointKind,
        transport: HostEndpointTransport,
        source: HostEndpointSource = .manual,
        isEnabled: Bool = true,
        lastSucceededAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = {
            let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? Self.defaultLabel(for: kind) : trimmed
        }()
        self.transport = transport
        self.source = source
        self.isEnabled = isEnabled
        self.lastSucceededAt = lastSucceededAt
    }

    var displayAddress: String {
        transport.displayAddress
    }

    static func defaultLabel(for kind: MobileEndpointKind) -> String {
        switch kind {
        case .lan: "LAN"
        case .tailscale: "Tailscale"
        case .custom: "Direct"
        case .tunnel: "Tunnel"
        case .relay: "Relay"
        }
    }

    static func classifyKind(forHost rawHost: String) -> MobileEndpointKind {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
        if (octets[0] == 192 && octets[1] == 168)
            || octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1])) {
            return .lan
        }
        return .custom
    }

    static func fromHint(_ hint: MobileEndpointHint) -> HostEndpoint {
        if hint.kind == .relay,
           let relayURL = hint.relayURL, !relayURL.isEmpty,
           let relayHostID = hint.relayHostID, !relayHostID.isEmpty {
            return HostEndpoint(
                label: hint.label ?? defaultLabel(for: .relay),
                kind: .relay,
                transport: .relay(
                    relayURL: relayURL,
                    hostID: relayHostID,
                    relayTokenRef: hint.relayToken
                ),
                source: .discovered,
                isEnabled: true
            )
        }
        return HostEndpoint(
            label: hint.label ?? defaultLabel(for: hint.kind),
            kind: hint.kind,
            transport: .webSocket(
                host: hint.host,
                port: hint.port,
                useTLS: hint.useTLS,
                path: hint.path
            ),
            source: .discovered,
            isEnabled: true
        )
    }

    static func webSocket(
        id: UUID = UUID(),
        host: String,
        port: UInt16 = 47821,
        useTLS: Bool = false,
        path: String = "/ws",
        kind: MobileEndpointKind? = nil,
        label: String? = nil,
        source: HostEndpointSource = .manual,
        isEnabled: Bool = true,
        lastSucceededAt: Date? = nil
    ) -> HostEndpoint {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedKind = kind ?? classifyKind(forHost: trimmedHost)
        return HostEndpoint(
            id: id,
            label: label ?? defaultLabel(for: resolvedKind),
            kind: resolvedKind,
            transport: .webSocket(
                host: trimmedHost,
                port: port,
                useTLS: useTLS,
                path: SanttyMobilePairingClient.normalizedWebSocketPath(path)
            ),
            source: source,
            isEnabled: isEnabled,
            lastSucceededAt: lastSucceededAt
        )
    }
}

enum HostRoutingPolicy: Codable, Sendable, Equatable, Hashable {
    case auto
    case pinned(endpointID: UUID)

    var isAuto: Bool {
        if case .auto = self { return true }
        return false
    }

    var pinnedEndpointID: UUID? {
        if case let .pinned(id) = self { return id }
        return nil
    }
}

struct ActiveRouteInfo: Sendable, Equatable {
    let endpointID: UUID?
    let isBonjour: Bool
    let kind: MobileEndpointKind
    let label: String
    let address: String
    let latencyMs: Int?

    var badgeLabel: String {
        isBonjour ? "Bonjour" : label
    }

    var summaryText: String {
        if let latencyMs {
            return "\(badgeLabel) · \(address) (\(latencyMs) ms)"
        }
        return "\(badgeLabel) · \(address)"
    }
}

/// Virtual paired host representing a single Mac or Linux `santtyd` machine.
/// Authentication tokens in Keychain are bound to `id`; multiple transport routes in `endpoints`
/// and LAN Bonjour discovery all share this virtual device identity without re-pairing.
struct SavedMobileHost: Codable, Sendable, Equatable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var hostID: String?
    var hostPubKey: String?
    var relayHostID: String?
    var daemonID: String
    var deviceID: String
    var bonjourEnabled: Bool
    var autoSyncEndpoints: Bool
    var routingPolicy: HostRoutingPolicy
    var endpoints: [HostEndpoint]
    var lastConnectedEndpointID: UUID?
    var lastConnectedAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        hostID: String? = nil,
        hostPubKey: String? = nil,
        relayHostID: String? = nil,
        daemonID: String,
        deviceID: String,
        bonjourEnabled: Bool = true,
        autoSyncEndpoints: Bool = true,
        routingPolicy: HostRoutingPolicy = .auto,
        endpoints: [HostEndpoint],
        lastConnectedEndpointID: UUID? = nil,
        lastConnectedAt: Date? = Date()
    ) {
        self.id = id
        self.name = name
        self.hostID = hostID
        self.hostPubKey = hostPubKey
        self.relayHostID = relayHostID
        self.daemonID = daemonID
        self.deviceID = deviceID
        self.bonjourEnabled = bonjourEnabled
        self.autoSyncEndpoints = autoSyncEndpoints
        self.routingPolicy = routingPolicy
        self.endpoints = endpoints
        self.lastConnectedEndpointID = lastConnectedEndpointID
        self.lastConnectedAt = lastConnectedAt
    }

    /// Convenience initializer preserving compatibility with single-host / alternate-host callers and tests.
    init(
        id: UUID = UUID(),
        name: String,
        daemonID: String,
        hostID: String? = nil,
        deviceID: String,
        host: String,
        alternateHosts: [String] = [],
        port: UInt16 = 47821,
        useTLS: Bool = false,
        bonjourEnabled: Bool = true,
        autoSyncEndpoints: Bool = true,
        lastConnectedAt: Date? = Date()
    ) {
        var built: [HostEndpoint] = []
        var seen = Set<String>()
        let allAddresses = [host] + alternateHosts
        for (index, addr) in allAddresses.enumerated() {
            let trimmed = addr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let endpoint = HostEndpoint.webSocket(
                host: trimmed,
                port: port,
                useTLS: useTLS,
                source: index == 0 ? .manual : .discovered,
                lastSucceededAt: index == 0 ? lastConnectedAt : nil
            )
            if seen.insert(endpoint.transport.normalizedKey).inserted {
                built.append(endpoint)
            }
        }
        self.init(
            id: id,
            name: name,
            hostID: hostID,
            daemonID: daemonID,
            deviceID: deviceID,
            bonjourEnabled: bonjourEnabled,
            autoSyncEndpoints: autoSyncEndpoints,
            routingPolicy: .auto,
            endpoints: built,
            lastConnectedEndpointID: built.first?.id,
            lastConnectedAt: lastConnectedAt
        )
    }

    var primaryEndpoint: HostEndpoint? {
        if case let .pinned(pinnedID) = routingPolicy,
           let pinned = endpoints.first(where: { $0.id == pinnedID }) {
            return pinned
        }
        if let lastID = lastConnectedEndpointID,
           let last = endpoints.first(where: { $0.id == lastID && $0.isEnabled }) {
            return last
        }
        return endpoints.first(where: \.isEnabled) ?? endpoints.first
    }

    var enabledRouteCount: Int {
        endpoints.filter(\.isEnabled).count + (bonjourEnabled ? 1 : 0)
    }

    var displayAddress: String {
        if let primary = primaryEndpoint {
            return primary.displayAddress
        }
        return bonjourEnabled ? "Bonjour (LAN)" : "No routes configured"
    }

    /// Merges server-advertised endpoints into `.discovered` routes without clobbering `.manual`
    /// routes or resetting a user's explicit `isEnabled == false` preference on a discovered route.
    mutating func mergeDiscoveredHints(_ hints: [MobileEndpointHint]) {
        let manualKeys = Set(
            endpoints
                .filter { $0.source == .manual }
                .map(\.transport.normalizedKey)
        )
        let existingDiscoveredByKey = Dictionary(
            endpoints
                .filter { $0.source == .discovered }
                .map { ($0.transport.normalizedKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var mergedDiscovered: [HostEndpoint] = []
        var seenHintKeys = Set<String>()
        for hint in hints {
            let trimmedHost = hint.host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty else { continue }
            let fresh = HostEndpoint.fromHint(hint)
            let key = fresh.transport.normalizedKey
            guard seenHintKeys.insert(key).inserted else { continue }
            if manualKeys.contains(key) { continue }
            if var existing = existingDiscoveredByKey[key] {
                existing.kind = fresh.kind
                existing.label = fresh.label
                existing.transport = fresh.transport
                mergedDiscovered.append(existing)
            } else {
                mergedDiscovered.append(fresh)
            }
        }

        let manualEndpoints = endpoints.filter { $0.source == .manual }
        endpoints = manualEndpoints + mergedDiscovered

        // Keep routing policy valid if a pruned discovered endpoint was previously pinned.
        if case let .pinned(pinnedID) = routingPolicy,
           !endpoints.contains(where: { $0.id == pinnedID }) {
            routingPolicy = .auto
        }
        if let lastID = lastConnectedEndpointID,
           !endpoints.contains(where: { $0.id == lastID }) {
            lastConnectedEndpointID = nil
        }
    }

    /// Inserts or updates a manual endpoint (deduplicated by normalized transport key).
    mutating func upsertManualEndpoint(_ endpoint: HostEndpoint) {
        var manual = endpoint
        manual.source = .manual
        let key = manual.transport.normalizedKey

        // Remove any discovered duplicate for the same transport.
        endpoints.removeAll { $0.source == .discovered && $0.transport.normalizedKey == key }

        if let idx = endpoints.firstIndex(where: { $0.id == manual.id }) {
            endpoints[idx] = manual
        } else if let dupIdx = endpoints.firstIndex(where: { $0.transport.normalizedKey == key }) {
            endpoints[dupIdx] = manual
        } else {
            endpoints.append(manual)
        }
    }
}

/// Legacy v1 persistence format for lossless automatic migration to v2 virtual hosts.
struct LegacySavedMobileHostV1: Codable, Sendable {
    let id: UUID
    var name: String
    var daemonID: String
    var deviceID: String
    var host: String
    var alternateHosts: [String]
    var port: UInt16
    var useTLS: Bool
    var lastConnectedAt: Date?

    func migratedToV2() -> SavedMobileHost {
        SavedMobileHost(
            id: id,
            name: name,
            daemonID: daemonID,
            hostID: nil,
            deviceID: deviceID,
            host: host,
            alternateHosts: alternateHosts,
            port: port,
            useTLS: useTLS,
            bonjourEnabled: true,
            autoSyncEndpoints: true,
            lastConnectedAt: lastConnectedAt
        )
    }
}

// MARK: - Bonjour Discovery (with persistent hostID TXT matching)

struct DiscoveredBonjourHost: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
    let hostID: String?
    let protocolVersion: Int?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.hostID == rhs.hostID
            && lhs.protocolVersion == rhs.protocolVersion
    }
}

@MainActor
@Observable
final class BonjourHostBrowser {
    private(set) var discovered: [DiscoveredBonjourHost] = []
    private(set) var isBrowsing = false
    var onHostsChanged: (([DiscoveredBonjourHost]) -> Void)?
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_santty._tcp", domain: "local.")
        let nwBrowser = NWBrowser(for: descriptor, using: params)
        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let items: [DiscoveredBonjourHost] = results.compactMap { result in
                guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                var hostID: String?
                var protoVersion: Int?
                if case let .bonjour(txtRecord) = result.metadata {
                    let dict = txtRecord.dictionary
                    let rawID = dict["hid"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let rawID, !rawID.isEmpty {
                        hostID = rawID
                    }
                    if let rawVer = dict["v"], let parsed = Int(rawVer) {
                        protoVersion = parsed
                    }
                }
                return DiscoveredBonjourHost(
                    id: "\(name).\(type).\(domain)",
                    name: name,
                    endpoint: result.endpoint,
                    hostID: hostID,
                    protocolVersion: protoVersion
                )
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.discovered != items {
                    self.discovered = items
                    self.onHostsChanged?(items)
                }
            }
        }
        nwBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                switch state {
                case .ready: self?.isBrowsing = true
                case .failed, .cancelled: self?.isBrowsing = false
                default: break
                }
            }
        }
        nwBrowser.start(queue: DispatchQueue(label: "Santty.ios.bonjour"))
        browser = nwBrowser
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isBrowsing = false
    }

    func discoveredHost(forHostID hostID: String?) -> DiscoveredBonjourHost? {
        guard let hostID, !hostID.isEmpty else { return nil }
        return discovered.first { $0.hostID == hostID }
    }

    /// Resolves a Bonjour service endpoint to its concrete IPv4/IPv6 host and TCP port using `NWConnection`.
    static func resolve(_ endpoint: NWEndpoint, timeoutSeconds: TimeInterval = 3.5) async -> (host: String, port: UInt16)? {
        final class ResolveGate: @unchecked Sendable {
            private let lock = NSLock()
            private var finished = false
            private let connection: NWConnection
            private let continuation: CheckedContinuation<(host: String, port: UInt16)?, Never>

            init(connection: NWConnection, continuation: CheckedContinuation<(host: String, port: UInt16)?, Never>) {
                self.connection = connection
                self.continuation = continuation
            }

            func finish(_ value: (host: String, port: UInt16)?) {
                let shouldResume: Bool = lock.withLock {
                    guard !finished else { return false }
                    finished = true
                    return true
                }
                guard shouldResume else { return }
                connection.cancel()
                continuation.resume(returning: value)
            }
        }

        return await withCheckedContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: .tcp)
            let gate = ResolveGate(connection: connection, continuation: continuation)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let remote = connection.currentPath?.remoteEndpoint,
                       case let .hostPort(host, port) = remote {
                        let rawHost: String
                        switch host {
                        case let .ipv4(addr): rawHost = "\(addr)"
                        case let .ipv6(addr): rawHost = "\(addr)"
                        case let .name(name, _): rawHost = name
                        @unknown default: rawHost = ""
                        }
                        let cleanHost = rawHost.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawHost
                        if !cleanHost.isEmpty {
                            gate.finish((cleanHost, port.rawValue))
                            return
                        }
                    }
                    gate.finish(nil)
                case .failed, .cancelled:
                    gate.finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: DispatchQueue(label: "Santty.ios.bonjour.resolve"))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                gate.finish(nil)
            }
        }
    }
}

// MARK: - Network Path Monitor (Wi-Fi / Cellular / VPN awareness)

@MainActor
@Observable
final class MobileNetworkPathMonitor {
    private(set) var isSatisfied = true
    private(set) var isCellularOnly = false
    private(set) var isOnWiFiOrEthernet = false
    private(set) var pathGeneration: Int = 0
    var onPathChanged: (() -> Void)?

    private var monitor: NWPathMonitor?
    private var debounceTask: Task<Void, Never>?
    private var lastSignature: String?

    func start() {
        guard monitor == nil else { return }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let hasWiFi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let hasCellular = path.usesInterfaceType(.cellular)
            let hasOther = path.usesInterfaceType(.other) // e.g., utun / Tailscale VPN
            let cellularOnly = satisfied && hasCellular && !hasWiFi
            let signature = "\(satisfied)|\(hasWiFi)|\(hasCellular)|\(hasOther)"

            Task { @MainActor [weak self] in
                guard let self else { return }
                let changed = self.lastSignature != nil && self.lastSignature != signature
                self.lastSignature = signature
                self.isSatisfied = satisfied
                self.isOnWiFiOrEthernet = hasWiFi
                self.isCellularOnly = cellularOnly

                if changed {
                    self.pathGeneration &+= 1
                    self.debounceTask?.cancel()
                    self.debounceTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(350))
                        guard !Task.isCancelled, let self else { return }
                        self.onPathChanged?()
                    }
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Santty.ios.netpath"))
        monitor = pathMonitor
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        monitor?.cancel()
        monitor = nil
    }
}
