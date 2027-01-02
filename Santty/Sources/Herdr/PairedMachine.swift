import Foundation
import SanttyAgentClient

enum MachineTransport: String, Codable, CaseIterable {
    case automatic = "Automatic", lan = "LAN", tailscale = "Tailscale", relay = "Relay"
}

/// A machine is pinned to its public key. The CLI can still read the Relay fields for port forwarding.
struct PairedMachine: Identifiable, Sendable {
    private struct Profile: Codable, Sendable {
        let key: String
        var token: String
        let url: String?
        let relayToken: String?
        var ssh: String?
        var hostID: String?
        var hostName: String?
        var direct: [MobileEndpointHint]?
        var transport: MachineTransport?
    }

    let id: String
    let target: String
    private var profile: Profile
    var name: String { profile.hostName ?? target }
    var hostID: String? { profile.hostID }
    var transport: MachineTransport { profile.transport ?? .relay }
    var isManaged: Bool { target == Self.targetName(id) && hostID != nil }
    static func targetName(_ id: String) -> String { "machine-" + id }

    private static let invalid = HerdrCoreError("Check the machine profile and its private file permissions.", kind: "invalid_target")
    private static let changed = HerdrCoreError("The machine identity changed. Check the host and pair again.", kind: "identity_changed")

    static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /[a-zA-Z0-9_-]{1,250}/) != nil && !["local", "daemon"].contains(name)
    }

    private static func validDirect(_ endpoint: MobileEndpointHint) -> Bool {
        var address = in_addr()
        return (endpoint.kind == .lan || endpoint.kind == .tailscale)
            && endpoint.port > 0 && endpoint.path == "/ws"
            && inet_pton(AF_INET, endpoint.host, &address) == 1
            && MobileEndpointKind.classify(for: endpoint.host) == endpoint.kind
    }

    private init(profile: Profile, target: String?) throws {
        guard let id = RelayHostIdentity.deriveRelayHostID(fromPublicKeyBase64URL: profile.key),
              profile.ssh == nil else { throw Self.invalid }
        if let direct = profile.direct {
            guard let host = profile.hostID, !host.isEmpty, direct.allSatisfy(Self.validDirect) else { throw Self.invalid }
        }
        if let base = profile.url {
            guard let url = RelayURLBuilder.clientConnectURL(baseURL: base, relayHostID: id),
                  url.user == nil, url.password == nil,
                  url.scheme == "wss" || ["localhost", "127.0.0.1", "[::1]"].contains(url.host)
            else { throw HerdrCoreError("Use an HTTPS Relay URL.") }
        }
        self.id = id
        self.profile = profile
        self.target = target ?? Self.targetName(id)
        guard !name.isEmpty, name.utf8.count <= 256, name.rangeOfCharacter(from: .controlCharacters) == nil else { throw Self.invalid }
        guard !routes.isEmpty else { throw HerdrCoreError("No usable transport. Enable Relay or listen on a LAN or Tailscale address.") }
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
            let relay = hints.first { $0.kind == .relay }
            if let relay {
                guard relay.hostPubKey == key, relay.relayHostID == id, relay.relayURL != nil else { throw changed }
            }
            // A loopback listener belongs to the remote host, never to this Mac.
            let direct = hints.filter(validDirect).map {
                MobileEndpointHint(kind: $0.kind, host: $0.host, port: $0.port, useTLS: $0.useTLS)
            }
            let name = payload.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
            machine = try PairedMachine(profile: Profile(key: key, token: "", url: relay?.relayURL,
                relayToken: relay?.relayToken, hostID: host, hostName: name.isEmpty ? "Machine \(id.prefix(6))" : name,
                direct: direct, transport: relay == nil ? .automatic : .relay), target: nil)
            try checkExpiry()
        }

        private func checkExpiry() throws {
            if let expires, Double(expires) <= Date.now.timeIntervalSince1970 * 1000 {
                throw HerdrCoreError("Pairing expired. Generate and paste fresh pairing JSON.")
            }
        }

        func pair(using transport: MachineTransport) async throws -> PairedMachine {
            try checkExpiry()
            var paired = try machine.selecting(transport)
            for route in paired.routes {
                try Task.checkCancellation()
                let response: MobilePairResponse
                do {
                    if let direct = route.direct {
                        response = try await SanttyMobilePairingClient.pair(host: direct.host, port: direct.port,
                            pairingCode: code, deviceName: "Santty Mac", useTLS: direct.useTLS)
                    } else if let url = paired.profile.url {
                        response = try await RelayWebSocketDaemonConnection.pairOverRelay(relayURL: url,
                            relayHostID: paired.id, hostPubKey: paired.profile.key, relayToken: paired.profile.relayToken,
                            pairingCode: code, deviceName: "Santty Mac")
                    } else { throw invalid }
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
            throw HerdrCoreError("Couldn’t reach this machine. Check the selected transport and try again.")
        }
    }

    private var available: [(kind: MachineTransport, direct: MobileEndpointHint?)] {
        let direct = profile.direct ?? []
        var result: [(MachineTransport, MobileEndpointHint?)] = []
        for hint in direct where hint.kind == .lan { result.append((.lan, hint)) }
        for hint in direct where hint.kind == .tailscale { result.append((.tailscale, hint)) }
        if profile.url != nil { result.append((.relay, nil)) }
        return result
    }

    var transports: [MachineTransport] {
        MachineTransport.allCases.filter { kind in available.contains { $0.kind == kind } }
    }

    private var routes: [(kind: MachineTransport, direct: MobileEndpointHint?)] {
        available.filter { transport == .automatic || transport == $0.kind }
    }

    func selecting(_ selection: MachineTransport) throws -> Self {
        var copy = self
        copy.profile.transport = selection
        guard !copy.routes.isEmpty else { throw Self.invalid }
        return copy
    }

    func connectors() throws -> [SanttyDaemonConnector] {
        guard !profile.token.isEmpty else { throw Self.invalid }
        return try routes.map { route in
            let path = isManaged ? "machine://" + id : "relay://" + id
            if let hint = route.direct {
                guard let url = SanttyMobilePairingClient.webSocketURL(host: hint.host, port: hint.port, useTLS: hint.useTLS)
                else { throw Self.invalid }
                return SanttyDaemonConnector(socketPath: path, isRemoteTransport: true, autoDrainOnVersionMismatch: false,
                    helloTimeout: .seconds(3), remoteLabel: name) { [profile] in
                    WebSocketDaemonConnection(url: url, bearerToken: profile.token, requestTimeout: 3)
                }
            }
            guard let base = profile.url else { throw Self.invalid }
            return SanttyDaemonConnector(socketPath: path, isRemoteTransport: true, autoDrainOnVersionMismatch: false,
                helloTimeout: .seconds(12), remoteLabel: name) { [profile, id] in
                try RelayWebSocketDaemonConnection(relayURL: base, relayHostID: id, hostPubKey: profile.key,
                    bearerToken: profile.token, relayToken: profile.relayToken)
            }
        }
    }

    func makeClient() throws -> SanttyDaemonClient {
        let routes = try connectors()
        guard let first = routes.first else { throw Self.invalid }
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
        var machines: [String: Self] = [:]
        for file in names.sorted() where file.hasSuffix(".json") {
            guard let machine = try? Self(name: String(file.dropLast(5)), home: home) else { continue }
            if machines[machine.id] == nil || machine.isManaged { machines[machine.id] = machine }
        }
        return machines.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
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
