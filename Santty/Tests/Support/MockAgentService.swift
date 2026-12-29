import Foundation
import SanttyAgentClient
@testable import Santty

/// Drives UI tests with injected provider events only. Never connects to a host or launches an agent.
actor MockAgentService: AgentSessionService {
    let threadStore: AgentThreadStore
    private let socketPath: String?
    private let workspaceFileReader: (@Sendable (String, String, Int) -> AgentWorkspaceFileContent?)?
    private let adapterFactory: MockAgentSession.AdapterFactory
    private let providerAvailabilityProbe: (@Sendable () async -> [AgentProviderAvailability])?
    private var sessions: [UUID: MockAgentSession] = [:]
    private var cachedSummaries: [UUID: AgentRuntimeSessionSummary] = [:]
    private var summarySubscribers: [UUID: AsyncStream<[AgentRuntimeSessionSummary]>.Continuation] = [:]

    init(threadStore: AgentThreadStore = .shared, socketPath: String? = nil,
         workspaceFileReader: (@Sendable (String, String, Int) -> AgentWorkspaceFileContent?)? = nil,
         adapterFactory: @escaping MockAgentSession.AdapterFactory = { spec in
             MainActorAdapterProxy(providerID: spec.providerID, factory: { _ in nil })
         },
         providerAvailabilityProbe: (@Sendable () async -> [AgentProviderAvailability])? = nil) {
        self.threadStore = threadStore
        self.socketPath = socketPath
        self.workspaceFileReader = workspaceFileReader
        self.adapterFactory = adapterFactory
        self.providerAvailabilityProbe = providerAvailabilityProbe
    }

    func daemonInfo() -> AgentDaemonInfo {
        AgentDaemonInfo(daemonID: "mock", protocolVersion: SanttyDaemonVersion.protocolVersion,
                        binaryVersion: SanttyDaemonVersion.binaryVersion, pid: 1, socketPath: socketPath,
                        isInProcess: true, activeSessionCount: sessions.count, runningTurnCount: 0, isDraining: false)
    }

    func listAvailableProviders() async -> [AgentProviderAvailability] {
        await providerAvailabilityProbe?() ?? []
    }

    func listThreads(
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

    /// A read never attaches a viewer, starts an agent, or changes the replay cursor.
    func readThread(_ request: AgentThreadReadRequest) async throws -> AgentThreadReadResult {
        try request.validate()
        if let session = sessions[request.threadID] {
            let snapshot = await session.currentSnapshot()
            return try SanttyAgentClient.AgentThreadReadFormatter.response(for: snapshot, request: request)
        }
        guard let stored = await threadStore.loadThread(id: request.threadID) else {
            throw ThreadReadError.notFound
        }
        return try SanttyAgentClient.AgentThreadReadFormatter.response(for: stored, request: request)
    }

    func loadThread(id: UUID) async -> PersistedAgentThread? {
        await threadStore.loadThread(id: id)
    }

    func forkThread(threadID: UUID, throughTurnID: String) async throws -> AgentThreadSummary {
        let live = await sessions[threadID]?.currentSnapshot()
        return try await threadStore.forkThread(id: threadID, live: live, throughTurnID: throughTurnID)
    }

    func saveThread(_ thread: PersistedAgentThread) async throws {
        try await threadStore.saveThread(thread)
    }

    func deleteThread(id: UUID) async throws {
        await stopSession(threadID: id)
        try await threadStore.deleteThread(id: id)
    }

    func togglePinThread(id: UUID) async throws {
        try await threadStore.togglePin(id: id)
    }

    func archiveImage(at url: URL) -> URL? {
        threadStore.imageAttachmentStore.archiveImage(at: url)
    }

    func uploadImageAttachment(data: Data, filename: String) -> AgentUploadedAttachment? {
        guard let url = threadStore.imageAttachmentStore.archiveImageData(data, filename: filename) else {
            return nil
        }
        return AgentUploadedAttachment(attachmentID: url.lastPathComponent, path: url.path)
    }

    func fetchImageAttachment(pathOrID: String) -> AgentFetchedAttachment? {
        guard let loaded = threadStore.imageAttachmentStore.readManagedImage(pathOrID: pathOrID) else {
            return nil
        }
        return AgentFetchedAttachment(
            attachmentID: loaded.attachmentID,
            mimeType: loaded.mimeType,
            data: loaded.data
        )
    }

    func listWorkspaceFiles(workingDirectory: String, query: String, limit: Int) async throws -> [String] { [] }
    func readWorkspaceFile(workingDirectory: String, path: String, maxBytes: Int) async throws -> AgentWorkspaceFileContent? {
        workspaceFileReader?(workingDirectory, path, maxBytes)
    }
    func openFileInHostNeovim(
        workingDirectory: String,
        path: String,
        line: Int?,
        column: Int?,
        preferredPIDs: [Int32]
    ) async throws -> AgentNeovimOpenResult {
        AgentNeovimOpenResult(opened: false, resolvedPath: path)
    }
    func listRuntimeSessions() async -> [AgentRuntimeSessionSummary] {
        var result: [AgentRuntimeSessionSummary] = []
        result.reserveCapacity(sessions.count)
        for (id, session) in sessions {
            let summary = await session.currentSummary()
            cachedSummaries[id] = summary
            result.append(summary)
        }
        return Self.sortedSummaries(result)
    }

    func subscribeRuntimeSessions() async -> AsyncStream<[AgentRuntimeSessionSummary]> {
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

    func ensureSession(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse {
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

    func subscribeSession(
        threadID: UUID,
        epoch: UInt64?,
        afterSeq: UInt64?
    ) async throws -> AgentSessionSubscription {
        guard let session = sessions[threadID] else {
            throw AgentTransportError("No active session for thread \(threadID.uuidString)", kind: .closed)
        }
        return await session.subscribe(epoch: epoch, afterSeq: afterSeq)
    }

    func sendTurn(_ request: AgentSessionSendTurnRequest) async throws {
        guard let session = sessions[request.threadID] else {
            throw AgentTransportError("Session is not active for thread \(request.threadID.uuidString)", kind: .closed)
        }
        try await session.sendTurn(request)
    }

    func refreshSubscriptionUsage(threadID: UUID) async {
        await sessions[threadID]?.refreshSubscriptionUsage()
    }

    func cancelTurn(threadID: UUID) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.cancelTurn()
    }

    func respondToApproval(
        threadID: UUID,
        requestID: String,
        decision: AgentApprovalDecision
    ) async throws -> AgentInteractionRespondStatus {
        guard let session = sessions[threadID] else { return .notFound }
        return try await session.respondToApproval(requestID: requestID, decision: decision)
    }

    func respondToQuestion(
        threadID: UUID,
        requestID: String,
        resolution: AgentQuestionResolution
    ) async throws -> AgentInteractionRespondStatus {
        guard let session = sessions[threadID] else { return .notFound }
        return try await session.respondToQuestion(requestID: requestID, resolution: resolution)
    }

    func setModel(threadID: UUID, modelID: String, reasoningEffort: String?) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.setModel(modelID: modelID, reasoningEffort: reasoningEffort)
    }

    func setPermissionMode(threadID: UUID, mode: NativeAgentPermissionMode) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.setPermissionMode(mode)
    }

    func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse {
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

    func stopSession(threadID: UUID) async {
        guard let session = sessions.removeValue(forKey: threadID) else { return }
        cachedSummaries.removeValue(forKey: threadID)
        await session.stop()
        broadcastSummaries()
    }

    private func sessionOrCreate(
        threadID: UUID,
        launchSpec: AgentProviderLaunchSpec,
        workingDirectory: String,
        permissionMode: NativeAgentPermissionMode
    ) -> MockAgentSession {
        if let existing = sessions[threadID] {
            return existing
        }
        let session = MockAgentSession(
            threadID: threadID,
            launchSpec: launchSpec,
            workingDirectory: workingDirectory,
            permissionMode: permissionMode,
            threadStore: threadStore,
            daemonSocketPath: socketPath,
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
    }

    private func broadcastSummaries() {
        let sorted = Self.sortedSummaries(Array(cachedSummaries.values))
        for cont in summarySubscribers.values {
            cont.yield(sorted)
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
    func gitStatus(workingDirectory: String, includeRemotePRLookup: Bool) async throws -> GitWorkingTreeStatus { throw CocoaError(.featureUnsupported) }
    func gitGenerateCommitMessage(_ request: GitGenerateCommitRequest) async throws -> GitCommitSuggestion { throw CocoaError(.featureUnsupported) }
    func gitRunStackedAction(
        _ request: GitRunStackedActionRequest,
        onProgress: (@Sendable (GitActionProgressEvent) -> Void)?
    ) async throws -> GitStackedActionResult { throw CocoaError(.featureUnsupported) }
    func gitCancelAction(actionID: String) async throws {}
}
