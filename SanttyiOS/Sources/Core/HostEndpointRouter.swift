import Foundation
import SanttyAgentClient

// MARK: - Candidate Planning & Staggered Racing

struct ConnectionCandidate: Sendable, Equatable, Identifiable {
    let id: UUID
    let endpointID: UUID?
    let isBonjour: Bool
    let kind: MobileEndpointKind
    let label: String
    let transport: HostEndpointTransport
    let tier: Int
    let wasLastGood: Bool

    init(
        id: UUID = UUID(),
        endpointID: UUID?,
        isBonjour: Bool,
        kind: MobileEndpointKind,
        label: String,
        transport: HostEndpointTransport,
        tier: Int,
        wasLastGood: Bool = false
    ) {
        self.id = id
        self.endpointID = endpointID
        self.isBonjour = isBonjour
        self.kind = kind
        self.label = label
        self.transport = transport
        self.tier = tier
        self.wasLastGood = wasLastGood
    }
}

struct RoutePlan: Sendable, Equatable {
    let tier0: [ConnectionCandidate]
    let tier1: [ConnectionCandidate]
    let tier2: [ConnectionCandidate]
    let tier1Delay: Duration
    let tier2Delay: Duration

    var isEmpty: Bool {
        tier0.isEmpty && tier1.isEmpty && tier2.isEmpty
    }

    var allCandidates: [ConnectionCandidate] {
        tier0 + tier1 + tier2
    }
}

struct DialSuccess<Client: Sendable>: Sendable {
    let client: Client
    let daemonInfo: AgentDaemonInfo
    let candidate: ConnectionCandidate
    let latencyMs: Int
}

protocol MobileEndpointDialer: Sendable {
    associatedtype Client: Sendable
    func dial(
        candidate: ConnectionCandidate,
        token: String,
        hostName: String,
        expectedHostID: String?
    ) async throws -> DialSuccess<Client>
    func close(client: Client) async
}

/// Default production dialer supporting `.webSocket`, WebSocket-backed `.tunnel`,
/// and E2E-encrypted `.relay` transports.
struct LiveMobileEndpointDialer: MobileEndpointDialer {
    typealias Client = SanttyDaemonClient

    let helloTimeout: Duration
    let requestTimeout: TimeInterval
    let expectedHostPubKey: String?

    init(
        helloTimeout: Duration = .seconds(8),
        requestTimeout: TimeInterval = 8,
        expectedHostPubKey: String? = nil
    ) {
        self.helloTimeout = helloTimeout
        self.requestTimeout = requestTimeout
        self.expectedHostPubKey = expectedHostPubKey
    }

    func dial(
        candidate: ConnectionCandidate,
        token: String,
        hostName: String,
        expectedHostID: String?
    ) async throws -> DialSuccess<SanttyDaemonClient> {
        let start = ContinuousClock.now
        let client: SanttyDaemonClient

        switch candidate.transport {
        case .webSocket:
            guard let built = candidate.transport.webSocketURL else {
                throw AgentTransportError("Invalid WebSocket address: \(candidate.transport.displayAddress)", kind: .protocolError)
            }
            client = SanttyDaemonClient(
                webSocketURL: built,
                bearerToken: token,
                displayName: hostName,
                helloTimeout: helloTimeout,
                requestTimeout: requestTimeout
            )
        case .tunnel:
            guard let built = candidate.transport.webSocketURL else {
                throw AgentTransportError("Invalid tunnel URL: \(candidate.transport.displayAddress)", kind: .protocolError)
            }
            client = SanttyDaemonClient(
                webSocketURL: built,
                bearerToken: token,
                displayName: hostName,
                helloTimeout: helloTimeout,
                requestTimeout: requestTimeout,
                additionalHeaders: candidate.transport.additionalHeaders
            )
        case let .relay(relayURL, relayHostID, relayTokenRef):
            guard let pubKey = expectedHostPubKey?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !pubKey.isEmpty else {
                throw AgentTransportError(
                    "Missing pinned host public key for E2E relay; re-pair or reconnect once on LAN to sync.",
                    kind: .protocolError
                )
            }
            client = SanttyDaemonClient(
                relayURL: relayURL,
                relayHostID: relayHostID,
                hostPubKey: pubKey,
                bearerToken: token,
                relayToken: relayTokenRef,
                displayName: hostName,
                helloTimeout: helloTimeout,
                requestTimeout: requestTimeout
            )
        }

        do {
            let info = try await client.daemonInfo()
            if Task.isCancelled {
                await client.disconnect()
                throw CancellationError()
            }
            // Verify persistent host identity to prevent connecting to a different machine on a recycled DHCP IP.
            if let expected = expectedHostID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !expected.isEmpty,
               let actual = info.hostID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !actual.isEmpty,
               expected != actual {
                await client.disconnect()
                throw AgentTransportError(
                    "Address \(candidate.transport.displayAddress) belongs to a different Santty host.",
                    kind: .remoteError
                )
            }
            let elapsed = ContinuousClock.now - start
            let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            return DialSuccess(
                client: client,
                daemonInfo: info,
                candidate: candidate,
                latencyMs: max(1, ms)
            )
        } catch {
            await client.disconnect()
            throw error
        }
    }

    func close(client: SanttyDaemonClient) async {
        await client.disconnect()
    }
}

enum HostEndpointRouter {
    static let defaultTier1Delay: Duration = .milliseconds(350)
    static let defaultTier2Delay: Duration = .milliseconds(900)

    /// Builds a tiered, deduplicated candidate plan respecting routing policy, LAN preference,
    /// Bonjour discovery, and cellular-only fast path.
    static func buildPlan(
        for host: SavedMobileHost,
        resolvedBonjour: (host: String, port: UInt16)?,
        isCellularOnly: Bool,
        tier1Delay: Duration = defaultTier1Delay,
        tier2Delay: Duration = defaultTier2Delay
    ) -> RoutePlan {
        // Pinned policy: dial only the explicitly selected route.
        if case let .pinned(pinnedID) = host.routingPolicy,
           let pinned = host.endpoints.first(where: { $0.id == pinnedID && $0.isEnabled }) {
            let candidate = ConnectionCandidate(
                endpointID: pinned.id,
                isBonjour: false,
                kind: pinned.kind,
                label: pinned.label,
                transport: pinned.transport,
                tier: 0,
                wasLastGood: host.lastConnectedEndpointID == pinned.id
            )
            return RoutePlan(
                tier0: [candidate],
                tier1: [],
                tier2: [],
                tier1Delay: .zero,
                tier2Delay: .zero
            )
        }

        var seenKeys = Set<String>()
        var tier0: [ConnectionCandidate] = []
        var tier1: [ConnectionCandidate] = []
        var tier2: [ConnectionCandidate] = []

        func sortEndpoints(_ list: [HostEndpoint]) -> [HostEndpoint] {
            list.sorted { lhs, rhs in
                let lhsLast = lhs.id == host.lastConnectedEndpointID
                let rhsLast = rhs.id == host.lastConnectedEndpointID
                if lhsLast != rhsLast { return lhsLast }
                let lhsTime = lhs.lastSucceededAt ?? .distantPast
                let rhsTime = rhs.lastSucceededAt ?? .distantPast
                if lhsTime != rhsTime { return lhsTime > rhsTime }
                // Prefer manual endpoints over auto-discovered ones when tied.
                if lhs.source != rhs.source { return lhs.source == .manual }
                return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
            }
        }

        // Tier 0: Bonjour + LAN (skipped on pure cellular so Tailscale starts immediately at 0ms).
        if !isCellularOnly {
            if host.bonjourEnabled, let resolvedBonjour, !resolvedBonjour.host.isEmpty {
                let transport = HostEndpointTransport.webSocket(
                    host: resolvedBonjour.host,
                    port: resolvedBonjour.port,
                    useTLS: false,
                    path: "/ws"
                )
                if seenKeys.insert(transport.normalizedKey).inserted {
                    tier0.append(
                        ConnectionCandidate(
                            endpointID: nil,
                            isBonjour: true,
                            kind: .lan,
                            label: "Bonjour",
                            transport: transport,
                            tier: 0,
                            wasLastGood: false
                        )
                    )
                }
            }

            let lanEndpoints = sortEndpoints(host.endpoints.filter { $0.isEnabled && $0.kind == .lan })
            for ep in lanEndpoints {
                guard seenKeys.insert(ep.transport.normalizedKey).inserted else { continue }
                tier0.append(
                    ConnectionCandidate(
                        endpointID: ep.id,
                        isBonjour: false,
                        kind: ep.kind,
                        label: ep.label,
                        transport: ep.transport,
                        tier: 0,
                        wasLastGood: host.lastConnectedEndpointID == ep.id
                    )
                )
            }
        }

        // Tier 1: Tailscale + Custom direct routes + Self-Hosted E2E Relay
        // (races in parallel off-LAN / on cellular so fast domestic relays beat slow Tailscale DERP).
        let directEndpoints = sortEndpoints(
            host.endpoints.filter { $0.isEnabled && ($0.kind == .tailscale || $0.kind == .custom || $0.kind == .relay) }
        )
        for ep in directEndpoints {
            guard seenKeys.insert(ep.transport.normalizedKey).inserted else { continue }
            tier1.append(
                ConnectionCandidate(
                    endpointID: ep.id,
                    isBonjour: false,
                    kind: ep.kind,
                    label: ep.label,
                    transport: ep.transport,
                    tier: 1,
                    wasLastGood: host.lastConnectedEndpointID == ep.id
                )
            )
        }

        // Tier 2: External Tunnel fallback routes.
        let fallbackEndpoints = sortEndpoints(
            host.endpoints.filter { $0.isEnabled && $0.kind == .tunnel }
        )
        for ep in fallbackEndpoints {
            guard seenKeys.insert(ep.transport.normalizedKey).inserted else { continue }
            tier2.append(
                ConnectionCandidate(
                    endpointID: ep.id,
                    isBonjour: false,
                    kind: ep.kind,
                    label: ep.label,
                    transport: ep.transport,
                    tier: 2,
                    wasLastGood: host.lastConnectedEndpointID == ep.id
                )
            )
        }

        let effectiveTier1Delay: Duration = tier0.isEmpty ? .zero : tier1Delay
        let effectiveTier2Delay: Duration = (tier0.isEmpty && tier1.isEmpty) ? .zero : tier2Delay

        return RoutePlan(
            tier0: tier0,
            tier1: tier1,
            tier2: tier2,
            tier1Delay: effectiveTier1Delay,
            tier2Delay: effectiveTier2Delay
        )
    }

    private enum AttemptOutcome<Client: Sendable>: Sendable {
        case success(DialSuccess<Client>)
        case failure(candidate: ConnectionCandidate, error: Error)
    }

    /// Executes a staggered parallel race across tiers. The first candidate to complete handshake
    /// and hostID verification wins; all remaining in-flight attempts are cancelled immediately.
    static func race<D: MobileEndpointDialer>(
        plan: RoutePlan,
        token: String,
        hostName: String,
        expectedHostID: String?,
        dialer: D
    ) async throws -> DialSuccess<D.Client> {
        guard !plan.isEmpty else {
            throw AgentTransportError("No enabled routes configured for \(hostName).", kind: .closed)
        }

        return try await withThrowingTaskGroup(of: AttemptOutcome<D.Client>.self) { group in
            func schedule(_ candidate: ConnectionCandidate, delay: Duration) {
                group.addTask {
                    if delay > .zero {
                        do {
                            try await Task.sleep(for: delay)
                        } catch {
                            return .failure(candidate: candidate, error: error)
                        }
                    }
                    if Task.isCancelled {
                        return .failure(candidate: candidate, error: CancellationError())
                    }
                    do {
                        let win = try await dialer.dial(
                            candidate: candidate,
                            token: token,
                            hostName: hostName,
                            expectedHostID: expectedHostID
                        )
                        return .success(win)
                    } catch {
                        return .failure(candidate: candidate, error: error)
                    }
                }
            }

            for candidate in plan.tier0 {
                schedule(candidate, delay: .zero)
            }
            for candidate in plan.tier1 {
                schedule(candidate, delay: plan.tier1Delay)
            }
            for candidate in plan.tier2 {
                schedule(candidate, delay: plan.tier2Delay)
            }

            var unauthorizedError: AgentTransportError?
            var failures: [(candidate: ConnectionCandidate, error: Error)] = []

            for try await outcome in group {
                switch outcome {
                case let .success(winner):
                    group.cancelAll()
                    return winner
                case let .failure(candidate, error):
                    if error is CancellationError { continue }
                    if let transportErr = error as? AgentTransportError, transportErr.kind == .unauthorized {
                        unauthorizedError = transportErr
                    }
                    failures.append((candidate, error))
                }
            }

            if let unauthorizedError {
                throw unauthorizedError
            }
            if let last = failures.last?.error {
                throw last
            }
            throw AgentTransportError("Unable to reach \(hostName) on any configured route.", kind: .closed)
        }
    }
}
