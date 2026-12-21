import Foundation

/// Actor owning one live NativeAgent session inside `santtyd` (or `InProcessAgentSessionService`).
/// Hosts the backend `AgentProviderAdapter`, pure `AgentThreadCoreState` reducer, ordered `seq`
/// event log, pending approval/question arbitration, git diff tracking, and multi-subscriber fan-out.
public actor AgentRuntimeSession {
    public typealias AdapterFactory = @Sendable (AgentProviderLaunchSpec) -> any AgentProviderAdapter
    public typealias SummaryChangeHandler = @Sendable (AgentRuntimeSessionSummary) async -> Void
    public typealias ModelsDiscoveredHandler = @Sendable (NativeAgentProviderID, [NativeAgentModelInfo]) async -> Void

    private static let maxInMemoryRingEvents = 4_096

    public let threadID: UUID
    private let threadStore: AgentThreadStore
    private let adapterFactory: AdapterFactory
    private let onSummaryChange: SummaryChangeHandler
    private let onModelsDiscovered: ModelsDiscoveredHandler?

    private var core: AgentThreadCoreState
    private var launchSpec: AgentProviderLaunchSpec
    private var adapter: (any AgentProviderAdapter)?
    private var eventTask: Task<Void, Never>?
    private var connectTask: Task<AgentSessionEnsureResponse, Error>?
    private var promptTask: Task<Void, Never>?
    private var activePromptTurnID: String?
    private var gitSummaryTasks: [String: Task<Void, Never>] = [:]
    private var gitBaselines: [String: AgentTurnGitTracker.Baseline] = [:]

    private var epoch: UInt64 = 1
    private var seq: UInt64 = 0
    private var ring: [AgentSessionEventEnvelope] = []
    private var subscribers: [UUID: AsyncStream<AgentSessionEventEnvelope>.Continuation] = [:]
    private var submittedTurnIDs: Set<String> = []
    private var resolvedApprovalIDs: Set<String> = []
    private var resolvedQuestionIDs: Set<String> = []
    private var lastNotableEvent: AgentRuntimeSessionNotableEvent?
    private var lastActivityAt: Date = Date()
    private var isStopped = false
    private let daemonSocketPath: String?

    public init(
        threadID: UUID,
        launchSpec: AgentProviderLaunchSpec,
        workingDirectory: String,
        permissionMode: NativeAgentPermissionMode,
        threadStore: AgentThreadStore,
        daemonSocketPath: String? = nil,
        adapterFactory: @escaping AdapterFactory,
        onSummaryChange: @escaping SummaryChangeHandler,
        onModelsDiscovered: ModelsDiscoveredHandler? = nil
    ) {
        self.threadID = threadID
        self.launchSpec = launchSpec
        self.threadStore = threadStore
        self.daemonSocketPath = daemonSocketPath
        self.adapterFactory = adapterFactory
        self.onSummaryChange = onSummaryChange
        self.onModelsDiscovered = onModelsDiscovered
        self.core = AgentThreadCoreState(
            threadID: threadID,
            providerID: launchSpec.providerID,
            workingDirectory: workingDirectory,
            permissionMode: permissionMode
        )
    }

    // MARK: - Queries

    public func currentSnapshot() -> AgentThreadCoreState {
        core
    }

    public func currentCursor() -> (epoch: UInt64, latestSeq: UInt64) {
        (epoch, seq)
    }

    public func currentSummary() -> AgentRuntimeSessionSummary {
        let statusMessage: String? = {
            if let approval = core.pendingApprovals.first {
                let title = approval.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return title.isEmpty ? "Approval required" : "Approval required: \(title)"
            }
            if let question = core.pendingQuestions.first {
                let prompt = (question.questions.first?.prompt ?? question.title ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return prompt.isEmpty ? "Waiting for your answer" : prompt
            }
            if let lastTurn = core.turns.last {
                switch lastTurn.status {
                case .running:
                    if let tool = lastTurn.items.reversed().compactMap({ item -> AgentToolCallSnapshot? in
                        if case let .toolCall(call) = item, call.status == .inProgress || call.status == .pending {
                            return call
                        }
                        return nil
                    }).first {
                        return tool.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return "Working…"
                case .waitingApproval:
                    return "Waiting for your response"
                case let .failed(message):
                    return message
                case .completed:
                    return core.lastAssistantSummary
                }
            }
            switch core.connectionState {
            case .connecting:
                return "Connecting…"
            case let .failed(message):
                return message
            default:
                return nil
            }
        }()

        let folder = URL(fileURLWithPath: core.workingDirectory).lastPathComponent
        let fallbackTitle = folder.isEmpty ? launchSpec.displayName : "\(launchSpec.displayName) · \(folder)"

        return AgentRuntimeSessionSummary(
            threadID: threadID,
            providerID: core.providerID,
            providerDisplayName: launchSpec.displayName,
            title: core.conversationTitle ?? fallbackTitle,
            workingDirectory: core.workingDirectory,
            connectionState: core.connectionState,
            isBusy: core.isBusy,
            hasPendingApproval: !core.pendingApprovals.isEmpty,
            hasPendingQuestion: !core.pendingQuestions.isEmpty,
            statusMessage: statusMessage,
            lastAssistantSummary: core.lastAssistantSummary,
            lastNotableEvent: lastNotableEvent,
            subscriberCount: subscribers.count,
            epoch: epoch,
            latestSeq: seq,
            updatedAt: core.updatedAt
        )
    }

    public func isIdleForSweep(olderThan cutoff: Date) -> Bool {
        guard !isStopped else { return true }
        guard subscribers.isEmpty else { return false }
        guard !core.isBusy, core.pendingApprovals.isEmpty, core.pendingQuestions.isEmpty else {
            return false
        }
        return lastActivityAt < cutoff
    }

    public var isRunningTurn: Bool {
        core.isBusy || !core.pendingApprovals.isEmpty || !core.pendingQuestions.isEmpty
    }

    // MARK: - Lifecycle

    public func ensureConnected(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse {
        isStopped = false
        lastActivityAt = Date()
        launchSpec = request.launchSpec

        if let existingTask = connectTask {
            return try await existingTask.value
        }

        if adapter != nil, case .ready = core.connectionState, core.providerID == request.launchSpec.providerID {
            return AgentSessionEnsureResponse(
                threadID: threadID,
                epoch: epoch,
                latestSeq: seq,
                snapshot: core
            )
        }

        let task = Task { [weak self] () throws -> AgentSessionEnsureResponse in
            guard let self else {
                throw AgentTransportError("Session runtime deallocated", kind: .closed)
            }
            return try await self.performConnect(request)
        }
        connectTask = task
        do {
            let response = try await task.value
            connectTask = nil
            return response
        } catch {
            connectTask = nil
            throw error
        }
    }

    private func performConnect(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse {
        // Hydrate from persisted store (or initial thread) on first connect if we have no turns yet.
        if core.turns.isEmpty {
            if let persisted = await threadStore.loadThread(id: threadID) {
                core.restore(from: persisted)
                if core.providerID != request.launchSpec.providerID {
                    _ = core.prepareProviderSwitch(to: request.launchSpec.providerID)
                }
            } else if let initial = request.initialThread, initial.summary.id == threadID {
                core.restore(from: initial)
                if core.providerID != request.launchSpec.providerID {
                    _ = core.prepareProviderSwitch(to: request.launchSpec.providerID)
                }
            } else {
                core.workingDirectory = AgentRuntimeManager.resolveDaemonWorkingDirectory(request.workingDirectory)
                core.providerID = request.launchSpec.providerID
                _ = core.updatePermissionMode(request.permissionMode)
            }
        } else if core.providerID != request.launchSpec.providerID {
            _ = core.prepareProviderSwitch(to: request.launchSpec.providerID)
        }
        core.workingDirectory = AgentRuntimeManager.resolveDaemonWorkingDirectory(core.workingDirectory)

        // Bump epoch if we previously had an adapter or events in an earlier epoch.
        if adapter != nil || seq > 0 {
            await teardownAdapterOnly()
            epoch &+= 1
            seq = 0
            ring.removeAll(keepingCapacity: true)
        }

        let resumeID = core.resumableNativeSessionID(for: core.providerID) ?? request.resumeSessionID
        let requestedModel = request.modelID ?? core.selectedModelID
        let requestedEffort = request.reasoningEffort ?? core.selectedReasoningEffort
        let effectivePermission = request.permissionMode
        _ = core.updatePermissionMode(effectivePermission)

        var resolvedSpec = AgentRuntimeManager
            .resolvingHostManagedAdapter(for: request.launchSpec)
            .mergingExtraEnvironment(["SANTTY_THREAD_ID": threadID.uuidString], overwrite: false)
        if let daemonSocketPath {
            resolvedSpec = resolvedSpec.mergingExtraEnvironment([SanttyDaemonPaths.socketEnvVar: daemonSocketPath])
        }
        let nextAdapter = adapterFactory(resolvedSpec)
        self.adapter = nextAdapter
        core.markConnecting()
        await notifySummaryChanged()

        eventTask = Task { [weak self] in
            guard let self else { return }
            for await event in nextAdapter.events {
                if Task.isCancelled { break }
                await self.handleAdapterEvent(event)
            }
        }

        do {
            let startResult = try await nextAdapter.startSession(AgentSessionStartRequest(
                workingDirectory: core.workingDirectory,
                resumeSessionID: resumeID,
                suppressHistoryReplay: !core.turns.isEmpty,
                modelID: requestedModel,
                reasoningEffort: requestedEffort,
                permissionMode: core.permissionMode
            ))

            if startResult.didFallbackToNewSession, !core.turns.isEmpty {
                _ = core.markNeedsHandoff(from: core.pendingHandoff?.fromProvider ?? core.providerID)
            }
            if let modelID = startResult.selectedModelID {
                core.updateModelSelection(
                    modelID: modelID,
                    reasoningEffort: startResult.selectedReasoningEffort ?? core.selectedReasoningEffort
                )
            }
            // Finalize any synthetic replay turn produced during session/load before marking ready.
            if let lastTurn = core.turns.last,
               lastTurn.status.isActive,
               lastTurn.userText.isEmpty,
               lastTurn.userImages.isEmpty
            {
                await recordAndBroadcast(.turnCompleted(turnID: lastTurn.id, stopReason: .endTurn, usage: nil))
            }
            // Ensure sessionReady is reflected even if the async event consumer hasn't drained it yet.
            if case .ready = core.connectionState {
                // Already applied via event stream.
            } else {
                await recordAndBroadcast(.sessionReady(
                    sessionID: startResult.sessionID,
                    serverName: startResult.serverName,
                    serverVersion: startResult.serverVersion,
                    capabilities: startResult.capabilities,
                    models: startResult.models,
                    selectedModelID: startResult.selectedModelID,
                    selectedReasoningEffort: startResult.selectedReasoningEffort
                ))
            }

            if !startResult.models.isEmpty {
                await onModelsDiscovered?(core.providerID, startResult.models)
            }
            if !core.turns.isEmpty {
                await persistNow()
            }
            await notifySummaryChanged()
            return AgentSessionEnsureResponse(
                threadID: threadID,
                epoch: epoch,
                latestSeq: seq,
                snapshot: core
            )
        } catch {
            if !Task.isCancelled {
                await recordAndBroadcast(.error(message: error.localizedDescription, recoverable: false))
            }
            await teardownAdapterOnly()
            await notifySummaryChanged()
            throw error
        }
    }

    // MARK: - Subscriptions (Multi-Client + Cursor Catch-Up)

    public func subscribe(
        epoch requestedEpoch: UInt64?,
        afterSeq requestedAfterSeq: UInt64?
    ) async -> AgentSessionSubscription {
        lastActivityAt = Date()
        let subID = UUID()
        let (stream, continuation) = AsyncStream<AgentSessionEventEnvelope>.makeStream(
            bufferingPolicy: .unbounded
        )
        subscribers[subID] = continuation

        let payload = await makeSubscribePayload(
            requestedEpoch: requestedEpoch,
            requestedAfterSeq: requestedAfterSeq
        )

        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.removeSubscriber(subID) }
        }

        await notifySummaryChanged()

        return AgentSessionSubscription(
            initial: payload,
            events: stream,
            onUnsubscribe: { [weak self] in
                await self?.removeSubscriber(subID)
            }
        )
    }

    private func makeSubscribePayload(
        requestedEpoch: UInt64?,
        requestedAfterSeq: UInt64?
    ) async -> AgentSessionSubscribePayload {
        if let requestedEpoch, let requestedAfterSeq, requestedEpoch == epoch {
            if requestedAfterSeq == seq {
                return AgentSessionSubscribePayload(
                    threadID: threadID,
                    epoch: epoch,
                    latestSeq: seq,
                    snapshot: nil,
                    replayedEvents: []
                )
            }
            if requestedAfterSeq < seq {
                // Fast path: in-memory ring covers the exact gap.
                if let firstRingSeq = ring.first?.seq, requestedAfterSeq + 1 >= firstRingSeq {
                    let missed = ring.filter { $0.seq > requestedAfterSeq }
                    return AgentSessionSubscribePayload(
                        threadID: threadID,
                        epoch: epoch,
                        latestSeq: seq,
                        snapshot: nil,
                        replayedEvents: missed
                    )
                }
                // Secondary path: SQLite event log covers the exact gap.
                let stored = await threadStore.loadSessionEvents(
                    threadID: threadID,
                    epoch: epoch,
                    afterSeq: requestedAfterSeq,
                    limit: Self.maxInMemoryRingEvents
                )
                if requestedEpoch == epoch, let firstStored = stored.first,
                   firstStored.seq == requestedAfterSeq + 1,
                   stored.last?.seq == seq,
                   UInt64(stored.count) == seq - requestedAfterSeq {
                    let missed = stored.map {
                        AgentSessionEventEnvelope(
                            threadID: threadID,
                            epoch: $0.epoch,
                            seq: $0.seq,
                            event: $0.event
                        )
                    }
                    return AgentSessionSubscribePayload(
                        threadID: threadID,
                        epoch: epoch,
                        latestSeq: seq,
                        snapshot: nil,
                        replayedEvents: missed
                    )
                }
            }
        }

        // Fallback: full state resync snapshot.
        return AgentSessionSubscribePayload(
            threadID: threadID,
            epoch: epoch,
            latestSeq: seq,
            snapshot: core,
            replayedEvents: []
        )
    }

    private func removeSubscriber(_ id: UUID) async {
        if let cont = subscribers.removeValue(forKey: id) {
            cont.finish()
            lastActivityAt = Date()
            await notifySummaryChanged()
        }
    }

    // MARK: - Commands

    public func sendTurn(_ request: AgentSessionSendTurnRequest) async throws {
        lastActivityAt = Date()
        guard !isStopped else {
            throw AgentTransportError("Agent session is stopped", kind: .closed)
        }
        // Idempotent retry protection by client turnID.
        if submittedTurnIDs.contains(request.turnID) {
            return
        }
        if core.isBusy, request.delivery == .standard {
            throw AgentTransportError("A turn is already running", kind: .protocolError)
        }
        guard let activeAdapter = adapter, case .ready = core.connectionState else {
            throw AgentTransportError("Agent is not connected.", kind: .closed)
        }

        submittedTurnIDs.insert(request.turnID)

        // Archive image attachments into managed store if not already managed.
        var managedAttachments: [AgentPromptAttachment] = []
        var managedImagePaths: [String] = []
        var seenImages = Set<String>()

        for attachment in request.attachments {
            if attachment.isImage {
                let managedURL = threadStore.imageAttachmentStore.archiveImage(at: attachment.url)
                    ?? attachment.url.standardizedFileURL
                if seenImages.insert(managedURL.path).inserted {
                    managedImagePaths.append(managedURL.path)
                }
                managedAttachments.append(AgentPromptAttachment(
                    id: attachment.id,
                    url: managedURL,
                    displayName: attachment.displayName,
                    isImage: true,
                    mimeType: attachment.mimeType
                ))
            } else {
                managedAttachments.append(attachment)
            }
        }
        for rawPath in request.imagePaths {
            let url = URL(fileURLWithPath: rawPath).standardizedFileURL
            let managedURL = threadStore.imageAttachmentStore.archiveImage(at: url) ?? url
            if seenImages.insert(managedURL.path).inserted {
                managedImagePaths.append(managedURL.path)
            }
        }

        let priorTurns = core.turns
        let pendingHandoff = core.pendingHandoff
        let currentProviderID = core.providerID
        let currentModelID = core.selectedModelID
        let workingDir = core.workingDirectory

        if request.delivery == .standard {
            await recordAndBroadcast(.userTurnSubmitted(
                turnID: request.turnID,
                text: request.displayText,
                imagePaths: managedImagePaths,
                providerID: currentProviderID,
                modelID: currentModelID
            ))
        }

        let wireText: String
        if let pendingHandoff, !priorTurns.isEmpty {
            wireText = AgentContextHandoffBuilder.buildWirePrompt(
                priorTurns: priorTurns,
                fromProvider: pendingHandoff.fromProvider,
                toProvider: currentProviderID,
                newUserMessage: request.wireText,
                mode: pendingHandoff.builderMode,
                threadID: threadID
            )
        } else {
            wireText = request.wireText
        }

        let promptRequest = AgentPromptRequest(
            turnID: request.turnID,
            text: wireText,
            attachments: managedAttachments,
            delivery: request.delivery
        )

        if request.delivery == .standard {
            let turnID = request.turnID
            activePromptTurnID = turnID
            promptTask?.cancel()
            promptTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    Task { await self.clearActivePromptTurnID(turnID) }
                }
                let baseline = await AgentTurnGitTracker.captureBaseline(workingDirectory: workingDir)
                if let baseline {
                    await self.storeGitBaseline(baseline, forTurnID: turnID)
                }
                do {
                    try await activeAdapter.sendPrompt(promptRequest)
                } catch is CancellationError {
                    // Handled by cancelTurn
                } catch {
                    await self.handlePromptSendError(error, turnID: turnID)
                }
            }
        } else {
            // Steer / followUp executes directly without replacing the active turn waiter.
            Task { [weak self] in
                do {
                    try await activeAdapter.sendPrompt(promptRequest)
                } catch is CancellationError {
                } catch {
                    await self?.handlePromptSendError(error, turnID: request.turnID)
                }
            }
        }
    }

    private func storeGitBaseline(_ baseline: AgentTurnGitTracker.Baseline, forTurnID turnID: String) {
        gitBaselines[turnID] = baseline
    }

    private func clearActivePromptTurnID(_ turnID: String) {
        if activePromptTurnID == turnID {
            activePromptTurnID = nil
        }
    }

    private func handlePromptSendError(_ error: Error, turnID: String) async {
        // Only emit an error if the turn is still active (adapter may already have emitted `.error`).
        if let turn = core.turns.last(where: { $0.id == turnID }), turn.status.isActive {
            await recordAndBroadcast(.error(message: error.localizedDescription, recoverable: true))
        }
    }

    public func refreshSubscriptionUsage() async {
        await adapter?.refreshSubscriptionUsage()
    }

    public func cancelTurn() async throws {
        lastActivityAt = Date()
        if let activeAdapter = adapter {
            try await activeAdapter.cancelTurn()
        }
        // If no backend prompt is actually in flight (e.g. a stuck/orphaned active turn),
        // converge immediately so the Stop button can never become a dead no-op.
        if (activePromptTurnID == nil || adapter == nil),
           (core.isBusy || !core.pendingApprovals.isEmpty || !core.pendingQuestions.isEmpty)
        {
            await recordAndBroadcast(.turnCompleted(turnID: core.turns.last?.id, stopReason: .cancelled, usage: nil))
        }
    }

    public func respondToApproval(
        requestID: String,
        decision: AgentApprovalDecision
    ) async throws -> AgentInteractionRespondStatus {
        lastActivityAt = Date()
        if resolvedApprovalIDs.contains(requestID) {
            return .alreadyResolved
        }
        guard let request = core.pendingApprovals.first(where: { $0.id == requestID }) else {
            return .notFound
        }
        if let expiry = request.expiresAt, expiry <= Date() { return .alreadyResolved }
        guard let activeAdapter = adapter else {
            throw AgentTransportError("Agent is not connected.", kind: .closed)
        }
        resolvedApprovalIDs.insert(requestID)
        try await activeAdapter.respondToApproval(requestID: requestID, decision: decision)
        // For timed requests only the adapter knows whether the answer beat the deadline.
        if request.expiresAt == nil, core.pendingApprovals.contains(where: { $0.id == requestID }) {
            await recordAndBroadcast(.approvalResolved(requestID: requestID, decision: decision))
        }
        return .applied
    }

    public func respondToQuestion(
        requestID: String,
        resolution: AgentQuestionResolution
    ) async throws -> AgentInteractionRespondStatus {
        lastActivityAt = Date()
        if resolvedQuestionIDs.contains(requestID) {
            return .alreadyResolved
        }
        guard let request = core.pendingQuestions.first(where: { $0.id == requestID }) else {
            return .notFound
        }
        if let expiry = request.expiresAt, expiry <= Date() { return .alreadyResolved }
        guard let activeAdapter = adapter else {
            throw AgentTransportError("Agent is not connected.", kind: .closed)
        }
        resolvedQuestionIDs.insert(requestID)
        try await activeAdapter.respondToQuestion(requestID: requestID, resolution: resolution)
        if request.expiresAt == nil, core.pendingQuestions.contains(where: { $0.id == requestID }) {
            await recordAndBroadcast(.questionResolved(requestID: requestID, resolution: resolution))
        }
        return .applied
    }

    public func setModel(modelID: String, reasoningEffort: String?) async throws {
        lastActivityAt = Date()
        if let activeAdapter = adapter {
            try await activeAdapter.setModel(modelID, reasoningEffort: reasoningEffort)
        }
        await recordAndBroadcast(.modelChanged(modelID: modelID, reasoningEffort: reasoningEffort))
        if !core.turns.isEmpty {
            await persistNow()
        }
    }

    public func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {
        lastActivityAt = Date()
        let allowed = core.availablePermissionModes
        let resolved: NativeAgentPermissionMode
        if allowed.isEmpty {
            resolved = mode
        } else {
            resolved = allowed.contains(mode) ? mode : (allowed.contains(.ask) ? .ask : allowed[0])
        }
        if let activeAdapter = adapter {
            try await activeAdapter.setPermissionMode(resolved)
        }
        await recordAndBroadcast(.permissionModeChanged(resolved))
    }

    public func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse {
        lastActivityAt = Date()
        guard !core.isBusy else {
            throw AgentTransportError("Cannot switch provider while a turn is active", kind: .protocolError)
        }
        let previousProvider = core.providerID
        if !core.turns.isEmpty {
            await persistNow()
        }
        await teardownAdapterOnly()

        let nextPermission = request.permissionMode ?? core.permissionMode
        let handoff = core.handoffRequirement(for: request.launchSpec.providerID, from: previousProvider)
        if previousProvider != request.launchSpec.providerID {
            await recordAndBroadcast(.providerSwitched(
                fromProvider: previousProvider,
                toProvider: request.launchSpec.providerID,
                pendingHandoff: handoff
            ))
        }
        if nextPermission != core.permissionMode {
            await recordAndBroadcast(.permissionModeChanged(nextPermission))
        }
        if !core.turns.isEmpty {
            await persistNow()
        }

        let ensureReq = AgentSessionEnsureRequest(
            threadID: threadID,
            launchSpec: request.launchSpec,
            workingDirectory: core.workingDirectory,
            resumeSessionID: core.resumableNativeSessionID(for: request.launchSpec.providerID),
            modelID: request.modelID,
            reasoningEffort: request.reasoningEffort,
            permissionMode: nextPermission
        )
        return try await ensureConnected(ensureReq)
    }

    public func stop() async {
        isStopped = true
        connectTask?.cancel()
        connectTask = nil
        promptTask?.cancel()
        promptTask = nil
        for task in gitSummaryTasks.values {
            task.cancel()
        }
        gitSummaryTasks.removeAll()
        gitBaselines.removeAll()

        if !core.turns.isEmpty {
            await persistNow()
        }
        await teardownAdapterOnly()

        let activeContinuations = Array(subscribers.values)
        subscribers.removeAll()
        for cont in activeContinuations {
            cont.finish()
        }
    }

    // MARK: - Event Pipeline

    private func handleAdapterEvent(_ event: AgentSessionEvent) async {
        if case let .sessionReady(_, _, _, _, models, _, _) = event, !models.isEmpty {
            await onModelsDiscovered?(core.providerID, models)
        }
        // Deduplicate synthetic sessionReady if performConnect already recorded an identical one,
        // while still finalizing any synthetic replay turn drained from the adapter stream right
        // before the adapter's own sessionReady event.
        if case let .sessionReady(sid, _, _, _, _, _, _) = event,
           case let .ready(existingID) = core.connectionState,
           sid == existingID,
           seq > 0
        {
            if let lastTurn = core.turns.last,
               lastTurn.status.isActive,
               lastTurn.userText.isEmpty,
               lastTurn.userImages.isEmpty
            {
                await recordAndBroadcast(.turnCompleted(turnID: lastTurn.id, stopReason: .endTurn, usage: nil))
            }
            return
        }
        await recordAndBroadcast(event)
    }

    private func recordAndBroadcast(_ event: AgentSessionEvent) async {
        // Account limits are live connection state, excluded from history and idle activity.
        if case .subscriptionUsageUpdated = event {
            guard case .ready = core.connectionState else { return }
        } else {
            lastActivityAt = Date()
        }
        let result = core.apply(event)

        // Track resolved IDs so multi-client duplicate submissions stay idempotent.
        switch event {
        case let .approvalResolved(requestID, _, _):
            resolvedApprovalIDs.insert(requestID)
        case let .questionResolved(requestID, _, _):
            resolvedQuestionIDs.insert(requestID)
        default:
            break
        }

        if let transition = result.transition {
            updateNotableEvent(for: transition)
        }

        seq &+= 1
        let envelope = AgentSessionEventEnvelope(
            threadID: threadID,
            epoch: epoch,
            seq: seq,
            event: event
        )
        ring.append(envelope)
        if ring.count > Self.maxInMemoryRingEvents {
            ring.removeFirst(ring.count - Self.maxInMemoryRingEvents)
        }

        try? await threadStore.appendSessionEvent(
            threadID: threadID,
            epoch: epoch,
            seq: seq,
            event: event
        )

        for cont in subscribers.values {
            cont.yield(envelope)
        }

        // Side-effects on turn boundaries.
        switch event {
        case let .turnCompleted(turnID, _, _):
            let resolvedTurnID = turnID ?? core.turns.last?.id
            if activePromptTurnID == nil || activePromptTurnID == resolvedTurnID {
                activePromptTurnID = nil
            }
            await persistNow()
            try? await threadStore.pruneSessionEvents(threadID: threadID, epoch: epoch, keepLatest: 2048)
            if let resolvedTurnID {
                scheduleGitSummaryComputation(forTurnID: resolvedTurnID)
            }
            await notifySummaryChanged()

        case .error, .disconnected:
            if !core.turns.isEmpty {
                await persistNow()
            }
            await notifySummaryChanged()

        case .approvalRequested, .approvalResolved, .questionRequested, .questionResolved,
             .sessionReady, .userTurnSubmitted, .turnStarted, .providerSwitched, .toolCallStarted:
            await notifySummaryChanged()

        case .turnChangesSummaryUpdated:
            if !core.turns.isEmpty {
                await persistNow()
            }

        default:
            break
        }
    }

    private func updateNotableEvent(for transition: AgentNotableTransition) {
        switch transition {
        case let .waitingApproval(request):
            let title = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
            lastNotableEvent = AgentRuntimeSessionNotableEvent(
                deduplicationKey: "approval:\(request.id)",
                kind: .waitingApproval,
                verb: "needs attention",
                body: title.isEmpty ? "Approval required" : "Approval required: \(title)"
            )
        case let .waitingQuestion(request):
            let prompt = (request.questions.first?.prompt ?? request.title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            lastNotableEvent = AgentRuntimeSessionNotableEvent(
                deduplicationKey: "question:\(request.id)",
                kind: .waitingQuestion,
                verb: "asked a question",
                body: prompt.isEmpty ? "Waiting for your answer" : prompt
            )
        case let .turnCompleted(turnID, stopReason):
            guard stopReason != .cancelled else { return }
            lastNotableEvent = AgentRuntimeSessionNotableEvent(
                deduplicationKey: "completed:\(turnID)",
                kind: .turnCompleted,
                verb: "finished",
                body: core.lastAssistantSummary ?? "Response ready"
            )
        case let .turnFailed(turnID, message):
            lastNotableEvent = AgentRuntimeSessionNotableEvent(
                deduplicationKey: "failed:\(turnID ?? "connection"):\(message)",
                kind: .turnFailed,
                verb: "reported an error",
                body: message
            )
        }
    }

    private func scheduleGitSummaryComputation(forTurnID turnID: String) {
        guard let baseline = gitBaselines.removeValue(forKey: turnID) else { return }
        gitSummaryTasks[turnID]?.cancel()
        gitSummaryTasks[turnID] = Task { [weak self] in
            let summary = await AgentTurnGitTracker.computeSummary(from: baseline)
            guard let self, !Task.isCancelled else { return }
            await self.finishGitSummary(summary, forTurnID: turnID)
        }
    }

    private func finishGitSummary(_ summary: AgentTurnChangesSummary?, forTurnID turnID: String) async {
        gitSummaryTasks.removeValue(forKey: turnID)
        guard let summary, !summary.isEmpty else { return }
        await recordAndBroadcast(.turnChangesSummaryUpdated(turnID: turnID, summary: summary))
    }

    private func teardownAdapterOnly() async {
        let old = adapter
        adapter = nil
        activePromptTurnID = nil
        eventTask?.cancel()
        eventTask = nil
        if let old {
            await old.stop()
        }
    }

    private func persistNow() async {
        guard !core.turns.isEmpty else { return }
        let snapshot = core.snapshotForPersistence()
        try? await threadStore.saveThread(snapshot)
    }

    private func notifySummaryChanged() async {
        let summary = currentSummary()
        await onSummaryChange(summary)
    }
}
