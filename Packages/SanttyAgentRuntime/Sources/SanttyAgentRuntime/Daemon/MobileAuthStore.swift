import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public struct MobilePairedDeviceRecord: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let tokenHashHex: String
    public let createdAtMs: Int64
    public var lastSeenAtMs: Int64

    public var summary: MobileDeviceSummary {
        MobileDeviceSummary(id: id, name: name, createdAtMs: createdAtMs, lastSeenAtMs: lastSeenAtMs)
    }
}

public struct MobileServerConfiguration: Codable, Sendable, Equatable {
    public static let defaultBindHost = "0.0.0.0"
    public static let defaultPort: UInt16 = 47821

    public var hostID: String
    public var hostIdentitySeed: String?
    public var enabled: Bool
    public var bindHost: String
    public var port: UInt16
    public var devices: [MobilePairedDeviceRecord]
    public var relay: MobileRelayConfiguration

    public init(
        hostID: String = UUID().uuidString,
        hostIdentitySeed: String? = nil,
        enabled: Bool = false,
        bindHost: String = MobileServerConfiguration.defaultBindHost,
        port: UInt16 = MobileServerConfiguration.defaultPort,
        devices: [MobilePairedDeviceRecord] = [],
        relay: MobileRelayConfiguration = MobileRelayConfiguration()
    ) {
        self.hostID = hostID
        self.hostIdentitySeed = hostIdentitySeed
        self.enabled = enabled
        self.bindHost = bindHost
        self.port = port
        self.devices = devices
        self.relay = relay
    }

    private enum CodingKeys: String, CodingKey {
        case hostID
        case hostIdentitySeed
        case enabled
        case bindHost
        case port
        case devices
        case relay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedHostID = try container.decodeIfPresent(String.self, forKey: .hostID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.hostID = (decodedHostID?.isEmpty == false) ? decodedHostID! : UUID().uuidString
        let decodedSeed = try container.decodeIfPresent(String.self, forKey: .hostIdentitySeed)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.hostIdentitySeed = (decodedSeed?.isEmpty == false) ? decodedSeed : nil
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.bindHost = try container.decodeIfPresent(String.self, forKey: .bindHost) ?? Self.defaultBindHost
        self.port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? Self.defaultPort
        self.devices = try container.decodeIfPresent([MobilePairedDeviceRecord].self, forKey: .devices) ?? []
        self.relay = try container.decodeIfPresent(MobileRelayConfiguration.self, forKey: .relay) ?? MobileRelayConfiguration()
    }
}

/// Manages mobile remote-access configuration, persistent host identity, one-time pairing codes,
/// and hashed Bearer device tokens in `~/.santty/run/mobile-server.json` (`0600`).
public actor MobileAuthStore {
    private static let logger = AgentRuntimeLogger(category: "MobileAuthStore")
    private struct ActivePairing {
        let normalizedCode: String
        let displayCode: String
        let expiresAtMs: Int64
        var failedAttempts: Int = 0
    }

    public let configURL: URL
    private var config: MobileServerConfiguration
    private var activePairing: ActivePairing?
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    public init(configURL: URL? = nil) {
        let resolvedURL = configURL ?? SanttyDaemonPaths.defaultRuntimeDirectory().appendingPathComponent("mobile-server.json")
        self.configURL = resolvedURL
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        if let data = try? Data(contentsOf: resolvedURL),
           let decoded = try? JSONDecoder().decode(MobileServerConfiguration.self, from: data) {
            self.config = decoded
            // If upgrading from a legacy mobile-server.json that lacked `hostID`, persist the generated ID immediately
            // so subsequent restarts keep the exact same host identity.
            if let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (rawObject["hostID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                if let encoded = try? enc.encode(decoded) {
                    try? encoded.write(to: resolvedURL, options: .atomic)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: resolvedURL.path)
                }
            }
        } else {
            self.config = MobileServerConfiguration()
        }
    }

    public func currentConfig() -> MobileServerConfiguration {
        config
    }

    public func persistentHostID() -> String {
        config.hostID
    }

    @discardableResult
    public func ensureHostIDPersisted() throws -> String {
        var needsPersist = !FileManager.default.fileExists(atPath: configURL.path)
        if config.hostIdentitySeed == nil {
            config.hostIdentitySeed = RelayBase64URL.encode(Data(Self.randomBytes(count: 32)))
            needsPersist = true
        }
        if needsPersist {
            try persist()
        }
        return config.hostID
    }

    #if canImport(CryptoKit)
    public func ensureHostIdentity() throws -> RelayHostIdentity {
        if let seed = config.hostIdentitySeed,
           let existing = try? RelayHostIdentity(seedBase64URL: seed) {
            return existing
        }
        let fresh = RelayHostIdentity()
        config.hostIdentitySeed = fresh.seedBase64URL
        try persist()
        return fresh
    }

    public func hostPubKeyBase64URL() -> String? {
        if let seed = config.hostIdentitySeed,
           let identity = try? RelayHostIdentity(seedBase64URL: seed) {
            return identity.publicKeyBase64URL
        }
        return nil
    }

    public func relayHostID() -> String? {
        if let seed = config.hostIdentitySeed,
           let identity = try? RelayHostIdentity(seedBase64URL: seed) {
            return identity.relayHostID
        }
        return nil
    }
    #else
    public func hostPubKeyBase64URL() -> String? { nil }
    public func relayHostID() -> String? { nil }
    #endif

    public func advertisedEndpointHints(port: UInt16) -> [MobileEndpointHint] {
        var hints = Self.localEndpointHints(port: port)
        if config.relay.enabled,
           let normalizedRelay = RelayURLBuilder.normalizeBaseURL(config.relay.relayURL),
           let relayHostID = relayHostID(),
           let hostPubKey = hostPubKeyBase64URL() {
            let comps = URLComponents(string: normalizedRelay)
            let relayHost = comps?.host ?? normalizedRelay
            let isTLS = (comps?.scheme?.lowercased() ?? "https") == "https" || (comps?.scheme?.lowercased() == "wss")
            let relayPort = UInt16(comps?.port ?? (isTLS ? 443 : 80))
            let clientToken = config.relay.clientToken.trimmingCharacters(in: .whitespacesAndNewlines)
            hints.append(
                MobileEndpointHint(
                    kind: .relay,
                    host: relayHost,
                    port: relayPort,
                    useTLS: isTLS,
                    path: "/v1/hosts/\(relayHostID)/ws",
                    label: "Relay",
                    relayURL: normalizedRelay,
                    relayHostID: relayHostID,
                    hostPubKey: hostPubKey,
                    relayToken: clientToken.isEmpty ? nil : clientToken
                )
            )
        }
        return hints
    }

    public func updateConfig(
        enabled: Bool,
        bindHost: String?,
        port: UInt16?,
        relayEnabled: Bool? = nil,
        relayURL: String? = nil,
        relayHostToken: String? = nil,
        relayClientToken: String? = nil
    ) throws -> MobileServerConfiguration {
        config.enabled = enabled
        if config.hostIdentitySeed == nil {
            config.hostIdentitySeed = RelayBase64URL.encode(Data(Self.randomBytes(count: 32)))
        }
        if let bindHost {
            let trimmed = bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                config.bindHost = trimmed
            }
        }
        if let port, port >= 1024 {
            config.port = port
        }
        if let relayEnabled {
            config.relay.enabled = relayEnabled
        }
        if let relayURL {
            let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                config.relay.relayURL = ""
            } else if let normalized = RelayURLBuilder.normalizeBaseURL(trimmed) {
                config.relay.relayURL = normalized
            } else {
                throw AgentTransportError("Invalid Relay URL: \(trimmed)", kind: .protocolError)
            }
        }
        if let relayHostToken {
            config.relay.hostToken = relayHostToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let relayClientToken {
            config.relay.clientToken = relayClientToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try persist()
        return config
    }

    public func createPairingCode(ttlSeconds: Int = 300) -> (code: String, expiresAtMs: Int64) {
        let bytes = Self.randomBytes(count: 4)
        let raw = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
        let number = raw % 1_000_000
        let digits = String(format: "%06u", number)
        let display = "\(digits.prefix(3))-\(digits.suffix(3))"
        let expiresAtMs = Self.nowMs() + Int64(max(30, ttlSeconds)) * 1000
        activePairing = ActivePairing(
            normalizedCode: digits,
            displayCode: display,
            expiresAtMs: expiresAtMs
        )
        return (display, expiresAtMs)
    }

    public func exchangePairingCode(
        _ rawCode: String,
        deviceName: String
    ) throws -> (device: MobilePairedDeviceRecord, token: String)? {
        guard var pairing = activePairing else { return nil }
        let now = Self.nowMs()
        guard now <= pairing.expiresAtMs else {
            activePairing = nil
            return nil
        }

        let normalized = rawCode.filter { $0.isASCII && $0.isNumber }
        guard Self.constantTimeEqual(normalized, pairing.normalizedCode) else {
            pairing.failedAttempts += 1
            if pairing.failedAttempts >= 5 {
                activePairing = nil
            } else {
                activePairing = pairing
            }
            return nil
        }

        // Single-use code consumed immediately upon match.
        activePairing = nil

        let tokenBytes = Self.randomBytes(count: 32)
        let token = Data(tokenBytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let hashHex = Self.sha256Hex(token)
        let cleanName = String(
            deviceName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(80)
        )
        let record = MobilePairedDeviceRecord(
            id: UUID().uuidString,
            name: cleanName.isEmpty ? "iOS Device" : cleanName,
            tokenHashHex: hashHex,
            createdAtMs: now,
            lastSeenAtMs: now
        )
        config.devices.append(record)
        try persist()
        return (record, token)
    }

    public func authenticate(bearerToken: String) -> MobilePairedDeviceRecord? {
        let trimmed = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidateHash = Self.sha256Hex(trimmed)
        let now = Self.nowMs()
        for idx in config.devices.indices {
            if Self.constantTimeEqual(candidateHash, config.devices[idx].tokenHashHex) {
                config.devices[idx].lastSeenAtMs = now
                try? persist()
                return config.devices[idx]
            }
        }
        return nil
    }

    public func revokeDevice(id: String) throws -> Bool {
        let before = config.devices.count
        config.devices.removeAll { $0.id == id }
        guard config.devices.count != before else { return false }
        try persist()
        return true
    }

    public func deviceSummaries() -> [MobileDeviceSummary] {
        config.devices.map(\.summary)
    }

    /// Enumerates non-loopback IPv4 addresses on this host, filtering out link-local and
    /// proxy/benchmark TUN ranges (`198.18.0.0/15`), and placing LAN and Tailscale (`100.64.0.0/10`)
    /// addresses first for QR code pairing and status display.
    public static func localHostAddresses() -> [String] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrPtr) }

        var rawAddresses: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            var sin = sockaddr_in()
            memcpy(&sin, addr, MemoryLayout<sockaddr_in>.size)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            rawAddresses.append(Self.decodeCString(buffer))
        }
        return prioritizeReachableHostAddresses(rawAddresses)
    }

    public static func prioritizeReachableHostAddresses(_ rawAddresses: [String]) -> [String] {
        var tailscale: [String] = []
        var privateLAN: [String] = []
        var other: [String] = []
        var seen = Set<String>()

        for raw in rawAddresses {
            let ip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let octets = ip.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
            guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { continue }

            // Exclude addresses unreachable from remote/mobile peers:
            // - 0.0.0.0/8 (unspecified), 127.0.0.0/8 (loopback), 169.254.0.0/16 (link-local)
            // - 198.18.0.0/15 (RFC 2544 / Surge, Clash, Shadowrocket Fake-IP TUN interfaces)
            // - 224.0.0.0/4+ (multicast / reserved)
            if octets[0] == 0
                || octets[0] == 127
                || (octets[0] == 169 && octets[1] == 254)
                || (octets[0] == 198 && (octets[1] == 18 || octets[1] == 19))
                || octets[0] >= 224 {
                continue
            }

            guard seen.insert(ip).inserted else { continue }

            if octets[0] == 100, (64...127).contains(octets[1]) {
                tailscale.append(ip)
            } else if (octets[0] == 192 && octets[1] == 168)
                || octets[0] == 10
                || (octets[0] == 172 && (16...31).contains(octets[1])) {
                privateLAN.append(ip)
            } else {
                other.append(ip)
            }
        }
        return privateLAN + tailscale + other
    }

    public static func classifyEndpointKind(for host: String) -> MobileEndpointKind {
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
        if (octets[0] == 192 && octets[1] == 168)
            || octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1])) {
            return .lan
        }
        return .custom
    }

    public static func localEndpointHints(port: UInt16) -> [MobileEndpointHint] {
        localHostAddresses().map { ip in
            let kind = classifyEndpointKind(for: ip)
            let label: String
            switch kind {
            case .lan: label = "LAN"
            case .tailscale: label = "Tailscale"
            case .custom: label = "Direct"
            case .tunnel: label = "Tunnel"
            case .relay: label = "Relay"
            }
            return MobileEndpointHint(
                kind: kind,
                host: ip,
                port: port,
                useTLS: false,
                path: "/ws",
                label: label
            )
        }
    }

    public static func currentHostDisplayName() -> String {
        #if canImport(Darwin)
        if let local = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !local.isEmpty {
            return local
        }
        #endif
        var buf = [CChar](repeating: 0, count: 256)
        if gethostname(&buf, buf.count) == 0 {
            let name = Self.decodeCString(buf).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return "Santty Host"
    }

    private static func decodeCString(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func persist() throws {
        let dir = configURL.deletingLastPathComponent().path
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try encoder.encode(config)
        try data.write(to: configURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static func sha256Hex(_ text: String) -> String {
        PlatformSHA256.prefixHex(for: Data(text.utf8), byteCount: 32)
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private static func randomBytes(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        #if canImport(Darwin)
        arc4random_buf(&bytes, count)
        #else
        let fd = open("/dev/urandom", O_RDONLY)
        if fd >= 0 {
            defer { _ = PlatformPOSIX.close(fd: fd) }
            var offset = 0
            while offset < count {
                let n = bytes.withUnsafeMutableBytes { raw in
                    PlatformPOSIX.read(fd: fd, buffer: raw.baseAddress!.advanced(by: offset), count: count - offset)
                }
                if n <= 0 { break }
                offset += n
            }
        } else {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        #endif
        return bytes
    }
}
