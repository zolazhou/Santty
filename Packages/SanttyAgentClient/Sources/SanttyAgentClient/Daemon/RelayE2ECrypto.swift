import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

#if canImport(Compression)
import Compression
#endif

// MARK: - E2E Inner Frame (Plaintext Inside ChaCha20-Poly1305)

public enum RelayE2EOuterKind: UInt8, Sendable {
    case clientHello = 0x01
    case serverHello = 0x02
    case encryptedFrame = 0x03
}

public enum RelayE2EInnerKind: UInt8, Sendable, Equatable {
    case authRequest = 0x01
    case authOK = 0x02
    case authError = 0x03
    case pairRequest = 0x04
    case pairResponse = 0x05
    case pairError = 0x06
    case appText = 0x10
    case appBinary = 0x11
    case appPing = 0x12
    case appPong = 0x13
}

public struct RelayE2EHelloFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let supportsDeflate = Self(rawValue: 1 << 0)
    public static let modePair = Self(rawValue: 1 << 1)
}

public struct RelayE2EInnerFrame: Sendable, Equatable {
    public static let flagDeflateCompressed: UInt8 = 1 << 0
    public static let compressionThresholdBytes = 256

    public let kind: RelayE2EInnerKind
    public let payload: Data

    public init(kind: RelayE2EInnerKind, payload: Data = Data()) {
        self.kind = kind
        self.payload = payload
    }

    public func encoded(allowDeflate: Bool) -> Data {
        var flags: UInt8 = 0
        var body = payload
        #if canImport(Compression)
        if allowDeflate, payload.count >= Self.compressionThresholdBytes,
           let compressed = RelayDeflateCodec.compress(payload),
           compressed.count + 8 < payload.count {
            flags |= Self.flagDeflateCompressed
            body = compressed
        }
        #endif
        var out = Data()
        out.reserveCapacity(2 + body.count)
        out.append(kind.rawValue)
        out.append(flags)
        out.append(body)
        return out
    }

    public static func decode(_ data: Data, maxDecompressedBytes: Int = 32 * 1024 * 1024) throws -> Self {
        guard data.count >= 2 else {
            throw AgentTransportError("Truncated E2E inner frame", kind: .protocolError)
        }
        let rawKind = data[data.startIndex]
        guard let kind = RelayE2EInnerKind(rawValue: rawKind) else {
            throw AgentTransportError("Unknown E2E inner frame kind 0x\(String(rawKind, radix: 16))", kind: .protocolError)
        }
        let flags = data[data.startIndex + 1]
        let rawBody = Data(data.dropFirst(2))
        let body: Data
        if (flags & Self.flagDeflateCompressed) != 0 {
            #if canImport(Compression)
            guard let decompressed = RelayDeflateCodec.decompress(rawBody, maxOutputBytes: maxDecompressedBytes) else {
                throw AgentTransportError("Failed to decompress E2E inner frame", kind: .protocolError)
            }
            body = decompressed
            #else
            throw AgentTransportError("Compressed E2E frame received on platform without deflate support", kind: .unsupported)
            #endif
        } else {
            body = rawBody
        }
        return Self(kind: kind, payload: body)
    }
}

// MARK: - E2E Control Payloads (JSON Inside Encrypted Channel)

public struct RelayE2EAuthRequest: Codable, Sendable {
    public let token: String
    public init(token: String) { self.token = token }
}

public struct RelayE2EAuthOK: Codable, Sendable {
    public let deviceID: String
    public let hostID: String
    public let protocolVersion: Int

    public init(deviceID: String, hostID: String, protocolVersion: Int) {
        self.deviceID = deviceID
        self.hostID = hostID
        self.protocolVersion = protocolVersion
    }
}

public struct RelayE2EErrorPayload: Codable, Sendable {
    public let status: Int
    public let message: String

    public init(status: Int, message: String) {
        self.status = status
        self.message = message
    }
}

// MARK: - RFC 1951 Raw Deflate Helper (Apple Compression Framework)

#if canImport(Compression)
enum RelayDeflateCodec {
    static func compress(_ input: Data) -> Data? {
        guard !input.isEmpty else { return Data() }
        let dstCapacity = max(64, input.count + 64)
        var dst = Data(count: dstCapacity)
        let written: Int = input.withUnsafeBytes { srcBuf in
            guard let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBytes { dstBuf in
                guard let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstPtr, dstCapacity, srcPtr, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0, written < dstCapacity else { return nil }
        dst.count = written
        return dst
    }

    static func decompress(_ input: Data, maxOutputBytes: Int) -> Data? {
        guard !input.isEmpty else { return Data() }
        var dstCapacity = min(maxOutputBytes, max(1024, input.count * 6))
        while dstCapacity <= maxOutputBytes {
            var dst = Data(count: dstCapacity)
            let written: Int = input.withUnsafeBytes { srcBuf in
                guard let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return dst.withUnsafeMutableBytes { dstBuf in
                    guard let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(dstPtr, dstCapacity, srcPtr, input.count, nil, COMPRESSION_ZLIB)
                }
            }
            if written > 0, written < dstCapacity {
                dst.count = written
                return dst
            }
            if dstCapacity == maxOutputBytes { break }
            dstCapacity = min(maxOutputBytes, dstCapacity * 2)
        }
        return nil
    }
}
#endif

// MARK: - CryptoKit Implementation (macOS & iOS)

#if canImport(CryptoKit)

public struct RelayHostIdentity: Sendable {
    private let privateKey: Curve25519.Signing.PrivateKey

    public init() {
        self.privateKey = Curve25519.Signing.PrivateKey()
    }

    public init(seed: Data) throws {
        guard seed.count == 32 else {
            throw AgentTransportError("Invalid Ed25519 identity seed length (\(seed.count))", kind: .protocolError)
        }
        self.privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    }

    public init(seedBase64URL: String) throws {
        guard let seed = RelayBase64URL.decode(seedBase64URL) else {
            throw AgentTransportError("Invalid base64url Ed25519 identity seed", kind: .protocolError)
        }
        try self.init(seed: seed)
    }

    public var seedData: Data {
        privateKey.rawRepresentation
    }

    public var seedBase64URL: String {
        RelayBase64URL.encode(seedData)
    }

    public var publicKeyData: Data {
        privateKey.publicKey.rawRepresentation
    }

    public var publicKeyBase64URL: String {
        RelayBase64URL.encode(publicKeyData)
    }

    public var relayHostID: String {
        Self.deriveRelayHostID(fromPublicKey: publicKeyData)
    }

    public static func deriveRelayHostID(fromPublicKey publicKeyData: Data) -> String {
        var input = Data()
        input.reserveCapacity(RelayProtocolConstants.hostIDDomain.count + publicKeyData.count)
        input.append(RelayProtocolConstants.hostIDDomain)
        input.append(publicKeyData)
        let digest = SHA256.hash(data: input)
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public static func deriveRelayHostID(fromPublicKeyBase64URL key: String) -> String? {
        guard let data = RelayBase64URL.decode(key), data.count == 32 else { return nil }
        return deriveRelayHostID(fromPublicKey: data)
    }

    public static func hostAuthSigningMessage(nonce: Data, hostPubKey: Data, serverTimeMs: UInt64) -> Data {
        var msg = Data()
        msg.reserveCapacity(RelayProtocolConstants.hostAuthDomain.count + nonce.count + hostPubKey.count + 8)
        msg.append(RelayProtocolConstants.hostAuthDomain)
        msg.append(nonce)
        msg.append(hostPubKey)
        var bigEndianTime = serverTimeMs.bigEndian
        withUnsafeBytes(of: &bigEndianTime) { msg.append(contentsOf: $0) }
        return msg
    }

    public func signHostAuth(nonce: Data, serverTimeMs: UInt64) throws -> Data {
        let message = Self.hostAuthSigningMessage(
            nonce: nonce,
            hostPubKey: publicKeyData,
            serverTimeMs: serverTimeMs
        )
        return try privateKey.signature(for: message)
    }

    public func signTranscript(_ transcriptHash: Data) throws -> Data {
        try privateKey.signature(for: transcriptHash)
    }
}

/// Stateful per-stream ChaCha20-Poly1305 AEAD cipher with strict monotonic nonce counters.
public final class RelayE2ECipherState: @unchecked Sendable {
    public let deflateEnabled: Bool

    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private let lock = NSLock()
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0

    init(sendKey: SymmetricKey, recvKey: SymmetricKey, deflateEnabled: Bool) {
        self.sendKey = sendKey
        self.recvKey = recvKey
        self.deflateEnabled = deflateEnabled
    }

    public func seal(_ inner: RelayE2EInnerFrame) throws -> Data {
        let plaintext = inner.encoded(allowDeflate: deflateEnabled)
        return try lock.withLock {
            guard sendCounter < UInt64.max - 1 else {
                throw AgentTransportError("E2E send counter exhausted; reconnect required", kind: .protocolError)
            }
            let counter = sendCounter
            sendCounter += 1

            var header = Data(capacity: 9)
            header.append(RelayE2EOuterKind.encryptedFrame.rawValue)
            header.append(RelayTunnelFrame.littleEndianBytes(counter))

            let nonce = try Self.makeNonce(counter: counter)
            let sealed = try ChaChaPoly.seal(
                plaintext,
                using: sendKey,
                nonce: nonce,
                authenticating: header
            )
            var out = Data(capacity: 9 + sealed.ciphertext.count + sealed.tag.count)
            out.append(header)
            out.append(sealed.ciphertext)
            out.append(sealed.tag)
            return out
        }
    }

    public func open(_ frame: Data) throws -> RelayE2EInnerFrame {
        guard frame.count >= 9 + 16 else {
            throw AgentTransportError("Truncated E2E encrypted frame", kind: .protocolError)
        }
        guard frame[frame.startIndex] == RelayE2EOuterKind.encryptedFrame.rawValue else {
            throw AgentTransportError("Unexpected E2E outer frame kind", kind: .protocolError)
        }
        let header = Data(frame.prefix(9))
        let counter = header.withUnsafeBytes {
            UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt64.self))
        }
        let ciphertextAndTag = frame.dropFirst(9)
        let tagStart = ciphertextAndTag.index(ciphertextAndTag.endIndex, offsetBy: -16)
        let ciphertext = ciphertextAndTag[..<tagStart]
        let tag = ciphertextAndTag[tagStart...]

        let plaintext: Data = try lock.withLock {
            guard counter == recvCounter else {
                throw AgentTransportError(
                    "E2E frame counter mismatch (expected \(recvCounter), got \(counter))",
                    kind: .protocolError
                )
            }
            let nonce = try Self.makeNonce(counter: counter)
            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let opened = try ChaChaPoly.open(box, using: recvKey, authenticating: header)
            recvCounter += 1
            return opened
        }
        return try RelayE2EInnerFrame.decode(plaintext)
    }

    private static func makeNonce(counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 12)
        // bytes[0..4] remain 0x00, bytes[4..12] = counter LE
        var little = counter.littleEndian
        withUnsafeBytes(of: &little) { raw in
            bytes.replaceSubrange(4..<12, with: raw)
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }
}

// MARK: - 1-RTT Handshake Helpers

public struct RelayE2EClientHandshake: Sendable {
    public static let clientHelloLength = 67
    public static let serverHelloWithoutSigLength = 67
    public static let serverHelloLength = 131

    private let ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey
    public let clientHelloBytes: Data
    public let clientFlags: RelayE2EHelloFlags

    public init(modePair: Bool = false, supportsDeflate: Bool = true) {
        let eph = Curve25519.KeyAgreement.PrivateKey()
        self.ephemeralPrivateKey = eph
        var flags: RelayE2EHelloFlags = []
        if supportsDeflate { flags.insert(.supportsDeflate) }
        if modePair { flags.insert(.modePair) }
        self.clientFlags = flags

        var nonce = Data(count: 32)
        nonce.withUnsafeMutableBytes { raw in
            if let ptr = raw.baseAddress {
                arc4random_buf(ptr, 32)
            }
        }
        var out = Data(capacity: Self.clientHelloLength)
        out.append(RelayE2EOuterKind.clientHello.rawValue)
        out.append(RelayProtocolConstants.version)
        out.append(flags.rawValue)
        out.append(eph.publicKey.rawRepresentation)
        out.append(nonce)
        self.clientHelloBytes = out
    }

    public func complete(
        serverHelloBytes: Data,
        expectedHostPubKeyBase64URL: String
    ) throws -> RelayE2ECipherState {
        guard serverHelloBytes.count == Self.serverHelloLength else {
            throw AgentTransportError("Invalid SERVER_HELLO length (\(serverHelloBytes.count))", kind: .protocolError)
        }
        guard serverHelloBytes[serverHelloBytes.startIndex] == RelayE2EOuterKind.serverHello.rawValue else {
            throw AgentTransportError("Expected SERVER_HELLO frame", kind: .protocolError)
        }
        guard serverHelloBytes[serverHelloBytes.startIndex + 1] == RelayProtocolConstants.version else {
            throw AgentTransportError("Unsupported E2E protocol version from host", kind: .protocolError)
        }
        let serverFlags = RelayE2EHelloFlags(rawValue: serverHelloBytes[serverHelloBytes.startIndex + 2])
        let serverEphPubData = Data(serverHelloBytes[3..<35])
        let serverHelloWithoutSig = Data(serverHelloBytes[0..<67])
        let signature = Data(serverHelloBytes[67..<131])

        guard let hostPubKeyData = RelayBase64URL.decode(expectedHostPubKeyBase64URL),
              hostPubKeyData.count == 32 else {
            throw AgentTransportError("Invalid pinned host public key", kind: .protocolError)
        }
        let signingPubKey = try Curve25519.Signing.PublicKey(rawRepresentation: hostPubKeyData)
        let transcript = Self.computeTranscript(
            clientHello: clientHelloBytes,
            serverHelloWithoutSig: serverHelloWithoutSig,
            hostPubKey: hostPubKeyData
        )
        guard signingPubKey.isValidSignature(signature, for: transcript) else {
            throw AgentTransportError(
                "Host identity signature verification failed — possible relay MITM or mismatched host key.",
                kind: .remoteError
            )
        }

        let serverEphPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverEphPubData)
        let shared = try ephemeralPrivateKey.sharedSecretFromKeyAgreement(with: serverEphPub)
        let (c2sKey, s2cKey) = Self.deriveSessionKeys(sharedSecret: shared, transcript: transcript)
        let deflateEnabled = clientFlags.contains(.supportsDeflate) && serverFlags.contains(.supportsDeflate)
        return RelayE2ECipherState(sendKey: c2sKey, recvKey: s2cKey, deflateEnabled: deflateEnabled)
    }

    static func computeTranscript(
        clientHello: Data,
        serverHelloWithoutSig: Data,
        hostPubKey: Data
    ) -> Data {
        var input = Data()
        input.reserveCapacity(
            RelayProtocolConstants.e2eTranscriptDomain.count
                + clientHello.count
                + serverHelloWithoutSig.count
                + hostPubKey.count
        )
        input.append(RelayProtocolConstants.e2eTranscriptDomain)
        input.append(clientHello)
        input.append(serverHelloWithoutSig)
        input.append(hostPubKey)
        return Data(SHA256.hash(data: input))
    }

    static func deriveSessionKeys(
        sharedSecret: SharedSecret,
        transcript: Data
    ) -> (c2s: SymmetricKey, s2c: SymmetricKey) {
        let c2s = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcript,
            sharedInfo: RelayProtocolConstants.e2eClientToServerInfo,
            outputByteCount: 32
        )
        let s2c = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcript,
            sharedInfo: RelayProtocolConstants.e2eServerToClientInfo,
            outputByteCount: 32
        )
        return (c2s, s2c)
    }
}

public enum RelayE2EServerHandshake {
    public struct Result: Sendable {
        public let serverHelloBytes: Data
        public let cipher: RelayE2ECipherState
        public let modePair: Bool
    }

    public static func respond(
        clientHelloBytes: Data,
        identity: RelayHostIdentity,
        allowDeflate: Bool = true
    ) throws -> Result {
        guard clientHelloBytes.count == RelayE2EClientHandshake.clientHelloLength else {
            throw AgentTransportError("Invalid CLIENT_HELLO length (\(clientHelloBytes.count))", kind: .protocolError)
        }
        guard clientHelloBytes[clientHelloBytes.startIndex] == RelayE2EOuterKind.clientHello.rawValue else {
            throw AgentTransportError("Expected CLIENT_HELLO frame", kind: .protocolError)
        }
        guard clientHelloBytes[clientHelloBytes.startIndex + 1] == RelayProtocolConstants.version else {
            throw AgentTransportError("Unsupported E2E protocol version from client", kind: .protocolError)
        }
        let clientFlags = RelayE2EHelloFlags(rawValue: clientHelloBytes[clientHelloBytes.startIndex + 2])
        let clientEphPubData = Data(clientHelloBytes[3..<35])
        let clientEphPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientEphPubData)

        let serverEph = Curve25519.KeyAgreement.PrivateKey()
        var serverNonce = Data(count: 32)
        serverNonce.withUnsafeMutableBytes { raw in
            if let ptr = raw.baseAddress {
                arc4random_buf(ptr, 32)
            }
        }
        let deflateEnabled = allowDeflate && clientFlags.contains(.supportsDeflate)
        var serverFlags: RelayE2EHelloFlags = []
        if deflateEnabled { serverFlags.insert(.supportsDeflate) }

        var prefix = Data(capacity: RelayE2EClientHandshake.serverHelloWithoutSigLength)
        prefix.append(RelayE2EOuterKind.serverHello.rawValue)
        prefix.append(RelayProtocolConstants.version)
        prefix.append(serverFlags.rawValue)
        prefix.append(serverEph.publicKey.rawRepresentation)
        prefix.append(serverNonce)

        let transcript = RelayE2EClientHandshake.computeTranscript(
            clientHello: clientHelloBytes,
            serverHelloWithoutSig: prefix,
            hostPubKey: identity.publicKeyData
        )
        let signature = try identity.signTranscript(transcript)

        var serverHello = Data(capacity: RelayE2EClientHandshake.serverHelloLength)
        serverHello.append(prefix)
        serverHello.append(signature)

        let shared = try serverEph.sharedSecretFromKeyAgreement(with: clientEphPub)
        let (c2sKey, s2cKey) = RelayE2EClientHandshake.deriveSessionKeys(
            sharedSecret: shared,
            transcript: transcript
        )
        let cipher = RelayE2ECipherState(sendKey: s2cKey, recvKey: c2sKey, deflateEnabled: deflateEnabled)
        return Result(
            serverHelloBytes: serverHello,
            cipher: cipher,
            modePair: clientFlags.contains(.modePair)
        )
    }
}

#endif
