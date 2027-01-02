import Foundation

/// Production `AgentSessionService` client communicating with `santtyd` over a persistent
/// Unix Domain Socket (local), SSH stdio bridge (remote Linux host), or WebSocket (iOS / LAN / Tailscale).
/// Supports detached auto-launch, multiplexed multi-pane subscriptions on a single stream,
/// binary Herdr terminal channels, and transparent cursor-based reconnection on disconnect.
public actor SanttyDaemonClient: AgentSessionService {
    private static let logger = AgentRuntimeLogger(category: "SanttyDaemonClient")

    public nonisolated let socketPath: String
    public nonisolated let isRemoteTransport: Bool
    private var connectors: [SanttyDaemonConnector]
    private let expectedHostID: String?
    private var connectionGeneration = 0
    private let autoDrainOnVersionMismatch: Bool

    private var connection: (any SanttyDaemonLineStream)?
    private var readerTask: Task<Void, Never>?
    private var binaryReaderTask: Task<Void, Never>?
    private var connectTask: Task<any SanttyDaemonLineStream, Error>?
    private var nextRequestID: UInt64 = 0
    private var pendingRequests: [UInt64: CheckedContinuation<Data, Error>] = [:]

    private struct ThreadSubEntry {
        let id: UUID
        let threadID: UUID
        let eventCont: AsyncStream<AgentSessionEventEnvelope>.Continuation
        let resyncCont: AsyncStream<AgentSessionSubscribePayload>.Continuation
        var lastEpoch: UInt64
        var lastSeq: UInt64
    }

    private var threadSubscriptions: [UUID: [UUID: ThreadSubEntry]] = [:]
    private var pendingSubscriptions: [UUID: (threadID: UUID, events: [AgentSessionEventEnvelope])] = [:]
    private var ensuredRequests: [UUID: AgentSessionEnsureRequest] = [:]
    private var mobileStopHandlers: [UUID: @MainActor @Sendable (UUID) -> Void] = [:]
    private var sessionSummarySubscribers: [UUID: AsyncStream<[AgentRuntimeSessionSummary]>.Continuation] = [:]
    private var herdrEventSubscribers: [UUID: AsyncStream<HerdrBridgeEventPayload>.Continuation] = [:]
    private var workspaceSubscribers: [UUID: AsyncStream<MobileWorkspaceSnapshot>.Continuation] = [:]
    private var modelCatalogSubscribers: [UUID: AsyncStream<AgentModelCatalogSnapshot>.Continuation] = [:]
    private var binaryChannels: [UInt32: @Sendable (Result<HerdrBridgeFrame, AgentTransportError>) -> Void] = [:]
    private var earlyBinaryFrames: [UInt32: [HerdrBridgeFrame]] = [:]
    private var earlyBinaryBytes: Int = 0
    private var retiredBinaryChannels: Set<UInt32> = []
    private var gitProgressHandlers: [String: @Sendable (GitActionProgressEvent) -> Void] = [:]
    private var latestSummaries: [AgentRuntimeSessionSummary] = []
    private var isSubscribedToGlobalSummaries = false
    private var isSubscribedToHerdrEvents = false
    private var isSubscribedToWorkspaces = false
    private var isSubscribedToModelCatalog = false
    private var globalSummarySyncTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(connector: SanttyDaemonConnector, fallbacks: [SanttyDaemonConnector] = [], expectedHostID: String? = nil) {
        self.connectors = [connector] + fallbacks
        self.expectedHostID = expectedHostID
        self.socketPath = connector.socketPath
        self.isRemoteTransport = connector.isRemoteTransport
        self.autoDrainOnVersionMismatch = connector.autoDrainOnVersionMismatch
    }

    #if !os(Linux)
    public init(
        webSocketURL: URL,
        bearerToken: String,
        displayName: String? = nil,
        helloTimeout: Duration = .seconds(12),
        requestTimeout: TimeInterval = 15,
        additionalHeaders: [String: String] = [:]
    ) {
        let label = displayName ?? webSocketURL.host ?? webSocketURL.absoluteString
        self.init(
            connector: SanttyDaemonConnector(
                socketPath: webSocketURL.absoluteString,
                isRemoteTransport: true,
                autoDrainOnVersionMismatch: false,
                helloTimeout: helloTimeout,
                remoteLabel: label,
                sshTarget: nil
            ) {
                WebSocketDaemonConnection(
                    url: webSocketURL,
                    bearerToken: bearerToken,
                    requestTimeout: requestTimeout,
                    additionalHeaders: additionalHeaders
                )
            }
        )
    }
    #endif

    #if canImport(CryptoKit) && !os(Linux)
    public init(
        relayURL: String,
        relayHostID: String,
        hostPubKey: String,
        bearerToken: String,
        relayToken: String? = nil,
        displayName: String? = nil,
        helloTimeout: Duration = .seconds(12),
        requestTimeout: TimeInterval = 15
    ) {
        let normalizedURL = RelayURLBuilder.normalizeBaseURL(relayURL) ?? relayURL
        let label = displayName ?? URL(string: normalizedURL)?.host ?? "Relay"
        self.init(
            connector: SanttyDaemonConnector(
                socketPath: "relay://\(relayHostID)@\(normalizedURL)",
                isRemoteTransport: true,
                autoDrainOnVersionMismatch: false,
                helloTimeout: helloTimeout,
                remoteLabel: label,
                sshTarget: nil
            ) {
                try RelayWebSocketDaemonConnection(
                    relayURL: normalizedURL,
                    relayHostID: relayHostID,
                    hostPubKey: hostPubKey,
                    bearerToken: bearerToken,
                    relayToken: relayToken,
                    requestTimeout: requestTimeout
                )
            }
        )
    }
    #endif

    public typealias AppHandler = @Sendable (AgentJSONValue, Bool) async -> AgentJSONValue
    private var appRegistration: AgentJSONValue?
    private var appHandler: AppHandler?
    private var appDelivered: (@Sendable (String) async -> Void)?

    public func configureAppControl(appID: UUID, instanceID: UUID, relay: Bool,
                                    handler: AppHandler?, delivered: @escaping @Sendable (String) async -> Void) async throws {
        appHandler = handler
        appDelivered = delivered
        appRegistration = handler == nil ? nil : .object([
            "appID": .string(appID.uuidString), "instanceID": .string(instanceID.uuidString), "relay": .bool(relay)
        ])
        if let connection {
            try await registerApp(on: connection)
        } else if handler != nil {
            _ = try await ensureConnection()
        }
    }

    private func registerApp(on conn: any SanttyDaemonLineStream) async throws {
        let _: DaemonEmptyResult = try await callOnConnection(conn, method: SanttyDaemonMethod.appRegister,
            params: appRegistration ?? .object(["disabled": .bool(true)]), timeout: .seconds(5))
    }

    // MARK: - Connection Management

    public func disconnect() async {
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionGeneration &+= 1
        connectTask?.cancel()
        connectTask = nil
        readerTask?.cancel()
        readerTask = nil
        binaryReaderTask?.cancel()
        binaryReaderTask = nil
        let conn = connection
        connection = nil
        isSubscribedToGlobalSummaries = false
        isSubscribedToHerdrEvents = false
        isSubscribedToWorkspaces = false
        isSubscribedToModelCatalog = false
        conn?.close()
        let closedError = AgentTransportError("Disconnected from santtyd", kind: .closed)
        failAllPendingRequests(closedError)
        failAllBinaryChannels(closedError)
    }

    /// Keep existing session subscriptions when changing the routes of a paired host.
    public func updateRoutes(_ routes: [SanttyDaemonConnector], hostID: String, keepConnected: Bool = false) async throws {
        guard isRemoteTransport, expectedHostID == hostID,
              routes.allSatisfy({ $0.isRemoteTransport && $0.sshTarget == nil }) else {
            throw AgentTransportError("Invalid machine routes", kind: .protocolError)
        }
        connectors = routes
        if keepConnected && !routes.isEmpty { return }
        if routes.isEmpty {
            // Removing the last route must also disable clients already held by open panes.
            await disconnect()
            return
        }
        connectionGeneration &+= 1
        connectTask?.cancel()
        connectTask = nil
        if let connection {
            connection.close()
            await handleConnectionClosed(connection)
        } else {
            reconnectIfObserved()
        }
    }

    private func ensureConnection() async throws -> any SanttyDaemonLineStream {
        // Join the hello check before exposing a candidate to concurrent RPCs.
        if let connectTask { return try await connectTask.value }
        if let connection { return connection }
        let generation = connectionGeneration
        let task = Task { try await self.establishConnection() }
        connectTask = task
        defer {
            if generation == connectionGeneration { connectTask = nil }
        }
        return try await task.value
    }

    private func establishConnection() async throws -> any SanttyDaemonLineStream {
        // Only retry the handshake. Never replay a caller's request or terminal input.
        for (index, connector) in connectors.enumerated() {
            try Task.checkCancellation()
            do {
                let conn = try await connector.connect()
                if Task.isCancelled {
                    conn.close()
                    throw CancellationError()
                }
                return try await installAndVerifyConnection(
                    conn,
                    helloTimeout: connector.helloTimeout,
                    remoteLabel: connector.remoteLabel,
                    sshTarget: connector.sshTarget
                )
            } catch {
                try Task.checkCancellation()
                if index == connectors.count - 1 { throw error }
            }
        }
        throw AgentTransportError("No routes to host", kind: .closed)
    }

    private func installAndVerifyConnection(
        _ conn: any SanttyDaemonLineStream,
        helloTimeout: Duration,
        remoteLabel: String?,
        sshTarget: String?
    ) async throws -> any SanttyDaemonLineStream {
        self.connection = conn
        self.isSubscribedToGlobalSummaries = false
        self.isSubscribedToHerdrEvents = false
        self.isSubscribedToWorkspaces = false
        self.retiredBinaryChannels.removeAll()
        readerTask?.cancel()
        readerTask = Task { [weak self] in
            for await line in conn.incomingLines {
                if Task.isCancelled { break }
                await self?.handleIncomingLine(line, from: conn)
            }
            await self?.handleConnectionClosed(conn)
        }
        binaryReaderTask?.cancel()
        if let binaryConn = conn as? any SanttyDaemonBinaryStream {
            binaryReaderTask = Task { [weak self] in
                for await payload in binaryConn.incomingBinaryFrames {
                    if Task.isCancelled { break }
                    await self?.handleIncomingBinaryFrame(payload, from: binaryConn)
                }
            }
        } else {
            binaryReaderTask = nil
        }

        do {
            let hello: AgentDaemonInfo = try await callOnConnection(
                conn,
                method: SanttyDaemonMethod.daemonHello,
                params: nil,
                timeout: helloTimeout
            )
            try Task.checkCancellation()
            if let expectedHostID, hello.hostID != expectedHostID {
                throw AgentTransportError("Connected to a different Santty host.", kind: .protocolError)
            }
            guard hello.protocolVersion == SanttyDaemonVersion.protocolVersion else {
                throw AgentTransportError(
                    "Incompatible santtyd protocol version \(hello.protocolVersion) (expected \(SanttyDaemonVersion.protocolVersion)).",
                    kind: .protocolError
                )
            }
            // If running an older compatible local binary, ask it to drain gracefully when idle.
            if autoDrainOnVersionMismatch, !isRemoteTransport, hello.binaryVersion != SanttyDaemonVersion.binaryVersion, !hello.isDraining {
                Task { [weak self] in
                    let _: DaemonDrainResult? = try? await self?.call(
                        method: SanttyDaemonMethod.daemonDrain,
                        params: nil,
                        timeout: .seconds(5)
                    )
                }
            }
            if appRegistration != nil {
                do { try await registerApp(on: conn) }
                catch { NSLog("Santty app control registration failed. Check the remote daemon version.") }
            }
            return conn
        } catch {
            let stderrText = await conn.diagnosticStderr()
            if self.connection === conn {
                self.connection = nil
                readerTask?.cancel()
                readerTask = nil
                binaryReaderTask?.cancel()
                binaryReaderTask = nil
            }
            conn.close()
            if stderrText.contains("SANTTY_DAEMON_NOT_INSTALLED") {
                let targetHint = sshTarget ?? "<host>"
                let hostName = remoteLabel ?? targetHint
                throw AgentTransportError(
                    "santtyd is not installed on \(hostName). Install Santty.app on macOS or deploy Linux santtyd with: Scripts/deploy-santtyd-linux.sh \(targetHint)",
                    kind: .notInstalled
                )
            }
            if stderrText.contains("HTTP 401") {
                let hostName = remoteLabel ?? "host"
                throw AgentTransportError(
                    "Authorization rejected by \(hostName) (HTTP 401). Pair this device again.",
                    kind: .unauthorized,
                    code: 401
                )
            }
            if let remoteLabel, !stderrText.isEmpty {
                let firstLine = stderrText.split(whereSeparator: \.isNewline).last.map(String.init) ?? stderrText
                throw AgentTransportError(
                    "Unable to connect to santtyd on \(remoteLabel): \(firstLine)",
                    kind: .launchFailed
                )
            }
            throw error
        }
    }

    private func handleConnectionClosed(_ closedConn: any SanttyDaemonLineStream) async {
        guard connection === closedConn else { return }
        connection = nil
        binaryReaderTask?.cancel()
        binaryReaderTask = nil
        isSubscribedToGlobalSummaries = false
        isSubscribedToHerdrEvents = false
        isSubscribedToWorkspaces = false
        isSubscribedToModelCatalog = false
        let closedError = AgentTransportError("Lost connection to santtyd", kind: .closed)
        failAllPendingRequests(closedError)
        failAllBinaryChannels(closedError)
        reconnectIfObserved()
    }

    private func reconnectIfObserved() {
        if appRegistration != nil || !threadSubscriptions.isEmpty
            || !sessionSummarySubscribers.isEmpty
            || !herdrEventSubscribers.isEmpty
            || !workspaceSubscribers.isEmpty
            || !modelCatalogSubscribers.isEmpty {
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil, !connectors.isEmpty else { return }
        reconnectTask = Task { [weak self] in
            for attempt in 0..<20 {
                if Task.isCancelled { break }
                let delayMs = min(2000, 150 * (attempt + 1))
                try? await Task.sleep(for: .milliseconds(delayMs))
                if Task.isCancelled { break }
                guard let self else { return }
                if await self.tryReconnectAndResubscribe() {
                    break
                }
            }
            await self?.clearReconnectTask()
        }
    }

    private func clearReconnectTask() {
        reconnectTask = nil
    }

    private func tryReconnectAndResubscribe() async -> Bool {
        do {
            _ = try await ensureConnection()
            // Resubscribe global runtime session summary list if observed.
            if !sessionSummarySubscribers.isEmpty {
                let list: [AgentRuntimeSessionSummary] = try await call(
                    method: SanttyDaemonMethod.sessionsSubscribe,
                    params: nil
                )
                isSubscribedToGlobalSummaries = true
                latestSummaries = list
                for cont in sessionSummarySubscribers.values {
                    cont.yield(list)
                }
            }

            // Resubscribe Herdr bridge events if observed.
            if !herdrEventSubscribers.isEmpty {
                if let snapshot: HerdrBridgeEventPayload = try? await call(
                    method: SanttyDaemonMethod.herdrEventsSubscribe,
                    params: nil
                ) {
                    isSubscribedToHerdrEvents = true
                    for cont in herdrEventSubscribers.values {
                        cont.yield(snapshot)
                    }
                }
            }

            // Resubscribe Mac workspace snapshot if observed.
            if !workspaceSubscribers.isEmpty {
                if let snapshot: MobileWorkspaceSnapshot = try? await call(
                    method: SanttyDaemonMethod.workspaceSubscribe,
                    params: nil
                ) {
                    isSubscribedToWorkspaces = true
                    for cont in workspaceSubscribers.values {
                        cont.yield(snapshot)
                    }
                }
            }

            // Resubscribe server-managed model catalog & favorites if observed.
            if !modelCatalogSubscribers.isEmpty {
                if let snapshot: AgentModelCatalogSnapshot = try? await call(
                    method: SanttyDaemonMethod.modelsSubscribe,
                    params: nil
                ) {
                    isSubscribedToModelCatalog = true
                    for cont in modelCatalogSubscribers.values {
                        cont.yield(snapshot)
                    }
                }
            }

            // Resubscribe each active thread with its last known (epoch, seq).
            // If `santtyd` was restarted (or swept an idle session), `session.subscribe`
            // returns `.closed`; transparently re-ensure the thread from its cached spec
            // so open panes recover without requiring manual retry.
            let activeThreadIDs = Array(threadSubscriptions.keys)
            for threadID in activeThreadIDs {
                guard let entries = threadSubscriptions[threadID], !entries.isEmpty else { continue }
                let minSeqEntry = entries.values.min(by: { $0.lastSeq < $1.lastSeq })
                let params = try SanttyDaemonWireCodec.encodeValue(DaemonSubscribeSessionParams(
                    threadID: threadID,
                    epoch: minSeqEntry?.lastEpoch,
                    afterSeq: minSeqEntry?.lastSeq
                ))
                do {
                    let payload: AgentSessionSubscribePayload = try await call(
                        method: SanttyDaemonMethod.sessionSubscribe,
                        params: params
                    )
                    deliverResubscribePayload(payload, for: threadID)
                } catch let transportError as AgentTransportError where transportError.kind == .closed {
                    guard let savedRequest = ensuredRequests[threadID] else {
                        Self.logger.error("Failed resubscribing thread \(threadID.uuidString): \(transportError.localizedDescription)")
                        continue
                    }
                    do {
                        let ensured = try await ensureSession(savedRequest)
                        let freshParams = try SanttyDaemonWireCodec.encodeValue(DaemonSubscribeSessionParams(
                            threadID: threadID,
                            epoch: ensured.epoch,
                            afterSeq: ensured.latestSeq
                        ))
                        let pendingID = UUID()
                        pendingSubscriptions[pendingID] = (threadID, [])
                        defer { pendingSubscriptions.removeValue(forKey: pendingID) }
                        let payload: AgentSessionSubscribePayload = try await call(
                            method: SanttyDaemonMethod.sessionSubscribe,
                            params: freshParams
                        )
                        var snapshot = payload.snapshot ?? ensured.snapshot
                        for envelope in payload.replayedEvents {
                            _ = snapshot.apply(envelope.event)
                        }
                        var latestSeq = payload.latestSeq
                        for envelope in pendingSubscriptions[pendingID]?.events ?? []
                            where envelope.epoch == payload.epoch && envelope.seq > latestSeq {
                            _ = snapshot.apply(envelope.event)
                            latestSeq = envelope.seq
                        }
                        let effectivePayload = AgentSessionSubscribePayload(
                            threadID: threadID,
                            epoch: payload.epoch,
                            latestSeq: latestSeq,
                            snapshot: snapshot,
                            replayedEvents: []
                        )
                        deliverResubscribePayload(effectivePayload, for: threadID)
                    } catch {
                        Self.logger.error("Failed re-ensuring thread \(threadID.uuidString) after reconnect: \(error.localizedDescription)")
                        if savedRequest.launchSpec.providerID == .hermes, !Task.isCancelled {
                            // End only these viewers. Retry must reuse the existing native session binding.
                            for entry in entries.values { entry.eventCont.finish() }
                        }
                    }
                } catch {
                    Self.logger.error("Failed resubscribing thread \(threadID.uuidString): \(error.localizedDescription)")
                }
            }
            return true
        } catch {
            return false
        }
    }

    // setModel may only acknowledge receipt. Reconnect with the last confirmed selection.
    private func cacheConfirmedEvent(_ envelope: AgentSessionEventEnvelope) {
        guard let cached = ensuredRequests[envelope.threadID] else { return }
        let sessionID: String?
        let model: String?
        let effort: String?
        switch envelope.event {
        case let .sessionReady(id, _, _, _, _, selected, reasoning):
            sessionID = id
            model = selected
            effort = reasoning
        case let .modelChanged(selected, reasoning, _):
            sessionID = cached.resumeSessionID
            model = selected
            effort = reasoning
        case let .providerSwitched(_, provider, _) where provider != cached.launchSpec.providerID:
            ensuredRequests.removeValue(forKey: envelope.threadID)
            return
        default:
            return
        }
        ensuredRequests[envelope.threadID] = AgentSessionEnsureRequest(
            threadID: cached.threadID, launchSpec: cached.launchSpec, workingDirectory: cached.workingDirectory,
            resumeSessionID: sessionID, modelID: model, reasoningEffort: effort, permissionMode: cached.permissionMode
        )
    }

    private func cacheConfirmedSnapshot(_ snapshot: AgentThreadCoreState, request: AgentSessionEnsureRequest) {
        guard request.launchSpec.providerID == snapshot.providerID else {
            ensuredRequests.removeValue(forKey: request.threadID)
            return
        }
        ensuredRequests[request.threadID] = AgentSessionEnsureRequest(
            threadID: request.threadID, launchSpec: request.launchSpec, workingDirectory: request.workingDirectory,
            resumeSessionID: snapshot.sessionID ?? request.resumeSessionID, modelID: snapshot.selectedModelID,
            reasoningEffort: snapshot.selectedReasoningEffort, permissionMode: snapshot.permissionMode
        )
    }

    private func cacheSubscription(_ payload: AgentSessionSubscribePayload) {
        if let snapshot = payload.snapshot, let request = ensuredRequests[payload.threadID] {
            cacheConfirmedSnapshot(snapshot, request: request)
        }
        for envelope in payload.replayedEvents { cacheConfirmedEvent(envelope) }
    }

    private func deliverResubscribePayload(_ payload: AgentSessionSubscribePayload, for threadID: UUID) {
        guard var currentEntries = threadSubscriptions[threadID] else { return }
        cacheSubscription(payload)
        for (subID, var entry) in currentEntries {
            if let snapshot = payload.snapshot {
                entry.lastEpoch = payload.epoch
                entry.lastSeq = payload.latestSeq
                entry.resyncCont.yield(AgentSessionSubscribePayload(
                    threadID: threadID,
                    epoch: payload.epoch,
                    latestSeq: payload.latestSeq,
                    snapshot: snapshot,
                    replayedEvents: []
                ))
            } else {
                for env in payload.replayedEvents where env.seq > entry.lastSeq {
                    entry.lastEpoch = env.epoch
                    entry.lastSeq = env.seq
                    entry.eventCont.yield(env)
                }
            }
            currentEntries[subID] = entry
        }
        threadSubscriptions[threadID] = currentEntries
    }

    // MARK: - RPC Framing

    private struct ResponseHeader: Decodable {
        let jsonrpc: String
        let id: UInt64
        let error: SanttyDaemonRPCError?
    }

    private func handleIncomingLine(_ line: Data, from conn: any SanttyDaemonLineStream) async {
        guard connection === conn else { return }
        // Distinguish response (has "id") vs notification (has "method").
        if let response = try? decoder.decode(ResponseHeader.self, from: line) {
            guard let cont = pendingRequests.removeValue(forKey: response.id) else { return }
            if let error = response.error {
                let kind = error.kind.flatMap(AgentTransportError.Kind.init(rawValue:)) ?? .remoteError
                cont.resume(throwing: AgentTransportError(error.message, kind: kind, code: error.code))
            } else {
                cont.resume(returning: line)
            }
            return
        }

        if let notification = try? decoder.decode(SanttyDaemonRPCNotification.self, from: line) {
            await handleNotification(notification)
        }
    }

    private func handleNotification(_ notification: SanttyDaemonRPCNotification) async {
        switch notification.method {
        case SanttyDaemonMethod.notifyAppRequest:
            guard let handler = appHandler, let conn = connection,
                  let id = notification.params?["id"], let request = notification.params?["request"],
                  let relay = notification.params?["relay"]?.boolValue else { return }
            // Keep reading the connection while the UI performs asynchronous close or input.
            Task {
                guard connection === conn else { return }
                let response = await handler(request, relay)
                guard connection === conn else { return }
                let ack: DaemonEmptyResult? = try? await callOnConnection(conn, method: SanttyDaemonMethod.appRespond,
                    params: .object(["id": id, "response": response]), timeout: .seconds(5))
                if ack != nil, response["status"]?.stringValue == "closed",
                   let token = response["requestID"]?.stringValue { await appDelivered?(token) }
            }
        case SanttyDaemonMethod.notifySessionEvent:
            guard let envelope = try? SanttyDaemonWireCodec.decodeValue(
                AgentSessionEventEnvelope.self,
                from: notification.params
            ) else { return }
            let waiting = pendingSubscriptions.keys.filter { pendingSubscriptions[$0]?.threadID == envelope.threadID }
            for id in waiting {
                pendingSubscriptions[id]?.events.append(envelope)
            }
            guard var entries = threadSubscriptions[envelope.threadID] else { return }
            if entries.values.allSatisfy({
                $0.lastEpoch < envelope.epoch || ($0.lastEpoch == envelope.epoch && $0.lastSeq < envelope.seq)
            }) {
                cacheConfirmedEvent(envelope)
            }
            for (subID, var entry) in entries {
                guard envelope.epoch > entry.lastEpoch ||
                        (envelope.epoch == entry.lastEpoch && envelope.seq > entry.lastSeq) else { continue }
                entry.lastEpoch = envelope.epoch
                entry.lastSeq = envelope.seq
                entry.eventCont.yield(envelope)
                entries[subID] = entry
            }
            threadSubscriptions[envelope.threadID] = entries

        case SanttyDaemonMethod.notifyMobileSessionStopped:
            guard let params = try? SanttyDaemonWireCodec.decodeValue(
                DaemonThreadIDParams.self, from: notification.params
            ) else { return }
            ensuredRequests.removeValue(forKey: params.threadID)
            for handler in mobileStopHandlers.values {
                await handler(params.threadID)
            }

        case SanttyDaemonMethod.notifySessionsUpdated:
            guard let list = try? SanttyDaemonWireCodec.decodeValue(
                [AgentRuntimeSessionSummary].self,
                from: notification.params
            ) else { return }
            latestSummaries = list
            for cont in sessionSummarySubscribers.values {
                cont.yield(list)
            }

        case SanttyDaemonMethod.notifyGitProgress:
            guard let event = try? SanttyDaemonWireCodec.decodeValue(
                GitActionProgressEvent.self,
                from: notification.params
            ) else { return }
            if let handler = gitProgressHandlers[event.actionID] {
                handler(event)
            }

        case SanttyDaemonMethod.notifyHerdrEvent:
            guard let payload = try? SanttyDaemonWireCodec.decodeValue(
                HerdrBridgeEventPayload.self,
                from: notification.params
            ) else { return }
            for cont in herdrEventSubscribers.values {
                cont.yield(payload)
            }

        case SanttyDaemonMethod.notifyWorkspacesUpdated:
            guard let snapshot = try? SanttyDaemonWireCodec.decodeValue(
                MobileWorkspaceSnapshot.self,
                from: notification.params
            ) else { return }
            for cont in workspaceSubscribers.values {
                cont.yield(snapshot)
            }

        case SanttyDaemonMethod.notifyModelsUpdated:
            guard let snapshot = try? SanttyDaemonWireCodec.decodeValue(
                AgentModelCatalogSnapshot.self,
                from: notification.params
            ) else { return }
            for cont in modelCatalogSubscribers.values {
                cont.yield(snapshot)
            }

        default:
            break
        }
    }

    private func call<T: Codable & Sendable>(
        method: String,
        params: AgentJSONValue?,
        timeout: Duration = .seconds(30)
    ) async throws -> T {
        let conn = try await ensureConnection()
        return try await callOnConnection(conn, method: method, params: params, timeout: timeout)
    }

    private func callOnConnection<T: Codable & Sendable>(
        _ conn: any SanttyDaemonLineStream,
        method: String,
        params: AgentJSONValue?,
        timeout: Duration
    ) async throws -> T {
        nextRequestID &+= 1
        let reqID = nextRequestID
        let req = SanttyDaemonRPCRequest(id: reqID, method: method, params: params)
        let data = try encoder.encode(req)
        let limit = SanttyDaemonWireCodec.maxRequestBytes
        guard data.count <= limit else {
            throw AgentTransportError("santtyd request '\(method)' exceeds the \(limit / 1_048_576) MiB limit.")
        }

        let rawResult: Data = try await withCheckedThrowingContinuation { cont in
            pendingRequests[reqID] = cont
            Task { [weak self] in
                do {
                    try await conn.sendLine(data)
                } catch {
                    await self?.failRequest(reqID, error: error)
                }
            }
            Task { [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                    await self?.failRequest(
                        reqID,
                        error: AgentTransportError("santtyd request '\(method)' timed out", kind: .timeout)
                    )
                } catch {}
            }
        }
        return try decoder.decode(SanttyDaemonRPCSuccess<T>.self, from: rawResult).result
    }

    private func failRequest(_ id: UInt64, error: Error) {
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func failAllPendingRequests(_ error: Error) {
        let all = Array(pendingRequests.values)
        pendingRequests.removeAll()
        for cont in all {
            cont.resume(throwing: error)
        }
    }

    // MARK: - AgentSessionService Conformance

    public func daemonInfo() async throws -> AgentDaemonInfo {
        try await call(method: SanttyDaemonMethod.daemonHello, params: nil, timeout: .seconds(5))
    }

    public func requestDrain() async throws -> DaemonDrainResult {
        try await call(method: SanttyDaemonMethod.daemonDrain, params: nil, timeout: .seconds(5))
    }

    public func listAvailableProviders() async throws -> [AgentProviderAvailability] {
        let entries: [AgentProviderAvailability] = try await call(
            method: SanttyDaemonMethod.providersList, params: nil, timeout: .seconds(10)
        )
        var seen = Set<NativeAgentProviderID>()
        return entries.filter { seen.insert($0.providerID).inserted }
    }

    public func modelCatalog() async throws -> AgentModelCatalogSnapshot {
        try await call(method: SanttyDaemonMethod.modelsCatalog, params: nil, timeout: .seconds(10))
    }

    public func subscribeModelCatalog() async -> AsyncStream<AgentModelCatalogSnapshot> {
        let subID = UUID()
        let (stream, cont) = AsyncStream<AgentModelCatalogSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(16))
        modelCatalogSubscribers[subID] = cont
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeModelCatalogSubscriber(subID) }
        }
        Task { [weak self] in
            await self?.ensureModelCatalogSubscription(for: subID)
        }
        return stream
    }

    private func removeModelCatalogSubscriber(_ id: UUID) {
        modelCatalogSubscribers.removeValue(forKey: id)
    }

    private func ensureModelCatalogSubscription(for subID: UUID) async {
        guard let snapshot: AgentModelCatalogSnapshot = try? await call(
            method: SanttyDaemonMethod.modelsSubscribe,
            params: nil,
            timeout: .seconds(10)
        ) else { return }
        isSubscribedToModelCatalog = true
        modelCatalogSubscribers[subID]?.yield(snapshot)
    }

    public func probeProviderModels(providerID: NativeAgentProviderID) async throws -> AgentModelCatalogSnapshot {
        let encoded = try SanttyDaemonWireCodec.encodeValue(
            DaemonProbeProviderModelsParams(providerID: providerID)
        )
        return try await call(
            method: SanttyDaemonMethod.modelsProbe, params: encoded,
            timeout: providerID == .hermes ? .seconds(45) : .seconds(20)
        )
    }

    public func setModelFavorite(
        providerID: NativeAgentProviderID,
        modelID: String,
        isFavorite: Bool
    ) async throws -> AgentModelCatalogSnapshot {
        let encoded = try SanttyDaemonWireCodec.encodeValue(
            DaemonSetModelFavoriteParams(providerID: providerID, modelID: modelID, isFavorite: isFavorite)
        )
        return try await call(method: SanttyDaemonMethod.modelsSetFavorite, params: encoded, timeout: .seconds(10))
    }

    public func updateModelCatalogCache(
        providerID: NativeAgentProviderID,
        models: [NativeAgentModelInfo]
    ) async throws -> AgentModelCatalogSnapshot {
        let encoded = try SanttyDaemonWireCodec.encodeValue(
            DaemonUpdateModelCatalogParams(providerID: providerID, models: models)
        )
        return try await call(method: SanttyDaemonMethod.modelsUpdateCache, params: encoded, timeout: .seconds(10))
    }

    public func listThreads(
        workingDirectory: String?,
        includeAllDirectories: Bool,
        query: String
    ) async throws -> [AgentThreadSummary] {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadListParams(
            workingDirectory: workingDirectory,
            includeAllDirectories: includeAllDirectories,
            query: query
        ))
        return try await call(method: SanttyDaemonMethod.threadList, params: params)
    }

    public func readThread(_ request: AgentThreadReadRequest) async throws -> AgentThreadReadResult {
        try request.validate()
        let params = try SanttyDaemonWireCodec.encodeValue(request)
        return try await call(method: SanttyDaemonMethod.threadRead, params: params)
    }

    public func loadThread(id: UUID) async throws -> PersistedAgentThread? {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: id))
        return try await call(method: SanttyDaemonMethod.threadGet, params: params)
    }

    public func forkThread(threadID: UUID, throughTurnID: String) async throws -> AgentThreadSummary {
        let params = try SanttyDaemonWireCodec.encodeValue(
            DaemonThreadForkParams(threadID: threadID, throughTurnID: throughTurnID)
        )
        return try await call(method: SanttyDaemonMethod.threadFork, params: params)
    }

    public func saveThread(_ thread: PersistedAgentThread) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(thread)
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.threadSave, params: params)
    }

    public func deleteThread(id: UUID) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: id))
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.threadDelete, params: params)
    }

    public func togglePinThread(id: UUID) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: id))
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.threadTogglePin, params: params)
    }

    public func archiveImage(at url: URL) async throws -> URL? {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonArchiveImageParams(path: url.standardizedFileURL.path))
        let res: DaemonArchiveImageResult = try await call(method: SanttyDaemonMethod.attachmentArchiveImage, params: params)
        return res.path.map { URL(fileURLWithPath: $0) }
    }

    public func uploadImageAttachment(data: Data, filename: String) async throws -> AgentUploadedAttachment? {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonUploadAttachmentParams(
            filename: filename,
            base64Data: data.base64EncodedString()
        ))
        let res: DaemonUploadAttachmentResult = try await call(
            method: SanttyDaemonMethod.attachmentUpload,
            params: params,
            timeout: .seconds(60)
        )
        return res.attachment
    }

    public func fetchImageAttachment(pathOrID: String) async throws -> AgentFetchedAttachment? {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonGetAttachmentParams(pathOrID: pathOrID))
        let res: DaemonGetAttachmentResult = try await call(
            method: SanttyDaemonMethod.attachmentGet,
            params: params,
            timeout: .seconds(60)
        )
        guard let id = res.attachmentID,
              let mime = res.mimeType,
              let b64 = res.base64Data,
              let raw = Data(base64Encoded: b64)
        else {
            return nil
        }
        return AgentFetchedAttachment(attachmentID: id, mimeType: mime, data: raw)
    }

    public func listWorkspaceFiles(workingDirectory: String, query: String, limit: Int) async throws -> [String] {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonListWorkspaceFilesParams(
            workingDirectory: workingDirectory,
            query: query,
            limit: limit
        ))
        let res: DaemonListWorkspaceFilesResult = try await call(
            method: SanttyDaemonMethod.workspaceListFiles,
            params: params,
            timeout: .seconds(10)
        )
        return res.files
    }

    public func readWorkspaceFile(
        workingDirectory: String,
        path: String,
        maxBytes: Int = 256 * 1024
    ) async throws -> AgentWorkspaceFileContent? {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonReadWorkspaceFileParams(
            workingDirectory: workingDirectory,
            path: path,
            maxBytes: maxBytes
        ))
        let res: DaemonReadWorkspaceFileResult = try await call(
            method: SanttyDaemonMethod.workspaceReadFile,
            params: params,
            timeout: .seconds(15)
        )
        return res.file
    }

    public func openFileInHostNeovim(
        workingDirectory: String,
        path: String,
        line: Int?,
        column: Int?,
        preferredPIDs: [Int32] = []
    ) async throws -> AgentNeovimOpenResult {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonOpenInNeovimParams(
            workingDirectory: workingDirectory,
            path: path,
            line: line,
            column: column,
            preferredPIDs: preferredPIDs
        ))
        return try await call(
            method: SanttyDaemonMethod.workspaceOpenInNeovim,
            params: params,
            timeout: .seconds(10)
        )
    }

    public func listRuntimeSessions() async throws -> [AgentRuntimeSessionSummary] {
        try await call(method: SanttyDaemonMethod.sessionList, params: nil)
    }

    public func subscribeRuntimeSessions() async -> AsyncStream<[AgentRuntimeSessionSummary]> {
        await subscribeRuntimeSessions(onMobileStop: nil)
    }

    public func subscribeRuntimeSessions(
        onMobileStop: (@MainActor @Sendable (UUID) -> Void)?
    ) async -> AsyncStream<[AgentRuntimeSessionSummary]> {
        let subID = UUID()
        mobileStopHandlers[subID] = onMobileStop
        let (stream, continuation) = AsyncStream<[AgentRuntimeSessionSummary]>.makeStream(
            bufferingPolicy: .bufferingNewest(8)
        )
        sessionSummarySubscribers[subID] = continuation
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.removeSummarySubscriber(subID) }
        }

        await syncGlobalSummarySubscription()
        if !latestSummaries.isEmpty {
            continuation.yield(latestSummaries)
        }
        return stream
    }

    private func syncGlobalSummarySubscription() async {
        // Coalesce concurrent subscribe/unsubscribe transitions so server state never races.
        if let existing = globalSummarySyncTask {
            await existing.value
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performGlobalSummarySync()
        }
        globalSummarySyncTask = task
        await task.value
        if globalSummarySyncTask == task {
            globalSummarySyncTask = nil
        }
    }

    private func performGlobalSummarySync() async {
        let wantsSubscription = !sessionSummarySubscribers.isEmpty
        if wantsSubscription, !isSubscribedToGlobalSummaries {
            do {
                let list: [AgentRuntimeSessionSummary] = try await call(
                    method: SanttyDaemonMethod.sessionsSubscribe,
                    params: nil
                )
                guard !sessionSummarySubscribers.isEmpty else {
                    let _: DaemonEmptyResult? = try? await call(
                        method: SanttyDaemonMethod.sessionsUnsubscribe,
                        params: nil,
                        timeout: .seconds(5)
                    )
                    isSubscribedToGlobalSummaries = false
                    return
                }
                isSubscribedToGlobalSummaries = true
                latestSummaries = list
                for cont in sessionSummarySubscribers.values {
                    cont.yield(list)
                }
            } catch {
                scheduleReconnect()
            }
        } else if !wantsSubscription, isSubscribedToGlobalSummaries {
            isSubscribedToGlobalSummaries = false
            let _: DaemonEmptyResult? = try? await call(
                method: SanttyDaemonMethod.sessionsUnsubscribe,
                params: nil,
                timeout: .seconds(5)
            )
            // If a new subscriber arrived while unsubscribe was in flight, re-subscribe cleanly.
            if !sessionSummarySubscribers.isEmpty {
                await performGlobalSummarySync()
            }
        }
    }

    private func removeSummarySubscriber(_ subID: UUID) async {
        mobileStopHandlers.removeValue(forKey: subID)
        sessionSummarySubscribers.removeValue(forKey: subID)
        await syncGlobalSummarySubscription()
    }

    public func ensureSession(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse {
        let params = try SanttyDaemonWireCodec.encodeValue(request)
        let response: AgentSessionEnsureResponse = try await call(
            method: SanttyDaemonMethod.sessionEnsure,
            params: params,
            timeout: .seconds(45)
        )
        cacheConfirmedSnapshot(response.snapshot, request: request)
        return response
    }

    public func subscribeSession(
        threadID: UUID,
        epoch: UInt64?,
        afterSeq: UInt64?
    ) async throws -> AgentSessionSubscription {
        let subID = UUID()
        let (eventStream, eventCont) = AsyncStream<AgentSessionEventEnvelope>.makeStream(bufferingPolicy: .unbounded)
        let (resyncStream, resyncCont) = AsyncStream<AgentSessionSubscribePayload>.makeStream(bufferingPolicy: .unbounded)

        let params = try SanttyDaemonWireCodec.encodeValue(DaemonSubscribeSessionParams(
            threadID: threadID,
            epoch: epoch,
            afterSeq: afterSeq
        ))
        // The server can push events before the subscribe reply reaches this actor.
        pendingSubscriptions[subID] = (threadID, [])
        defer { pendingSubscriptions.removeValue(forKey: subID) }
        let payload: AgentSessionSubscribePayload = try await call(
            method: SanttyDaemonMethod.sessionSubscribe,
            params: params
        )

        cacheSubscription(payload)
        var entry = ThreadSubEntry(
            id: subID,
            threadID: threadID,
            eventCont: eventCont,
            resyncCont: resyncCont,
            lastEpoch: payload.epoch,
            lastSeq: payload.latestSeq
        )
        for envelope in pendingSubscriptions[subID]?.events ?? [] {
            guard envelope.epoch > entry.lastEpoch ||
                    (envelope.epoch == entry.lastEpoch && envelope.seq > entry.lastSeq) else { continue }
            entry.lastEpoch = envelope.epoch
            entry.lastSeq = envelope.seq
            cacheConfirmedEvent(envelope)
            eventCont.yield(envelope)
        }
        threadSubscriptions[threadID, default: [:]][subID] = entry

        eventCont.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.removeThreadSubscriber(threadID: threadID, subID: subID) }
        }

        return AgentSessionSubscription(
            initial: payload,
            events: eventStream,
            resyncs: resyncStream,
            onUnsubscribe: { [weak self] in
                await self?.removeThreadSubscriber(threadID: threadID, subID: subID)
            }
        )
    }

    private func removeThreadSubscriber(threadID: UUID, subID: UUID) async {
        guard var entries = threadSubscriptions[threadID],
              let removed = entries.removeValue(forKey: subID) else { return }
        removed.eventCont.finish()
        removed.resyncCont.finish()
        if entries.isEmpty {
            threadSubscriptions.removeValue(forKey: threadID)
            ensuredRequests.removeValue(forKey: threadID)
            if let params = try? SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: threadID)) {
                let _: DaemonEmptyResult? = try? await call(
                    method: SanttyDaemonMethod.sessionUnsubscribe,
                    params: params,
                    timeout: .seconds(5)
                )
            }
        } else {
            threadSubscriptions[threadID] = entries
        }
    }

    public func sendTurn(_ request: AgentSessionSendTurnRequest) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(request)
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.turnSend, params: params)
    }

    public func refreshSubscriptionUsage(threadID: UUID) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: threadID))
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.sessionRefreshSubscriptionUsage, params: params)
    }

    public func cancelTurn(threadID: UUID) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: threadID))
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.turnCancel, params: params)
    }

    public func respondToApproval(
        threadID: UUID,
        requestID: String,
        decision: AgentApprovalDecision
    ) async throws -> AgentInteractionRespondStatus {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonApprovalRespondParams(
            threadID: threadID,
            requestID: requestID,
            decision: decision
        ))
        let res: DaemonInteractionRespondResult = try await call(method: SanttyDaemonMethod.approvalRespond, params: params)
        return res.status
    }

    public func respondToQuestion(
        threadID: UUID,
        requestID: String,
        resolution: AgentQuestionResolution
    ) async throws -> AgentInteractionRespondStatus {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonQuestionRespondParams(
            threadID: threadID,
            requestID: requestID,
            resolution: resolution
        ))
        let res: DaemonInteractionRespondResult = try await call(method: SanttyDaemonMethod.questionRespond, params: params)
        return res.status
    }

    public func setModel(threadID: UUID, modelID: String, reasoningEffort: String?) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonSetModelParams(
            threadID: threadID,
            modelID: modelID,
            reasoningEffort: reasoningEffort
        ))
        let _: DaemonEmptyResult = try await call(
            method: SanttyDaemonMethod.sessionSetModel, params: params,
            timeout: ensuredRequests[threadID]?.launchSpec.providerID == .hermes ? .seconds(45) : .seconds(30)
        )
    }

    public func setPermissionMode(threadID: UUID, mode: NativeAgentPermissionMode) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonSetPermissionModeParams(
            threadID: threadID,
            mode: mode
        ))
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.sessionSetPermissionMode, params: params)
        if let cached = ensuredRequests[threadID] {
            ensuredRequests[threadID] = AgentSessionEnsureRequest(
                threadID: cached.threadID,
                launchSpec: cached.launchSpec,
                workingDirectory: cached.workingDirectory,
                resumeSessionID: cached.resumeSessionID,
                modelID: cached.modelID,
                reasoningEffort: cached.reasoningEffort,
                permissionMode: mode,
                initialThread: nil
            )
        }
    }

    public func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse {
        let params = try SanttyDaemonWireCodec.encodeValue(request)
        let response: AgentSessionEnsureResponse = try await call(
            method: SanttyDaemonMethod.sessionSwitchProvider,
            params: params,
            timeout: .seconds(45)
        )
        cacheConfirmedSnapshot(response.snapshot, request: AgentSessionEnsureRequest(
            threadID: request.threadID, launchSpec: request.launchSpec,
            workingDirectory: response.snapshot.workingDirectory
        ))
        return response
    }

    public func stopSession(threadID: UUID) async throws {
        ensuredRequests.removeValue(forKey: threadID)
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: threadID))
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.sessionStop, params: params)
    }

    // MARK: - Git Workflow RPC

    public func gitStatus(
        workingDirectory: String,
        includeRemotePRLookup: Bool
    ) async throws -> GitWorkingTreeStatus {
        let params = try SanttyDaemonWireCodec.encodeValue(
            DaemonGitStatusParams(
                workingDirectory: workingDirectory,
                includeRemotePRLookup: includeRemotePRLookup
            )
        )
        return try await call(
            method: SanttyDaemonMethod.gitStatus,
            params: params,
            timeout: .seconds(30)
        )
    }

    public func gitGenerateCommitMessage(
        _ request: GitGenerateCommitRequest
    ) async throws -> GitCommitSuggestion {
        let effectiveRequest = isRemoteTransport
            ? GitGenerateCommitRequest(
                workingDirectory: request.workingDirectory,
                filePaths: request.filePaths,
                includeBranch: request.includeBranch,
                settings: request.settings.sanitizedForRemote(),
                preferredProviderID: request.preferredProviderID
            )
            : request
        let params = try SanttyDaemonWireCodec.encodeValue(effectiveRequest)
        return try await call(
            method: SanttyDaemonMethod.gitGenerateCommitMessage,
            params: params,
            timeout: .seconds(200)
        )
    }

    public func gitRunStackedAction(
        _ request: GitRunStackedActionRequest,
        onProgress: (@Sendable (GitActionProgressEvent) -> Void)?
    ) async throws -> GitStackedActionResult {
        let effectiveRequest = isRemoteTransport
            ? GitRunStackedActionRequest(
                actionID: request.actionID,
                workingDirectory: request.workingDirectory,
                action: request.action,
                commitMessage: request.commitMessage,
                filePaths: request.filePaths,
                featureBranch: request.featureBranch,
                customBranchName: request.customBranchName,
                expectedBranch: request.expectedBranch,
                threadID: request.threadID,
                settings: request.settings.sanitizedForRemote(),
                preferredProviderID: request.preferredProviderID
            )
            : request

        let (completion, signal) = AsyncStream<Void>.makeStream()
        if let onProgress {
            gitProgressHandlers[effectiveRequest.actionID] = { event in
                onProgress(event)
                if event.kind == .actionFinished { signal.finish() }
            }
        }
        defer {
            gitProgressHandlers.removeValue(forKey: effectiveRequest.actionID)
        }

        let params = try SanttyDaemonWireCodec.encodeValue(effectiveRequest)
        let result: GitStackedActionResult = try await call(
            method: SanttyDaemonMethod.gitRunStackedAction,
            params: params,
            timeout: .seconds(660)
        )
        // Swift dispatches progress separately, so the reply can precede actionFinished.
        if onProgress != nil {
            let timeout = Task {
                try await Task.sleep(for: .seconds(1))
                signal.finish()
            }
            defer { timeout.cancel() }
            var iterator = completion.makeAsyncIterator()
            await iterator.next()
        }
        return result
    }

    public func gitCancelAction(actionID: String) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonGitCancelParams(actionID: actionID))
        let _: DaemonEmptyResult = try await call(
            method: SanttyDaemonMethod.gitCancelAction,
            params: params,
            timeout: .seconds(10)
        )
    }

    // MARK: - Binary Multiplexed Herdr Terminal Channels

    private func handleIncomingBinaryFrame(_ raw: Data, from stream: any SanttyDaemonBinaryStream) {
        guard connection === stream else { return }
        guard let frame = try? HerdrBridgeFrame.decode(raw) else { return }
        if retiredBinaryChannels.contains(frame.channel) { return }
        if let handler = binaryChannels[frame.channel] {
            handler(.success(frame))
            return
        }
        if earlyBinaryBytes + frame.payload.count <= HerdrBridgeFrame.maximumPayload {
            earlyBinaryFrames[frame.channel, default: []].append(frame)
            earlyBinaryBytes += frame.payload.count
        }
    }

    private func failAllBinaryChannels(_ error: AgentTransportError) {
        let handlers = Array(binaryChannels.values)
        binaryChannels.removeAll()
        earlyBinaryFrames.removeAll()
        earlyBinaryBytes = 0
        retiredBinaryChannels.removeAll()
        for handler in handlers {
            handler(.failure(error))
        }
    }

    public func registerBinaryChannel(
        _ channel: UInt32,
        receive: @escaping @Sendable (Result<HerdrBridgeFrame, AgentTransportError>) -> Void
    ) {
        retiredBinaryChannels.remove(channel)
        binaryChannels[channel] = receive
        if let buffered = earlyBinaryFrames.removeValue(forKey: channel) {
            for frame in buffered {
                earlyBinaryBytes -= frame.payload.count
                receive(.success(frame))
            }
        }
    }

    public func unregisterBinaryChannel(_ channel: UInt32) {
        retiredBinaryChannels.insert(channel)
        binaryChannels.removeValue(forKey: channel)
        if let buffered = earlyBinaryFrames.removeValue(forKey: channel) {
            for frame in buffered {
                earlyBinaryBytes -= frame.payload.count
            }
        }
    }

    public func sendBinaryFrame(_ frame: HerdrBridgeFrame) async throws {
        guard let binaryConn = connection as? any SanttyDaemonBinaryStream else {
            throw AgentTransportError("Current santtyd transport does not support binary terminal streams", kind: .unsupported)
        }
        try await binaryConn.sendBinaryFrame(frame.encoded())
    }

    // MARK: - Herdr Bridge & Workspace Projection RPCs

    public func herdrStatus() async throws -> HerdrBridgeStatusResult {
        try await call(method: SanttyDaemonMethod.herdrStatus, params: nil, timeout: .seconds(15))
    }

    public func herdrTerminalList(
        includeFinished: Bool = false,
        coreID: String? = nil,
        paneID: UUID? = nil
    ) async throws -> HerdrBridgeTerminalListResult {
        let params = try SanttyDaemonWireCodec.encodeValue(
            HerdrBridgeTerminalListParams(includeFinished: includeFinished, coreID: coreID, paneID: paneID)
        )
        return try await call(method: SanttyDaemonMethod.herdrTerminalList, params: params, timeout: .seconds(15))
    }

    public func herdrTerminalRun(
        workingDirectory: String? = nil,
        remoteCoreID: String? = nil,
        paneID: UUID? = nil,
        expectedCoreID: String? = nil
    ) async throws -> HerdrBridgeTerminalRunResult {
        let params = try SanttyDaemonWireCodec.encodeValue(
            HerdrBridgeTerminalRunParams(
                workingDirectory: workingDirectory,
                remoteCoreID: remoteCoreID,
                paneID: paneID,
                expectedCoreID: expectedCoreID
            )
        )
        return try await call(method: SanttyDaemonMethod.herdrTerminalRun, params: params, timeout: .seconds(20))
    }

    public func herdrTerminalAttach(
        _ request: HerdrBridgeTerminalAttachParams
    ) async throws -> HerdrBridgeTerminalAttachResult {
        let params = try SanttyDaemonWireCodec.encodeValue(request)
        return try await call(method: SanttyDaemonMethod.herdrTerminalAttach, params: params, timeout: .seconds(20))
    }

    /// Channel numbers can repeat after reconnect. Bind the viewer to the socket that answered attach.
    public struct HerdrViewer: Sendable {
        public let attachment: HerdrBridgeTerminalAttachResult
        public let frames: AsyncThrowingStream<HerdrBridgeFrame, Error>
        fileprivate let stream: any SanttyDaemonBinaryStream

        public func send(kind: UInt8, payload: Data) async throws {
            let frame = HerdrBridgeFrame(channel: attachment.channel, kind: kind, payload: payload)
            try await stream.sendBinaryFrame(frame.encoded())
        }
    }

    public func openHerdrViewer(_ request: HerdrBridgeTerminalAttachParams) async throws -> HerdrViewer {
        guard let stream = try await ensureConnection() as? any SanttyDaemonBinaryStream else {
            throw AgentTransportError("Binary terminal transport required", kind: .unsupported)
        }
        let params = try SanttyDaemonWireCodec.encodeValue(request)
        let attachment: HerdrBridgeTerminalAttachResult = try await callOnConnection(
            stream, method: SanttyDaemonMethod.herdrTerminalAttach, params: params, timeout: .seconds(20))
        guard connection === stream else { throw AgentTransportError("Connection changed", kind: .closed) }
        let (frames, continuation) = AsyncThrowingStream<HerdrBridgeFrame, Error>.makeStream()
        registerBinaryChannel(attachment.channel) { result in
            switch result {
            case .success(let frame): continuation.yield(frame)
            case .failure(let error): continuation.finish(throwing: error)
            }
        }
        return HerdrViewer(attachment: attachment, frames: frames, stream: stream)
    }

    public func detachHerdrViewer(_ viewer: HerdrViewer) async {
        guard connection === viewer.stream else { return }
        unregisterBinaryChannel(viewer.attachment.channel)
        let params = try? SanttyDaemonWireCodec.encodeValue(HerdrBridgeTerminalDetachParams(channel: viewer.attachment.channel))
        let _: DaemonEmptyResult? = try? await callOnConnection(
            viewer.stream, method: SanttyDaemonMethod.herdrTerminalDetach, params: params, timeout: .seconds(5))
    }

    public func herdrTerminalDetach(channel: UInt32) async {
        unregisterBinaryChannel(channel)
        if let params = try? SanttyDaemonWireCodec.encodeValue(HerdrBridgeTerminalDetachParams(channel: channel)) {
            let _: DaemonEmptyResult? = try? await call(
                method: SanttyDaemonMethod.herdrTerminalDetach,
                params: params,
                timeout: .seconds(5)
            )
        }
    }

    public func herdrTerminalKill(coreID: String, address: String, remote: Bool) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(
            HerdrBridgeTerminalKillParams(coreID: coreID, address: address, remote: remote)
        )
        let _: DaemonEmptyResult = try await call(
            method: SanttyDaemonMethod.herdrTerminalKill,
            params: params,
            timeout: .seconds(15)
        )
    }

    public func subscribeHerdrEvents() -> AsyncStream<HerdrBridgeEventPayload> {
        let subID = UUID()
        let (stream, cont) = AsyncStream<HerdrBridgeEventPayload>.makeStream(bufferingPolicy: .bufferingNewest(64))
        herdrEventSubscribers[subID] = cont
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeHerdrEventSubscriber(subID) }
        }
        Task { [weak self] in
            await self?.ensureHerdrEventsSubscription(for: subID)
        }
        return stream
    }

    private func removeHerdrEventSubscriber(_ id: UUID) {
        herdrEventSubscribers.removeValue(forKey: id)
    }

    private func ensureHerdrEventsSubscription(for subID: UUID) async {
        guard let snapshot: HerdrBridgeEventPayload = try? await call(
            method: SanttyDaemonMethod.herdrEventsSubscribe,
            params: nil,
            timeout: .seconds(15)
        ) else { return }
        isSubscribedToHerdrEvents = true
        herdrEventSubscribers[subID]?.yield(snapshot)
    }

    public func workspaceSnapshot() async throws -> MobileWorkspaceSnapshot {
        try await call(method: SanttyDaemonMethod.workspaceSnapshot, params: nil, timeout: .seconds(10))
    }

    public func subscribeWorkspaceSnapshot() -> AsyncStream<MobileWorkspaceSnapshot> {
        let subID = UUID()
        let (stream, cont) = AsyncStream<MobileWorkspaceSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(16))
        workspaceSubscribers[subID] = cont
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeWorkspaceSubscriber(subID) }
        }
        Task { [weak self] in
            await self?.ensureWorkspaceSubscription(for: subID)
        }
        return stream
    }

    private func removeWorkspaceSubscriber(_ id: UUID) {
        workspaceSubscribers.removeValue(forKey: id)
    }

    private func ensureWorkspaceSubscription(for subID: UUID) async {
        guard let snapshot: MobileWorkspaceSnapshot = try? await call(
            method: SanttyDaemonMethod.workspaceSubscribe,
            params: nil,
            timeout: .seconds(10)
        ) else { return }
        isSubscribedToWorkspaces = true
        workspaceSubscribers[subID]?.yield(snapshot)
    }

    // MARK: - Mobile Endpoint Discovery & Gateway Management RPCs

    public func mobileEndpoints() async throws -> MobileHostEndpointsResult {
        try await call(method: SanttyDaemonMethod.mobileEndpoints, params: nil, timeout: .seconds(8))
    }

    public func mobileStatus() async throws -> MobileServerStatus {
        try await call(method: SanttyDaemonMethod.mobileStatus, params: nil, timeout: .seconds(10))
    }

    public func mobileConfigure(_ params: MobileServerConfigureParams) async throws -> MobileServerStatus {
        let encoded = try SanttyDaemonWireCodec.encodeValue(params)
        return try await call(method: SanttyDaemonMethod.mobileConfigure, params: encoded, timeout: .seconds(10))
    }

    public func mobileCreatePairing() async throws -> MobilePairCreateResult {
        try await call(method: SanttyDaemonMethod.mobilePairCreate, params: nil, timeout: .seconds(10))
    }

    public func mobileRevokeDevice(deviceID: String) async throws -> MobileServerStatus {
        let encoded = try SanttyDaemonWireCodec.encodeValue(MobileRevokeDeviceParams(deviceID: deviceID))
        return try await call(method: SanttyDaemonMethod.mobileDeviceRevoke, params: encoded, timeout: .seconds(10))
    }
}
