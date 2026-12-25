import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(SystemConfiguration) && os(macOS)
import SystemConfiguration
#endif

public struct MobileHostAddress: Sendable, Equatable, Hashable {
    public let ip: String
    public let interfaceName: String?
    public let kind: MobileEndpointKind
    public let label: String

    public init(ip: String, interfaceName: String? = nil, kind: MobileEndpointKind, label: String) {
        self.ip = ip
        self.interfaceName = interfaceName
        self.kind = kind
        self.label = label
    }
}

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

    /// Enumerates non-loopback IPv4 addresses on this host with interface metadata, filtering out
    /// link-local and proxy/benchmark TUN ranges (`198.18.0.0/15`), and ordering physical LAN
    /// interfaces before Tailscale, VPN, virtual bridges, and other addresses.
    public static func localHostAddressEntries() -> [MobileHostAddress] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrPtr) }

        var rawEntries: [(interfaceName: String?, ip: String)] = []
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
            let ifaceName = current.pointee.ifa_name.map { String(cString: $0) }
            rawEntries.append((interfaceName: ifaceName, ip: Self.decodeCString(buffer)))
        }
        return prioritizeReachableHostAddresses(rawEntries, hardwareLabels: Self.hardwareInterfaceLabels())
    }

    /// Enumerates non-loopback IPv4 addresses on this host, filtering out link-local and
    /// proxy/benchmark TUN ranges (`198.18.0.0/15`), and placing LAN and Tailscale (`100.64.0.0/10`)
    /// addresses first for QR code pairing and status display.
    public static func localHostAddresses() -> [String] {
        localHostAddressEntries().map(\.ip)
    }

    public static func prioritizeReachableHostAddresses(
        _ rawEntries: [(interfaceName: String?, ip: String)],
        hardwareLabels: [String: String] = [:]
    ) -> [MobileHostAddress] {
        var physicalLAN: [MobileHostAddress] = []
        var tailscale: [MobileHostAddress] = []
        var vpnTunnel: [MobileHostAddress] = []
        var virtualBridge: [MobileHostAddress] = []
        var other: [MobileHostAddress] = []
        var seen = Set<String>()

        for raw in rawEntries {
            let ip = raw.ip.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let octets = Self.parseReachableIPv4Octets(ip) else { continue }
            guard seen.insert(ip).inserted else { continue }

            let iface = raw.interfaceName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedIface = iface.flatMap { $0.isEmpty ? nil : $0 }
            let classification = Self.classifyLocalInterface(
                interfaceName: normalizedIface,
                ip: ip,
                octets: octets,
                hardwareLabels: hardwareLabels
            )
            let entry = MobileHostAddress(
                ip: ip,
                interfaceName: normalizedIface,
                kind: classification.kind,
                label: classification.label
            )

            switch classification.tier {
            case .physicalLAN: physicalLAN.append(entry)
            case .tailscale: tailscale.append(entry)
            case .vpnTunnel: vpnTunnel.append(entry)
            case .virtualBridge: virtualBridge.append(entry)
            case .other: other.append(entry)
            }
        }
        return physicalLAN + tailscale + vpnTunnel + virtualBridge + other
    }

    public static func prioritizeReachableHostAddresses(_ rawAddresses: [String]) -> [String] {
        var tailscale: [String] = []
        var privateLAN: [String] = []
        var other: [String] = []
        var seen = Set<String>()

        for raw in rawAddresses {
            let ip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let octets = Self.parseReachableIPv4Octets(ip) else { continue }
            guard seen.insert(ip).inserted else { continue }

            if octets[0] == 100, (64...127).contains(octets[1]) {
                tailscale.append(ip)
            } else if Self.isRFC1918PrivateIPv4(octets) {
                privateLAN.append(ip)
            } else {
                other.append(ip)
            }
        }
        return privateLAN + tailscale + other
    }

    private enum LocalAddressTier {
        case physicalLAN
        case tailscale
        case vpnTunnel
        case virtualBridge
        case other
    }

    private static func parseReachableIPv4Octets(_ ip: String) -> [Int]? {
        let octets = ip.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return nil }

        // Exclude addresses unreachable from remote/mobile peers:
        // - 0.0.0.0/8 (unspecified), 127.0.0.0/8 (loopback), 169.254.0.0/16 (link-local)
        // - 198.18.0.0/15 (RFC 2544 / Surge, Clash, Shadowrocket Fake-IP TUN interfaces)
        // - 224.0.0.0/4+ (multicast / reserved)
        if octets[0] == 0
            || octets[0] == 127
            || (octets[0] == 169 && octets[1] == 254)
            || (octets[0] == 198 && (octets[1] == 18 || octets[1] == 19))
            || octets[0] >= 224 {
            return nil
        }
        return octets
    }

    private static func isRFC1918PrivateIPv4(_ octets: [Int]) -> Bool {
        (octets[0] == 192 && octets[1] == 168)
            || octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1]))
    }

    private static func classifyLocalInterface(
        interfaceName: String?,
        ip: String,
        octets: [Int],
        hardwareLabels: [String: String]
    ) -> (kind: MobileEndpointKind, label: String, tier: LocalAddressTier) {
        let lowerIface = interfaceName?.lowercased() ?? ""
        let isCGNAT = octets[0] == 100 && (64...127).contains(octets[1])
        let isPrivate = isRFC1918PrivateIPv4(octets)

        if isCGNAT || lowerIface.hasPrefix("tailscale") {
            return (.tailscale, "Tailscale", .tailscale)
        }

        let kind = classifyEndpointKind(for: ip)

        if let iface = interfaceName, let hardwareLabel = hardwareLabels[iface] {
            let tier: LocalAddressTier = isPrivate ? .physicalLAN : .other
            return (kind, hardwareLabel, tier)
        }

        if lowerIface.hasPrefix("bridge")
            || lowerIface.hasPrefix("vmnet")
            || lowerIface.hasPrefix("virbr")
            || lowerIface.hasPrefix("br-") {
            return (kind, "Bridge", .virtualBridge)
        }

        if lowerIface.hasPrefix("docker")
            || lowerIface.hasPrefix("podman")
            || lowerIface.hasPrefix("veth")
            || lowerIface.hasPrefix("cni")
            || lowerIface.hasPrefix("flannel") {
            return (kind, "Container", .virtualBridge)
        }

        if lowerIface.hasPrefix("zt") {
            return (kind, "ZeroTier", .vpnTunnel)
        }

        if lowerIface.hasPrefix("wg") {
            return (kind, "WireGuard", .vpnTunnel)
        }

        if lowerIface.hasPrefix("utun")
            || lowerIface.hasPrefix("tun")
            || lowerIface.hasPrefix("tap")
            || lowerIface.hasPrefix("ppp")
            || lowerIface.hasPrefix("ipsec") {
            return (kind, "VPN", .vpnTunnel)
        }

        if lowerIface.hasPrefix("wl") {
            return (kind, "Wi-Fi", isPrivate ? .physicalLAN : .other)
        }

        if lowerIface.hasPrefix("eth")
            || lowerIface.hasPrefix("enp")
            || lowerIface.hasPrefix("eno")
            || lowerIface.hasPrefix("ens") {
            return (kind, "Ethernet", isPrivate ? .physicalLAN : .other)
        }

        if lowerIface.hasPrefix("en") {
            return (kind, isPrivate ? "LAN" : "Direct", isPrivate ? .physicalLAN : .other)
        }

        let fallbackLabel: String
        switch kind {
        case .lan: fallbackLabel = "LAN"
        case .tailscale: fallbackLabel = "Tailscale"
        case .custom: fallbackLabel = "Direct"
        case .tunnel: fallbackLabel = "Tunnel"
        case .relay: fallbackLabel = "Relay"
        }
        return (kind, fallbackLabel, isPrivate ? .physicalLAN : .other)
    }

    private static func hardwareInterfaceLabels() -> [String: String] {
        #if canImport(SystemConfiguration) && os(macOS)
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            return [:]
        }
        var labels: [String: String] = [:]
        for interface in interfaces {
            guard let bsdName = SCNetworkInterfaceGetBSDName(interface) as String?, !bsdName.isEmpty else {
                continue
            }
            let interfaceType = SCNetworkInterfaceGetInterfaceType(interface) as String?
            let localizedName = (SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if interfaceType == (kSCNetworkInterfaceTypeIEEE80211 as String) {
                labels[bsdName] = "Wi-Fi"
            } else if interfaceType == "Bridge" || bsdName.hasPrefix("bridge") {
                if let localizedName, localizedName.localizedCaseInsensitiveContains("thunderbolt") {
                    labels[bsdName] = "Thunderbolt Bridge"
                } else {
                    labels[bsdName] = "Bridge"
                }
            } else if interfaceType == (kSCNetworkInterfaceTypeEthernet as String) {
                if let localizedName, localizedName.localizedCaseInsensitiveContains("thunderbolt") {
                    labels[bsdName] = "Thunderbolt"
                } else {
                    labels[bsdName] = "Ethernet"
                }
            } else if interfaceType == (kSCNetworkInterfaceTypeFireWire as String) {
                labels[bsdName] = "FireWire"
            } else if interfaceType == (kSCNetworkInterfaceTypePPP as String)
                || interfaceType == (kSCNetworkInterfaceTypeL2TP as String)
                || interfaceType == (kSCNetworkInterfaceTypeIPSec as String) {
                labels[bsdName] = "VPN"
            } else if let localizedName, !localizedName.isEmpty {
                let suffix = " (\(bsdName))"
                if localizedName.hasSuffix(suffix) {
                    labels[bsdName] = String(localizedName.dropLast(suffix.count))
                } else {
                    labels[bsdName] = localizedName
                }
            }
        }
        return labels
        #else
        return [:]
        #endif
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
        if Self.isRFC1918PrivateIPv4(octets) {
            return .lan
        }
        return .custom
    }

    public static func localEndpointHints(port: UInt16) -> [MobileEndpointHint] {
        localHostAddressEntries().map { entry in
            MobileEndpointHint(
                kind: entry.kind,
                host: entry.ip,
                port: port,
                useTLS: false,
                path: "/ws",
                label: entry.label,
                interfaceName: entry.interfaceName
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
