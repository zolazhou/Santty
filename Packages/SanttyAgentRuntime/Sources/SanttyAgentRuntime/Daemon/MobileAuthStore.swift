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

    public var enabled: Bool
    public var bindHost: String
    public var port: UInt16
    public var devices: [MobilePairedDeviceRecord]

    public init(
        enabled: Bool = false,
        bindHost: String = MobileServerConfiguration.defaultBindHost,
        port: UInt16 = MobileServerConfiguration.defaultPort,
        devices: [MobilePairedDeviceRecord] = []
    ) {
        self.enabled = enabled
        self.bindHost = bindHost
        self.port = port
        self.devices = devices
    }
}

/// Manages mobile remote-access configuration, one-time pairing codes, and hashed Bearer device tokens
/// in `~/.santty/run/mobile-server.json` (`0600`).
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
        } else {
            self.config = MobileServerConfiguration()
        }
    }

    public func currentConfig() -> MobileServerConfiguration {
        config
    }

    public func updateConfig(enabled: Bool, bindHost: String?, port: UInt16?) throws -> MobileServerConfiguration {
        config.enabled = enabled
        if let bindHost {
            let trimmed = bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                config.bindHost = trimmed
            }
        }
        if let port, port >= 1024 {
            config.port = port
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

    /// Enumerates non-loopback IPv4 addresses on this host, placing LAN and Tailscale (`100.64.0.0/10`)
    /// addresses first for QR code pairing and status display.
    public static func localHostAddresses() -> [String] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrPtr) }

        var tailscale: [String] = []
        var privateLAN: [String] = []
        var other: [String] = []
        var seen = Set<String>()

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
            let ip = Self.decodeCString(buffer)
            guard !ip.hasPrefix("169.254."), seen.insert(ip).inserted else { continue }

            let octets = ip.split(separator: ".").compactMap { Int($0) }
            if octets.count == 4, octets[0] == 100, (64...127).contains(octets[1]) {
                tailscale.append(ip)
            } else if octets.count == 4,
                      (octets[0] == 192 && octets[1] == 168)
                        || octets[0] == 10
                        || (octets[0] == 172 && (16...31).contains(octets[1])) {
                privateLAN.append(ip)
            } else {
                other.append(ip)
            }
        }
        return privateLAN + tailscale + other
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
