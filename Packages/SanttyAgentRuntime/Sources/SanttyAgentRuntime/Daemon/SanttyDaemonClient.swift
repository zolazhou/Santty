import Foundation

/// Transport backing a `SanttyDaemonClient` — either a local Unix Domain Socket
/// (with detached auto-launch) or a stdio bridge process (such as `ssh -T <host> santtyd --connect`).
public enum SanttyDaemonTransportMode: Sendable {
    case unixSocket(
        socketPath: String = SanttyDaemonPaths.defaultSocketPath(),
        dataDirectoryPath: String? = nil,
        autoLaunch: Bool = true,
        daemonExecutableProvider: @Sendable () -> String? = SanttyDaemonClient.defaultDaemonExecutablePath
    )
    case sshStdio(
        target: String,
        remoteDisplayName: String,
        remoteCommand: String? = nil,
        sshExecutablePath: String = "/usr/bin/ssh"
    )
    case customStdio(
        executablePath: String,
        arguments: [String],
        environment: [String: String]? = nil,
        displayName: String = "santtyd"
    )
}

/// Production `AgentSessionService` client communicating with `santtyd` over a persistent
/// Unix Domain Socket (local) or SSH stdio bridge (remote Linux host). Supports detached
/// auto-launch, multiplexed multi-pane subscriptions on a single stream, and transparent
/// cursor-based reconnection on disconnect.
public actor SanttyDaemonClient: AgentSessionService {
    private static let logger = AgentRuntimeLogger(category: "SanttyDaemonClient")

    public nonisolated let socketPath: String
    public nonisolated let isRemoteTransport: Bool
    private let transportMode: SanttyDaemonTransportMode
    private let autoDrainOnVersionMismatch: Bool

    private var connection: (any SanttyDaemonLineStream)?
    private var readerTask: Task<Void, Never>?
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
    private var sessionSummarySubscribers: [UUID: AsyncStream<[AgentRuntimeSessionSummary]>.Continuation] = [:]
    private var gitProgressHandlers: [String: @Sendable (GitActionProgressEvent) -> Void] = [:]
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
        autoDrainOnVersionMismatch: Bool = true,
        daemonExecutableProvider: @escaping @Sendable () -> String? = SanttyDaemonClient.defaultDaemonExecutablePath
    ) {
        self.socketPath = socketPath
        self.isRemoteTransport = false
        self.autoDrainOnVersionMismatch = autoDrainOnVersionMismatch
        self.transportMode = .unixSocket(
            socketPath: socketPath,
            dataDirectoryPath: dataDirectoryPath,
            autoLaunch: autoLaunch,
            daemonExecutableProvider: daemonExecutableProvider
        )
    }

    public init(transport: SanttyDaemonTransportMode) {
        self.transportMode = transport
        self.autoDrainOnVersionMismatch = true
        switch transport {
        case let .unixSocket(socketPath, _, _, _):
            self.socketPath = socketPath
            self.isRemoteTransport = false
        case let .sshStdio(target, _, _, _):
            self.socketPath = "ssh://\(target)/~/.santty/run/santtyd.sock"
            self.isRemoteTransport = true
        case let .customStdio(_, _, _, displayName):
            self.socketPath = "stdio://\(displayName)"
            self.isRemoteTransport = true
        }
    }

    /// POSIX `/bin/sh` snippet executed over `ssh -T` to locate and attach to `santtyd` on
    /// either Linux or macOS remote hosts (including `Santty.app` helper bundles).
    public static let defaultRemoteConnectCommand = """
        for p in \
        "$HOME/.santty/bin/santtyd" \
        "/Applications/Santty.app/Contents/Helpers/santtyd" \
        "$HOME/Applications/Santty.app/Contents/Helpers/santtyd" \
        "$HOME/.local/bin/santtyd" \
        "/opt/homebrew/bin/santtyd" \
        "/usr/local/bin/santtyd"; do \
        if [ -x "$p" ]; then exec "$p" --connect; fi; \
        done; \
        if command -v santtyd >/dev/null 2>&1; then exec santtyd --connect; fi; \
        echo 'SANTTY_DAEMON_NOT_INSTALLED' >&2; exit 127
        """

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

    private func ensureConnection() async throws -> any SanttyDaemonLineStream {
        if let connection {
            return connection
        }
        if let connectTask {
            return try await connectTask.value
        }

        let task = Task { [weak self] () throws -> any SanttyDaemonLineStream in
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

    private func establishConnection() async throws -> any SanttyDaemonLineStream {
        // Older local daemons can still own running turns and send unabridged snapshots.
        let maxLineBytes = isRemoteTransport ? SanttyDaemonWireCodec.maxResponseBytes : 256 * 1024 * 1024
        switch transportMode {
        case let .unixSocket(targetSocket, dataDirectoryPath, autoLaunch, daemonExecutableProvider):
            if let fd = try? await Task.detached(operation: { try UnixSocketSupport.connectSocket(to: targetSocket) }).value {
                let conn = UnixSocketLineConnection(fd: fd, labelPrefix: "Santty.daemon.client", maxLineBytes: maxLineBytes)
                return try await installAndVerifyConnection(conn, helloTimeout: .seconds(5), remoteLabel: nil, sshTarget: nil)
            }

            guard autoLaunch else {
                throw AgentTransportError("santtyd is not running at \(targetSocket)", kind: .closed)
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
                    let conn = UnixSocketLineConnection(fd: fd, labelPrefix: "Santty.daemon.client", maxLineBytes: maxLineBytes)
                    return try await installAndVerifyConnection(conn, helloTimeout: .seconds(5), remoteLabel: nil, sshTarget: nil)
                } catch {
                    lastError = error
                }
            }
            throw AgentTransportError(
                "Unable to connect to santtyd: \(lastError.localizedDescription)",
                kind: .launchFailed
            )

        case let .sshStdio(target, remoteDisplayName, remoteCommand, sshExecutablePath):
            let remoteShellCommand = remoteCommand ?? Self.defaultRemoteConnectCommand
            let sshArgs = [
                "-T",
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=10",
                "-o", "ServerAliveInterval=15",
                "-o", "ServerAliveCountMax=3",
                "--",
                target,
                remoteShellCommand,
            ]
            let config = StdioLineTransport.Configuration(
                executableURL: URL(fileURLWithPath: sshExecutablePath),
                arguments: sshArgs,
                workingDirectoryURL: FileManager.default.homeDirectoryForCurrentUser,
                environment: ProcessInfo.processInfo.environment,
                maxLineBytes: maxLineBytes
            )
            let conn = try ProcessStdioDaemonConnection(configuration: config)
            return try await installAndVerifyConnection(
                conn,
                helloTimeout: .seconds(15),
                remoteLabel: remoteDisplayName,
                sshTarget: target
            )

        case let .customStdio(executablePath, arguments, environment, displayName):
            let config = StdioLineTransport.Configuration(
                executableURL: URL(fileURLWithPath: executablePath),
                arguments: arguments,
                workingDirectoryURL: FileManager.default.homeDirectoryForCurrentUser,
                environment: environment ?? ProcessInfo.processInfo.environment,
                maxLineBytes: maxLineBytes
            )
            let conn = try ProcessStdioDaemonConnection(configuration: config)
            return try await installAndVerifyConnection(
                conn,
                helloTimeout: .seconds(10),
                remoteLabel: displayName,
                sshTarget: nil
            )
        }
    }

    private func installAndVerifyConnection(
        _ conn: any SanttyDaemonLineStream,
        helloTimeout: Duration,
        remoteLabel: String?,
        sshTarget: String?
    ) async throws -> any SanttyDaemonLineStream {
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
                timeout: helloTimeout
            )
            guard hello.protocolVersion == AgentRuntimeManager.protocolVersion else {
                throw AgentTransportError(
                    "Incompatible santtyd protocol version \(hello.protocolVersion) (expected \(AgentRuntimeManager.protocolVersion)).",
                    kind: .protocolError
                )
            }
            // If running an older compatible local binary, ask it to drain gracefully when idle.
            if autoDrainOnVersionMismatch, !isRemoteTransport, hello.binaryVersion != AgentRuntimeManager.binaryVersion, !hello.isDraining {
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
            let stderrText = await conn.diagnosticStderr()
            if self.connection === conn {
                self.connection = nil
                readerTask?.cancel()
                readerTask = nil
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

    private func deliverResubscribePayload(_ payload: AgentSessionSubscribePayload, for threadID: UUID) {
        guard var currentEntries = threadSubscriptions[threadID] else { return }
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

    private func handleIncomingLine(_ line: Data) async {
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
        case SanttyDaemonMethod.notifySessionEvent:
            guard let envelope = try? SanttyDaemonWireCodec.decodeValue(
                AgentSessionEventEnvelope.self,
                from: notification.params
            ) else { return }
            if case let .sessionReady(sessionID, _, _, _, _, selectedModelID, selectedReasoningEffort) = envelope.event,
               let cached = ensuredRequests[envelope.threadID] {
                ensuredRequests[envelope.threadID] = AgentSessionEnsureRequest(
                    threadID: cached.threadID,
                    launchSpec: cached.launchSpec,
                    workingDirectory: cached.workingDirectory,
                    resumeSessionID: sessionID,
                    modelID: selectedModelID ?? cached.modelID,
                    reasoningEffort: selectedReasoningEffort ?? cached.reasoningEffort,
                    permissionMode: cached.permissionMode,
                    initialThread: nil
                )
            }
            let waiting = pendingSubscriptions.keys.filter { pendingSubscriptions[$0]?.threadID == envelope.threadID }
            for id in waiting {
                pendingSubscriptions[id]?.events.append(envelope)
            }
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

        case SanttyDaemonMethod.notifyGitProgress:
            guard let event = try? SanttyDaemonWireCodec.decodeValue(
                GitActionProgressEvent.self,
                from: notification.params
            ) else { return }
            if let handler = gitProgressHandlers[event.actionID] {
                handler(event)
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
        let limit = UnixSocketSupport.maxLineBytes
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
        try await call(method: SanttyDaemonMethod.providersList, params: nil, timeout: .seconds(10))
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
        let response: AgentSessionEnsureResponse = try await call(
            method: SanttyDaemonMethod.sessionEnsure,
            params: params,
            timeout: .seconds(45)
        )
        ensuredRequests[request.threadID] = AgentSessionEnsureRequest(
            threadID: request.threadID,
            launchSpec: request.launchSpec,
            workingDirectory: request.workingDirectory,
            resumeSessionID: response.snapshot.sessionID ?? request.resumeSessionID,
            modelID: response.snapshot.selectedModelID ?? request.modelID,
            reasoningEffort: response.snapshot.selectedReasoningEffort ?? request.reasoningEffort,
            permissionMode: response.snapshot.permissionMode,
            initialThread: nil
        )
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
        let _: DaemonEmptyResult = try await call(method: SanttyDaemonMethod.sessionSetModel, params: params)
        if let cached = ensuredRequests[threadID] {
            ensuredRequests[threadID] = AgentSessionEnsureRequest(
                threadID: cached.threadID,
                launchSpec: cached.launchSpec,
                workingDirectory: cached.workingDirectory,
                resumeSessionID: cached.resumeSessionID,
                modelID: modelID,
                reasoningEffort: reasoningEffort,
                permissionMode: cached.permissionMode,
                initialThread: nil
            )
        }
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
        if let cached = ensuredRequests[request.threadID] {
            ensuredRequests[request.threadID] = AgentSessionEnsureRequest(
                threadID: cached.threadID,
                launchSpec: request.launchSpec,
                workingDirectory: cached.workingDirectory,
                resumeSessionID: response.snapshot.sessionID,
                modelID: response.snapshot.selectedModelID ?? request.modelID,
                reasoningEffort: response.snapshot.selectedReasoningEffort ?? request.reasoningEffort,
                permissionMode: response.snapshot.permissionMode,
                initialThread: nil
            )
        }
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

        if let onProgress {
            gitProgressHandlers[effectiveRequest.actionID] = onProgress
        }
        defer {
            gitProgressHandlers.removeValue(forKey: effectiveRequest.actionID)
        }

        let params = try SanttyDaemonWireCodec.encodeValue(effectiveRequest)
        return try await call(
            method: SanttyDaemonMethod.gitRunStackedAction,
            params: params,
            timeout: .seconds(660)
        )
    }

    public func gitCancelAction(actionID: String) async throws {
        let params = try SanttyDaemonWireCodec.encodeValue(DaemonGitCancelParams(actionID: actionID))
        let _: DaemonEmptyResult = try await call(
            method: SanttyDaemonMethod.gitCancelAction,
            params: params,
            timeout: .seconds(10)
        )
    }
}
