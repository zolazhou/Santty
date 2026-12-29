import Foundation

public struct AgentDaemonInfo: Codable, Sendable, Equatable {
    public let daemonID: String
    public let hostID: String?
    public let protocolVersion: Int
    public let binaryVersion: String
    public let pid: Int32
    public let socketPath: String?
    public let isInProcess: Bool
    public let activeSessionCount: Int
    public let runningTurnCount: Int
    public let isDraining: Bool

    public init(
        daemonID: String,
        hostID: String? = nil,
        protocolVersion: Int,
        binaryVersion: String,
        pid: Int32,
        socketPath: String?,
        isInProcess: Bool,
        activeSessionCount: Int,
        runningTurnCount: Int,
        isDraining: Bool
    ) {
        self.daemonID = daemonID
        self.hostID = hostID
        self.protocolVersion = protocolVersion
        self.binaryVersion = binaryVersion
        self.pid = pid
        self.socketPath = socketPath
        self.isInProcess = isInProcess
        self.activeSessionCount = activeSessionCount
        self.runningTurnCount = runningTurnCount
        self.isDraining = isDraining
    }
}

public struct AgentSessionEventEnvelope: Codable, Sendable, Equatable {
    public let threadID: UUID
    public let epoch: UInt64
    public let seq: UInt64
    public let event: AgentSessionEvent

    public init(threadID: UUID, epoch: UInt64, seq: UInt64, event: AgentSessionEvent) {
        self.threadID = threadID
        self.epoch = epoch
        self.seq = seq
        self.event = event
    }
}

public struct MobileAgentPaneTarget: Codable, Sendable, Hashable {
    public let anchorPaneID: UUID
    public let newPaneID: UUID

    public init(anchorPaneID: UUID, newPaneID: UUID = UUID()) {
        self.anchorPaneID = anchorPaneID
        self.newPaneID = newPaneID
    }
}

public struct AgentSessionEnsureRequest: Codable, Sendable, Equatable {
    public let threadID: UUID
    public let mobilePaneTarget: MobileAgentPaneTarget?
    public let launchSpec: AgentProviderLaunchSpec
    public let workingDirectory: String
    public let resumeSessionID: String?
    public let modelID: String?
    public let reasoningEffort: String?
    public let permissionMode: NativeAgentPermissionMode
    /// Optional client-provided persisted state for brand-new or pre-populated threads.
    public let initialThread: PersistedAgentThread?

    public init(
        threadID: UUID,
        launchSpec: AgentProviderLaunchSpec,
        workingDirectory: String,
        resumeSessionID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: NativeAgentPermissionMode = .ask,
        initialThread: PersistedAgentThread? = nil,
        mobilePaneTarget: MobileAgentPaneTarget? = nil
    ) {
        self.threadID = threadID
        self.mobilePaneTarget = mobilePaneTarget
        self.launchSpec = launchSpec
        self.workingDirectory = workingDirectory
        self.resumeSessionID = resumeSessionID
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.permissionMode = launchSpec.providerID == .hermes && permissionMode != .autoEdit ? .ask : permissionMode
        self.initialThread = initialThread
    }
}

public struct AgentSessionEnsureResponse: Codable, Sendable, Equatable {
    public let threadID: UUID
    public let epoch: UInt64
    public let latestSeq: UInt64
    public let snapshot: AgentThreadCoreState

    public init(threadID: UUID, epoch: UInt64, latestSeq: UInt64, snapshot: AgentThreadCoreState) {
        self.threadID = threadID
        self.epoch = epoch
        self.latestSeq = latestSeq
        self.snapshot = snapshot
    }
}

public struct AgentSessionSubscribePayload: Codable, Sendable, Equatable {
    public let threadID: UUID
    public let epoch: UInt64
    public let latestSeq: UInt64
    /// Non-nil when the client needs a full state resync (first attach, epoch change, or cursor gap).
    public let snapshot: AgentThreadCoreState?
    /// Ordered missed events strictly after the client's `afterSeq` when incremental catch-up succeeds.
    public let replayedEvents: [AgentSessionEventEnvelope]

    public init(
        threadID: UUID,
        epoch: UInt64,
        latestSeq: UInt64,
        snapshot: AgentThreadCoreState?,
        replayedEvents: [AgentSessionEventEnvelope]
    ) {
        self.threadID = threadID
        self.epoch = epoch
        self.latestSeq = latestSeq
        self.snapshot = snapshot
        self.replayedEvents = replayedEvents
    }
}

public struct AgentSessionSubscription: Sendable {
    public let initial: AgentSessionSubscribePayload
    public let events: AsyncStream<AgentSessionEventEnvelope>
    public let resyncs: AsyncStream<AgentSessionSubscribePayload>
    private let onUnsubscribe: @Sendable () async -> Void

    public init(
        initial: AgentSessionSubscribePayload,
        events: AsyncStream<AgentSessionEventEnvelope>,
        resyncs: AsyncStream<AgentSessionSubscribePayload> = AsyncStream { $0.finish() },
        onUnsubscribe: @escaping @Sendable () async -> Void
    ) {
        self.initial = initial
        self.events = events
        self.resyncs = resyncs
        self.onUnsubscribe = onUnsubscribe
    }

    public func unsubscribe() async {
        await onUnsubscribe()
    }
}

public struct AgentSessionSendTurnRequest: Codable, Sendable, Equatable {
    public let threadID: UUID
    public let turnID: String
    public let displayText: String
    public let wireText: String
    public let imagePaths: [String]
    public let attachments: [AgentPromptAttachment]
    public let delivery: AgentPromptDelivery

    public init(
        threadID: UUID,
        turnID: String = UUID().uuidString,
        displayText: String,
        wireText: String,
        imagePaths: [String] = [],
        attachments: [AgentPromptAttachment] = [],
        delivery: AgentPromptDelivery = .standard
    ) {
        self.threadID = threadID
        self.turnID = turnID
        self.displayText = displayText
        self.wireText = wireText
        self.imagePaths = imagePaths
        self.attachments = attachments
        self.delivery = delivery
    }
}

public struct AgentSessionSwitchProviderRequest: Codable, Sendable, Equatable {
    public let threadID: UUID
    public let launchSpec: AgentProviderLaunchSpec
    public let modelID: String?
    public let reasoningEffort: String?
    public let permissionMode: NativeAgentPermissionMode?

    public init(
        threadID: UUID,
        launchSpec: AgentProviderLaunchSpec,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: NativeAgentPermissionMode? = nil
    ) {
        self.threadID = threadID
        self.launchSpec = launchSpec
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.permissionMode = launchSpec.providerID == .hermes && permissionMode != .autoEdit ? .ask : permissionMode
    }
}

public enum AgentInteractionRespondStatus: String, Codable, Sendable, Equatable {
    case applied
    case alreadyResolved
    case notFound
}

public enum AgentRuntimeNotableKind: String, Codable, Sendable, Equatable {
    case waitingApproval
    case waitingQuestion
    case turnCompleted
    case turnFailed
}

public struct AgentRuntimeSessionNotableEvent: Codable, Sendable, Equatable {
    public let deduplicationKey: String
    public let kind: AgentRuntimeNotableKind
    public let verb: String
    public let body: String?

    public init(
        deduplicationKey: String,
        kind: AgentRuntimeNotableKind,
        verb: String,
        body: String?
    ) {
        self.deduplicationKey = deduplicationKey
        self.kind = kind
        self.verb = verb
        self.body = body
    }
}

/// Summary of an active `RuntimeSession` hosted in `santtyd` (or in-process manager),
/// used by the Agents overview panel and future mobile inbox.
public struct AgentRuntimeSessionSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID { threadID }
    public let threadID: UUID
    public let mobilePaneTarget: MobileAgentPaneTarget?
    public let providerID: NativeAgentProviderID
    public let providerDisplayName: String
    public let title: String
    public let workingDirectory: String
    public let connectionState: AgentConnectionState
    public let isBusy: Bool
    public let hasPendingApproval: Bool
    public let hasPendingQuestion: Bool
    public let statusMessage: String?
    public let lastAssistantSummary: String?
    public let lastNotableEvent: AgentRuntimeSessionNotableEvent?
    public let subscriberCount: Int
    public let epoch: UInt64
    public let latestSeq: UInt64
    public let updatedAt: Date

    public init(
        threadID: UUID,
        providerID: NativeAgentProviderID,
        providerDisplayName: String,
        title: String,
        workingDirectory: String,
        connectionState: AgentConnectionState,
        isBusy: Bool,
        hasPendingApproval: Bool,
        hasPendingQuestion: Bool,
        statusMessage: String?,
        lastAssistantSummary: String?,
        lastNotableEvent: AgentRuntimeSessionNotableEvent?,
        subscriberCount: Int,
        epoch: UInt64,
        latestSeq: UInt64,
        updatedAt: Date,
        mobilePaneTarget: MobileAgentPaneTarget? = nil
    ) {
        self.threadID = threadID
        self.mobilePaneTarget = mobilePaneTarget
        self.providerID = providerID
        self.providerDisplayName = providerDisplayName
        self.title = title
        self.workingDirectory = workingDirectory
        self.connectionState = connectionState
        self.isBusy = isBusy
        self.hasPendingApproval = hasPendingApproval
        self.hasPendingQuestion = hasPendingQuestion
        self.statusMessage = statusMessage
        self.lastAssistantSummary = lastAssistantSummary
        self.lastNotableEvent = lastNotableEvent
        self.subscriberCount = subscriberCount
        self.epoch = epoch
        self.latestSeq = latestSeq
        self.updatedAt = updatedAt
    }
}

public struct AgentUploadedAttachment: Codable, Sendable, Equatable {
    public let attachmentID: String
    public let path: String

    public init(attachmentID: String, path: String) {
        self.attachmentID = attachmentID
        self.path = path
    }
}

public struct AgentFetchedAttachment: Codable, Sendable, Equatable {
    public let attachmentID: String
    public let mimeType: String
    public let data: Data

    public init(attachmentID: String, mimeType: String, data: Data) {
        self.attachmentID = attachmentID
        self.mimeType = mimeType
        self.data = data
    }
}

public struct AgentProviderAvailability: Codable, Sendable, Equatable, Identifiable {
    public var id: NativeAgentProviderID { providerID }
    public let providerID: NativeAgentProviderID
    public let displayName: String
    public let protocolKind: NativeAgentProtocolKind
    public let executableName: String
    public let defaultArguments: [String]
    public let installed: Bool
    public let resolvedExecutablePath: String?
    public let isManagedAdapter: Bool

    public func unavailableReason(on host: String) -> String {
        let reason = "\(displayName) ('\(executableName)') is not installed on \(host)."
        return providerID == .hermes ? reason + " Install hermes-acp there and run hermes-acp --check or hermes-acp --setup." : reason
    }

    public init(
        providerID: NativeAgentProviderID,
        displayName: String,
        protocolKind: NativeAgentProtocolKind,
        executableName: String,
        defaultArguments: [String] = [],
        installed: Bool,
        resolvedExecutablePath: String? = nil,
        isManagedAdapter: Bool = false
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.protocolKind = protocolKind
        self.executableName = executableName
        self.defaultArguments = defaultArguments
        self.installed = installed
        self.resolvedExecutablePath = resolvedExecutablePath
        self.isManagedAdapter = isManagedAdapter
    }
}

public struct AgentWorkspaceFileContent: Codable, Sendable, Equatable {
    public let resolvedPath: String
    public let content: String
    public let truncated: Bool
    public let byteCount: Int
    public let isBinary: Bool

    public init(
        resolvedPath: String,
        content: String,
        truncated: Bool,
        byteCount: Int,
        isBinary: Bool = false
    ) {
        self.resolvedPath = resolvedPath
        self.content = content
        self.truncated = truncated
        self.byteCount = byteCount
        self.isBinary = isBinary
    }
}

public struct AgentNeovimOpenResult: Codable, Sendable, Equatable {
    public let opened: Bool
    public let resolvedPath: String
    public let socketPath: String?
    public let pid: Int32?
    public let matchedPreferredPID: Int32?
    public let workingDirectory: String?

    public init(
        opened: Bool,
        resolvedPath: String,
        socketPath: String? = nil,
        pid: Int32? = nil,
        matchedPreferredPID: Int32? = nil,
        workingDirectory: String? = nil
    ) {
        self.opened = opened
        self.resolvedPath = resolvedPath
        self.socketPath = socketPath
        self.pid = pid
        self.matchedPreferredPID = matchedPreferredPID
        self.workingDirectory = workingDirectory
    }
}

/// Abstract service boundary between UI panes (`AgentSessionPaneController`) and the
/// Rust daemon via `SanttyDaemonClient`.
public protocol AgentSessionService: AnyObject, Sendable {
    func daemonInfo() async throws -> AgentDaemonInfo
    func listAvailableProviders() async throws -> [AgentProviderAvailability]

    func modelCatalog() async throws -> AgentModelCatalogSnapshot
    func subscribeModelCatalog() async -> AsyncStream<AgentModelCatalogSnapshot>
    func probeProviderModels(providerID: NativeAgentProviderID) async throws -> AgentModelCatalogSnapshot
    func setModelFavorite(providerID: NativeAgentProviderID, modelID: String, isFavorite: Bool) async throws -> AgentModelCatalogSnapshot
    func updateModelCatalogCache(providerID: NativeAgentProviderID, models: [NativeAgentModelInfo]) async throws -> AgentModelCatalogSnapshot

    func listThreads(
        workingDirectory: String?,
        includeAllDirectories: Bool,
        query: String
    ) async throws -> [AgentThreadSummary]
    func loadThread(id: UUID) async throws -> PersistedAgentThread?
    func forkThread(threadID: UUID, throughTurnID: String) async throws -> AgentThreadSummary
    func saveThread(_ thread: PersistedAgentThread) async throws
    func deleteThread(id: UUID) async throws
    func togglePinThread(id: UUID) async throws
    func archiveImage(at url: URL) async throws -> URL?
    func uploadImageAttachment(data: Data, filename: String) async throws -> AgentUploadedAttachment?
    func fetchImageAttachment(pathOrID: String) async throws -> AgentFetchedAttachment?
    func listWorkspaceFiles(workingDirectory: String, query: String, limit: Int) async throws -> [String]
    func readWorkspaceFile(workingDirectory: String, path: String, maxBytes: Int) async throws -> AgentWorkspaceFileContent?
    func openFileInHostNeovim(
        workingDirectory: String,
        path: String,
        line: Int?,
        column: Int?,
        preferredPIDs: [Int32]
    ) async throws -> AgentNeovimOpenResult

    func listRuntimeSessions() async throws -> [AgentRuntimeSessionSummary]
    func subscribeRuntimeSessions() async -> AsyncStream<[AgentRuntimeSessionSummary]>

    func ensureSession(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse
    func subscribeSession(
        threadID: UUID,
        epoch: UInt64?,
        afterSeq: UInt64?
    ) async throws -> AgentSessionSubscription

    func sendTurn(_ request: AgentSessionSendTurnRequest) async throws
    func refreshSubscriptionUsage(threadID: UUID) async throws
    func cancelTurn(threadID: UUID) async throws
    func respondToApproval(
        threadID: UUID,
        requestID: String,
        decision: AgentApprovalDecision
    ) async throws -> AgentInteractionRespondStatus
    func respondToQuestion(
        threadID: UUID,
        requestID: String,
        resolution: AgentQuestionResolution
    ) async throws -> AgentInteractionRespondStatus
    func setModel(
        threadID: UUID,
        modelID: String,
        reasoningEffort: String?
    ) async throws
    func setPermissionMode(
        threadID: UUID,
        mode: NativeAgentPermissionMode
    ) async throws
    func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse
    func stopSession(threadID: UUID) async throws

    // MARK: - Git Workflow

    func gitStatus(
        workingDirectory: String,
        includeRemotePRLookup: Bool
    ) async throws -> GitWorkingTreeStatus
    func gitGenerateCommitMessage(
        _ request: GitGenerateCommitRequest
    ) async throws -> GitCommitSuggestion
    func gitRunStackedAction(
        _ request: GitRunStackedActionRequest,
        onProgress: (@Sendable (GitActionProgressEvent) -> Void)?
    ) async throws -> GitStackedActionResult
    func gitCancelAction(actionID: String) async throws
}

public extension AgentSessionService {
    func gitStatus(workingDirectory: String) async throws -> GitWorkingTreeStatus {
        try await gitStatus(workingDirectory: workingDirectory, includeRemotePRLookup: false)
    }

    func gitRunStackedAction(
        _ request: GitRunStackedActionRequest
    ) async throws -> GitStackedActionResult {
        try await gitRunStackedAction(request, onProgress: nil)
    }

    func modelCatalog() async throws -> AgentModelCatalogSnapshot {
        AgentModelCatalogSnapshot()
    }

    func subscribeModelCatalog() async -> AsyncStream<AgentModelCatalogSnapshot> {
        AsyncStream { cont in
            cont.yield(AgentModelCatalogSnapshot())
            cont.finish()
        }
    }

    func probeProviderModels(providerID: NativeAgentProviderID) async throws -> AgentModelCatalogSnapshot {
        try await modelCatalog()
    }

    func setModelFavorite(
        providerID: NativeAgentProviderID,
        modelID: String,
        isFavorite: Bool
    ) async throws -> AgentModelCatalogSnapshot {
        try await modelCatalog()
    }

    func updateModelCatalogCache(
        providerID: NativeAgentProviderID,
        models: [NativeAgentModelInfo]
    ) async throws -> AgentModelCatalogSnapshot {
        try await modelCatalog()
    }
}
