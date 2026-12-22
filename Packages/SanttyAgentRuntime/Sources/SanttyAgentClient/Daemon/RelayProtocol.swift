import Foundation

// MARK: - Santty Relay Tunnel Wire Protocol v1
// Byte-for-byte compatible with `SanttyRelay/src/protocol.rs`.

public enum RelayProtocolConstants {
    public static let version: UInt8 = 1
    public static let frameHeaderLength = 10
    public static let defaultMaxFrameBytes: UInt32 = 4 * 1024 * 1024
    public static let defaultStreamWindowBytes: UInt32 = 2 * 1024 * 1024
    public static let creditBatchThresholdBytes: UInt32 = 256 * 1024
    public static let defaultHeartbeatIntervalSeconds: UInt64 = 20

    public static let hostIDDomain = Data("santty-relay-host-id-v1:".utf8)
    public static let hostAuthDomain = Data("santty-relay-host-auth-v1\n".utf8)
    public static let e2eTranscriptDomain = Data("santty-e2e-v1".utf8)
    public static let e2eClientToServerInfo = Data("santty-e2e-v1-c2s-key".utf8)
    public static let e2eServerToClientInfo = Data("santty-e2e-v1-s2c-key".utf8)
}

public enum RelayCloseCode {
    public static let normal: UInt16 = 1000
    public static let goingAway: UInt16 = 1001
    public static let protocolError: UInt16 = 1002
    public static let hostOffline: UInt16 = 4004
    public static let openTimeout: UInt16 = 4008
    public static let superseded: UInt16 = 4009
    public static let tooManyStreams: UInt16 = 4029
    public static let backpressureExceeded: UInt16 = 4030
}

public enum RelayTunnelFrameKind: UInt8, Sendable, Equatable {
    case open = 0x01
    case openAck = 0x02
    case data = 0x03
    case credit = 0x04
    case close = 0x05
    case ping = 0x06
    case pong = 0x07
    case error = 0x08
}

public struct RelayTunnelFrame: Sendable, Equatable {
    public let kind: RelayTunnelFrameKind
    public let streamID: UInt32
    public let payload: Data

    public init(kind: RelayTunnelFrameKind, streamID: UInt32, payload: Data = Data()) {
        self.kind = kind
        self.streamID = streamID
        self.payload = payload
    }

    public static func openAck(streamID: UInt32, initialCredit: UInt32) -> Self {
        Self(kind: .openAck, streamID: streamID, payload: littleEndianBytes(initialCredit))
    }

    public static func data(streamID: UInt32, payload: Data) -> Self {
        Self(kind: .data, streamID: streamID, payload: payload)
    }

    public static func credit(streamID: UInt32, bytes: UInt32) -> Self {
        Self(kind: .credit, streamID: streamID, payload: littleEndianBytes(bytes))
    }

    public static func close(streamID: UInt32, code: UInt16, reason: String = "") -> Self {
        var payload = littleEndianBytes(code)
        payload.append(Data(reason.utf8))
        return Self(kind: .close, streamID: streamID, payload: payload)
    }

    public static func ping(_ payload: Data = Data()) -> Self {
        Self(kind: .ping, streamID: 0, payload: payload)
    }

    public static func pong(_ payload: Data = Data()) -> Self {
        Self(kind: .pong, streamID: 0, payload: payload)
    }

    public func encoded() -> Data {
        var out = Data()
        out.reserveCapacity(RelayProtocolConstants.frameHeaderLength + payload.count)
        out.append(RelayProtocolConstants.version)
        out.append(kind.rawValue)
        out.append(Self.littleEndianBytes(streamID))
        out.append(Self.littleEndianBytes(UInt32(payload.count)))
        out.append(payload)
        return out
    }

    public static func decode(
        _ data: Data,
        maxPayloadBytes: UInt32 = RelayProtocolConstants.defaultMaxFrameBytes
    ) throws -> Self {
        guard data.count >= RelayProtocolConstants.frameHeaderLength else {
            throw AgentTransportError("Relay tunnel frame too short (\(data.count) bytes)", kind: .protocolError)
        }
        let version = data[data.startIndex]
        guard version == RelayProtocolConstants.version else {
            throw AgentTransportError("Unsupported relay tunnel frame version \(version)", kind: .protocolError)
        }
        let rawKind = data[data.startIndex + 1]
        guard let kind = RelayTunnelFrameKind(rawValue: rawKind) else {
            throw AgentTransportError("Unknown relay tunnel frame kind 0x\(String(rawKind, radix: 16))", kind: .protocolError)
        }
        let streamID = data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt32.self))
        }
        let declared = data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 6, as: UInt32.self))
        }
        guard declared <= maxPayloadBytes else {
            throw AgentTransportError("Relay tunnel frame too large (\(declared) > \(maxPayloadBytes))", kind: .protocolError)
        }
        let actual = data.count - RelayProtocolConstants.frameHeaderLength
        guard actual == Int(declared) else {
            throw AgentTransportError("Relay tunnel frame length mismatch (declared \(declared), actual \(actual))", kind: .protocolError)
        }
        let payload = actual == 0 ? Data() : Data(data.dropFirst(RelayProtocolConstants.frameHeaderLength))
        return Self(kind: kind, streamID: streamID, payload: payload)
    }

    public func parseUInt32LE() -> UInt32? {
        guard payload.count >= 4 else { return nil }
        return payload.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
        }
    }

    public func parseClose() -> (code: UInt16, reason: String) {
        guard payload.count >= 2 else { return (RelayCloseCode.normal, "") }
        let code = payload.withUnsafeBytes {
            UInt16(littleEndian: $0.loadUnaligned(as: UInt16.self))
        }
        let reason = String(data: payload.dropFirst(2), encoding: .utf8) ?? ""
        return (code, reason)
    }

    public static func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Data($0) }
    }
}

// MARK: - Host Registration Handshake DTOs

public struct RelayHostChallengeMessage: Codable, Sendable, Equatable {
    public let type: String
    public let protocolVersion: UInt8
    public let nonce: String
    public let serverTimeMs: UInt64
}

public struct RelayHostAuthMessage: Codable, Sendable, Equatable {
    public let type: String
    public let protocolVersion: UInt8
    public let hostPubKey: String
    public let signature: String
    public let hostName: String?
    public let maxConcurrentStreams: Int?

    public init(
        protocolVersion: UInt8 = RelayProtocolConstants.version,
        hostPubKey: String,
        signature: String,
        hostName: String? = nil,
        maxConcurrentStreams: Int? = 32
    ) {
        self.type = "auth"
        self.protocolVersion = protocolVersion
        self.hostPubKey = hostPubKey
        self.signature = signature
        self.hostName = hostName
        self.maxConcurrentStreams = maxConcurrentStreams
    }
}

public struct RelayHostReadyMessage: Codable, Sendable, Equatable {
    public let type: String
    public let relayHostId: String
    public let heartbeatIntervalMs: UInt64
    public let maxFrameBytes: UInt32
    public let initialStreamWindowBytes: UInt32
}

public struct RelayHostAuthErrorMessage: Codable, Sendable, Equatable {
    public let type: String
    public let code: String
    public let message: String
}

public struct RelayOpenStreamMetadata: Codable, Sendable, Equatable {
    public let mode: String

    public init(mode: String = "ws") {
        self.mode = mode
    }
}

// MARK: - Base64URL & URL Normalization Helpers

public enum RelayBase64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        var base64 = string
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 2 {
            base64 += "=="
        } else if remainder == 3 {
            base64 += "="
        } else if remainder == 1 {
            return nil
        }
        return Data(base64Encoded: base64)
    }
}

public enum RelayURLBuilder {
    /// Normalizes a user-supplied relay base URL (`https://relay.example.com`, `wss://relay.example.com:8443`,
    /// `http://127.0.0.1:8080`, or bare `relay.example.com`) into a canonical base URL string without trailing slash.
    public static func normalizeBaseURL(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }
        guard var comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        comps.query = nil
        comps.fragment = nil
        while comps.path.hasSuffix("/") {
            comps.path.removeLast()
        }
        return comps.url?.absoluteString
    }

    public static func hostConnectURL(baseURL: String) -> URL? {
        webSocketURL(baseURL: baseURL, suffixPath: "/v1/host/connect", queryItems: nil)
    }

    public static func clientConnectURL(baseURL: String, relayHostID: String, mode: String = "ws") -> URL? {
        let cleanID = relayHostID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanID.count == 32 else { return nil }
        return webSocketURL(
            baseURL: baseURL,
            suffixPath: "/v1/hosts/\(cleanID)/ws",
            queryItems: [URLQueryItem(name: "mode", value: mode)]
        )
    }

    private static func webSocketURL(baseURL: String, suffixPath: String, queryItems: [URLQueryItem]?) -> URL? {
        guard let normalized = normalizeBaseURL(baseURL),
              var comps = URLComponents(string: normalized),
              let scheme = comps.scheme?.lowercased() else {
            return nil
        }
        switch scheme {
        case "https", "wss":
            comps.scheme = "wss"
        case "http", "ws":
            comps.scheme = "ws"
        default:
            return nil
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + suffixPath
        comps.queryItems = queryItems
        return comps.url
    }
}
