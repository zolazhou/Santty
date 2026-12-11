import Foundation

/// Production `AgentSessionService` client communicating with `santtyd` over a persistent
/// Unix Domain Socket. Supports detached auto-launch, multiplexed multi-pane subscriptions
/// on a single socket, and transparent cursor-based reconnection on disconnect.
public actor SanttyDaemonClient: AgentSessionService {
    private static let logger = AgentRuntimeLogger(category: "SanttyDaemonClient")

    public nonisolated let socketPath: String
    private let daemonExecutableProvider: @Sendable () -> String?
    private let dataDirectoryPath: String?
    private let autoLaunch: Bool

    private var connection: UnixSocketLineConnection?
    private var readerTask: Task<Void, Never>?
    private var connectTask: Task<UnixSocketLineConnection, Error>?
    private var nextRequestID: UInt64 = 0
    private var pendingRequests: [UInt64: CheckedContinuation<AgentJSONValue, Error>] = [:]

    private struct ThreadSubEntry {
        let id: UUID
        let threadID: UUID
        let eventCont: AsyncStream<AgentSessionEventEnvelope>.Continuation
        let resyncCont: AsyncStream<AgentSessionSubscribePayload>.Continuation
        var lastEpoch: UInt64
        var lastSeq: UInt64
    }

    private var threadSubscriptions: [UUID: [UUID: ThreadSubEntry]] = [:]
    private var sessionSummarySubscribers: [UUID: AsyncStream<[AgentRuntimeSessionSummary]>.Continuation] = [:]
    private var latestSummaries: [AgentRuntimeSessionSummary] = []
    private var isSubscribedToGlobalSummaries = false
    private var globalSummarySyncTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        socketPath: String = SanttyDaemonPaths.defaultSocketPath(),
        dataDirectoryPath: String? = nil,
        autoLaunch: Bool = true,
        daemonExecutableProvider: @escaping @Sendable () -> String? = SanttyDaemonClient.defaultDaemonExecutablePath
    ) {
        self.socketPath = socketPath
        self.dataDirectoryPath = dataDirectoryPath
        self.autoLaunch = autoLaunch
        self.daemonExecutableProvider = daemonExecutableProvider
    }

    public static func defaultDaemonExecutablePath() -> String? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/santtyd")
            .path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        let sibling = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("santtyd")
            .path
        if let sibling, FileManager.default.isExecutableFile(atPath: sibling) {
            return sibling
        }
        return nil
    }

    // MARK: - Connection Management

    public func disconnect() async {
        reconnectTask?.cancel()
        reconnectTask = nil
        connectTask?.cancel()
        connectTask = nil
        readerTask?.cancel()
        readerTask = nil
        let conn = connection
        connection = nil
        isSubscribedToGlobalSummaries = false
        conn?.close()
        failAllPendingRequests(AgentTransportError("Disconnected from santtyd", kind: .closed))
    }

    private func ensureConnection() async throws -> UnixSocketLineConnection {
        if let connection {
            return connection
        }
        if let connectTask {
            return try await connectTask.value
        }

        let task = Task { [weak self] () throws -> UnixSocketLineConnection in
            guard let self else {
                throw AgentTransportError("Daemon client deallocated", kind: .closed)
            }
            return try await self.establishConnection()
        }
        connectTask = task
        do {
            let conn = try await task.value
            connectTask = nil
            return conn
        } catch {
            connectTask = nil
            throw error
        }
    }

    private func establishConnection() async throws -> UnixSocketLineConnection {
        let targetSocket = socketPath
        if let fd = try? await Task.detached(operation: { try UnixSocketSupport.connectSocket(to: targetSocket) }).value {
            return try await installAndVerifyConnection(fd: fd)
        }

        guard autoLaunch else {
            throw AgentTransportError("santtyd is not running at \(socketPath)", kind: .closed)
        }
        guard let executablePath = daemonExecutableProvider(),
              FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw AgentTransportError("santtyd helper executable not found.", kind: .notInstalled)
        }

        var args = ["--socket", targetSocket]
        if let dataDirectoryPath, !dataDirectoryPath.isEmpty {
            args.append(contentsOf: ["--data-dir", dataDirectoryPath])
        }
        _ = try await Task.detached {
            try UnixSocketSupport.spawnDetached(executablePath: executablePath, arguments: args)
        }.value

        // Retry connect briefly while the newly spawned daemon binds its Unix socket.
        var lastError: Error = AgentTransportError("Timed out waiting for santtyd", kind: .timeout)
        for attempt in 0..<40 {
            if attempt > 0 {
                try await Task.sleep(for: .milliseconds(50))
            }
            do {
                let fd = try await Task.detached { try UnixSocketSupport.connectSocket(to: targetSocket) }.value
                return try await installAndVerifyConnection(fd: fd)
            } catch {
                lastError = error
            }
        }
        throw AgentTransportError(
            "Unable to connect to santtyd: \(lastError.localizedDescription)",
            kind: .launchFailed
        )
    }

    private func installAndVerifyConnection(fd: Int32) async throws -> UnixSocketLineConnection {
        let conn = UnixSocketLineConnection(fd: fd, labelPrefix: "Santty.daemon.client")
        self.connection = conn
        self.isSubscribedToGlobalSummaries = false
        readerTask?.cancel()
        readerTask = Task { [weak self] in
            for await line in conn.incomingLines {
                if Task.isCancelled { break }
                await self?.handleIncomingLine(line)
            }
            await self?.handleConnectionClosed(conn)
        }

        do {
            let hello: AgentDaemonInfo = try await callOnConnection(
                conn,
                method: SanttyDaemonMethod.daemonHello,
                params: nil,
                timeout: .seconds(5)
            )
            guard hello.protocolVersion == AgentRuntimeManager.protocolVersion else {
                throw AgentTransportError(
                    "Incompatible santtyd protocol version \(hello.protocolVersion) (expected \(AgentRuntimeManager.protocolVersion)).",
                    kind: .protocolError
                )
            }
            // If running an older compatible binary, ask it to drain gracefully when idle.
            if hello.binaryVersion != AgentRuntimeManager.binaryVersion, !hello.isDraining {
                Task { [weak self] in
                    let _: DaemonDrainResult? = try? await self?.call(
                        method: SanttyDaemonMethod.daemonDrain,
                        params: nil,
                        timeout: .seconds(5)
                    )
                }
            }
            return conn
        } catch {
            if self.connection === conn {
                self.connection = nil
                readerTask?.cancel()
                readerTask = nil
            }
            conn.close()
            throw error
        }
    }

    private func handleConnectionClosed(_ closedConn: UnixSocketLineConnection) async {
        guard connection === closedConn else { return }
        connection = nil
        isSubscribedToGlobalSummaries = false
        failAllPendingRequests(AgentTransportError("Lost connection to santtyd", kind: .closed))

        if !threadSubscriptions.isEmpty || !sessionSummarySubscribers.isEmpty {
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil else { return }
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

            // Resubscribe each active thread with its last known (epoch, seq).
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
                    guard var currentEntries = threadSubscriptions[threadID] else { continue }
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
                } catch {
                    Self.logger.error("Failed resubscribing thread \(threadID.uuidString): \(error.localizedDescription)")
                }
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - RPC Framing

    private func handleIncomingLine(_ line: Data) async {
        // Distinguish response (has "id") vs notification (has "method").
        if let response = try? decoder.decode(SanttyDaemonRPCResponse.self, from: line) {
            guard let cont = pendingRequests.removeValue(forKey: response.id) else { return }
            if let error = response.error {
                let kind = error.kind.flatMap(AgentTransportError.Kind.init(rawValue:)) ?? .remoteError
                cont.resume(throwing: AgentTransportError(error.message, kind: kind, code: error.code))
            } else {
                cont.resume(returning: response.result ?? .null)
            }
            return
        }

        if let notification = try? decoder.decode(SanttyDaemonRPCNotification.self, from: line) {
            await handleNotification(notification)
        }
    }

    private func handleNotification(_ notification: SanttyDaemonRPCNotification) async {
        switch notification.method {
        case SanttyDaemonMethod.notifySessionEvent:
            guard let envelope = try? SanttyDaemonWireCodec.decodeValue(
                AgentSessionEventEnvelope.self,
                from: notification.params
            ) else { return }
            guard var entries = threadSubscriptions[envelope.threadID] else { return }
            for (subID, var entry) in entries {
                if envelope.epoch == entry.lastEpoch, envelope.seq <= entry.lastSeq {
                    continue
                }
                entry.lastEpoch = envelope.epoch
                entry.lastSeq = envelope.seq
                entry.eventCont.yield(envelope)
                entries[subID] = entry
            }
            threadSubscriptions[envelope.threadID] = entries

        case SanttyDaemonMethod.notifySessionsUpdated:
            guard let list = try? SanttyDaemonWireCodec.decodeValue(
                [AgentRuntimeSessionSummary].self,
                from: notification.params
            ) else { return }
            latestSummaries = list
            for cont in sessionSummarySubscribers.values {
                cont.yield(list)
            }

        default:
            break
        }
    }

    private func call<T: Decodable & Sendable>(
        method: String,
        params: AgentJSONValue?,
        timeout: Duration = .seconds(30)
    ) async throws -> T {
        let conn = try await ensureConnection()
        return try await callOnConnection(conn, method: method, params: params, timeout: timeout)
    }

    private func callOnConnection<T: Decodable & Sendable>(
        _ conn: UnixSocketLineConnection,
        method: String,
        params: AgentJSONValue?,
        timeout: Duration
    ) async throws -> T {
        nextRequestID &+= 1
        let reqID = nextRequestID
        let req = SanttyDaemonRPCRequest(id: reqID, method: method, params: params)
        let data = try encoder.encode(req)

        let rawResult: AgentJSONValue = try await withCheckedThrowingContinuation { cont in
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
        return try SanttyDaemonWireCodec.decodeValue(T.self, from: rawResult)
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

    public func loadThread(id: UUID) async throws -> PersistedAgentThread? {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: id))
        let raw: AgentJSONValue = try await call(method: SanttyDaemonMethod.threadGet, params: params)
        if case .null = raw { return nil }
        return try SanttyDaemonWireCodec.decodeValue(PersistedAgentThread.self, from: raw)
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

    public func listRuntimeSessions() async throws -> [AgentRuntimeSessionSummary] {
        try await call(method: SanttyDaemonMethod.sessionList, params: nil)
    }

    public func subscribeRuntimeSessions() async -> AsyncStream<[AgentRuntimeSessionSummary]> {
        let subID = UUID()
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
        sessionSummarySubscribers.removeValue(forKey: subID)
        await syncGlobalSummarySubscription()
    }

    public func ensureSession(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse {
        let params = try SanttyDaemonWireCodec.encodeValue(request)
        return try await call(method: SanttyDaemonMethod.sessionEnsure, params: params, timeout: .seconds(45))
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
        let payload: AgentSessionSubscribePayload = try await call(
            method: SanttyDaemonMethod.sessionSubscribe,
            params: params
        )

        let entry = ThreadSubEntry(
            id: subID,
            threadID: threadID,
            eventCont: eventCont,
            resyncCont: resyncCont,
            lastEpoch: payload.epoch,
            lastSeq: payload.latestSeq
        )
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
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.sessionSetModel, params: params)
    }

    public func setPermissionMode(threadID: UUID, mode: NativeAgentPermissionMode) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonSetPermissionModeParams(
            threadID: threadID,
            mode: mode
        ))
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.sessionSetPermissionMode, params: params)
    }

    public func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse {
        let params = try SanttyDaemonWireCodec.encodeValue(request)
        return try await call(method: SanttyDaemonMethod.sessionSwitchProvider, params: params, timeout: .seconds(45))
    }

    public func stopSession(threadID: UUID) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: threadID))
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.sessionStop, params: params)
    }
}
