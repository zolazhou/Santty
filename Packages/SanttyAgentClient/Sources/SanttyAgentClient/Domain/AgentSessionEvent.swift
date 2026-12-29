import Foundation

public enum AgentToolCallKind: String, Codable, Sendable, Equatable {
    case read
    case edit
    case delete
    case move
    case search
    case execute
    case think
    case fetch
    case mcp
    case other

    public init(rawACPValue: String?) {
        switch rawACPValue?.lowercased() {
        case "read": self = .read
        case "edit": self = .edit
        case "delete": self = .delete
        case "move": self = .move
        case "search": self = .search
        case "execute", "bash", "command", "terminal": self = .execute
        case "think": self = .think
        case "fetch", "web": self = .fetch
        case "mcp", "mcp_tool", "mcptool", "mcptoolcall": self = .mcp
        default: self = .other
        }
    }

    public static func isExplicitMCPToolName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("mcp__") {
            let remainder = String(trimmed.dropFirst(5))
            return !remainder.isEmpty
        }
        if lower.hasPrefix("mcp:") || lower.hasPrefix("mcp/") {
            let rest = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            return !rest.isEmpty
        }
        return false
    }
}

public enum AgentToolCallStatus: String, Codable, Sendable, Equatable {
    case pending
    case inProgress
    case completed
    case failed

    public init(rawACPValue: String?) {
        switch rawACPValue?.lowercased() {
        case "pending": self = .pending
        case "in_progress", "inprogress", "running": self = .inProgress
        case "completed", "complete", "done", "success": self = .completed
        case "failed", "error", "cancelled", "canceled": self = .failed
        default: self = .inProgress
        }
    }
}

public struct AgentFileDiff: Codable, Sendable, Equatable, Hashable {
    public let path: String
    public let oldText: String?
    public let newText: String
    public let unifiedPatch: String?
    public let startLine: Int?

    public init(
        path: String,
        oldText: String?,
        newText: String,
        unifiedPatch: String? = nil,
        startLine: Int? = nil
    ) {
        self.path = path
        self.oldText = oldText
        self.newText = newText
        self.unifiedPatch = unifiedPatch
        self.startLine = startLine
    }
}

public struct AgentToolCallSnapshot: Codable, Sendable, Equatable {
    public let id: String
    public var title: String
    public var kind: AgentToolCallKind
    public var status: AgentToolCallStatus
    public var locations: [String]
    public var rawInput: AgentJSONValue?
    public var outputText: String?
    public var diffs: [AgentFileDiff]

    public init(
        id: String,
        title: String,
        kind: AgentToolCallKind = .other,
        status: AgentToolCallStatus = .inProgress,
        locations: [String] = [],
        rawInput: AgentJSONValue? = nil,
        outputText: String? = nil,
        diffs: [AgentFileDiff] = []
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.status = status
        self.locations = locations
        self.rawInput = rawInput
        self.outputText = outputText
        self.diffs = diffs
    }
}

public enum AgentApprovalOptionKind: String, Codable, Sendable, Equatable {
    case allowOnce
    case allowAlways
    case rejectOnce
    case rejectAlways
    case other

    public init(rawACPValue: String?) {
        switch rawACPValue?.lowercased() {
        case "allow_once", "allowonce": self = .allowOnce
        case "allow_always", "allowalways": self = .allowAlways
        case "reject_once", "rejectonce": self = .rejectOnce
        case "reject_always", "rejectalways": self = .rejectAlways
        default: self = .other
        }
    }
}

public struct AgentApprovalOption: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let kind: AgentApprovalOptionKind

    public init(id: String, label: String, kind: AgentApprovalOptionKind) {
        self.id = id
        self.label = label
        self.kind = kind
    }
}

public enum AgentApprovalDecision: Codable, Sendable, Equatable {
    case selected(optionID: String)
    case cancelled
}

public struct AgentApprovalRequest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let toolCallID: String?
    public let title: String
    public let subtitle: String?
    public let detail: String?
    public let kind: AgentToolCallKind
    public let options: [AgentApprovalOption]
    public let expiresAt: Date?
    public let diffs: [AgentFileDiff]

    public init(
        id: String,
        toolCallID: String?,
        title: String,
        subtitle: String? = nil,
        detail: String?,
        kind: AgentToolCallKind,
        options: [AgentApprovalOption],
        diffs: [AgentFileDiff] = [],
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.toolCallID = toolCallID
        self.title = title
        self.subtitle = subtitle
        self.detail = detail
        self.kind = kind
        self.options = options
        self.expiresAt = expiresAt
        self.diffs = diffs
    }
}

public struct AgentQuestionOption: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let description: String?

    public init(id: String, label: String, description: String? = nil) {
        self.id = id
        self.label = label
        self.description = description
    }
}

public enum AgentQuestionInputKind: String, Codable, Sendable, Equatable {
    case singleSelect
    case multiSelect
    case text
}

public struct AgentQuestionItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let header: String?
    public let prompt: String
    public let inputKind: AgentQuestionInputKind
    public let options: [AgentQuestionOption]
    public let allowsOther: Bool
    public let isSecret: Bool
    public let isRequired: Bool
    public let placeholder: String?
    public let defaultValue: String?

    public init(
        id: String,
        header: String? = nil,
        prompt: String,
        inputKind: AgentQuestionInputKind = .singleSelect,
        options: [AgentQuestionOption] = [],
        allowsOther: Bool = false,
        isSecret: Bool = false,
        isRequired: Bool = false,
        placeholder: String? = nil,
        defaultValue: String? = nil
    ) {
        self.id = id
        self.header = header
        self.prompt = prompt
        self.inputKind = inputKind
        self.options = options
        self.allowsOther = allowsOther
        self.isSecret = isSecret
        self.isRequired = isRequired
        self.placeholder = placeholder
        self.defaultValue = defaultValue
    }
}

public struct AgentQuestionRequest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let toolCallID: String?
    public let title: String?
    public let questions: [AgentQuestionItem]
    public let expiresAt: Date?

    public init(
        id: String,
        toolCallID: String? = nil,
        title: String? = nil,
        questions: [AgentQuestionItem],
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.toolCallID = toolCallID
        self.title = title
        self.questions = questions
        self.expiresAt = expiresAt
    }
}

public struct AgentQuestionAnswer: Codable, Sendable, Equatable {
    public let questionID: String
    public let selectedOptionIDs: [String]
    public let customText: String?
    public let displayValues: [String]

    public init(
        questionID: String,
        selectedOptionIDs: [String] = [],
        customText: String? = nil,
        displayValues: [String] = []
    ) {
        self.questionID = questionID
        self.selectedOptionIDs = selectedOptionIDs
        self.customText = customText
        self.displayValues = displayValues
    }

    public var isEmpty: Bool {
        selectedOptionIDs.isEmpty
            && (customText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && displayValues.isEmpty
    }

    public var formattedDisplayText: String {
        if !displayValues.isEmpty {
            return displayValues.joined(separator: ", ")
        }
        if let customText {
            let trimmed = customText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return selectedOptionIDs.joined(separator: ", ")
    }

    /// Returns a redacted copy suitable for transcript rendering and persistence when `isSecret` is set.
    public func sanitizedForDisplay(isSecret: Bool) -> AgentQuestionAnswer {
        guard isSecret, !isEmpty else { return self }
        return AgentQuestionAnswer(
            questionID: questionID,
            selectedOptionIDs: [],
            customText: nil,
            displayValues: ["••••••••"]
        )
    }
}

public enum AgentQuestionResolution: Codable, Sendable, Equatable {
    case answered([AgentQuestionAnswer])
    case cancelled

    public func sanitizedForDisplay(using request: AgentQuestionRequest) -> AgentQuestionResolution {
        switch self {
        case .cancelled:
            return .cancelled
        case let .answered(answers):
            let secretIDs = Set(request.questions.filter(\.isSecret).map(\.id))
            guard !secretIDs.isEmpty else { return self }
            return .answered(answers.map { answer in
                answer.sanitizedForDisplay(isSecret: secretIDs.contains(answer.questionID))
            })
        }
    }
}

public enum AgentPlanStatus: String, Codable, Sendable, Equatable {
    case pending
    case inProgress
    case completed

    public init(rawACPValue: String?) {
        switch rawACPValue?.lowercased() {
        case "pending": self = .pending
        case "in_progress", "inprogress": self = .inProgress
        case "completed", "done": self = .completed
        default: self = .pending
        }
    }
}

public struct AgentPlanEntry: Codable, Sendable, Equatable {
    public let content: String
    public let status: AgentPlanStatus
    public let priority: String?

    public init(content: String, status: AgentPlanStatus, priority: String? = nil) {
        self.content = content
        self.status = status
        self.priority = priority
    }
}

public enum AgentSlashCommandKind: String, Codable, Sendable, Equatable, Hashable {
    case command
    case skill
}

public struct AgentSlashCommand: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let description: String?
    public let inputHint: String?
    public let kind: AgentSlashCommandKind
    public let insertionText: String?

    public init(
        name: String,
        description: String?,
        inputHint: String?,
        kind: AgentSlashCommandKind = .command,
        insertionText: String? = nil
    ) {
        self.name = name
        self.description = description
        self.inputHint = inputHint
        self.kind = kind
        self.insertionText = insertionText
    }

    public var isSkill: Bool { kind == .skill }

    /// Clean display title without leading `/` or `skill:` namespace prefix.
    public var displayName: String {
        var stripped = name.hasPrefix("/") ? String(name.dropFirst()) : name
        if kind == .skill, stripped.lowercased().hasPrefix("skill:") {
            stripped = String(stripped.dropFirst("skill:".count))
        }
        return stripped
    }

    /// Exact slash token inserted into the Composer when selected.
    public var resolvedInsertionText: String {
        if let insertionText, !insertionText.isEmpty {
            return insertionText
        }
        let raw = name.hasPrefix("/") ? String(name.dropFirst()) : name
        return "/\(raw) "
    }
}

public enum AgentStopReason: String, Codable, Sendable, Equatable {
    case endTurn
    case maxTokens
    case maxTurnRequests
    case refusal
    case cancelled
    case unknown

    public init(rawACPValue: String?) {
        switch rawACPValue?.lowercased() {
        case "end_turn", "endturn", "completed", "stop": self = .endTurn
        case "max_tokens", "maxtokens": self = .maxTokens
        case "max_turn_requests", "maxturnrequests": self = .maxTurnRequests
        case "refusal": self = .refusal
        case "cancelled", "canceled", "interrupted": self = .cancelled
        default: self = .unknown
        }
    }
}

public struct AgentTokenUsage: Codable, Sendable, Equatable {
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cachedTokens: Int?
    public let costUSD: Double?

    public init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedTokens: Int? = nil,
        costUSD: Double? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.costUSD = costUSD
    }
}

/// Active context window occupancy reported by an agent backend (ACP `usage_update`,
/// Codex `thread/tokenUsage/updated`, or Pi `get_session_stats`).
public struct AgentContextUsage: Codable, Sendable, Equatable {
    public let usedTokens: Int
    public let contextWindow: Int
    public let costUSD: Double?

    public init(
        usedTokens: Int,
        contextWindow: Int,
        costUSD: Double? = nil
    ) {
        self.usedTokens = max(0, usedTokens)
        self.contextWindow = max(0, contextWindow)
        self.costUSD = costUSD
    }

    /// Context occupancy fraction clamped to `0.0...1.0`, or `nil` when `contextWindow` is unknown (`0`).
    public var fraction: Double? {
        guard contextWindow > 0 else { return nil }
        return min(1.0, max(0.0, Double(usedTokens) / Double(contextWindow)))
    }

    /// Rounded occupancy percentage (`0...100`), or `nil` when `contextWindow` is unknown (`0`).
    public var percent: Int? {
        guard let fraction else { return nil }
        return Int((fraction * 100).rounded())
    }

    public var hasMeaningfulData: Bool {
        contextWindow > 0 || usedTokens > 0
    }
}

/// Unified event stream emitted by every provider adapter (ACP, Codex app-server, Pi RPC)
/// and synchronized across multi-client daemon subscribers.
public enum AgentSessionEvent: Codable, Sendable, Equatable {
    case sessionReady(
        sessionID: String,
        serverName: String?,
        serverVersion: String?,
        capabilities: NativeAgentCapabilities,
        models: [NativeAgentModelInfo],
        selectedModelID: String?,
        selectedReasoningEffort: String? = nil
    )
    case commandsUpdated([AgentSlashCommand])
    case modelChanged(modelID: String, reasoningEffort: String?, model: NativeAgentModelInfo? = nil)
    case permissionModeChanged(NativeAgentPermissionMode)
    case subscriptionUsageUpdated(AgentSubscriptionUsage?)
    case contextUsageUpdated(AgentContextUsage)
    case providerSwitched(
        fromProvider: NativeAgentProviderID,
        toProvider: NativeAgentProviderID,
        pendingHandoff: AgentPendingHandoff?
    )
    case userTurnSubmitted(
        turnID: String,
        text: String,
        imagePaths: [String],
        providerID: NativeAgentProviderID?,
        modelID: String?
    )
    case turnStarted(turnID: String)
    case textDelta(turnID: String?, itemID: String?, delta: String)
    case thinkingDelta(turnID: String?, itemID: String?, delta: String)
    case toolCallStarted(turnID: String?, call: AgentToolCallSnapshot)
    case toolCallUpdated(
        turnID: String?,
        callID: String,
        title: String?,
        kind: AgentToolCallKind?,
        status: AgentToolCallStatus?,
        locations: [String]?,
        rawInput: AgentJSONValue?,
        outputText: String?,
        diffs: [AgentFileDiff]?
    )
    case approvalRequested(AgentApprovalRequest)
    case approvalAutoApproved(AgentApprovalRequest, decision: AgentApprovalDecision)
    case approvalResolved(requestID: String, decision: AgentApprovalDecision, timedOut: Bool? = nil)
    case questionRequested(AgentQuestionRequest)
    case questionResolved(requestID: String, resolution: AgentQuestionResolution, timedOut: Bool? = nil)
    case planUpdated(turnID: String?, entries: [AgentPlanEntry])
    case turnCompleted(turnID: String?, stopReason: AgentStopReason, usage: AgentTokenUsage?)
    case turnChangesSummaryUpdated(turnID: String, summary: AgentTurnChangesSummary?)
    case notice(String)
    case error(message: String, recoverable: Bool)
    case disconnected(reason: String?)
}
