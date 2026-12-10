import Foundation

enum AgentConnectionState: Sendable, Equatable {
    case idle
    case connecting
    case ready(sessionID: String)
    case failed(String)
    case closed
}

enum AgentTurnStatus: Sendable, Equatable {
    case running
    case waitingApproval
    case completed(AgentStopReason)
    case failed(String)

    var isActive: Bool {
        switch self {
        case .running, .waitingApproval: true
        case .completed, .failed: false
        }
    }
}

enum AgentTimelineItem: Sendable, Equatable, Identifiable {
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

    var id: String {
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

struct AgentTurn: Sendable, Equatable, Identifiable {
    let id: String
    let providerID: NativeAgentProviderID?
    let modelID: String?
    let userText: String
    let userImages: [String]
    var status: AgentTurnStatus
    var items: [AgentTimelineItem]
    var usage: AgentTokenUsage?
    var changesSummary: AgentTurnChangesSummary?
    let startedAt: Date
    var finishedAt: Date?

    init(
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

enum AgentNotableTransition: Sendable, Equatable {
    case waitingApproval(request: AgentApprovalRequest)
    case waitingQuestion(request: AgentQuestionRequest)
    case turnCompleted(turnID: String, stopReason: AgentStopReason)
    case turnFailed(turnID: String?, message: String)
}

enum AgentPendingHandoff: Sendable, Equatable {
    /// Target provider has no reusable native session; inject full budgeted prior history.
    case full(fromProvider: NativeAgentProviderID?)
    /// Target provider's native session is being resumed; inject only turns strictly after `sinceTurnID`.
    case delta(fromProvider: NativeAgentProviderID, sinceTurnID: String)

    var fromProvider: NativeAgentProviderID? {
        switch self {
        case let .full(fromProvider): fromProvider
        case let .delta(fromProvider, _): fromProvider
        }
    }

    var builderMode: AgentContextHandoffBuilder.Mode {
        switch self {
        case .full: .full
        case let .delta(_, sinceTurnID): .delta(sinceTurnID: sinceTurnID)
        }
    }
}

/// Protocol-agnostic `@MainActor` state machine that consumes normalized `AgentSessionEvent`s
/// and exposes a clean Turn -> TimelineItem model for pure AppKit views.
@MainActor
final class AgentThreadState {
    private(set) var threadID: UUID
    private(set) var title: String
    private(set) var createdAt: Date
    private(set) var updatedAt: Date
    private(set) var isPinned: Bool = false

    private(set) var providerID: NativeAgentProviderID
    private(set) var workingDirectory: String
    private(set) var connectionState: AgentConnectionState = .idle
    private(set) var sessionID: String?
    private(set) var serverName: String?
    private(set) var serverVersion: String?
    private(set) var capabilities = NativeAgentCapabilities()
    private(set) var availableModels: [NativeAgentModelInfo] = []
    private(set) var selectedModelID: String?
    private(set) var selectedReasoningEffort: String?
    private(set) var permissionMode: NativeAgentPermissionMode = .ask
    private(set) var availableCommands: [AgentSlashCommand] = []
    private(set) var turns: [AgentTurn] = []
    private(set) var pendingApprovals: [AgentApprovalRequest] = []
    private(set) var pendingQuestions: [AgentQuestionRequest] = []
    private(set) var providerBindings: [NativeAgentProviderID: ProviderSessionBinding] = [:]
    private(set) var pendingHandoff: AgentPendingHandoff?
    var pendingHandoffFrom: NativeAgentProviderID? { pendingHandoff?.fromProvider }
    private(set) var revision: UInt64 = 0

    var onChange: (() -> Void)?
    var onNotableTransition: ((AgentNotableTransition) -> Void)?

    private var generatedItemCounter: UInt64 = 0

    init(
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
        self.permissionMode = permissionMode
    }

    var isBusy: Bool {
        turns.last?.status.isActive == true
    }

    var availablePermissionModes: [NativeAgentPermissionMode] {
        if case .ready = connectionState {
            return capabilities.effectivePermissionModes
        }
        if capabilities.supportsPermissionModes {
            return capabilities.effectivePermissionModes
        }
        return providerID == .pi ? [] : NativeAgentPermissionMode.allCases
    }

    /// Returns the conversation title once available (derived from the first turn or restored
    /// from persistence), or `nil` while the thread is still an untitled new chat.
    var conversationTitle: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "New Chat", turns.isEmpty { return nil }
        return trimmed
    }

    var lastCompletedTurnID: String? {
        turns.last(where: { !$0.status.isActive })?.id
    }

    /// Returns a native backend session ID that can be resumed directly (either already
    /// up to date or eligible for incremental delta handoff), or `nil` if this provider
    /// has never participated in this thread or its synced anchor turn is no longer present.
    func resumableNativeSessionID(for targetProvider: NativeAgentProviderID) -> String? {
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

    /// Computes whether switching to / restoring `targetProvider` requires no handoff,
    /// an incremental `.delta` handoff into its resumed session, or a `.full` handoff.
    func handoffRequirement(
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

    func markConnecting() {
        connectionState = .connecting
        bumpRevision()
    }

    func updatePermissionMode(_ mode: NativeAgentPermissionMode) {
        guard permissionMode != mode else { return }
        permissionMode = mode
        bumpRevision()
    }

    func setTurnChangesSummary(_ summary: AgentTurnChangesSummary?, forTurnID turnID: String) {
        guard let idx = turns.lastIndex(where: { $0.id == turnID }) else { return }
        let normalized = summary?.isEmpty == true ? nil : summary
        guard turns[idx].changesSummary != normalized else { return }
        turns[idx].changesSummary = normalized
        updatedAt = Date()
        bumpRevision()
    }

    func beginUserTurn(
        turnID: String = UUID().uuidString,
        text: String,
        imagePaths: [String] = []
    ) {
        if turns.isEmpty || title == "New Chat" {
            let derived = Self.deriveTitle(from: text)
            if !derived.isEmpty {
                title = derived
            } else if let firstImage = imagePaths.first {
                let name = (firstImage as NSString).lastPathComponent
                title = name.isEmpty ? "Image" : Self.deriveTitle(from: name)
            }
        }
        let turn = AgentTurn(
            id: turnID,
            providerID: providerID,
            modelID: selectedModelID,
            userText: text,
            userImages: imagePaths,
            status: .running
        )
        turns.append(turn)
        updatedAt = Date()
        bumpRevision()
    }

    func prepareProviderSwitch(to nextProvider: NativeAgentProviderID) {
        guard nextProvider != providerID else { return }
        let previous = providerID
        providerID = nextProvider
        connectionState = .idle
        sessionID = nil
        serverName = nil
        serverVersion = nil
        capabilities = NativeAgentCapabilities()
        availableModels = []
        selectedModelID = nil
        selectedReasoningEffort = nil
        availableCommands = []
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
        bumpRevision()
    }

    func markNeedsHandoff(from sourceProvider: NativeAgentProviderID?) {
        guard !turns.isEmpty else { return }
        pendingHandoff = .full(fromProvider: sourceProvider ?? pendingHandoff?.fromProvider ?? providerID)
        bumpRevision()
    }

    func clearPendingHandoff() {
        pendingHandoff = nil
    }

    func restore(from persisted: PersistedAgentThread) {
        threadID = persisted.summary.id
        title = persisted.summary.title
        createdAt = persisted.summary.createdAt
        updatedAt = persisted.summary.updatedAt
        isPinned = persisted.summary.isPinned
        providerID = persisted.summary.activeProviderID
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
        pendingApprovals = []
        pendingQuestions = []
        turns = persisted.turns.map { $0.toDomain(defaultProviderID: persisted.summary.activeProviderID) }

        var restoredBindings: [NativeAgentProviderID: ProviderSessionBinding] = [:]
        for (_, binding) in persisted.providerBindings {
            restoredBindings[binding.providerID] = binding
        }
        providerBindings = restoredBindings
        pendingHandoff = handoffRequirement(for: providerID, from: turns.last?.providerID ?? providerID)
        bumpRevision()
    }

    func snapshotForPersistence() -> PersistedAgentThread {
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
            turns: turns.map { PersistedAgentTurn(from: $0) }
        )
    }

    var selectedModelInfo: NativeAgentModelInfo? {
        guard let selectedModelID else { return availableModels.first }
        return availableModels.first { $0.id == selectedModelID } ?? availableModels.first
    }

    func updateModelSelection(modelID: String, reasoningEffort: String?) {
        selectedModelID = modelID
        selectedReasoningEffort = reasoningEffort
        bumpRevision()
    }

    func resetForNewThread() {
        threadID = UUID()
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
        turns = []
        pendingApprovals = []
        pendingQuestions = []
        providerBindings = [:]
        pendingHandoff = nil
        bumpRevision()
    }

    private static func deriveTitle(from text: String) -> String {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let cleaned = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }
        return cleaned.count > 64 ? String(cleaned.prefix(61)) + "…" : cleaned
    }

    func apply(_ event: AgentSessionEvent) {
        switch event {
        case let .sessionReady(sessionID, serverName, serverVersion, capabilities, models, selectedModelID, selectedReasoningEffort):
            self.sessionID = sessionID
            self.serverName = serverName
            self.serverVersion = serverVersion
            self.capabilities = capabilities
            let supportedModes = capabilities.effectivePermissionModes
            if !supportedModes.isEmpty, !supportedModes.contains(self.permissionMode) {
                self.permissionMode = supportedModes.contains(.ask) ? .ask : supportedModes[0]
            }
            self.availableModels = models
            if let selectedModelID {
                self.selectedModelID = selectedModelID
                self.selectedReasoningEffort = selectedReasoningEffort
            } else if let selectedReasoningEffort {
                self.selectedReasoningEffort = selectedReasoningEffort
            }
            self.connectionState = .ready(sessionID: sessionID)
            let existingSync = providerBindings[providerID]?.nativeSessionID == sessionID
                ? providerBindings[providerID]?.lastSyncedTurnID
                : (turns.isEmpty ? nil : nil)
            providerBindings[providerID] = ProviderSessionBinding(
                providerID: providerID,
                nativeSessionID: sessionID,
                lastSyncedTurnID: existingSync,
                updatedAt: Date()
            )
            bumpRevision()

        case let .commandsUpdated(commands):
            self.availableCommands = commands
            bumpRevision()

        case let .modelChanged(modelID, reasoningEffort):
            self.selectedModelID = modelID
            self.selectedReasoningEffort = reasoningEffort
            bumpRevision()

        case let .turnStarted(turnID):
            if turns.firstIndex(where: { $0.id == turnID }) == nil {
                turns.append(AgentTurn(id: turnID, userText: "", status: .running))
            }
            bumpRevision()

        case let .textDelta(turnID, itemID, delta):
            guard !delta.isEmpty else { return }
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            appendStreamingText(delta, itemID: itemID, isThinking: false, in: turnIndex)
            bumpRevision()

        case let .thinkingDelta(turnID, itemID, delta):
            guard !delta.isEmpty else { return }
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            appendStreamingText(delta, itemID: itemID, isThinking: true, in: turnIndex)
            bumpRevision()

        case let .toolCallStarted(turnID, call):
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            closeStreamingTextItems(in: turnIndex)
            upsertToolCall(call, in: turnIndex)
            bumpRevision()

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
            bumpRevision()

        case let .approvalRequested(request):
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
            bumpRevision()
            onNotableTransition?(.waitingApproval(request: enrichedRequest))

        case let .approvalAutoApproved(request, decision):
            let turnIndex = ensureActiveTurnIndex(for: nil)
            if let existingIndex = turns[turnIndex].items.firstIndex(where: { $0.id == "approval:\(request.id)" }) {
                turns[turnIndex].items[existingIndex] = .approval(request: request, resolution: decision)
            } else {
                turns[turnIndex].items.append(.approval(request: request, resolution: decision))
            }
            bumpRevision()

        case let .approvalResolved(requestID, decision):
            pendingApprovals.removeAll { $0.id == requestID }
            for turnIdx in turns.indices.reversed() {
                if let itemIdx = turns[turnIdx].items.firstIndex(where: { $0.id == "approval:\(requestID)" }),
                   case let .approval(request, _) = turns[turnIdx].items[itemIdx] {
                    turns[turnIdx].items[itemIdx] = .approval(request: request, resolution: decision)
                    break
                }
            }
            if pendingApprovals.isEmpty, pendingQuestions.isEmpty {
                for turnIdx in turns.indices where turns[turnIdx].status == .waitingApproval {
                    turns[turnIdx].status = .running
                }
            }
            bumpRevision()

        case let .questionRequested(request):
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
            bumpRevision()
            onNotableTransition?(.waitingQuestion(request: request))

        case let .questionResolved(requestID, resolution):
            pendingQuestions.removeAll { $0.id == requestID }
            for turnIdx in turns.indices.reversed() {
                if let itemIdx = turns[turnIdx].items.firstIndex(where: { $0.id == "question:\(requestID)" }),
                   case let .question(request, _) = turns[turnIdx].items[itemIdx] {
                    let sanitized = resolution.sanitizedForDisplay(using: request)
                    turns[turnIdx].items[itemIdx] = .question(request: request, resolution: sanitized)
                    break
                }
            }
            if pendingApprovals.isEmpty, pendingQuestions.isEmpty {
                for turnIdx in turns.indices where turns[turnIdx].status == .waitingApproval {
                    turns[turnIdx].status = .running
                }
            }
            bumpRevision()

        case let .planUpdated(turnID, entries):
            let turnIndex = ensureActiveTurnIndex(for: turnID)
            let planID = "plan:\(turns[turnIndex].id)"
            if let existing = turns[turnIndex].items.firstIndex(where: { $0.id == planID }) {
                turns[turnIndex].items[existing] = .plan(id: planID, entries: entries)
            } else {
                turns[turnIndex].items.append(.plan(id: planID, entries: entries))
            }
            bumpRevision()

        case let .turnCompleted(turnID, stopReason, usage):
            guard let turnIndex = resolveTurnIndex(for: turnID) else { return }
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
            bumpRevision()
            onNotableTransition?(.turnCompleted(turnID: completedTurnID, stopReason: stopReason))

        case let .notice(text):
            let turnIndex = ensureActiveTurnIndex(for: nil)
            turns[turnIndex].items.append(.notice(id: nextGeneratedID(prefix: "notice"), text: text))
            bumpRevision()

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
                connectionState = .failed(message)
            }
            bumpRevision()
            onNotableTransition?(.turnFailed(turnID: activeTurnID, message: message))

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
            connectionState = reason.map { .failed($0) } ?? .closed
            bumpRevision()
        }
    }

    private func resolveTurnIndex(for turnID: String?) -> Int? {
        if let turnID, let exact = turns.lastIndex(where: { $0.id == turnID }) {
            return exact
        }
        return turns.indices.last
    }

    private func ensureActiveTurnIndex(for turnID: String?) -> Int {
        if let turnID, let exact = turns.lastIndex(where: { $0.id == turnID }) {
            return exact
        }
        if let last = turns.indices.last, turns[last].status.isActive {
            return last
        }
        let id = turnID ?? nextGeneratedID(prefix: "turn")
        turns.append(AgentTurn(id: id, userText: "", status: .running))
        return turns.count - 1
    }

    private func appendStreamingText(_ delta: String, itemID: String?, isThinking: Bool, in turnIndex: Int) {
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

        // No explicit itemID (common in ACP chunk notifications): coalesce onto the trailing matching streaming item.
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

    private func closeStreamingTextItems(in turnIndex: Int, now: Date = Date()) {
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

    private func upsertToolCall(_ call: AgentToolCallSnapshot, in turnIndex: Int) {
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

    private func updateToolCall(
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
            diffs: call.diffs
        )
    }

    private func resolveOutstandingApprovalsAsCancelled(in turnIndex: Int) {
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

    private func nextGeneratedID(prefix: String) -> String {
        generatedItemCounter &+= 1
        return "\(prefix):\(generatedItemCounter)"
    }

    private func bumpRevision() {
        revision &+= 1
        onChange?()
    }
}
