import Foundation

/// In-process implementation of `AgentSessionService` backed directly by `AgentRuntimeManager`.
/// Used in unit tests (with mock adapters) and as a zero-daemon fallback when needed.
public final class InProcessAgentSessionService: AgentSessionService, Sendable {
    public let manager: AgentRuntimeManager

    public init(manager: AgentRuntimeManager) {
        self.manager = manager
    }

    public convenience init(
        threadStore: AgentThreadStore = .shared,
        adapterFactory: @escaping AgentRuntimeSession.AdapterFactory = { $0.makeLocalAdapter() }
    ) {
        self.init(manager: AgentRuntimeManager(
            threadStore: threadStore,
            isInProcess: true,
            socketPath: nil,
            adapterFactory: adapterFactory
        ))
    }

    public func daemonInfo() async throws -> AgentDaemonInfo {
        await manager.daemonInfo()
    }

    public func listThreads(
        workingDirectory: String?,
        includeAllDirectories: Bool,
        query: String
    ) async throws -> [AgentThreadSummary] {
        await manager.listThreads(
            workingDirectory: workingDirectory,
            includeAllDirectories: includeAllDirectories,
            query: query
        )
    }

    public func loadThread(id: UUID) async throws -> PersistedAgentThread? {
        await manager.loadThread(id: id)
    }

    public func saveThread(_ thread: PersistedAgentThread) async throws {
        try await manager.saveThread(thread)
    }

    public func deleteThread(id: UUID) async throws {
        try await manager.deleteThread(id: id)
    }

    public func togglePinThread(id: UUID) async throws {
        try await manager.togglePinThread(id: id)
    }

    public func archiveImage(at url: URL) async throws -> URL? {
        await manager.archiveImage(at: url)
    }

    public func listRuntimeSessions() async throws -> [AgentRuntimeSessionSummary] {
        await manager.listRuntimeSessions()
    }

    public func subscribeRuntimeSessions() async -> AsyncStream<[AgentRuntimeSessionSummary]> {
        await manager.subscribeRuntimeSessions()
    }

    public func ensureSession(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse {
        try await manager.ensureSession(request)
    }

    public func subscribeSession(
        threadID: UUID,
        epoch: UInt64?,
        afterSeq: UInt64?
    ) async throws -> AgentSessionSubscription {
        try await manager.subscribeSession(threadID: threadID, epoch: epoch, afterSeq: afterSeq)
    }

    public func sendTurn(_ request: AgentSessionSendTurnRequest) async throws {
        try await manager.sendTurn(request)
    }

    public func cancelTurn(threadID: UUID) async throws {
        try await manager.cancelTurn(threadID: threadID)
    }

    public func respondToApproval(
        threadID: UUID,
        requestID: String,
        decision: AgentApprovalDecision
    ) async throws -> AgentInteractionRespondStatus {
        try await manager.respondToApproval(threadID: threadID, requestID: requestID, decision: decision)
    }

    public func respondToQuestion(
        threadID: UUID,
        requestID: String,
        resolution: AgentQuestionResolution
    ) async throws -> AgentInteractionRespondStatus {
        try await manager.respondToQuestion(threadID: threadID, requestID: requestID, resolution: resolution)
    }

    public func setModel(threadID: UUID, modelID: String, reasoningEffort: String?) async throws {
        try await manager.setModel(threadID: threadID, modelID: modelID, reasoningEffort: reasoningEffort)
    }

    public func setPermissionMode(threadID: UUID, mode: NativeAgentPermissionMode) async throws {
        try await manager.setPermissionMode(threadID: threadID, mode: mode)
    }

    public func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse {
        try await manager.switchProvider(request)
    }

    public func stopSession(threadID: UUID) async throws {
        await manager.stopSession(threadID: threadID)
    }
}
