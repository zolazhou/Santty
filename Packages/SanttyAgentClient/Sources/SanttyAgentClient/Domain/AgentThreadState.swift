import Foundation

public enum AgentConnectionState: Codable, Sendable, Equatable {
    case idle
    case connecting
    case ready(sessionID: String)
    case failed(String)
    case closed
}

public enum AgentTurnStatus: Codable, Sendable, Equatable {
    case running
    case waitingApproval
    case completed(AgentStopReason)
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .running, .waitingApproval: true
        case .completed, .failed: false
        }
    }
}

public enum AgentTimelineItem: Codable, Sendable, Equatable, Identifiable {
    case assistantText(id: String, text: String, isStreaming: Bool)
    case thinking(
        id: String,
        text: String,
        isStreaming: Bool,
        startedAt: Date? = nil,
        durationSeconds: TimeInterval? = nil
    )
    case toolCall(AgentToolCallSnapshot)
    case approval(request: AgentApprovalRequest, resolution: AgentApprovalDecision?)
    case question(request: AgentQuestionRequest, resolution: AgentQuestionResolution?)
    case plan(id: String, entries: [AgentPlanEntry])
    case handoff(id: String, fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID)
    case notice(id: String, text: String)
    case error(id: String, text: String)

    public var id: String {
        switch self {
        case let .assistantText(id, _, _): id
        case let .thinking(id, _, _, _, _): id
        case let .toolCall(call): "tool:\(call.id)"
        case let .approval(request, _): "approval:\(request.id)"
        case let .question(request, _): "question:\(request.id)"
        case let .plan(id, _): id
        case let .handoff(id, _, _): id
        case let .notice(id, _): id
        case let .error(id, _): id
        }
    }
}

public struct AgentTurn: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let providerID: NativeAgentProviderID?
    public let modelID: String?
    public let userText: String
    public var userImages: [String]
    public var status: AgentTurnStatus
    public var canFork: Bool {
        guard case let .completed(reason) = status else { return false }
        return reason != .cancelled
    }

    public var items: [AgentTimelineItem]
    public var usage: AgentTokenUsage?
    public var changesSummary: AgentTurnChangesSummary?
    public let startedAt: Date
    public var finishedAt: Date?

    public init(
        id: String,
        providerID: NativeAgentProviderID? = nil,
        modelID: String? = nil,
        userText: String,
        userImages: [String] = [],
        status: AgentTurnStatus = .running,
        items: [AgentTimelineItem] = [],
        usage: AgentTokenUsage? = nil,
        changesSummary: AgentTurnChangesSummary? = nil,
        startedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.providerID = providerID
        self.modelID = modelID
        self.userText = userText
        self.userImages = userImages
        self.status = status
        self.items = items
        self.usage = usage
        self.changesSummary = changesSummary
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

public enum AgentNotableTransition: Codable, Sendable, Equatable {
    case waitingApproval(request: AgentApprovalRequest)
    case waitingQuestion(request: AgentQuestionRequest)
    case turnCompleted(turnID: String, stopReason: AgentStopReason)
    case turnFailed(turnID: String?, message: String)
}

public enum AgentPendingHandoff: Codable, Sendable, Equatable {
    /// Target provider has no reusable native session; inject full budgeted prior history.
    case full(fromProvider: NativeAgentProviderID?)
    /// Target provider's native session is being resumed; inject only turns strictly after `sinceTurnID`.
    case delta(fromProvider: NativeAgentProviderID, sinceTurnID: String)

    public var fromProvider: NativeAgentProviderID? {
        switch self {
        case let .full(fromProvider): fromProvider
        case let .delta(fromProvider, _): fromProvider
        }
    }
}

/// Client-side reducer for daemon snapshots and session events.
public struct AgentThreadCoreState: Codable, Sendable, Equatable {
    public var threadID: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var isPinned: Bool = false
    public var forkOrigin: AgentThreadForkOrigin?

    public var providerID: NativeAgentProviderID
    public var workingDirectory: String
    public var connectionState: AgentConnectionState = .idle
    public var sessionID: String?
    public var serverName: String?
    public var serverVersion: String?
    public var capabilities = NativeAgentCapabilities()
    public var availableModels: [NativeAgentModelInfo] = []
    public var selectedModelID: String?
    public var selectedReasoningEffort: String?
    public var permissionMode: NativeAgentPermissionMode = .ask
    public var availableCommands: [AgentSlashCommand] = []
    public var subscriptionUsage: AgentSubscriptionUsage?
    public var contextUsage: AgentContextUsage? = nil
    public var turns: [AgentTurn] = []
    public var pendingApprovals: [AgentApprovalRequest] = []
    public var pendingQuestions: [AgentQuestionRequest] = []
    public var providerBindings: [NativeAgentProviderID: ProviderSessionBinding] = [:]
    public var pendingHandoff: AgentPendingHandoff?
    public var revision: UInt64 = 0
    public var generatedItemCounter: UInt64 = 0

    public init(
        threadID: UUID = UUID(),
        providerID: NativeAgentProviderID,
        workingDirectory: String,
        permissionMode: NativeAgentPermissionMode = .ask
    ) {
        self.threadID = threadID
        self.title = "New Chat"
        let now = Date()
        self.createdAt = now
        self.updatedAt = now
        self.providerID = providerID
        self.workingDirectory = workingDirectory
        self.permissionMode = providerID == .hermes ? .ask : permissionMode
    }

    public var pendingHandoffFrom: NativeAgentProviderID? { pendingHandoff?.fromProvider }

    public var isBusy: Bool {
        turns.last?.status.isActive == true
    }

    public mutating func validatePermissionMode() {
        if providerID == .hermes, !availablePermissionModes.contains(permissionMode) { permissionMode = .ask }
    }

    public var isReady: Bool {
        if case .ready = connectionState { return true }
        return false
    }

    public var hasPendingInteraction: Bool {
        !pendingApprovals.isEmpty || !pendingQuestions.isEmpty
    }

    public var availablePermissionModes: [NativeAgentPermissionMode] {
        if providerID == .hermes {
            guard isReady, capabilities.supportsPermissionModes else { return [] }
            return [.ask, .autoEdit].filter { capabilities.supportedPermissionModes.contains($0) }
        }
        if case .ready = connectionState {
            return capabilities.effectivePermissionModes
        }
        if capabilities.supportsPermissionModes {
            return capabilities.effectivePermissionModes
        }
        return providerID == .pi ? [] : NativeAgentPermissionMode.allCases
    }

    public var conversationTitle: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "New Chat", turns.isEmpty { return nil }
        return trimmed
    }

    public var lastCompletedTurnID: String? {
        turns.last(where: { !$0.status.isActive })?.id
    }

    public var selectedModelInfo: NativeAgentModelInfo? {
        if providerID == .hermes { return availableModels.first { $0.id == selectedModelID } }
        guard let selectedModelID else { return availableModels.first }
        return availableModels.first { $0.id == selectedModelID } ?? availableModels.first
    }

    public var lastAssistantSummary: String? {
        guard let lastTurn = turns.last else { return nil }
        for item in lastTurn.items.reversed() {
            if case let .assistantText(_, text, false) = item {
                let singleLine = text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                if !singleLine.isEmpty {
                    return singleLine.count > 140 ? String(singleLine.prefix(137)) + "…" : singleLine
                }
            }
        }
        return nil
    }

    public func resumableNativeSessionID(for targetProvider: NativeAgentProviderID) -> String? {
        guard let binding = providerBindings[targetProvider], !binding.nativeSessionID.isEmpty else {
            return nil
        }
        guard let latestID = lastCompletedTurnID else {
            return binding.nativeSessionID
        }
        if binding.lastSyncedTurnID == latestID {
            return binding.nativeSessionID
        }
        if let syncedID = binding.lastSyncedTurnID,
           turns.contains(where: { $0.id == syncedID }) {
            return binding.nativeSessionID
        }
        return nil
    }

    public func handoffRequirement(
        for targetProvider: NativeAgentProviderID,
        from sourceProvider: NativeAgentProviderID?
    ) -> AgentPendingHandoff? {
        guard !turns.isEmpty else { return nil }
        if let binding = providerBindings[targetProvider], !binding.nativeSessionID.isEmpty {
            if let latestID = lastCompletedTurnID, binding.lastSyncedTurnID == latestID {
                return nil
            }
            if let syncedID = binding.lastSyncedTurnID,
               turns.contains(where: { $0.id == syncedID }) {
                return .delta(fromProvider: sourceProvider ?? providerID, sinceTurnID: syncedID)
            }
        }
        return .full(fromProvider: sourceProvider ?? providerID)
    }

    public mutating func markConnecting() {
        subscriptionUsage = nil
        connectionState = .connecting
        revision &+= 1
    }

    public mutating func updatePermissionMode(_ mode: NativeAgentPermissionMode) -> Bool {
        if providerID == .hermes && !availablePermissionModes.contains(mode) { return false }
        guard permissionMode != mode else { return false }
        permissionMode = mode
        revision &+= 1
        return true
    }

    @discardableResult
    public mutating func setTurnChangesSummary(_ summary: AgentTurnChangesSummary?, forTurnID turnID: String) -> Bool {
        guard let idx = turns.lastIndex(where: { $0.id == turnID }) else { return false }
        let normalized = summary?.isEmpty == true ? nil : summary
        guard turns[idx].changesSummary != normalized else { return false }
        turns[idx].changesSummary = normalized
        updatedAt = Date()
        revision &+= 1
        return true
    }

    public mutating func beginUserTurn(
        turnID: String = UUID().uuidString,
        text: String,
        imagePaths: [String] = [],
        providerID overrideProviderID: NativeAgentProviderID? = nil,
        modelID overrideModelID: String? = nil
    ) {
        if let existingIdx = turns.firstIndex(where: { $0.id == turnID }) {
            // Idempotent when a multi-pane broadcast echoes a locally submitted turn.
            if !turns[existingIdx].userText.isEmpty || !turns[existingIdx].userImages.isEmpty {
                return
            }
            turns[existingIdx] = AgentTurn(
                id: turnID,
                providerID: overrideProviderID ?? providerID,
                modelID: overrideModelID ?? selectedModelID,
                userText: text,
                userImages: imagePaths,
                status: turns[existingIdx].status,
                items: turns[existingIdx].items,
                usage: turns[existingIdx].usage,
                changesSummary: turns[existingIdx].changesSummary,
                startedAt: turns[existingIdx].startedAt,
                finishedAt: turns[existingIdx].finishedAt
            )
            updateTitleIfNeeded(text: text, imagePaths: imagePaths)
            updatedAt = Date()
            revision &+= 1
            return
        }
        updateTitleIfNeeded(text: text, imagePaths: imagePaths)
        let turn = AgentTurn(
            id: turnID,
            providerID: overrideProviderID ?? providerID,
            modelID: overrideModelID ?? selectedModelID,
            userText: text,
            userImages: imagePaths,
            status: .running
        )
        turns.append(turn)
        updatedAt = Date()
        revision &+= 1
    }

    private mutating func updateTitleIfNeeded(text: String, imagePaths: [String]) {
        if turns.isEmpty || title == "New Chat" {
            let derived = Self.deriveTitle(from: text)
            if !derived.isEmpty {
                title = derived
            } else if let firstImage = imagePaths.first {
                let name = (firstImage as NSString).lastPathComponent
                title = name.isEmpty ? "Image" : Self.deriveTitle(from: name)
            }
        }
    }

    public mutating func prepareProviderSwitch(to nextProvider: NativeAgentProviderID) -> Bool {
        guard nextProvider != providerID else { return false }
        let previous = providerID
        providerID = nextProvider
        if providerID == .hermes { permissionMode = .ask }
        connectionState = .idle
        sessionID = nil
        serverName = nil
        serverVersion = nil
        capabilities = NativeAgentCapabilities()
        availableModels = []
        selectedModelID = nil
        selectedReasoningEffort = nil
        availableCommands = []
        subscriptionUsage = nil
        contextUsage = nil
        pendingApprovals = []
        pendingQuestions = []

        if !turns.isEmpty {
            let handoffItem = AgentTimelineItem.handoff(
                id: nextGeneratedID(prefix: "handoff"),
                fromProvider: previous,
                toProvider: nextProvider
            )
            turns[turns.count - 1].items.append(handoffItem)
            pendingHandoff = handoffRequirement(for: nextProvider, from: previous)
        } else {
            pendingHandoff = nil
        }
        updatedAt = Date()
        revision &+= 1
        return true
    }

    public mutating func markNeedsHandoff(from sourceProvider: NativeAgentProviderID?) -> Bool {
        guard !turns.isEmpty else { return false }
        pendingHandoff = .full(fromProvider: sourceProvider ?? pendingHandoff?.fromProvider ?? providerID)
        revision &+= 1
        return true
    }

    public mutating func clearPendingHandoff() {
        pendingHandoff = nil
    }

    public mutating func restore(from persisted: PersistedAgentThread) {
        forkOrigin = persisted.forkOrigin
        threadID = persisted.summary.id
        title = persisted.summary.title
        createdAt = persisted.summary.createdAt
        updatedAt = persisted.summary.updatedAt
        isPinned = persisted.summary.isPinned
        providerID = persisted.summary.activeProviderID
        if providerID == .hermes { permissionMode = .ask }
        if !persisted.summary.workingDirectory.isEmpty {
            workingDirectory = persisted.summary.workingDirectory
        }
        selectedModelID = persisted.summary.activeModelID
        selectedReasoningEffort = persisted.summary.activeReasoningEffort
        connectionState = .idle
        sessionID = nil
        serverName = nil
        serverVersion = nil
        capabilities = NativeAgentCapabilities()
        availableModels = []
        availableCommands = []
        subscriptionUsage = nil
        contextUsage = nil
        pendingApprovals = []
        pendingQuestions = []
        turns = persisted.turns.map { $0.toDomain(defaultProviderID: persisted.summary.activeProviderID) }
        generatedItemCounter = Self.highestGeneratedItemCounter(in: turns)

        var restoredBindings: [NativeAgentProviderID: ProviderSessionBinding] = [:]
        for (_, binding) in persisted.providerBindings {
            restoredBindings[binding.providerID] = binding
        }
        providerBindings = restoredBindings
        pendingHandoff = handoffRequirement(for: providerID, from: turns.last?.providerID ?? providerID)
        revision &+= 1
    }

    public func fork(throughTurnID: String) throws -> PersistedAgentThread {
        guard let index = turns.firstIndex(where: { $0.id == throughTurnID }), turns[index].canFork else {
            throw AgentTransportError("Choose a completed turn to fork.", kind: .protocolError)
        }
        var child = AgentThreadCoreState(providerID: providerID, workingDirectory: workingDirectory)
        child.forkOrigin = AgentThreadForkOrigin(
            threadID: threadID, turnID: throughTurnID, title: title, turnNumber: index + 1
        )
        child.title = "Fork · \(title)"
        child.selectedModelID = selectedModelID
        child.selectedReasoningEffort = selectedReasoningEffort
        child.turns = Array(turns[...index])
        // Provider switches after completion are appended to the preceding turn.
        child.turns[index].items.removeAll {
            if case .handoff = $0 { return true }
            return false
        }
        return child.snapshotForPersistence()
    }

    public func snapshotForPersistence() -> PersistedAgentThread {
        let previewSource: String = {
            if let last = turns.last {
                for item in last.items.reversed() {
                    if case let .assistantText(_, text, _) = item {
                        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty { return String(cleaned.prefix(140)) }
                    }
                }
                let userCleaned = last.userText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !userCleaned.isEmpty {
                    return String(userCleaned.prefix(140))
                }
                if !last.userImages.isEmpty {
                    return last.userImages.count == 1 ? "[Image]" : "[\(last.userImages.count) images]"
                }
                return ""
            }
            return ""
        }()

        let summary = AgentThreadSummary(
            id: threadID,
            title: title,
            workingDirectory: workingDirectory,
            activeProviderID: providerID,
            activeModelID: selectedModelID,
            activeReasoningEffort: selectedReasoningEffort,
            turnCount: turns.count,
            lastPreview: previewSource,
            createdAt: createdAt,
            updatedAt: updatedAt,
            isPinned: isPinned,
            isArchived: false
        )
        var rawBindings: [String: ProviderSessionBinding] = [:]
        for (pid, binding) in providerBindings {
            rawBindings[pid.rawValue] = binding
        }
        return PersistedAgentThread(
            summary: summary,
            providerBindings: rawBindings,
            turns: turns.map { PersistedAgentTurn(from: $0) },
            forkOrigin: forkOrigin
        )
    }

    public mutating func updateModelSelection(modelID: String, reasoningEffort: String?) {
        selectedModelID = modelID
        selectedReasoningEffort = reasoningEffort
        revision &+= 1
    }

    public mutating func resetForNewThread() {
        threadID = UUID()
        if providerID == .hermes { permissionMode = .ask }
        forkOrigin = nil
        title = "New Chat"
        let now = Date()
        createdAt = now
        updatedAt = now
        isPinned = false
        connectionState = .idle
        sessionID = nil
        serverName = nil
        serverVersion = nil
        capabilities = NativeAgentCapabilities()
        availableModels = []
        selectedModelID = nil
        selectedReasoningEffort = nil
        availableCommands = []
        subscriptionUsage = nil
        contextUsage = nil
        turns = []
        pendingApprovals = []
        pendingQuestions = []
        providerBindings = [:]
        pendingHandoff = nil
        generatedItemCounter = 0
        revision &+= 1
    }

    public static func deriveTitle(from text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let cleaned = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }
        return cleaned.count > 64 ? String(cleaned.prefix(61)) + "…" : cleaned
    }

    /// Applies one normalized event. Returns `(didMutate, notableTransition)`.
    @discardableResult
    public mutating func apply(_ event: AgentSessionEvent) -> (changed: Bool, transition: AgentNotableTransition?) {
        switch event {
        case let .sessionReady(sessionID, serverName, serverVersion, capabilities, models, selectedModelID, selectedReasoningEffort):
            self.sessionID = sessionID
            self.serverName = serverName
            self.serverVersion = serverVersion
            self.capabilities = capabilities
            self.connectionState = .ready(sessionID: sessionID)
            let supportedModes = availablePermissionModes
            validatePermissionMode()
            if providerID != .hermes, !supportedModes.isEmpty, !supportedModes.contains(self.permissionMode) {
                self.permissionMode = supportedModes.contains(.ask) ? .ask : supportedModes[0]
            }
            self.availableModels = models
            if selectedModelID != nil || providerID == .hermes {
                self.selectedModelID = selectedModelID
                self.selectedReasoningEffort = selectedReasoningEffort
            } else if let selectedReasoningEffort {
                self.selectedReasoningEffort = selectedReasoningEffort
            }
            // Finalize any synthetic replay turn created during session/load handshake
            // (never touches a locally submitted optimistic user turn which carries userText/userImages).
            if let lastIdx = turns.indices.last,
               turns[lastIdx].status.isActive,
               turns[lastIdx].userText.isEmpty,
               turns[lastIdx].userImages.isEmpty
            {
                closeStreamingTextItems(in: lastIdx)
                resolveOutstandingApprovalsAsCancelled(in: lastIdx)
                turns[lastIdx].status = .completed(.endTurn)
                turns[lastIdx].finishedAt = Date()
            }
            let existingSync = providerBindings[providerID]?.nativeSessionID == sessionID
                ? providerBindings[providerID]?.lastSyncedTurnID
                : nil
            providerBindings[providerID] = ProviderSessionBinding(
                providerID: providerID,
                nativeSessionID: sessionID,
                lastSyncedTurnID: existingSync,
                updatedAt: Date()
            )
            revision &+= 1
            return (true, nil)

        case let .commandsUpdated(commands):
            self.availableCommands = commands
            revision &+= 1
            return (true, nil)

        case let .modelChanged(modelID, reasoningEffort, model):
            if let model, let index = availableModels.firstIndex(where: { $0.id == model.id }) {
                availableModels[index] = model
            }
            self.selectedModelID = modelID
            self.selectedReasoningEffort = reasoningEffort
            revision &+= 1
            return (true, nil)

        case let .permissionModeChanged(mode):
            let changed = updatePermissionMode(mode)
            return (changed, nil)

        case let .subscriptionUsageUpdated(usage):
            guard subscriptionUsage != usage else { return (false, nil) }
            subscriptionUsage = usage
            revision &+= 1
            return (true, nil)

        case let .contextUsageUpdated(usage):
            let nextUsage = usage.hasMeaningfulData ? usage : nil
            guard contextUsage != nextUsage else { return (false, nil) }
            contextUsage = nextUsage
            revision &+= 1
            return (true, nil)

        case let .providerSwitched(fromProvider, toProvider, nextPendingHandoff):
            let didSwitch = prepareProviderSwitch(to: toProvider)
            if !didSwitch {
                // Already switched locally; still sync handoff metadata.
                if pendingHandoff != nextPendingHandoff {
                    pendingHandoff = nextPendingHandoff
                    revision &+= 1
                    return (true, nil)
                }
                return (false, nil)
            }
            if let nextPendingHandoff {
                pendingHandoff = nextPendingHandoff
            } else if fromProvider == toProvider {
                pendingHandoff = nil
            }
            return (true, nil)

        case let .userTurnSubmitted(turnID, text, imagePaths, turnProviderID, turnModelID):
            let beforeRevision = revision
            beginUserTurn(
                turnID: turnID,
                text: text,
                imagePaths: imagePaths,
                providerID: turnProviderID,
                modelID: turnModelID
            )
            return (revision != beforeRevision, nil)

        case let .turnStarted(turnID):
            if turns.firstIndex(where: { $0.id == turnID }) == nil {
                turns.append(AgentTurn(id: turnID, providerID: providerID, modelID: selectedModelID, userText: "", status: .running))
            }
            revision &+= 1
            return (true, nil)

        case let .textDelta(turnID, itemID, delta):
            guard !delta.isEmpty else { return (false, nil) }
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            appendStreamingText(delta, itemID: itemID, isThinking: false, in: turnIndex)
            revision &+= 1
            return (true, nil)

        case let .thinkingDelta(turnID, itemID, delta):
            guard !delta.isEmpty else { return (false, nil) }
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            appendStreamingText(delta, itemID: itemID, isThinking: true, in: turnIndex)
            revision &+= 1
            return (true, nil)

        case let .toolCallStarted(turnID, call):
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            closeStreamingTextItems(in: turnIndex)
            upsertToolCall(call, in: turnIndex)
            revision &+= 1
            return (true, nil)

        case let .toolCallUpdated(turnID, callID, title, kind, status, locations, rawInput, outputText, diffs):
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            updateToolCall(
                callID: callID,
                title: title,
                kind: kind,
                status: status,
                locations: locations,
                rawInput: rawInput,
                outputText: outputText,
                diffs: diffs,
                in: turnIndex
            )
            revision &+= 1
            return (true, nil)

        case let .approvalRequested(request):
            if providerID == .hermes, !isBusy {
                guard !pendingApprovals.contains(where: { $0.id == request.id }) else { return (false, nil) }
                pendingApprovals.append(request)
                revision &+= 1
                return (true, .waitingApproval(request: request))
            }
            let turnIndex = ensureActiveTurnIndex(for: nil)
            closeStreamingTextItems(in: turnIndex)
            let enrichedRequest = enrichApprovalDiffs(request, in: turnIndex)
            if !pendingApprovals.contains(where: { $0.id == enrichedRequest.id }) {
                pendingApprovals.append(enrichedRequest)
            }
            if let existingIndex = turns[turnIndex].items.firstIndex(where: { $0.id == "approval:\(enrichedRequest.id)" }) {
                turns[turnIndex].items[existingIndex] = .approval(request: enrichedRequest, resolution: nil)
            } else {
                turns[turnIndex].items.append(.approval(request: enrichedRequest, resolution: nil))
            }
            turns[turnIndex].status = .waitingApproval
            revision &+= 1
            return (true, .waitingApproval(request: enrichedRequest))

        case let .approvalAutoApproved(request, decision):
            if providerID == .hermes, !isBusy { return (false, nil) }
            let turnIndex = ensureActiveTurnIndex(for: nil)
            if let existingIndex = turns[turnIndex].items.firstIndex(where: { $0.id == "approval:\(request.id)" }) {
                turns[turnIndex].items[existingIndex] = .approval(request: request, resolution: decision)
            } else {
                turns[turnIndex].items.append(.approval(request: request, resolution: decision))
            }
            revision &+= 1
            return (true, nil)

        case let .approvalResolved(requestID, decision, timedOut):
            pendingApprovals.removeAll { $0.id == requestID }
            if providerID == .hermes, !isBusy {
                revision &+= 1
                return (true, nil)
            }
            for turnIdx in turns.indices.reversed() {
                if let itemIdx = turns[turnIdx].items.firstIndex(where: { $0.id == "approval:\(requestID)" }),
                   case let .approval(request, _) = turns[turnIdx].items[itemIdx] {
                    turns[turnIdx].items[itemIdx] = timedOut == true
                        ? .notice(id: "approval:\(requestID)", text: "Timed out · \(request.title)")
                        : .approval(request: request, resolution: decision)
                    break
                }
            }
            if pendingApprovals.isEmpty, pendingQuestions.isEmpty {
                for turnIdx in turns.indices where turns[turnIdx].status == .waitingApproval {
                    turns[turnIdx].status = .running
                }
            }
            revision &+= 1
            return (true, nil)

        case let .questionRequested(request):
            if providerID == .hermes, !isBusy {
                guard !pendingQuestions.contains(where: { $0.id == request.id }) else { return (false, nil) }
                pendingQuestions.append(request)
                revision &+= 1
                return (true, .waitingQuestion(request: request))
            }
            let turnIndex = ensureActiveTurnIndex(for: nil)
            closeStreamingTextItems(in: turnIndex)
            if !pendingQuestions.contains(where: { $0.id == request.id }) {
                pendingQuestions.append(request)
            }
            if let existingIndex = turns[turnIndex].items.firstIndex(where: { $0.id == "question:\(request.id)" }) {
                turns[turnIndex].items[existingIndex] = .question(request: request, resolution: nil)
            } else {
                turns[turnIndex].items.append(.question(request: request, resolution: nil))
            }
            turns[turnIndex].status = .waitingApproval
            revision &+= 1
            return (true, .waitingQuestion(request: request))

        case let .questionResolved(requestID, resolution, timedOut):
            pendingQuestions.removeAll { $0.id == requestID }
            if providerID == .hermes, !isBusy {
                revision &+= 1
                return (true, nil)
            }
            for turnIdx in turns.indices.reversed() {
                if let itemIdx = turns[turnIdx].items.firstIndex(where: { $0.id == "question:\(requestID)" }),
                   case let .question(request, _) = turns[turnIdx].items[itemIdx] {
                    if timedOut == true {
                        let prompt = request.title ?? request.questions.first?.prompt ?? "Question"
                        turns[turnIdx].items[itemIdx] = .notice(id: "question:\(requestID)", text: "Timed out · \(prompt)")
                    } else {
                        let sanitized = resolution.sanitizedForDisplay(using: request)
                        turns[turnIdx].items[itemIdx] = .question(request: request, resolution: sanitized)
                    }
                    break
                }
            }
            if pendingApprovals.isEmpty, pendingQuestions.isEmpty {
                for turnIdx in turns.indices where turns[turnIdx].status == .waitingApproval {
                    turns[turnIdx].status = .running
                }
            }
            revision &+= 1
            return (true, nil)

        case let .planUpdated(turnID, entries):
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            let planID = "plan:\(turns[turnIndex].id)"
            if let existing = turns[turnIndex].items.firstIndex(where: { $0.id == planID }) {
                turns[turnIndex].items[existing] = .plan(id: planID, entries: entries)
            } else {
                turns[turnIndex].items.append(.plan(id: planID, entries: entries))
            }
            revision &+= 1
            return (true, nil)

        case let .turnCompleted(turnID, stopReason, usage):
            guard let turnIndex = resolveTurnIndex(for: turnID) else { return (false, nil) }
            closeStreamingTextItems(in: turnIndex)
            resolveOutstandingApprovalsAsCancelled(in: turnIndex)
            turns[turnIndex].status = .completed(stopReason)
            if let usage { turns[turnIndex].usage = usage }
            turns[turnIndex].finishedAt = Date()
            updatedAt = Date()
            let completedTurnID = turns[turnIndex].id
            if let sessionID {
                providerBindings[providerID] = ProviderSessionBinding(
                    providerID: providerID,
                    nativeSessionID: sessionID,
                    lastSyncedTurnID: completedTurnID,
                    updatedAt: Date()
                )
            }
            if stopReason != .cancelled {
                pendingHandoff = nil
            }
            revision &+= 1
            return (true, .turnCompleted(turnID: completedTurnID, stopReason: stopReason))

        case let .turnChangesSummaryUpdated(turnID, summary):
            let changed = setTurnChangesSummary(summary, forTurnID: turnID)
            return (changed, nil)

        case let .notice(text):
            // Session-level notices are presented outside the transcript.
            if providerID == .hermes, !isBusy { return (false, nil) }
            let noticeItem = AgentTimelineItem.notice(id: nextGeneratedID(prefix: "notice"), text: text)
            if let lastIdx = turns.indices.last {
                turns[lastIdx].items.append(noticeItem)
            } else {
                turns.append(AgentTurn(
                    id: nextGeneratedID(prefix: "turn"),
                    providerID: providerID,
                    modelID: selectedModelID,
                    userText: "",
                    status: .completed(.endTurn),
                    items: [noticeItem],
                    finishedAt: Date()
                ))
            }
            revision &+= 1
            return (true, nil)

        case let .error(message, recoverable):
            var activeTurnID: String?
            if let turnIndex = resolveTurnIndex(for: nil), turns[turnIndex].status.isActive {
                closeStreamingTextItems(in: turnIndex)
                resolveOutstandingApprovalsAsCancelled(in: turnIndex)
                turns[turnIndex].items.append(.error(id: nextGeneratedID(prefix: "error"), text: message))
                turns[turnIndex].status = .failed(message)
                turns[turnIndex].finishedAt = Date()
                activeTurnID = turns[turnIndex].id
            }
            if !recoverable {
                subscriptionUsage = nil
                connectionState = .failed(message)
            }
            revision &+= 1
            return (true, .turnFailed(turnID: activeTurnID, message: message))

        case let .disconnected(reason):
            if let turnIndex = resolveTurnIndex(for: nil), turns[turnIndex].status.isActive {
                closeStreamingTextItems(in: turnIndex)
                resolveOutstandingApprovalsAsCancelled(in: turnIndex)
                let message = reason ?? "Agent disconnected."
                turns[turnIndex].status = .failed(message)
                turns[turnIndex].finishedAt = Date()
            }
            pendingApprovals.removeAll()
            pendingQuestions.removeAll()
            subscriptionUsage = nil
            connectionState = reason.map { .failed($0) } ?? .closed
            revision &+= 1
            return (true, nil)
        }
    }

    private func resolveTurnIndex(for turnID: String?) -> Int? {
        if let turnID, let exact = turns.lastIndex(where: { $0.id == turnID }) {
            return exact
        }
        return turns.indices.last
    }

    private mutating func ensureActiveTurnIndex(for turnID: String?) -> Int {
        if let turnID, let exact = turns.lastIndex(where: { $0.id == turnID }) {
            return exact
        }
        if let last = turns.indices.last, turns[last].status.isActive {
            return last
        }
        let id = turnID ?? nextGeneratedID(prefix: "turn")
        turns.append(AgentTurn(id: id, providerID: providerID, modelID: selectedModelID, userText: "", status: .running))
        return turns.count - 1
    }

    private mutating func appendStreamingText(_ delta: String, itemID: String?, isThinking: Bool, in turnIndex: Int) {
        let now = Date()
        if let itemID {
            let keyedID = isThinking ? "thinking:\(itemID)" : "text:\(itemID)"
            if let idx = turns[turnIndex].items.firstIndex(where: { $0.id == keyedID }) {
                switch turns[turnIndex].items[idx] {
                case let .assistantText(id, existing, _) where !isThinking:
                    turns[turnIndex].items[idx] = .assistantText(id: id, text: existing + delta, isStreaming: true)
                    return
                case let .thinking(id, existing, _, startedAt, durationSeconds) where isThinking:
                    turns[turnIndex].items[idx] = .thinking(
                        id: id,
                        text: existing + delta,
                        isStreaming: true,
                        startedAt: startedAt ?? now,
                        durationSeconds: durationSeconds
                    )
                    return
                default:
                    break
                }
            }
            closeStreamingTextItems(in: turnIndex, now: now)
            if isThinking {
                turns[turnIndex].items.append(.thinking(
                    id: keyedID,
                    text: delta,
                    isStreaming: true,
                    startedAt: now,
                    durationSeconds: nil
                ))
            } else {
                turns[turnIndex].items.append(.assistantText(id: keyedID, text: delta, isStreaming: true))
            }
            return
        }

        if let lastIndex = turns[turnIndex].items.indices.last {
            switch turns[turnIndex].items[lastIndex] {
            case let .assistantText(id, existing, true) where !isThinking:
                turns[turnIndex].items[lastIndex] = .assistantText(id: id, text: existing + delta, isStreaming: true)
                return
            case let .thinking(id, existing, true, startedAt, durationSeconds) where isThinking:
                turns[turnIndex].items[lastIndex] = .thinking(
                    id: id,
                    text: existing + delta,
                    isStreaming: true,
                    startedAt: startedAt ?? now,
                    durationSeconds: durationSeconds
                )
                return
            default:
                break
            }
        }

        closeStreamingTextItems(in: turnIndex, now: now)
        if isThinking {
            turns[turnIndex].items.append(.thinking(
                id: nextGeneratedID(prefix: "thinking"),
                text: delta,
                isStreaming: true,
                startedAt: now,
                durationSeconds: nil
            ))
        } else {
            turns[turnIndex].items.append(.assistantText(id: nextGeneratedID(prefix: "text"), text: delta, isStreaming: true))
        }
    }

    private mutating func closeStreamingTextItems(in turnIndex: Int, now: Date = Date()) {
        for idx in turns[turnIndex].items.indices {
            switch turns[turnIndex].items[idx] {
            case let .assistantText(id, text, true):
                turns[turnIndex].items[idx] = .assistantText(id: id, text: text, isStreaming: false)
            case let .thinking(id, text, true, startedAt, existingDuration):
                let computedDuration: TimeInterval? = existingDuration ?? startedAt.map {
                    max(0, now.timeIntervalSince($0))
                }
                turns[turnIndex].items[idx] = .thinking(
                    id: id,
                    text: text,
                    isStreaming: false,
                    startedAt: startedAt,
                    durationSeconds: computedDuration
                )
            default:
                break
            }
        }
    }

    private mutating func upsertToolCall(_ call: AgentToolCallSnapshot, in turnIndex: Int) {
        let itemID = "tool:\(call.id)"
        if let idx = turns[turnIndex].items.firstIndex(where: { $0.id == itemID }),
           case var .toolCall(existing) = turns[turnIndex].items[idx] {
            if !call.title.isEmpty { existing.title = call.title }
            if call.kind != .other { existing.kind = call.kind }
            existing.status = call.status
            if !call.locations.isEmpty { existing.locations = call.locations }
            if let input = call.rawInput { existing.rawInput = input }
            if let output = call.outputText { existing.outputText = output }
            if !call.diffs.isEmpty { existing.diffs = call.diffs }
            turns[turnIndex].items[idx] = .toolCall(existing)
        } else {
            turns[turnIndex].items.append(.toolCall(call))
        }
    }

    private mutating func updateToolCall(
        callID: String,
        title: String?,
        kind: AgentToolCallKind?,
        status: AgentToolCallStatus?,
        locations: [String]?,
        rawInput: AgentJSONValue?,
        outputText: String?,
        diffs: [AgentFileDiff]?,
        in turnIndex: Int
    ) {
        let itemID = "tool:\(callID)"
        if let idx = turns[turnIndex].items.firstIndex(where: { $0.id == itemID }),
           case var .toolCall(existing) = turns[turnIndex].items[idx] {
            if let title, !title.isEmpty { existing.title = title }
            if let kind, kind != .other { existing.kind = kind }
            if let status { existing.status = status }
            if let locations, !locations.isEmpty { existing.locations = locations }
            if let rawInput { existing.rawInput = rawInput }
            if let outputText { existing.outputText = outputText }
            if let diffs, !diffs.isEmpty { existing.diffs = diffs }
            turns[turnIndex].items[idx] = .toolCall(existing)
        } else {
            let created = AgentToolCallSnapshot(
                id: callID,
                title: title ?? "Tool",
                kind: kind ?? .other,
                status: status ?? .inProgress,
                locations: locations ?? [],
                rawInput: rawInput,
                outputText: outputText,
                diffs: diffs ?? []
            )
            turns[turnIndex].items.append(.toolCall(created))
        }
    }

    private func enrichApprovalDiffs(_ request: AgentApprovalRequest, in turnIndex: Int) -> AgentApprovalRequest {
        guard request.diffs.isEmpty, let callID = request.toolCallID else {
            return request
        }
        let itemID = "tool:\(callID)"
        guard let idx = turns[turnIndex].items.firstIndex(where: { $0.id == itemID }),
              case let .toolCall(call) = turns[turnIndex].items[idx],
              !call.diffs.isEmpty
        else {
            return request
        }
        return AgentApprovalRequest(
            id: request.id,
            toolCallID: request.toolCallID,
            title: request.title,
            subtitle: request.subtitle,
            detail: request.detail,
            kind: request.kind,
            options: request.options,
            diffs: call.diffs,
            expiresAt: request.expiresAt
        )
    }

    private mutating func resolveOutstandingApprovalsAsCancelled(in turnIndex: Int) {
        var resolvedApprovalIDs = Set<String>()
        var resolvedQuestionIDs = Set<String>()
        for idx in turns[turnIndex].items.indices {
            switch turns[turnIndex].items[idx] {
            case let .approval(request, nil):
                turns[turnIndex].items[idx] = .approval(request: request, resolution: .cancelled)
                resolvedApprovalIDs.insert(request.id)
            case let .question(request, nil):
                turns[turnIndex].items[idx] = .question(request: request, resolution: .cancelled)
                resolvedQuestionIDs.insert(request.id)
            default:
                break
            }
        }
        if !resolvedApprovalIDs.isEmpty {
            pendingApprovals.removeAll { resolvedApprovalIDs.contains($0.id) }
        }
        if !resolvedQuestionIDs.isEmpty {
            pendingQuestions.removeAll { resolvedQuestionIDs.contains($0.id) }
        }
    }

    private mutating func nextGeneratedID(prefix: String) -> String {
        generatedItemCounter &+= 1
        return "\(prefix):\(generatedItemCounter)"
    }

    private static func highestGeneratedItemCounter(in turns: [AgentTurn]) -> UInt64 {
        var maxCounter: UInt64 = 0
        func observe(_ rawID: String) {
            guard let colon = rawID.firstIndex(of: ":") else { return }
            let prefix = rawID[..<colon]
            guard prefix == "text"
                || prefix == "thinking"
                || prefix == "turn"
                || prefix == "handoff"
                || prefix == "notice"
                || prefix == "error"
            else { return }
            let suffix = rawID[rawID.index(after: colon)...]
            if let value = UInt64(suffix), value > maxCounter {
                maxCounter = value
            }
        }
        for turn in turns {
            observe(turn.id)
            for item in turn.items {
                observe(item.id)
            }
        }
        return maxCounter
    }
}

/// Protocol-agnostic `@MainActor` state machine that consumes normalized `AgentSessionEvent`s
/// (or full `AgentThreadCoreState` resync snapshots from `santtyd`) and exposes a clean
/// Turn -> TimelineItem model for pure AppKit views.
@MainActor
public final class AgentThreadState {
    public private(set) var core: AgentThreadCoreState

    public var threadID: UUID { core.threadID }
    public var title: String { core.title }
    public var createdAt: Date { core.createdAt }
    public var updatedAt: Date { core.updatedAt }
    public var isPinned: Bool { core.isPinned }
    public var providerID: NativeAgentProviderID { core.providerID }
    public var workingDirectory: String { core.workingDirectory }
    public var connectionState: AgentConnectionState { core.connectionState }
    public var sessionID: String? { core.sessionID }
    public var serverName: String? { core.serverName }
    public var serverVersion: String? { core.serverVersion }
    public var capabilities: NativeAgentCapabilities { core.capabilities }
    public var availableModels: [NativeAgentModelInfo] { core.availableModels }
    public var selectedModelID: String? { core.selectedModelID }
    public var selectedReasoningEffort: String? { core.selectedReasoningEffort }
    public var permissionMode: NativeAgentPermissionMode { core.permissionMode }
    public var availableCommands: [AgentSlashCommand] { core.availableCommands }
    public var subscriptionUsage: AgentSubscriptionUsage? { core.subscriptionUsage }
    public var contextUsage: AgentContextUsage? { core.contextUsage }
    public var turns: [AgentTurn] { core.turns }
    public var pendingApprovals: [AgentApprovalRequest] { core.pendingApprovals }
    public var pendingQuestions: [AgentQuestionRequest] { core.pendingQuestions }
    public var providerBindings: [NativeAgentProviderID: ProviderSessionBinding] { core.providerBindings }
    public var pendingHandoff: AgentPendingHandoff? { core.pendingHandoff }
    public var pendingHandoffFrom: NativeAgentProviderID? { core.pendingHandoffFrom }
    public var revision: UInt64 { core.revision }

    public var onChange: (() -> Void)?
    public var onNotableTransition: ((AgentNotableTransition) -> Void)?

    public init(
        threadID: UUID = UUID(),
        providerID: NativeAgentProviderID,
        workingDirectory: String,
        permissionMode: NativeAgentPermissionMode = .ask
    ) {
        self.core = AgentThreadCoreState(
            threadID: threadID,
            providerID: providerID,
            workingDirectory: workingDirectory,
            permissionMode: permissionMode
        )
    }

    public var isBusy: Bool { core.isBusy }
    public var availablePermissionModes: [NativeAgentPermissionMode] { core.availablePermissionModes }
    public var conversationTitle: String? { core.conversationTitle }
    public var lastCompletedTurnID: String? { core.lastCompletedTurnID }
    public var selectedModelInfo: NativeAgentModelInfo? { core.selectedModelInfo }

    public func resumableNativeSessionID(for targetProvider: NativeAgentProviderID) -> String? {
        core.resumableNativeSessionID(for: targetProvider)
    }

    public func handoffRequirement(
        for targetProvider: NativeAgentProviderID,
        from sourceProvider: NativeAgentProviderID?
    ) -> AgentPendingHandoff? {
        core.handoffRequirement(for: targetProvider, from: sourceProvider)
    }

    public func applyRuntimeSnapshot(_ snapshot: AgentThreadCoreState) {
        let nextRevision = max(core.revision &+ 1, snapshot.revision)
        core = snapshot
        core.validatePermissionMode()
        core.revision = nextRevision
        onChange?()
    }

    public func markConnecting() {
        core.markConnecting()
        onChange?()
    }

    public func updatePermissionMode(_ mode: NativeAgentPermissionMode) {
        if core.updatePermissionMode(mode) {
            onChange?()
        }
    }

    public func setTurnChangesSummary(_ summary: AgentTurnChangesSummary?, forTurnID turnID: String) {
        if core.setTurnChangesSummary(summary, forTurnID: turnID) {
            onChange?()
        }
    }

    public func beginUserTurn(
        turnID: String = UUID().uuidString,
        text: String,
        imagePaths: [String] = []
    ) {
        core.beginUserTurn(turnID: turnID, text: text, imagePaths: imagePaths)
        onChange?()
    }

    public func prepareProviderSwitch(to nextProvider: NativeAgentProviderID) {
        if core.prepareProviderSwitch(to: nextProvider) {
            onChange?()
        }
    }

    public func markNeedsHandoff(from sourceProvider: NativeAgentProviderID?) {
        if core.markNeedsHandoff(from: sourceProvider) {
            onChange?()
        }
    }

    public func clearPendingHandoff() {
        core.clearPendingHandoff()
    }

    public func restore(from persisted: PersistedAgentThread) {
        core.restore(from: persisted)
        onChange?()
    }

    public func snapshotForPersistence() -> PersistedAgentThread {
        core.snapshotForPersistence()
    }

    public func updateModelSelection(modelID: String, reasoningEffort: String?) {
        core.updateModelSelection(modelID: modelID, reasoningEffort: reasoningEffort)
        onChange?()
    }

    public func resetForNewThread() {
        core.resetForNewThread()
        onChange?()
    }

    public func apply(_ event: AgentSessionEvent) {
        let result = core.apply(event)
        if result.changed {
            onChange?()
        }
        if let transition = result.transition {
            onNotableTransition?(transition)
        }
    }
}
