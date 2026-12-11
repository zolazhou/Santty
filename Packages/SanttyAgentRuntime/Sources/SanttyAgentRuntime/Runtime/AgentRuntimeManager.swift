import Foundation

/// Central actor owning all live `AgentRuntimeSession`s, the sole `AgentThreadStore`
/// SQLite instance, idle session reaping, draining support, and global session list broadcasts.
public actor AgentRuntimeManager {
    public static let protocolVersion = 1
    public static let binaryVersion = "1.3.0"

    public let daemonID: String
    public let threadStore: AgentThreadStore
    public let isInProcess: Bool
    public let socketPath: String?

    private let adapterFactory: AgentRuntimeSession.AdapterFactory
    private let idleTimeout: Duration
    private var sessions: [UUID: AgentRuntimeSession] = [:]
    private var cachedSummaries: [UUID: AgentRuntimeSessionSummary] = [:]
    private var summarySubscribers: [UUID: AsyncStream<[AgentRuntimeSessionSummary]>.Continuation] = [:]
    private var sweeperTask: Task<Void, Never>?
    private var isDraining = false
    private var onDrainReady: (@Sendable () async -> Void)?

    public init(
        daemonID: String = UUID().uuidString,
        threadStore: AgentThreadStore = .shared,
        isInProcess: Bool = false,
        socketPath: String? = nil,
        idleTimeout: Duration = .seconds(30 * 60),
        adapterFactory: @escaping AgentRuntimeSession.AdapterFactory = { $0.makeLocalAdapter() }
    ) {
        self.daemonID = daemonID
        self.threadStore = threadStore
        self.isInProcess = isInProcess
        self.socketPath = socketPath
        self.idleTimeout = idleTimeout
        self.adapterFactory = adapterFactory
    }

    public func startMaintenanceLoops() {
        guard sweeperTask == nil else { return }
        let interval = idleTimeout
        sweeperTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                await self?.sweepIdleSessions(olderThan: interval)
            }
        }
    }

    public func stopMaintenanceLoops() {
        sweeperTask?.cancel()
        sweeperTask = nil
    }

    // MARK: - Daemon Info & Draining

    public func daemonInfo() async -> AgentDaemonInfo {
        var runningTurns = 0
        for session in sessions.values {
            if await session.isRunningTurn {
                runningTurns += 1
            }
        }
        return AgentDaemonInfo(
            daemonID: daemonID,
            protocolVersion: Self.protocolVersion,
            binaryVersion: Self.binaryVersion,
            pid: ProcessInfo.processInfo.processIdentifier,
            socketPath: socketPath,
            isInProcess: isInProcess,
            activeSessionCount: sessions.count,
            runningTurnCount: runningTurns,
            isDraining: isDraining
        )
    }

    public func beginDraining(onReady: (@Sendable () async -> Void)? = nil) async -> Bool {
        isDraining = true
        if let onReady {
            onDrainReady = onReady
        }
        return await checkDrainCompletion()
    }

    @discardableResult
    private func checkDrainCompletion() async -> Bool {
        guard isDraining else { return false }
        for session in sessions.values {
            if await session.isRunningTurn {
                return false
            }
            let summary = await session.currentSummary()
            if summary.subscriberCount > 0 {
                return false
            }
        }
        let callback = onDrainReady
        onDrainReady = nil
        if let callback {
            await callback()
        }
        return true
    }

    // MARK: - Thread Persistence (Single Authority)

    public func listThreads(
        workingDirectory: String? = nil,
        includeAllDirectories: Bool = false,
        query: String = ""
    ) async -> [AgentThreadSummary] {
        await threadStore.listSummaries(
            workingDirectory: workingDirectory,
            includeAllDirectories: includeAllDirectories,
            query: query
        )
    }

    public func loadThread(id: UUID) async -> PersistedAgentThread? {
        await threadStore.loadThread(id: id)
    }

    public func saveThread(_ thread: PersistedAgentThread) async throws {
        try await threadStore.saveThread(thread)
    }

    public func deleteThread(id: UUID) async throws {
        await stopSession(threadID: id)
        try await threadStore.deleteThread(id: id)
    }

    public func togglePinThread(id: UUID) async throws {
        try await threadStore.togglePin(id: id)
    }

    public func archiveImage(at url: URL) -> URL? {
        threadStore.imageAttachmentStore.archiveImage(at: url)
    }

    // MARK: - Runtime Sessions

    public func listRuntimeSessions() async -> [AgentRuntimeSessionSummary] {
        var result: [AgentRuntimeSessionSummary] = []
        result.reserveCapacity(sessions.count)
        for (id, session) in sessions {
            let summary = await session.currentSummary()
            cachedSummaries[id] = summary
            result.append(summary)
        }
        return Self.sortedSummaries(result)
    }

    public func subscribeRuntimeSessions() async -> AsyncStream<[AgentRuntimeSessionSummary]> {
        let subID = UUID()
        let (stream, continuation) = AsyncStream<[AgentRuntimeSessionSummary]>.makeStream(
            bufferingPolicy: .bufferingNewest(8)
        )
        summarySubscribers[subID] = continuation
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.removeSummarySubscriber(subID) }
        }
        let initial = await listRuntimeSessions()
        continuation.yield(initial)
        return stream
    }

    private func removeSummarySubscriber(_ id: UUID) {
        summarySubscribers.removeValue(forKey: id)
    }

    public func ensureSession(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse {
        let session = sessionOrCreate(
            threadID: request.threadID,
            launchSpec: request.launchSpec,
            workingDirectory: request.workingDirectory,
            permissionMode: request.permissionMode
        )
        let response = try await session.ensureConnected(request)
        let summary = await session.currentSummary()
        cachedSummaries[request.threadID] = summary
        broadcastSummaries()
        return response
    }

    public func subscribeSession(
        threadID: UUID,
        epoch: UInt64?,
        afterSeq: UInt64?
    ) async throws -> AgentSessionSubscription {
        guard let session = sessions[threadID] else {
            throw AgentTransportError("No active session for thread \(threadID.uuidString)", kind: .closed)
        }
        return await session.subscribe(epoch: epoch, afterSeq: afterSeq)
    }

    public func sendTurn(_ request: AgentSessionSendTurnRequest) async throws {
        guard let session = sessions[request.threadID] else {
            throw AgentTransportError("Session is not active for thread \(request.threadID.uuidString)", kind: .closed)
        }
        try await session.sendTurn(request)
    }

    public func cancelTurn(threadID: UUID) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.cancelTurn()
    }

    public func respondToApproval(
        threadID: UUID,
        requestID: String,
        decision: AgentApprovalDecision
    ) async throws -> AgentInteractionRespondStatus {
        guard let session = sessions[threadID] else { return .notFound }
        return try await session.respondToApproval(requestID: requestID, decision: decision)
    }

    public func respondToQuestion(
        threadID: UUID,
        requestID: String,
        resolution: AgentQuestionResolution
    ) async throws -> AgentInteractionRespondStatus {
        guard let session = sessions[threadID] else { return .notFound }
        return try await session.respondToQuestion(requestID: requestID, resolution: resolution)
    }

    public func setModel(threadID: UUID, modelID: String, reasoningEffort: String?) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.setModel(modelID: modelID, reasoningEffort: reasoningEffort)
    }

    public func setPermissionMode(threadID: UUID, mode: NativeAgentPermissionMode) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.setPermissionMode(mode)
    }

    public func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse {
        let session = sessionOrCreate(
            threadID: request.threadID,
            launchSpec: request.launchSpec,
            workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            permissionMode: request.permissionMode ?? .ask
        )
        let response = try await session.switchProvider(request)
        cachedSummaries[request.threadID] = await session.currentSummary()
        broadcastSummaries()
        return response
    }

    public func stopSession(threadID: UUID) async {
        guard let session = sessions.removeValue(forKey: threadID) else { return }
        cachedSummaries.removeValue(forKey: threadID)
        await session.stop()
        broadcastSummaries()
        _ = await checkDrainCompletion()
    }

    public func stopAllSessions() async {
        stopMaintenanceLoops()
        let all = Array(sessions.values)
        sessions.removeAll()
        cachedSummaries.removeAll()
        for session in all {
            await session.stop()
        }
        broadcastSummaries()
    }

    // MARK: - Internal Helpers

    private func sessionOrCreate(
        threadID: UUID,
        launchSpec: AgentProviderLaunchSpec,
        workingDirectory: String,
        permissionMode: NativeAgentPermissionMode
    ) -> AgentRuntimeSession {
        if let existing = sessions[threadID] {
            return existing
        }
        let session = AgentRuntimeSession(
            threadID: threadID,
            launchSpec: launchSpec,
            workingDirectory: workingDirectory,
            permissionMode: permissionMode,
            threadStore: threadStore,
            adapterFactory: adapterFactory,
            onSummaryChange: { [weak self] summary in
                await self?.handleSessionSummaryChange(summary)
            }
        )
        sessions[threadID] = session
        return session
    }

    private func handleSessionSummaryChange(_ summary: AgentRuntimeSessionSummary) async {
        guard sessions[summary.threadID] != nil else { return }
        cachedSummaries[summary.threadID] = summary
        broadcastSummaries()
        if isDraining {
            _ = await checkDrainCompletion()
        }
    }

    private func broadcastSummaries() {
        let sorted = Self.sortedSummaries(Array(cachedSummaries.values))
        for cont in summarySubscribers.values {
            cont.yield(sorted)
        }
    }

    private func sweepIdleSessions(olderThan timeout: Duration) async {
        let (seconds, attoseconds) = timeout.components
        let interval = Double(seconds) + Double(attoseconds) / 1e18
        let cutoff = Date().addingTimeInterval(-max(1, interval))
        var toStop: [UUID] = []
        for (id, session) in sessions {
            if await session.isIdleForSweep(olderThan: cutoff) {
                toStop.append(id)
            }
        }
        for id in toStop {
            await stopSession(threadID: id)
        }
        if isDraining {
            _ = await checkDrainCompletion()
        }
    }

    private static func sortedSummaries(_ list: [AgentRuntimeSessionSummary]) -> [AgentRuntimeSessionSummary] {
        list.sorted { lhs, rhs in
            let lhsAttention = lhs.hasPendingApproval || lhs.hasPendingQuestion
            let rhsAttention = rhs.hasPendingApproval || rhs.hasPendingQuestion
            if lhsAttention != rhsAttention { return lhsAttention }
            if lhs.isBusy != rhs.isBusy { return lhs.isBusy }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.threadID.uuidString < rhs.threadID.uuidString
        }
    }
}
