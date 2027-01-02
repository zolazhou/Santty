import Foundation
import SanttyAgentClient

enum MachineTransport: Codable, Equatable, Sendable, Identifiable {
    enum Kind: String, CaseIterable {
        case lan = "LAN", tailscale = "Tailscale", relay = "Relay"
    }

    case direct(host: String, port: UInt16, useTLS: Bool)
    case relay(url: String, token: String?)

    var kind: Kind {
        switch self {
        case .direct(let host, _, _): MobileEndpointKind.classify(for: host) == .tailscale ? .tailscale : .lan
        case .relay: .relay
        }
    }

    var address: String {
        switch self {
        case .direct(let host, let port, let tls): (tls ? "wss://" : "") + "\(host):\(port)"
        case .relay(let url, _): url
        }
    }

    // Neither a token nor the row position belongs in SwiftUI's identity.
    var id: String { kind.rawValue + "/" + address }

    static func direct(_ kind: Kind, host: String, port: UInt16, useTLS: Bool = false) throws -> Self {
        var address = in_addr()
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard port > 0, inet_pton(AF_INET, host, &address) == 1,
              (kind == .lan && MobileEndpointKind.classify(for: host) == .lan)
                || (kind == .tailscale && MobileEndpointKind.classify(for: host) == .tailscale)
        else { throw HerdrCoreError("Enter a valid \(kind.rawValue) IPv4 address and a port from 1 to 65535.") }
        return .direct(host: host, port: port, useTLS: useTLS)
    }

    static func relay(_ base: String, token: String?) throws -> Self {
        let raw = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.contains("?"), !raw.contains("#"),
              let normalized = RelayURLBuilder.normalizeBaseURL(raw),
              var parts = URLComponents(string: normalized), let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil, (1...65535).contains(parts.port ?? 443),
              token?.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw HerdrCoreError("Enter a Relay URL without credentials, query or fragment.")
        }
        let secure = ["https", "wss"].contains(parts.scheme?.lowercased())
        guard secure || ["localhost", "127.0.0.1", "[::1]"].contains(host) else {
            throw HerdrCoreError("Use an HTTPS Relay URL.")
        }
        parts.scheme = secure ? "https" : "http"
        parts.host = host
        if parts.port == (secure ? 443 : 80) { parts.port = nil }
        guard let url = parts.url else { throw HerdrCoreError("Invalid Relay URL.") }
        return .relay(url: url.absoluteString, token: token?.isEmpty == true ? nil : token)
    }

    func validated() throws -> Self {
        switch self {
        case .direct(let host, let port, let tls): try .direct(kind, host: host, port: port, useTLS: tls)
        case .relay(let url, let token): try .relay(url, token: token)
        }
    }
}

/// A machine is pinned to its public key. The CLI can still read the Relay fields for port forwarding.
struct PairedMachine: Identifiable, Sendable {
    private struct Profile: Codable, Sendable {
        let key: String
        var token: String
        var url: String?
        var relayToken: String?
        var ssh: String?
        var hostID: String?
        var hostName: String?
        var direct: [MobileEndpointHint]?
        var transport: String? // Pre-priority profiles stored a single policy.
        var routes: [MachineTransport]?
    }

    let id: String
    let target: String
    private var profile: Profile
    var name: String { profile.hostName ?? target }
    var hostID: String? { profile.hostID }
    var transports: [MachineTransport] { profile.routes ?? [] }
    var firstRelay: MachineTransport? { transports.first { $0.kind == .relay } }
    var isManaged: Bool { target == Self.targetName(id) && hostID != nil }
    static func targetName(_ id: String) -> String { "machine-" + id }

    private static let invalid = HerdrCoreError("Check the machine profile and its private file permissions.", kind: "invalid_target")
    private static let changed = HerdrCoreError("The machine identity changed. Check the host and pair again.", kind: "identity_changed")

    static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /[a-zA-Z0-9_-]{1,250}/) != nil && !["local", "daemon"].contains(name)
    }

    private static func directRoutes(_ hints: [MobileEndpointHint]) -> [MachineTransport] {
        var seen = Set<String>()
        return hints.compactMap { hint in
            guard hint.path == "/ws", hint.kind == .lan || hint.kind == .tailscale,
                  let route = try? MachineTransport.direct(hint.kind == .lan ? .lan : .tailscale,
                    host: hint.host, port: hint.port, useTLS: hint.useTLS), seen.insert(route.id).inserted
            else { return nil }
            return route
        }
    }

    private init(profile: Profile, target: String?) throws {
        guard let id = RelayHostIdentity.deriveRelayHostID(fromPublicKeyBase64URL: profile.key),
              profile.ssh == nil else { throw Self.invalid }
        self.id = id
        self.profile = profile
        self.target = target ?? Self.targetName(id)
        guard !name.isEmpty, name.utf8.count <= 256, name.rangeOfCharacter(from: .controlCharacters) == nil else { throw Self.invalid }
        if let routes = profile.routes {
            guard isManaged else { throw Self.invalid }
            try setTransports(routes)
        } else {
            // Preserve old pins. Enabling a previously unused LAN endpoint would expose the bearer on that network.
            let direct = Self.directRoutes(profile.direct ?? [])
            var routes = direct.filter { $0.kind == .lan } + direct.filter { $0.kind == .tailscale }
            if let url = profile.url { routes.append(try .relay(url, token: profile.relayToken)) }
            let policy = profile.transport ?? "Relay"
            if policy != "Automatic" { routes.removeAll { $0.kind.rawValue != policy } }
            guard !routes.isEmpty else { throw Self.invalid }
            try setTransports(routes)
        }
    }

    private mutating func setTransports(_ routes: [MachineTransport]) throws {
        let routes = try routes.map { try $0.validated() }
        guard Set(routes.map(\.id)).count == routes.count else {
            throw HerdrCoreError("This address is already in the list.")
        }
        guard hostID?.isEmpty == false || (!isManaged && routes.allSatisfy({ $0.kind == .relay })) else { throw Self.invalid }
        profile.routes = routes
        profile.direct = nil
        profile.transport = nil
        // The CLI port forwarder reads only the first Relay.
        if case let .relay(url, token) = firstRelay {
            profile.url = url
            profile.relayToken = token
        } else {
            profile.url = nil
            profile.relayToken = nil
        }
    }

    func retainsConnections(of previous: Self) -> Bool {
        id == previous.id && hostID == previous.hostID && profile.token == previous.profile.token
            && !previous.transports.isEmpty && previous.transports.allSatisfy(transports.contains)
    }

    func replacingTransports(_ routes: [MachineTransport]) throws -> Self {
        guard isManaged else { throw Self.invalid }
        var copy = self
        try copy.setTransports(routes)
        return copy
    }

    struct Pairing {
        let machine: PairedMachine
        private let code: String
        private let expires: Int64?

        init(_ text: String) throws {
            let invalid = HerdrCoreError("Paste the full JSON from santty server mobile pair --json.")
            guard text.utf8.count <= 65536 else { throw invalid }
            let data = Data(text.utf8)
            let result = try? JSONDecoder().decode(MobilePairCreateResult.self, from: data)
            guard let payload = result?.payload ?? (try? JSONDecoder().decode(MobilePairingQRPayload.self, from: data)),
                  payload.version == 1, let key = payload.hostPubKey, let host = payload.hostID, !host.isEmpty,
                  let id = RelayHostIdentity.deriveRelayHostID(fromPublicKeyBase64URL: key), payload.relayHostID == id,
                  payload.pairingCode.wholeMatch(of: /[0-9]{3}-?[0-9]{3}/) != nil else { throw invalid }
            code = payload.pairingCode
            expires = result?.expiresAtMs
            let hints = payload.endpoints ?? []
            var routes: [MachineTransport] = []
            for relay in hints where relay.kind == .relay {
                guard relay.hostPubKey == key, relay.relayHostID == id, let url = relay.relayURL else { throw changed }
                let route = try MachineTransport.relay(url, token: relay.relayToken)
                if !routes.contains(where: { $0.id == route.id }) { routes.append(route) }
            }
            let direct = directRoutes(hints)
            routes += direct.filter { $0.kind == .tailscale } + direct.filter { $0.kind == .lan }
            guard !routes.isEmpty else { throw HerdrCoreError("Enable Relay or listen on a LAN or Tailscale address.") }
            let name = payload.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
            machine = try PairedMachine(profile: Profile(key: key, token: "", hostID: host,
                hostName: name.isEmpty ? "Machine \(id.prefix(6))" : name, routes: routes), target: nil)
            try checkExpiry()
        }

        private func checkExpiry() throws {
            if let expires, Double(expires) <= Date.now.timeIntervalSince1970 * 1000 {
                throw HerdrCoreError("Pairing expired. Generate and paste fresh pairing JSON.")
            }
        }

        func pair(using transports: [MachineTransport]) async throws -> PairedMachine {
            try checkExpiry()
            guard !transports.isEmpty, transports.allSatisfy(machine.transports.contains) else { throw invalid }
            var paired = try machine.replacingTransports(transports)
            for route in paired.transports {
                try Task.checkCancellation()
                let response: MobilePairResponse
                do {
                    switch route {
                    case let .direct(host, port, tls):
                        response = try await SanttyMobilePairingClient.pair(host: host, port: port,
                            pairingCode: code, deviceName: "Santty Mac", useTLS: tls)
                    case let .relay(url, token):
                        response = try await RelayWebSocketDaemonConnection.pairOverRelay(relayURL: url,
                            relayHostID: paired.id, hostPubKey: paired.profile.key, relayToken: token,
                            pairingCode: code, deviceName: "Santty Mac")
                    }
                } catch let error as AgentTransportError where error.kind == .unauthorized {
                    throw HerdrCoreError("Relay rejected the access token. Check the host’s Relay settings.")
                } catch let error as AgentTransportError where error.kind == .remoteError {
                    throw HerdrCoreError("Pairing rejected. Generate and paste fresh pairing JSON.")
                } catch {
                    continue
                }
                guard response.hostID == paired.hostID, response.relayHostID == paired.id,
                      response.hostPubKey == paired.profile.key, !response.token.isEmpty else { throw changed }
                paired.profile.token = response.token
                return paired
            }
            throw HerdrCoreError("Couldn’t reach this machine. Check the available transports and try again.")
        }
    }

    func connectors() throws -> [SanttyDaemonConnector] {
        guard !profile.token.isEmpty else { throw Self.invalid }
        let path = (isManaged ? "machine://" : "relay://") + id
        return try transports.map { route in
            switch route {
            case let .direct(host, port, tls):
                guard let url = SanttyMobilePairingClient.webSocketURL(host: host, port: port, useTLS: tls)
                else { throw Self.invalid }
                return SanttyDaemonConnector(socketPath: path, isRemoteTransport: true, autoDrainOnVersionMismatch: false,
                    helloTimeout: .seconds(3), remoteLabel: name) { [token = profile.token] in
                    WebSocketDaemonConnection(url: url, bearerToken: token, requestTimeout: 3)
                }
            case let .relay(url, relayToken):
                return SanttyDaemonConnector(socketPath: path, isRemoteTransport: true, autoDrainOnVersionMismatch: false,
                    helloTimeout: .seconds(12), remoteLabel: name) { [key = profile.key, token = profile.token, id] in
                    try RelayWebSocketDaemonConnection(relayURL: url, relayHostID: id, hostPubKey: key,
                        bearerToken: token, relayToken: relayToken)
                }
            }
        }
    }

    func makeClient() throws -> SanttyDaemonClient {
        let routes = try connectors()
        guard let first = routes.first else { throw HerdrCoreError("Add a transport in Settings → Machines.") }
        return SanttyDaemonClient(connector: first, fallbacks: Array(routes.dropFirst()), expectedHostID: hostID)
    }
}

extension PairedMachine {
    private static func directory(home: URL) throws -> Int32 {
        let dir = open(home.appendingPathComponent("targets").path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw invalid }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(dir)
            throw invalid
        }
        return dir
    }

    init(name: String, pinnedHostID: String? = nil, home: URL = SanttyHomePaths.homeDirectory()) throws {
        guard Self.validName(name) else { throw Self.invalid }
        let dir = try Self.directory(home: home)
        defer { close(dir) }
        let fd = openat(dir, name + ".json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65536,
              let data = try? file.read(upToCount: 65537), data.count <= 65536,
              let profile = try? JSONDecoder().decode(Profile.self, from: data), !profile.token.isEmpty
        else { throw Self.invalid }
        try self.init(profile: profile, target: name)
        guard pinnedHostID == nil || pinnedHostID == id else { throw Self.changed }
    }

    static func saved(home: URL = SanttyHomePaths.homeDirectory()) -> [Self] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("targets").path)) ?? []
        return names.compactMap { file -> Self? in
            guard file.hasPrefix("machine-"), file.hasSuffix(".json"),
                  let machine = try? Self(name: String(file.dropLast(5)), home: home), machine.isManaged else { return nil }
            return machine
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func remove(home: URL = SanttyHomePaths.homeDirectory()) throws {
        guard isManaged else { throw Self.invalid }
        let previous = try Self(name: target, pinnedHostID: id, home: home)
        guard previous.isManaged, previous.hostID == hostID, previous.profile.token == profile.token else { throw Self.changed }
        let dir = try Self.directory(home: home)
        defer { close(dir) }
        guard unlinkat(dir, target + ".json", 0) == 0 else { throw Self.invalid }
    }

    func save(home: URL = SanttyHomePaths.homeDirectory()) throws {
        guard isManaged, !profile.token.isEmpty else { throw Self.invalid }
        try FileManager.default.createDirectory(at: home.appendingPathComponent("targets"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let dir = try Self.directory(home: home)
        defer { close(dir) }
        let file = target + ".json"
        var info = stat()
        let exists = fstatat(dir, file, &info, AT_SYMLINK_NOFOLLOW) == 0
        if exists {
            let previous = try Self(name: target, pinnedHostID: id, home: home)
            guard previous.isManaged, previous.hostID == hostID else { throw Self.changed }
        }
        let data = try JSONEncoder().encode(profile)
        guard data.count <= 65536 else { throw Self.invalid }
        let temp = "." + UUID().uuidString
        let fd = openat(dir, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.invalid }
        defer { unlinkat(dir, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameatx_np(dir, temp, dir, file, exists ? 0 : UInt32(RENAME_EXCL)) == 0 else { throw Self.invalid }
    }
}
