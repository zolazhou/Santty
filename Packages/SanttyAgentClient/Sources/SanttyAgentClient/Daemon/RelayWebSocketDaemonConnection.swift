import Foundation

#if canImport(CryptoKit) && !os(Linux)

/// Client-side E2E-encrypted WebSocket connection through `santty-relay` conforming to `SanttyDaemonBinaryStream`.
/// Performs a 1-RTT X25519 + Ed25519 handshake verified against the host's pinned `hostPubKey`, then authenticates
/// the device Bearer token inside the encrypted channel before streaming JSON-RPC and `HerdrBridgeFrame` payloads.
public final class RelayWebSocketDaemonConnection: SanttyDaemonBinaryStream, @unchecked Sendable {
    public let incomingLines: AsyncStream<Data>
    public let incomingBinaryFrames: AsyncStream<Data>

    private let relayWSURL: URL
    private let expectedHostPubKey: String
    private let bearerToken: String
    private let relayToken: String?
    private let requestTimeout: TimeInterval

    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lineContinuation: AsyncStream<Data>.Continuation
    private let binaryContinuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var isClosed = false
    private var lastErrorMessage = ""
    private var cipher: RelayE2ECipherState?
    private var readyWaiters: [CheckedContinuation<RelayE2ECipherState, Error>] = []
    private var handshakeError: Error?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    public init(
        relayURL: String,
        relayHostID: String,
        hostPubKey: String,
        bearerToken: String,
        relayToken: String? = nil,
        maxMessageSize: Int = 64 * 1024 * 1024,
        requestTimeout: TimeInterval = 15
    ) throws {
        guard let wsURL = RelayURLBuilder.clientConnectURL(
            baseURL: relayURL,
            relayHostID: relayHostID,
            mode: "ws"
        ) else {
            throw AgentTransportError("Invalid relay URL or host ID", kind: .protocolError)
        }
        self.relayWSURL = wsURL
        self.expectedHostPubKey = hostPubKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bearerToken = bearerToken
        self.relayToken = relayToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requestTimeout = requestTimeout

        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = 0
        self.session = URLSession(configuration: config)

        var request = URLRequest(url: wsURL)
        request.timeoutInterval = requestTimeout
        if let relayToken = self.relayToken, !relayToken.isEmpty {
            request.setValue(relayToken, forHTTPHeaderField: "X-Santty-Relay-Token")
        }
        let wsTask = session.webSocketTask(with: request)
        wsTask.maximumMessageSize = maxMessageSize
        self.task = wsTask

        let (lineStream, lineCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let (binaryStream, binaryCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = lineStream
        self.incomingBinaryFrames = binaryStream
        self.lineContinuation = lineCont
        self.binaryContinuation = binaryCont

        wsTask.resume()
        startSessionLoop()
    }

    public func sendLine(_ data: Data) async throws {
        try await send(.init(kind: .appText, payload: data))
    }

    public func sendBinaryFrame(_ data: Data) async throws {
        try await send(.init(kind: .appBinary, payload: data))
    }

    public func close() {
        let waiters: [CheckedContinuation<RelayE2ECipherState, Error>] = lock.withLock {
            if isClosed { return [] }
            isClosed = true
            let pending = readyWaiters
            readyWaiters.removeAll()
            return pending
        }
        let closeErr = AgentTransportError("Relay WebSocket connection is closed", kind: .closed)
        for waiter in waiters {
            waiter.resume(throwing: closeErr)
        }
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
        lineContinuation.finish()
        binaryContinuation.finish()
    }

    public func diagnosticStderr() async -> String {
        lock.withLock { lastErrorMessage }
    }

    // MARK: - E2E Pairing Over Relay

    public static func pairOverRelay(
        relayURL: String,
        relayHostID: String,
        hostPubKey: String,
        relayToken: String? = nil,
        pairingCode: String,
        deviceName: String,
        timeout: TimeInterval = 15
    ) async throws -> MobilePairResponse {
        guard let wsURL = RelayURLBuilder.clientConnectURL(
            baseURL: relayURL,
            relayHostID: relayHostID,
            mode: "pair"
        ) else {
            throw AgentTransportError("Invalid relay URL or host ID", kind: .protocolError)
        }
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: wsURL)
        request.timeoutInterval = timeout
        if let token = relayToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Santty-Relay-Token")
        }
        let wsTask = session.webSocketTask(with: request)
        wsTask.resume()
        defer { wsTask.cancel(with: .goingAway, reason: nil) }

        do {
            // 1. E2E Handshake
            let handshake = RelayE2EClientHandshake(modePair: true, supportsDeflate: true)
            try await wsTask.send(.data(handshake.clientHelloBytes))
            let serverHelloMsg = try await wsTask.receive()
            guard case let .data(serverHelloBytes) = serverHelloMsg else {
                throw AgentTransportError("Unexpected non-binary relay response during pairing", kind: .protocolError)
            }
            let cipher = try handshake.complete(
                serverHelloBytes: serverHelloBytes,
                expectedHostPubKeyBase64URL: hostPubKey
            )

            // 2. Send encrypted PAIR_REQUEST
            let reqPayload = try JSONEncoder().encode(
                MobilePairRequest(
                    pairingCode: pairingCode,
                    deviceName: deviceName.isEmpty ? "iOS Device" : deviceName
                )
            )
            let sealedReq = try cipher.seal(RelayE2EInnerFrame(kind: .pairRequest, payload: reqPayload))
            try await wsTask.send(.data(sealedReq))

            // 3. Receive encrypted PAIR_RESPONSE or PAIR_ERROR
            let respMsg = try await wsTask.receive()
            guard case let .data(respBytes) = respMsg else {
                throw AgentTransportError("Unexpected non-binary relay pairing reply", kind: .protocolError)
            }
            let inner = try cipher.open(respBytes)
            switch inner.kind {
            case .pairResponse:
                return try JSONDecoder().decode(MobilePairResponse.self, from: inner.payload)
            case .pairError:
                let err = try? JSONDecoder().decode(RelayE2EErrorPayload.self, from: inner.payload)
                throw AgentTransportError(
                    err?.message ?? "Invalid or expired pairing code",
                    kind: .remoteError
                )
            default:
                throw AgentTransportError("Unexpected E2E frame during pairing", kind: .protocolError)
            }
        } catch let err as AgentTransportError {
            throw err
        } catch {
            if let httpStatus = (wsTask.response as? HTTPURLResponse)?.statusCode {
                if httpStatus == 401 {
                    throw AgentTransportError("Relay rejected access token (HTTP 401)", kind: .unauthorized)
                }
                if httpStatus == 503 {
                    throw AgentTransportError("Host is currently offline on relay (HTTP 503)", kind: .closed)
                }
            }
            throw AgentTransportError("Relay pairing failed: \(error.localizedDescription)", kind: .closed)
        }
    }

    // MARK: - Internal Session Loop

    private func waitForReadyCipher() async throws -> RelayE2ECipherState {
        try await withCheckedThrowingContinuation { cont in
            enum Outcome {
                case ready(RelayE2ECipherState)
                case failed(Error)
                case wait
            }
            let outcome: Outcome = lock.withLock {
                if let cipher { return .ready(cipher) }
                if let handshakeError { return .failed(handshakeError) }
                if isClosed {
                    return .failed(AgentTransportError(
                        lastErrorMessage.isEmpty ? "Relay connection closed" : lastErrorMessage,
                        kind: .closed
                    ))
                }
                readyWaiters.append(cont)
                return .wait
            }
            switch outcome {
            case let .ready(c): cont.resume(returning: c)
            case let .failed(e): cont.resume(throwing: e)
            case .wait: break
            }
        }
    }

    private let sendLock = NSLock()

    private func send(_ frame: RelayE2EInnerFrame) async throws {
        let cipher = try await waitForReadyCipher()
        guard !isClosedSnapshot() else {
            throw AgentTransportError("Relay WebSocket connection is closed", kind: .closed)
        }
        do {
            // RPC, terminal and heartbeat writers must enqueue in cipher counter order.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                do {
                    try sendLock.withLock {
                        let data = try cipher.seal(frame)
                        task.send(.data(data)) { error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume() }
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        } catch {
            recordError(error)
            close()
            throw AgentTransportError("Relay send failed: \(error.localizedDescription)", kind: .closed)
        }
    }

    private func isClosedSnapshot() -> Bool {
        lock.withLock { isClosed }
    }

    private func resolveHandshake(success cipher: RelayE2ECipherState) {
        let waiters: [CheckedContinuation<RelayE2ECipherState, Error>] = lock.withLock {
            self.cipher = cipher
            let pending = readyWaiters
            readyWaiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume(returning: cipher)
        }
    }

    private func failHandshake(_ error: Error) {
        let waiters: [CheckedContinuation<RelayE2ECipherState, Error>] = lock.withLock {
            if handshakeError == nil {
                handshakeError = error
            }
            if lastErrorMessage.isEmpty {
                lastErrorMessage = error.localizedDescription
            }
            let pending = readyWaiters
            readyWaiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
        close()
    }

    private func recordError(_ error: Error) {
        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode
        lock.withLock {
            if lastErrorMessage.isEmpty {
                if httpStatus == 401 {
                    lastErrorMessage = "HTTP 401 Unauthorized"
                } else if httpStatus == 503 {
                    lastErrorMessage = "Host is offline on relay (HTTP 503)"
                } else {
                    lastErrorMessage = error.localizedDescription
                }
            }
        }
    }

    private func startSessionLoop() {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Step 1: 1-RTT E2E Handshake
                let handshake = RelayE2EClientHandshake(modePair: false, supportsDeflate: true)
                try await self.task.send(.data(handshake.clientHelloBytes))

                let serverHelloMsg = try await self.task.receive()
                guard case let .data(serverHelloBytes) = serverHelloMsg else {
                    throw AgentTransportError("Expected binary SERVER_HELLO from host", kind: .protocolError)
                }
                let activeCipher = try handshake.complete(
                    serverHelloBytes: serverHelloBytes,
                    expectedHostPubKeyBase64URL: self.expectedHostPubKey
                )

                // Step 2: Encrypted Bearer Token Auth
                let authPayload = try JSONEncoder().encode(RelayE2EAuthRequest(token: self.bearerToken))
                let sealedAuth = try activeCipher.seal(RelayE2EInnerFrame(kind: .authRequest, payload: authPayload))
                try await self.task.send(.data(sealedAuth))

                let authReplyMsg = try await self.task.receive()
                guard case let .data(authReplyBytes) = authReplyMsg else {
                    throw AgentTransportError("Expected binary AUTH reply from host", kind: .protocolError)
                }
                let authInner = try activeCipher.open(authReplyBytes)
                switch authInner.kind {
                case .authOK:
                    break
                case .authError:
                    let err = try? JSONDecoder().decode(RelayE2EErrorPayload.self, from: authInner.payload)
                    let msg = err?.message ?? "HTTP 401 Unauthorized"
                    throw AgentTransportError(msg, kind: .unauthorized)
                default:
                    throw AgentTransportError("Unexpected E2E frame during auth", kind: .protocolError)
                }

                self.resolveHandshake(success: activeCipher)
                self.startPingLoop()

                // Step 3: Encrypted App Frame Receive Loop
                while !Task.isCancelled, !self.isClosedSnapshot() {
                    let message = try await self.task.receive()
                    guard case let .data(raw) = message else { continue }
                    let inner = try activeCipher.open(raw)
                    switch inner.kind {
                    case .appText:
                        if !inner.payload.isEmpty {
                            self.lineContinuation.yield(inner.payload)
                        }
                    case .appBinary:
                        if !inner.payload.isEmpty {
                            self.binaryContinuation.yield(inner.payload)
                        }
                    case .appPing:
                        try await self.send(.init(kind: .appPong, payload: inner.payload))
                    case .appPong:
                        break
                    default:
                        break
                    }
                }
            } catch {
                if let httpStatus = (self.task.response as? HTTPURLResponse)?.statusCode {
                    if httpStatus == 401 {
                        self.failHandshake(AgentTransportError("Relay rejected access token (HTTP 401)", kind: .unauthorized))
                        return
                    }
                    if httpStatus == 503 {
                        self.failHandshake(AgentTransportError("Host is offline on relay (HTTP 503)", kind: .closed))
                        return
                    }
                }
                self.recordError(error)
                self.failHandshake(error)
            }
        }
    }

    private func startPingLoop() {
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, !Task.isCancelled, !self.isClosedSnapshot() else { return }
                let failed = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
                    self.task.sendPing { error in
                        cont.resume(returning: error)
                    }
                }
                if let failed {
                    self.recordError(failed)
                    self.close()
                    return
                }
                try? await self.send(.init(kind: .appPing))
            }
        }
    }
}

#endif
