import Foundation
import SanttyAgentClient

#if canImport(CryptoKit) && !os(Linux)

/// Outbound persistent WebSocket tunnel client running inside `santtyd` that connects to a
/// self-hosted `santty-relay` server, authenticates with the host's Ed25519 identity key,
/// demultiplexes concurrent client streams, performs 1-RTT E2E handshakes, and dispatches
/// authenticated streams directly into `SanttyDaemonServer`.
public actor MobileRelayClient {
    private static let logger = AgentRuntimeLogger(category: "MobileRelayClient")

    private let authStore: MobileAuthStore
    private let daemonIDProvider: @Sendable () async -> String
    private let boundPortProvider: @Sendable () async -> UInt16
    private let onAuthenticatedConnection: @Sendable (String, any SanttyDaemonBinaryStream) async -> Void

    private var config = MobileRelayConfiguration()
    private var runTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    private var state: String = "disabled"
    private var lastError: String?
    private var latencyMs: Int?
    private var activeTask: URLSessionWebSocketTask?
    private var activeSession: URLSession?
    private var streams: [UInt32: RelayHostStream] = [:]
    private var pendingPingSentAt: [UInt64: ContinuousClock.Instant] = [:]
    private var nextPingSeq: UInt64 = 1

    public init(
        authStore: MobileAuthStore,
        daemonIDProvider: @escaping @Sendable () async -> String,
        boundPortProvider: @escaping @Sendable () async -> UInt16,
        onAuthenticatedConnection: @escaping @Sendable (String, any SanttyDaemonBinaryStream) async -> Void
    ) {
        self.authStore = authStore
        self.daemonIDProvider = daemonIDProvider
        self.boundPortProvider = boundPortProvider
        self.onAuthenticatedConnection = onAuthenticatedConnection
    }

    public func apply(config newConfig: MobileRelayConfiguration, gatewayEnabled: Bool) async {
        let shouldRun = gatewayEnabled && newConfig.enabled && !newConfig.relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !shouldRun {
            self.config = newConfig
            await stopInternal(error: nil)
            return
        }

        // Restart tunnel whenever configuration changes or it isn't running yet.
        if self.config == newConfig, runTask != nil {
            return
        }
        self.config = newConfig
        await stopInternal(error: nil)

        generation &+= 1
        let expectedGen = generation
        state = "connecting"
        lastError = nil
        runTask = Task { [weak self] in
            await self?.runSupervisorLoop(generation: expectedGen, config: newConfig)
        }
    }

    public func stop() async {
        await stopInternal(error: nil)
    }

    public func status() async -> MobileRelayStatus {
        let stored = await authStore.currentConfig().relay
        let effectiveURL = RelayURLBuilder.normalizeBaseURL(stored.relayURL)
        let hostPubKey = await authStore.hostPubKeyBase64URL()
        let relayHostID = await authStore.relayHostID()
        return MobileRelayStatus(
            enabled: stored.enabled,
            state: state,
            relayURL: effectiveURL,
            relayHostID: relayHostID,
            hostPubKey: hostPubKey,
            latencyMs: latencyMs,
            activeStreams: streams.count,
            lastError: lastError,
            hasHostToken: !stored.hostToken.isEmpty,
            hasClientToken: !stored.clientToken.isEmpty
        )
    }

    // MARK: - Supervisor Loop

    private func stopInternal(error: String?) async {
        generation &+= 1
        runTask?.cancel()
        runTask = nil
        await tearDownActiveTunnel()
        state = error == nil ? "disabled" : "error"
        lastError = error
        latencyMs = nil
    }

    private func tearDownActiveTunnel() async {
        let activeStreams = Array(streams.values)
        streams.removeAll()
        for stream in activeStreams {
            stream.closeFromRelay()
        }
        pendingPingSentAt.removeAll()
        activeTask?.cancel(with: .goingAway, reason: nil)
        activeTask = nil
        activeSession?.invalidateAndCancel()
        activeSession = nil
    }

    private func runSupervisorLoop(generation: UInt64, config: MobileRelayConfiguration) async {
        var backoffSeconds: Double = 1.0
        while !Task.isCancelled, self.generation == generation {
            let startedAt = ContinuousClock.now
            do {
                try await connectAndServe(generation: generation, config: config)
                if Task.isCancelled || self.generation != generation { break }
                // Connection ended normally; reset backoff if it stayed healthy >= 30s.
                if ContinuousClock.now - startedAt >= .seconds(30) {
                    backoffSeconds = 1.0
                }
            } catch is CancellationError {
                break
            } catch {
                if self.generation != generation { break }
                state = "error"
                lastError = error.localizedDescription
                Self.logger.warning("Relay tunnel disconnected: \(error.localizedDescription)")
                if ContinuousClock.now - startedAt >= .seconds(30) {
                    backoffSeconds = 1.0
                }
            }

            await tearDownActiveTunnel()
            guard !Task.isCancelled, self.generation == generation else { break }

            let jitter = Double.random(in: 0.8...1.2)
            let delay = min(30.0, backoffSeconds) * jitter
            state = "connecting"
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            backoffSeconds = min(30.0, backoffSeconds * 2.0)
        }
    }

    private func connectAndServe(generation: UInt64, config: MobileRelayConfiguration) async throws {
        guard let wsURL = RelayURLBuilder.hostConnectURL(baseURL: config.relayURL) else {
            throw AgentTransportError("Invalid Relay URL: \(config.relayURL)", kind: .protocolError)
        }
        let identity = try await authStore.ensureHostIdentity()

        let urlConfig = URLSessionConfiguration.default
        urlConfig.waitsForConnectivity = false
        urlConfig.timeoutIntervalForRequest = 15
        urlConfig.timeoutIntervalForResource = 0
        let session = URLSession(configuration: urlConfig)
        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 15
        let hostToken = config.hostToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostToken.isEmpty {
            request.setValue("Bearer \(hostToken)", forHTTPHeaderField: "Authorization")
        }

        let wsTask = session.webSocketTask(with: request)
        wsTask.maximumMessageSize = Int(RelayProtocolConstants.defaultMaxFrameBytes) + 1024
        self.activeSession = session
        self.activeTask = wsTask
        self.state = "connecting"
        wsTask.resume()

        // 1. Receive HostChallenge JSON text
        let challengeMsg: URLSessionWebSocketTask.Message
        do {
            challengeMsg = try await wsTask.receive()
        } catch {
            if let httpStatus = (wsTask.response as? HTTPURLResponse)?.statusCode {
                if httpStatus == 401 {
                    throw AgentTransportError("Relay rejected host token (HTTP 401)", kind: .unauthorized)
                }
                throw AgentTransportError("Relay connection failed (HTTP \(httpStatus))", kind: .closed)
            }
            throw error
        }

        guard case let .string(challengeJSON) = challengeMsg else {
            throw AgentTransportError("Unexpected non-text challenge from relay", kind: .protocolError)
        }
        let challenge = try JSONDecoder().decode(RelayHostChallengeMessage.self, from: Data(challengeJSON.utf8))
        guard challenge.type == "challenge",
              challenge.protocolVersion == RelayProtocolConstants.version,
              let nonceData = RelayBase64URL.decode(challenge.nonce),
              nonceData.count == 32 else {
            throw AgentTransportError("Malformed challenge from relay", kind: .protocolError)
        }

        // 2. Sign challenge with persistent Ed25519 host key
        let sigData = try identity.signHostAuth(nonce: nonceData, serverTimeMs: challenge.serverTimeMs)
        let authMsg = RelayHostAuthMessage(
            hostPubKey: identity.publicKeyBase64URL,
            signature: RelayBase64URL.encode(sigData),
            hostName: MobileAuthStore.currentHostDisplayName(),
            maxConcurrentStreams: 32
        )
        let authData = try JSONEncoder().encode(authMsg)
        try await wsTask.send(.string(String(decoding: authData, as: UTF8.self)))

        // 3. Receive HostReady or HostAuthError
        let replyMsg = try await wsTask.receive()
        guard case let .string(replyJSON) = replyMsg else {
            throw AgentTransportError("Expected JSON ready message from relay", kind: .protocolError)
        }
        let replyData = Data(replyJSON.utf8)
        if let errMsg = try? JSONDecoder().decode(RelayHostAuthErrorMessage.self, from: replyData),
           errMsg.type == "error" {
            throw AgentTransportError("Relay auth failed (\(errMsg.code)): \(errMsg.message)", kind: .unauthorized)
        }
        let ready = try JSONDecoder().decode(RelayHostReadyMessage.self, from: replyData)
        guard ready.type == "ready" else {
            throw AgentTransportError("Unexpected relay handshake reply '\(ready.type)'", kind: .protocolError)
        }

        let maxFrameBytes = ready.maxFrameBytes
        let initialWindow = ready.initialStreamWindowBytes
        let heartbeatMs = max(5_000, ready.heartbeatIntervalMs)

        self.state = "connected"
        self.lastError = nil
        Self.logger.info("Connected to santty-relay \(config.relayURL) as \(ready.relayHostId)")

        // Heartbeat task measuring RTT via tunnel PING/PONG
        let pingTask = Task { [weak self] in
            // Send an initial ping right after connect so RTT populates immediately.
            await self?.sendTunnelPing(wsTask: wsTask)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Int(heartbeatMs)))
                guard let self, !Task.isCancelled else { return }
                await self.sendTunnelPing(wsTask: wsTask)
            }
        }
        defer { pingTask.cancel() }

        // 4. Multiplexed binary tunnel frame loop
        while !Task.isCancelled, self.generation == generation {
            let message = try await wsTask.receive()
            switch message {
            case let .data(raw):
                let frame = try RelayTunnelFrame.decode(raw, maxPayloadBytes: maxFrameBytes)
                await handleTunnelFrame(
                    frame,
                    wsTask: wsTask,
                    identity: identity,
                    initialWindow: initialWindow
                )
            case .string:
                throw AgentTransportError("Unexpected text frame after relay ready", kind: .protocolError)
            @unknown default:
                break
            }
        }
    }

    private func sendTunnelPing(wsTask: URLSessionWebSocketTask) async {
        let seq = nextPingSeq
        nextPingSeq &+= 1
        pendingPingSentAt[seq] = ContinuousClock.now
        if pendingPingSentAt.count > 16 {
            pendingPingSentAt.removeAll()
            pendingPingSentAt[seq] = ContinuousClock.now
        }
        let frame = RelayTunnelFrame.ping(RelayTunnelFrame.littleEndianBytes(seq))
        try? await wsTask.send(.data(frame.encoded()))
    }

    private func sendFrame(_ frame: RelayTunnelFrame, on wsTask: URLSessionWebSocketTask) async throws {
        try await wsTask.send(.data(frame.encoded()))
    }

    private func handleTunnelFrame(
        _ frame: RelayTunnelFrame,
        wsTask: URLSessionWebSocketTask,
        identity: RelayHostIdentity,
        initialWindow: UInt32
    ) async {
        switch frame.kind {
        case .open:
            let streamID = frame.streamID
            guard streamID != 0 else { return }
            let stream = RelayHostStream(
                streamID: streamID,
                identity: identity,
                authStore: authStore,
                daemonIDProvider: daemonIDProvider,
                boundPortProvider: boundPortProvider,
                sendTunnelFrame: { [weak self] outFrame in
                    guard let self else {
                        throw AgentTransportError("Relay tunnel disconnected", kind: .closed)
                    }
                    try await self.sendFrameOnActiveTask(outFrame)
                },
                onAuthenticated: onAuthenticatedConnection,
                onClosed: { [weak self] closedID in
                    await self?.removeStream(closedID)
                }
            )
            streams[streamID] = stream
            do {
                try await sendFrame(
                    RelayTunnelFrame.openAck(streamID: streamID, initialCredit: initialWindow),
                    on: wsTask
                )
            } catch {
                streams.removeValue(forKey: streamID)
                stream.closeFromRelay()
            }

        case .data:
            if let stream = streams[frame.streamID] {
                await stream.handleIncomingData(frame.payload)
            }

        case .credit:
            // Host outbound backpressure credit ack (accepted).
            break

        case .close:
            if let stream = streams.removeValue(forKey: frame.streamID) {
                stream.closeFromRelay()
            }

        case .ping:
            try? await sendFrame(RelayTunnelFrame.pong(frame.payload), on: wsTask)

        case .pong:
            if frame.payload.count >= 8 {
                let seq = frame.payload.withUnsafeBytes {
                    UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self))
                }
                if let sent = pendingPingSentAt.removeValue(forKey: seq) {
                    let elapsed = ContinuousClock.now - sent
                    let ms = Int(elapsed.components.seconds * 1000)
                        + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
                    latencyMs = max(1, ms)
                }
            }

        case .error:
            let (code, msg) = frame.parseClose()
            lastError = "Relay error (\(code)): \(msg)"
            Self.logger.warning("Relay tunnel error frame (\(code)): \(msg)")

        case .openAck:
            break
        }
    }

    private func sendFrameOnActiveTask(_ frame: RelayTunnelFrame) async throws {
        guard let wsTask = activeTask else {
            throw AgentTransportError("Relay tunnel is not connected", kind: .closed)
        }
        try await wsTask.send(.data(frame.encoded()))
    }

    private func removeStream(_ streamID: UInt32) {
        streams.removeValue(forKey: streamID)
    }
}

// MARK: - Per-Client E2E Stream Adapter (Conforms to SanttyDaemonBinaryStream)

final class RelayHostStream: SanttyDaemonBinaryStream, @unchecked Sendable {
    public let incomingLines: AsyncStream<Data>
    public let incomingBinaryFrames: AsyncStream<Data>

    private enum Phase {
        case awaitingClientHello
        case awaitingAuthOrPair(RelayE2ECipherState, modePair: Bool)
        case authenticated(RelayE2ECipherState)
        case closed
    }

    private let streamID: UInt32
    private let identity: RelayHostIdentity
    private let authStore: MobileAuthStore
    private let daemonIDProvider: @Sendable () async -> String
    private let boundPortProvider: @Sendable () async -> UInt16
    private let sendTunnelFrame: @Sendable (RelayTunnelFrame) async throws -> Void
    private let onAuthenticated: @Sendable (String, any SanttyDaemonBinaryStream) async -> Void
    private let onClosed: @Sendable (UInt32) async -> Void

    private let lineContinuation: AsyncStream<Data>.Continuation
    private let binaryContinuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var phase: Phase = .awaitingClientHello
    private var unackedInboundBytes: UInt32 = 0

    init(
        streamID: UInt32,
        identity: RelayHostIdentity,
        authStore: MobileAuthStore,
        daemonIDProvider: @escaping @Sendable () async -> String,
        boundPortProvider: @escaping @Sendable () async -> UInt16,
        sendTunnelFrame: @escaping @Sendable (RelayTunnelFrame) async throws -> Void,
        onAuthenticated: @escaping @Sendable (String, any SanttyDaemonBinaryStream) async -> Void,
        onClosed: @escaping @Sendable (UInt32) async -> Void
    ) {
        self.streamID = streamID
        self.identity = identity
        self.authStore = authStore
        self.daemonIDProvider = daemonIDProvider
        self.boundPortProvider = boundPortProvider
        self.sendTunnelFrame = sendTunnelFrame
        self.onAuthenticated = onAuthenticated
        self.onClosed = onClosed

        let (lineStream, lineCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let (binaryStream, binaryCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = lineStream
        self.incomingBinaryFrames = binaryStream
        self.lineContinuation = lineCont
        self.binaryContinuation = binaryCont
    }

    func handleIncomingData(_ raw: Data) async {
        let creditToSend: UInt32 = lock.withLock {
            unackedInboundBytes = unackedInboundBytes &+ UInt32(clamping: raw.count)
            if unackedInboundBytes >= RelayProtocolConstants.creditBatchThresholdBytes {
                let grant = unackedInboundBytes
                unackedInboundBytes = 0
                return grant
            }
            return 0
        }
        if creditToSend > 0 {
            try? await sendTunnelFrame(RelayTunnelFrame.credit(streamID: streamID, bytes: creditToSend))
        }

        let currentPhase = lock.withLock { phase }
        switch currentPhase {
        case .closed:
            return

        case .awaitingClientHello:
            do {
                let result = try RelayE2EServerHandshake.respond(
                    clientHelloBytes: raw,
                    identity: identity,
                    allowDeflate: true
                )
                lock.withLock {
                    if case .awaitingClientHello = phase {
                        phase = .awaitingAuthOrPair(result.cipher, modePair: result.modePair)
                    }
                }
                try await sendTunnelFrame(RelayTunnelFrame.data(streamID: streamID, payload: result.serverHelloBytes))
            } catch {
                await closeWithRelayNotify(code: RelayCloseCode.protocolError, reason: "E2E handshake failed")
            }

        case let .awaitingAuthOrPair(cipher, _):
            do {
                let inner = try cipher.open(raw)
                switch inner.kind {
                case .pairRequest:
                    await handleEncryptedPair(inner.payload, cipher: cipher)
                case .authRequest:
                    await handleEncryptedAuth(inner.payload, cipher: cipher)
                default:
                    await closeWithRelayNotify(code: RelayCloseCode.protocolError, reason: "Expected auth or pair frame")
                }
            } catch {
                await closeWithRelayNotify(code: RelayCloseCode.protocolError, reason: "E2E decrypt failed")
            }

        case let .authenticated(cipher):
            do {
                let inner = try cipher.open(raw)
                switch inner.kind {
                case .appText:
                    if !inner.payload.isEmpty {
                        lineContinuation.yield(inner.payload)
                    }
                case .appBinary:
                    if !inner.payload.isEmpty {
                        binaryContinuation.yield(inner.payload)
                    }
                case .appPing:
                    if let pong = try? cipher.seal(RelayE2EInnerFrame(kind: .appPong, payload: inner.payload)) {
                        try? await sendTunnelFrame(RelayTunnelFrame.data(streamID: streamID, payload: pong))
                    }
                case .appPong:
                    break
                default:
                    break
                }
            } catch {
                await closeWithRelayNotify(code: RelayCloseCode.protocolError, reason: "E2E frame error")
            }
        }
    }

    private func handleEncryptedPair(_ payload: Data, cipher: RelayE2ECipherState) async {
        defer {
            Task { await self.closeWithRelayNotify(code: RelayCloseCode.normal, reason: "pairing finished") }
        }
        guard let pairReq = try? JSONDecoder().decode(MobilePairRequest.self, from: payload) else {
            await sendEncryptedError(kind: .pairError, status: 400, message: "Invalid pairing request", cipher: cipher)
            return
        }
        do {
            guard let result = try await authStore.exchangePairingCode(
                pairReq.pairingCode,
                deviceName: pairReq.deviceName
            ) else {
                await sendEncryptedError(kind: .pairError, status: 401, message: "Invalid or expired pairing code", cipher: cipher)
                return
            }
            let daemonID = await daemonIDProvider()
            let hostID = await authStore.persistentHostID()
            let effectivePort = await boundPortProvider()
            let endpoints = await authStore.advertisedEndpointHints(port: effectivePort)
            let response = MobilePairResponse(
                token: result.token,
                deviceID: result.device.id,
                daemonID: daemonID,
                hostID: hostID,
                hostPubKey: identity.publicKeyBase64URL,
                relayHostID: identity.relayHostID,
                hostName: MobileAuthStore.currentHostDisplayName(),
                protocolVersion: SanttyDaemonVersion.protocolVersion,
                endpoints: endpoints
            )
            let encoded = try JSONEncoder().encode(response)
            let sealed = try cipher.seal(RelayE2EInnerFrame(kind: .pairResponse, payload: encoded))
            try await sendTunnelFrame(RelayTunnelFrame.data(streamID: streamID, payload: sealed))
        } catch {
            await sendEncryptedError(kind: .pairError, status: 500, message: "Failed to persist paired device", cipher: cipher)
        }
    }

    private func handleEncryptedAuth(_ payload: Data, cipher: RelayE2ECipherState) async {
        guard let req = try? JSONDecoder().decode(RelayE2EAuthRequest.self, from: payload),
              let device = await authStore.authenticate(bearerToken: req.token) else {
            await sendEncryptedError(kind: .authError, status: 401, message: "Invalid Bearer token", cipher: cipher)
            await closeWithRelayNotify(code: RelayCloseCode.normal, reason: "unauthorized")
            return
        }

        let hostID = await authStore.persistentHostID()
        let okPayload = RelayE2EAuthOK(
            deviceID: device.id,
            hostID: hostID,
            protocolVersion: SanttyDaemonVersion.protocolVersion
        )
        do {
            let encoded = try JSONEncoder().encode(okPayload)
            let sealed = try cipher.seal(RelayE2EInnerFrame(kind: .authOK, payload: encoded))
            let transitioned: Bool = lock.withLock {
                if case .awaitingAuthOrPair = phase {
                    phase = .authenticated(cipher)
                    return true
                }
                return false
            }
            guard transitioned else { return }
            try await sendTunnelFrame(RelayTunnelFrame.data(streamID: streamID, payload: sealed))
            await onAuthenticated(device.id, self)
        } catch {
            await closeWithRelayNotify(code: RelayCloseCode.goingAway, reason: "failed to send auth_ok")
        }
    }

    private func sendEncryptedError(
        kind: RelayE2EInnerKind,
        status: Int,
        message: String,
        cipher: RelayE2ECipherState
    ) async {
        let err = RelayE2EErrorPayload(status: status, message: message)
        if let encoded = try? JSONEncoder().encode(err),
           let sealed = try? cipher.seal(RelayE2EInnerFrame(kind: kind, payload: encoded)) {
            try? await sendTunnelFrame(RelayTunnelFrame.data(streamID: streamID, payload: sealed))
        }
    }

    public func sendLine(_ data: Data) async throws {
        try await sendEncryptedAppFrame(kind: .appText, payload: data)
    }

    public func sendBinaryFrame(_ data: Data) async throws {
        try await sendEncryptedAppFrame(kind: .appBinary, payload: data)
    }

    private func sendEncryptedAppFrame(kind: RelayE2EInnerKind, payload: Data) async throws {
        let activeCipher: RelayE2ECipherState? = lock.withLock {
            if case let .authenticated(c) = phase { return c }
            return nil
        }
        guard let activeCipher else {
            throw AgentTransportError("Relay host stream is closed", kind: .closed)
        }
        let sealed = try activeCipher.seal(RelayE2EInnerFrame(kind: kind, payload: payload))
        try await sendTunnelFrame(RelayTunnelFrame.data(streamID: streamID, payload: sealed))
    }

    public func close() {
        let shouldNotify = markClosed()
        guard shouldNotify else { return }
        Task {
            try? await self.sendTunnelFrame(RelayTunnelFrame.close(streamID: self.streamID, code: RelayCloseCode.normal))
            await self.onClosed(self.streamID)
        }
    }

    func closeFromRelay() {
        _ = markClosed()
    }

    private func closeWithRelayNotify(code: UInt16, reason: String) async {
        let shouldNotify = markClosed()
        guard shouldNotify else { return }
        try? await sendTunnelFrame(RelayTunnelFrame.close(streamID: streamID, code: code, reason: reason))
        await onClosed(streamID)
    }

    private func markClosed() -> Bool {
        let wasOpen = lock.withLock { () -> Bool in
            if case .closed = phase { return false }
            phase = .closed
            return true
        }
        if wasOpen {
            lineContinuation.finish()
            binaryContinuation.finish()
        }
        return wasOpen
    }

    public func diagnosticStderr() async -> String { "" }
}

#endif
