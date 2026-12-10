import Foundation

/// Lightweight index entry persisted in `index.json` for sub-millisecond session listing.
struct AgentThreadSummary: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    var title: String
    var workingDirectory: String
    var activeProviderID: NativeAgentProviderID
    var activeModelID: String?
    var activeReasoningEffort: String?
    var turnCount: Int
    var lastPreview: String
    let createdAt: Date
    var updatedAt: Date
    var isPinned: Bool
    var isArchived: Bool

    init(
        id: UUID,
        title: String,
        workingDirectory: String,
        activeProviderID: NativeAgentProviderID,
        activeModelID: String? = nil,
        activeReasoningEffort: String? = nil,
        turnCount: Int = 0,
        lastPreview: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        isPinned: Bool = false,
        isArchived: Bool = false
    ) {
        self.id = id
        self.title = title
        self.workingDirectory = workingDirectory
        self.activeProviderID = activeProviderID
        self.activeModelID = activeModelID
        self.activeReasoningEffort = activeReasoningEffort
        self.turnCount = turnCount
        self.lastPreview = lastPreview
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isPinned = isPinned
        self.isArchived = isArchived
    }
}

/// Maps a provider used in this thread to its native backend session ID and last synchronized turn.
struct ProviderSessionBinding: Codable, Sendable, Equatable {
    let providerID: NativeAgentProviderID
    var nativeSessionID: String
    var lastSyncedTurnID: String?
    var updatedAt: Date

    init(
        providerID: NativeAgentProviderID,
        nativeSessionID: String,
        lastSyncedTurnID: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.providerID = providerID
        self.nativeSessionID = nativeSessionID
        self.lastSyncedTurnID = lastSyncedTurnID
        self.updatedAt = updatedAt
    }
}

struct PersistedFileDiff: Codable, Sendable, Equatable {
    let path: String
    let oldText: String?
    let newText: String
    let unifiedPatch: String?
    let startLine: Int?

    init(from diff: AgentFileDiff, maxChars: Int = 8_192) {
        self.path = diff.path
        self.oldText = diff.oldText.map { String($0.prefix(maxChars)) }
        self.newText = String(diff.newText.prefix(maxChars))
        self.unifiedPatch = diff.unifiedPatch.map { String($0.prefix(maxChars)) }
        self.startLine = diff.startLine
    }

    func toDomain() -> AgentFileDiff {
        AgentFileDiff(
            path: path,
            oldText: oldText,
            newText: newText,
            unifiedPatch: unifiedPatch,
            startLine: startLine
        )
    }
}

struct PersistedToolCall: Codable, Sendable, Equatable {
    let id: String
    let title: String
    let kind: AgentToolCallKind
    let status: AgentToolCallStatus
    let locations: [String]
    let outputText: String?
    let diffs: [PersistedFileDiff]

    init(from call: AgentToolCallSnapshot, maxOutputChars: Int = 16_384) {
        self.id = call.id
        self.title = call.title
        self.kind = call.kind
        self.status = call.status
        self.locations = Array(call.locations.prefix(32))
        self.outputText = call.outputText.map { String($0.prefix(maxOutputChars)) }
        self.diffs = Array(call.diffs.prefix(16)).map { PersistedFileDiff(from: $0) }
    }

    func toDomain() -> AgentToolCallSnapshot {
        AgentToolCallSnapshot(
            id: id,
            title: title,
            kind: kind,
            status: status,
            locations: locations,
            rawInput: nil,
            outputText: outputText,
            diffs: diffs.map { $0.toDomain() }
        )
    }
}

struct PersistedPlanEntry: Codable, Sendable, Equatable {
    let content: String
    let status: AgentPlanStatus
    let priority: String?

    init(from entry: AgentPlanEntry) {
        self.content = entry.content
        self.status = entry.status
        self.priority = entry.priority
    }

    func toDomain() -> AgentPlanEntry {
        AgentPlanEntry(content: content, status: status, priority: priority)
    }
}

struct PersistedTokenUsage: Codable, Sendable, Equatable {
    let inputTokens: Int?
    let outputTokens: Int?
    let cachedTokens: Int?
    let costUSD: Double?

    init(from usage: AgentTokenUsage) {
        self.inputTokens = usage.inputTokens
        self.outputTokens = usage.outputTokens
        self.cachedTokens = usage.cachedTokens
        self.costUSD = usage.costUSD
    }

    func toDomain() -> AgentTokenUsage {
        AgentTokenUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cachedTokens: cachedTokens,
            costUSD: costUSD
        )
    }
}

enum PersistedTimelineItem: Codable, Sendable, Equatable {
    case assistantText(id: String, text: String)
    case thinking(id: String, text: String, durationSeconds: TimeInterval? = nil)
    case toolCall(PersistedToolCall)
    case resolvedApproval(id: String, title: String, outcomeLabel: String)
    case resolvedQuestion(request: AgentQuestionRequest, resolution: AgentQuestionResolution)
    case plan(id: String, entries: [PersistedPlanEntry])
    case handoff(id: String, fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID)
    case notice(id: String, text: String)
    case error(id: String, text: String)

    init?(from item: AgentTimelineItem) {
        switch item {
        case let .assistantText(id, text, _):
            self = .assistantText(id: id, text: text)
        case let .thinking(id, text, _, _, durationSeconds):
            self = .thinking(id: id, text: String(text.prefix(16_384)), durationSeconds: durationSeconds)
        case let .toolCall(call):
            self = .toolCall(PersistedToolCall(from: call))
        case let .approval(request, resolution):
            guard let resolution else { return nil }
            let label: String
            switch resolution {
            case let .selected(optionID):
                label = request.options.first(where: { $0.id == optionID })?.label ?? optionID
            case .cancelled:
                label = "Skipped"
            }
            self = .resolvedApproval(id: request.id, title: request.title, outcomeLabel: label)
        case let .question(request, resolution):
            guard let resolution else { return nil }
            self = .resolvedQuestion(
                request: request,
                resolution: resolution.sanitizedForDisplay(using: request)
            )
        case let .plan(id, entries):
            self = .plan(id: id, entries: entries.map { PersistedPlanEntry(from: $0) })
        case let .handoff(id, from, to):
            self = .handoff(id: id, fromProvider: from, toProvider: to)
        case let .notice(id, text):
            self = .notice(id: id, text: text)
        case let .error(id, text):
            self = .error(id: id, text: text)
        }
    }

    func toDomain() -> AgentTimelineItem {
        switch self {
        case let .assistantText(id, text):
            return .assistantText(id: id, text: text, isStreaming: false)
        case let .thinking(id, text, durationSeconds):
            return .thinking(id: id, text: text, isStreaming: false, startedAt: nil, durationSeconds: durationSeconds)
        case let .toolCall(call):
            return .toolCall(call.toDomain())
        case let .resolvedApproval(id, title, outcomeLabel):
            let request = AgentApprovalRequest(
                id: id,
                toolCallID: nil,
                title: title,
                detail: nil,
                kind: .other,
                options: [AgentApprovalOption(id: outcomeLabel, label: outcomeLabel, kind: .other)]
            )
            return .approval(request: request, resolution: .selected(optionID: outcomeLabel))
        case let .resolvedQuestion(request, resolution):
            return .question(request: request, resolution: resolution.sanitizedForDisplay(using: request))
        case let .plan(id, entries):
            return .plan(id: id, entries: entries.map { $0.toDomain() })
        case let .handoff(id, from, to):
            return .handoff(id: id, fromProvider: from, toProvider: to)
        case let .notice(id, text):
            return .notice(id: id, text: text)
        case let .error(id, text):
            return .error(id: id, text: text)
        }
    }
}

enum PersistedTurnStatus: Codable, Sendable, Equatable {
    case completed(AgentStopReason)
    case failed(String)

    init(from status: AgentTurnStatus) {
        switch status {
        case .running, .waitingApproval:
            self = .completed(.cancelled)
        case let .completed(reason):
            self = .completed(reason)
        case let .failed(message):
            self = .failed(message)
        }
    }

    func toDomain() -> AgentTurnStatus {
        switch self {
        case let .completed(reason): .completed(reason)
        case let .failed(message): .failed(message)
        }
    }
}

struct PersistedAgentTurn: Codable, Sendable, Equatable {
    let id: String
    let providerID: NativeAgentProviderID?
    let modelID: String?
    let userText: String
    let userImages: [String]?
    let status: PersistedTurnStatus
    let items: [PersistedTimelineItem]
    let usage: PersistedTokenUsage?
    let changesSummary: AgentTurnChangesSummary?
    let startedAt: Date
    let finishedAt: Date?

    init(from turn: AgentTurn) {
        self.id = turn.id
        self.providerID = turn.providerID
        self.modelID = turn.modelID
        self.userText = turn.userText
        self.userImages = turn.userImages.isEmpty ? nil : Array(turn.userImages.prefix(16))
        self.status = PersistedTurnStatus(from: turn.status)
        self.items = turn.items.compactMap { PersistedTimelineItem(from: $0) }
        self.usage = turn.usage.map { PersistedTokenUsage(from: $0) }
        self.changesSummary = turn.changesSummary.flatMap { $0.isEmpty ? nil : $0.trimmedForPersistence() }
        self.startedAt = turn.startedAt
        self.finishedAt = turn.finishedAt
    }

    func toDomain(defaultProviderID: NativeAgentProviderID) -> AgentTurn {
        AgentTurn(
            id: id,
            providerID: providerID ?? defaultProviderID,
            modelID: modelID,
            userText: userText,
            userImages: userImages ?? [],
            status: status.toDomain(),
            items: items.map { $0.toDomain() },
            usage: usage?.toDomain(),
            changesSummary: changesSummary,
            startedAt: startedAt,
            finishedAt: finishedAt
        )
    }
}

/// Complete durable representation of one Santty-owned Agent Thread (`<threadID>.json`).
struct PersistedAgentThread: Codable, Sendable, Equatable {
    static let currentVersion = 1

    var version: Int = Self.currentVersion
    var summary: AgentThreadSummary
    var providerBindings: [String: ProviderSessionBinding]
    var turns: [PersistedAgentTurn]

    init(
        summary: AgentThreadSummary,
        providerBindings: [String: ProviderSessionBinding],
        turns: [PersistedAgentTurn]
    ) {
        self.summary = summary
        self.providerBindings = providerBindings
        self.turns = turns
    }
}
