import Foundation

/// Lightweight index entry persisted in `index.json` for sub-millisecond session listing.
public struct AgentThreadSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var title: String
    public var workingDirectory: String
    public var activeProviderID: NativeAgentProviderID
    public var activeModelID: String?
    public var activeReasoningEffort: String?
    public var turnCount: Int
    public var lastPreview: String
    public let createdAt: Date
    public var updatedAt: Date
    public var isPinned: Bool
    public var isArchived: Bool

    public init(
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
public struct ProviderSessionBinding: Codable, Sendable, Equatable {
    public let providerID: NativeAgentProviderID
    public var nativeSessionID: String
    public var lastSyncedTurnID: String?
    public var updatedAt: Date

    public init(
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

public struct PersistedFileDiff: Codable, Sendable, Equatable {
    public let path: String
    public let oldText: String?
    public let newText: String
    public let unifiedPatch: String?
    public let startLine: Int?

    public init(from diff: AgentFileDiff, maxChars: Int = 8_192) {
        self.path = diff.path
        self.oldText = diff.oldText.map { String($0.prefix(maxChars)) }
        self.newText = String(diff.newText.prefix(maxChars))
        self.unifiedPatch = diff.unifiedPatch.map { String($0.prefix(maxChars)) }
        self.startLine = diff.startLine
    }

    public func toDomain() -> AgentFileDiff {
        AgentFileDiff(
            path: path,
            oldText: oldText,
            newText: newText,
            unifiedPatch: unifiedPatch,
            startLine: startLine
        )
    }
}

public struct PersistedToolCall: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let kind: AgentToolCallKind
    public let status: AgentToolCallStatus
    public let locations: [String]
    public let outputText: String?
    public let diffs: [PersistedFileDiff]

    public init(from call: AgentToolCallSnapshot, maxOutputChars: Int = 16_384) {
        self.id = call.id
        self.title = call.title
        self.kind = call.kind
        self.status = call.status
        self.locations = Array(call.locations.prefix(32))
        self.outputText = call.outputText.map { String($0.prefix(maxOutputChars)) }
        self.diffs = Array(call.diffs.prefix(16)).map { PersistedFileDiff(from: $0) }
    }

    public func toDomain() -> AgentToolCallSnapshot {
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

public struct PersistedPlanEntry: Codable, Sendable, Equatable {
    public let content: String
    public let status: AgentPlanStatus
    public let priority: String?

    public init(from entry: AgentPlanEntry) {
        self.content = entry.content
        self.status = entry.status
        self.priority = entry.priority
    }

    public func toDomain() -> AgentPlanEntry {
        AgentPlanEntry(content: content, status: status, priority: priority)
    }
}

public struct PersistedTokenUsage: Codable, Sendable, Equatable {
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cachedTokens: Int?
    public let costUSD: Double?

    public init(from usage: AgentTokenUsage) {
        self.inputTokens = usage.inputTokens
        self.outputTokens = usage.outputTokens
        self.cachedTokens = usage.cachedTokens
        self.costUSD = usage.costUSD
    }

    public func toDomain() -> AgentTokenUsage {
        AgentTokenUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cachedTokens: cachedTokens,
            costUSD: costUSD
        )
    }
}

public enum PersistedTimelineItem: Codable, Sendable, Equatable {
    case assistantText(id: String, text: String)
    case thinking(id: String, text: String, durationSeconds: TimeInterval? = nil)
    case toolCall(PersistedToolCall)
    case resolvedApproval(id: String, title: String, outcomeLabel: String)
    case resolvedQuestion(request: AgentQuestionRequest, resolution: AgentQuestionResolution)
    case plan(id: String, entries: [PersistedPlanEntry])
    case handoff(id: String, fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID)
    case notice(id: String, text: String)
    case error(id: String, text: String)

    public init?(from item: AgentTimelineItem) {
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

    public func toDomain() -> AgentTimelineItem {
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

public enum PersistedTurnStatus: Codable, Sendable, Equatable {
    case completed(AgentStopReason)
    case failed(String)

    public init(from status: AgentTurnStatus) {
        switch status {
        case .running, .waitingApproval:
            self = .completed(.cancelled)
        case let .completed(reason):
            self = .completed(reason)
        case let .failed(message):
            self = .failed(message)
        }
    }

    public func toDomain() -> AgentTurnStatus {
        switch self {
        case let .completed(reason): .completed(reason)
        case let .failed(message): .failed(message)
        }
    }
}

public struct PersistedAgentTurn: Codable, Sendable, Equatable {
    public let id: String
    public let providerID: NativeAgentProviderID?
    public let modelID: String?
    public let userText: String
    public let userImages: [String]?
    public let status: PersistedTurnStatus
    public let items: [PersistedTimelineItem]
    public let usage: PersistedTokenUsage?
    public let changesSummary: AgentTurnChangesSummary?
    public let startedAt: Date
    public let finishedAt: Date?

    public init(from turn: AgentTurn) {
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

    public func toDomain(defaultProviderID: NativeAgentProviderID) -> AgentTurn {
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

public struct AgentThreadForkOrigin: Codable, Sendable, Equatable {
    public let threadID: UUID
    public let turnID: String
    public let title: String
    public let turnNumber: Int
}

/// Complete durable representation of one Santty-owned Agent Thread (`<threadID>.json`).
public struct PersistedAgentThread: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int = Self.currentVersion
    public var forkOrigin: AgentThreadForkOrigin?
    public var summary: AgentThreadSummary
    public var providerBindings: [String: ProviderSessionBinding]
    public var turns: [PersistedAgentTurn]

    public init(
        summary: AgentThreadSummary,
        providerBindings: [String: ProviderSessionBinding],
        turns: [PersistedAgentTurn],
        forkOrigin: AgentThreadForkOrigin? = nil
    ) {
        self.forkOrigin = forkOrigin
        self.summary = summary
        self.providerBindings = providerBindings
        self.turns = turns
    }
}
