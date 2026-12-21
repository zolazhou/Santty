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
        adapterFactory: @escaping AgentRuntimeSession.AdapterFactory = { $0.makeLocalAdapter() },
        providerAvailabilityProbe: (@Sendable () async -> [AgentProviderAvailability])? = nil
    ) {
        self.init(manager: AgentRuntimeManager(
            threadStore: threadStore,
            isInProcess: true,
            socketPath: nil,
            adapterFactory: adapterFactory,
            providerAvailabilityProbe: providerAvailabilityProbe
        ))
    }

    public func daemonInfo() async throws -> AgentDaemonInfo {
        await manager.daemonInfo()
    }

    public func listAvailableProviders() async throws -> [AgentProviderAvailability] {
        await manager.listAvailableProviders()
    }

    public func modelCatalog() async throws -> AgentModelCatalogSnapshot {
        await manager.modelCatalogSnapshot()
    }

    public func subscribeModelCatalog() async -> AsyncStream<AgentModelCatalogSnapshot> {
        let (initial, stream) = await manager.subscribeModelCatalog()
        return AsyncStream { cont in
            cont.yield(initial)
            let task = Task {
                for await snap in stream {
                    if Task.isCancelled { break }
                    cont.yield(snap)
                }
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    public func probeProviderModels(providerID: NativeAgentProviderID) async throws -> AgentModelCatalogSnapshot {
        try await manager.probeProviderModels(providerID: providerID)
    }

    public func setModelFavorite(
        providerID: NativeAgentProviderID,
        modelID: String,
        isFavorite: Bool
    ) async throws -> AgentModelCatalogSnapshot {
        await manager.setModelFavorite(providerID: providerID, modelID: modelID, isFavorite: isFavorite)
    }

    public func updateModelCatalogCache(
        providerID: NativeAgentProviderID,
        models: [NativeAgentModelInfo]
    ) async throws -> AgentModelCatalogSnapshot {
        await manager.updateModelCatalogCache(providerID: providerID, models: models)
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

    public func forkThread(threadID: UUID, throughTurnID: String) async throws -> AgentThreadSummary {
        try await manager.forkThread(threadID: threadID, throughTurnID: throughTurnID)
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

    public func uploadImageAttachment(data: Data, filename: String) async throws -> AgentUploadedAttachment? {
        await manager.uploadImageAttachment(data: data, filename: filename)
    }

    public func fetchImageAttachment(pathOrID: String) async throws -> AgentFetchedAttachment? {
        await manager.fetchImageAttachment(pathOrID: pathOrID)
    }

    public func listWorkspaceFiles(workingDirectory: String, query: String, limit: Int) async throws -> [String] {
        await manager.listWorkspaceFiles(workingDirectory: workingDirectory, query: query, limit: limit)
    }

    public func readWorkspaceFile(workingDirectory: String, path: String, maxBytes: Int) async throws -> AgentWorkspaceFileContent? {
        await manager.readWorkspaceFile(workingDirectory: workingDirectory, path: path, maxBytes: maxBytes)
    }

    public func openFileInHostNeovim(
        workingDirectory: String,
        path: String,
        line: Int?,
        column: Int?,
        preferredPIDs: [Int32]
    ) async throws -> AgentNeovimOpenResult {
        await manager.openFileInHostNeovim(
            workingDirectory: workingDirectory,
            path: path,
            line: line,
            column: column,
            preferredPIDs: preferredPIDs
        )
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

    public func refreshSubscriptionUsage(threadID: UUID) async throws {
        await manager.refreshSubscriptionUsage(threadID: threadID)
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

    public func gitStatus(
        workingDirectory: String,
        includeRemotePRLookup: Bool
    ) async throws -> GitWorkingTreeStatus {
        try await manager.gitWorkflowManager.status(
            workingDirectory: workingDirectory,
            includeRemotePRLookup: includeRemotePRLookup
        )
    }

    public func gitGenerateCommitMessage(
        _ request: GitGenerateCommitRequest
    ) async throws -> GitCommitSuggestion {
        try await manager.gitWorkflowManager.generateCommitSuggestion(request)
    }

    public func gitRunStackedAction(
        _ request: GitRunStackedActionRequest,
        onProgress: (@Sendable (GitActionProgressEvent) -> Void)?
    ) async throws -> GitStackedActionResult {
        try await manager.gitWorkflowManager.runStackedAction(request, onProgress: onProgress)
    }

    public func gitCancelAction(actionID: String) async throws {
        await manager.gitWorkflowManager.cancelAction(actionID: actionID)
    }
}
