import Foundation

enum AgentToolCallKind: String, Codable, Sendable, Equatable {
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

    init(rawACPValue: String?) {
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
}

enum AgentToolCallStatus: String, Codable, Sendable, Equatable {
    case pending
    case inProgress
    case completed
    case failed

    init(rawACPValue: String?) {
        switch rawACPValue?.lowercased() {
        case "pending": self = .pending
        case "in_progress", "inprogress", "running": self = .inProgress
        case "completed", "complete", "done", "success": self = .completed
        case "failed", "error", "cancelled", "canceled": self = .failed
        default: self = .inProgress
        }
    }
}

struct AgentFileDiff: Sendable, Equatable, Hashable {
    let path: String
    let oldText: String?
    let newText: String
    let unifiedPatch: String?
    let startLine: Int?

    init(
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

struct AgentToolCallSnapshot: Sendable, Equatable {
    let id: String
    var title: String
    var kind: AgentToolCallKind
    var status: AgentToolCallStatus
    var locations: [String]
    var rawInput: AgentJSONValue?
    var outputText: String?
    var diffs: [AgentFileDiff]

    init(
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

enum AgentApprovalOptionKind: String, Codable, Sendable, Equatable {
    case allowOnce
    case allowAlways
    case rejectOnce
    case rejectAlways
    case other

    init(rawACPValue: String?) {
        switch rawACPValue?.lowercased() {
        case "allow_once", "allowonce": self = .allowOnce
        case "allow_always", "allowalways": self = .allowAlways
        case "reject_once", "rejectonce": self = .rejectOnce
        case "reject_always", "rejectalways": self = .rejectAlways
        default: self = .other
        }
    }
}

struct AgentApprovalOption: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let kind: AgentApprovalOptionKind
}

enum AgentApprovalDecision: Sendable, Equatable {
    case selected(optionID: String)
    case cancelled
}

struct AgentApprovalRequest: Sendable, Equatable, Identifiable {
    let id: String
    let toolCallID: String?
    let title: String
    let subtitle: String?
    let detail: String?
    let kind: AgentToolCallKind
    let options: [AgentApprovalOption]
    let diffs: [AgentFileDiff]

    init(
        id: String,
        toolCallID: String?,
        title: String,
        subtitle: String? = nil,
        detail: String?,
        kind: AgentToolCallKind,
        options: [AgentApprovalOption],
        diffs: [AgentFileDiff] = []
    ) {
        self.id = id
        self.toolCallID = toolCallID
        self.title = title
        self.subtitle = subtitle
        self.detail = detail
        self.kind = kind
        self.options = options
        self.diffs = diffs
    }
}

struct AgentQuestionOption: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let description: String?

    init(id: String, label: String, description: String? = nil) {
        self.id = id
        self.label = label
        self.description = description
    }
}

enum AgentQuestionInputKind: String, Codable, Sendable, Equatable {
    case singleSelect
    case multiSelect
    case text
}

struct AgentQuestionItem: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let header: String?
    let prompt: String
    let inputKind: AgentQuestionInputKind
    let options: [AgentQuestionOption]
    let allowsOther: Bool
    let isSecret: Bool
    let isRequired: Bool
    let placeholder: String?
    let defaultValue: String?

    init(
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

struct AgentQuestionRequest: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let toolCallID: String?
    let title: String?
    let questions: [AgentQuestionItem]

    init(
        id: String,
        toolCallID: String? = nil,
        title: String? = nil,
        questions: [AgentQuestionItem]
    ) {
        self.id = id
        self.toolCallID = toolCallID
        self.title = title
        self.questions = questions
    }
}

struct AgentQuestionAnswer: Codable, Sendable, Equatable {
    let questionID: String
    let selectedOptionIDs: [String]
    let customText: String?
    let displayValues: [String]

    init(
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

    var isEmpty: Bool {
        selectedOptionIDs.isEmpty
            && (customText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && displayValues.isEmpty
    }

    var formattedDisplayText: String {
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
    func sanitizedForDisplay(isSecret: Bool) -> AgentQuestionAnswer {
        guard isSecret, !isEmpty else { return self }
        return AgentQuestionAnswer(
            questionID: questionID,
            selectedOptionIDs: [],
            customText: nil,
            displayValues: ["••••••••"]
        )
    }
}

enum AgentQuestionResolution: Codable, Sendable, Equatable {
    case answered([AgentQuestionAnswer])
    case cancelled

    func sanitizedForDisplay(using request: AgentQuestionRequest) -> AgentQuestionResolution {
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

enum AgentPlanStatus: String, Codable, Sendable, Equatable {
    case pending
    case inProgress
    case completed

    init(rawACPValue: String?) {
        switch rawACPValue?.lowercased() {
        case "pending": self = .pending
        case "in_progress", "inprogress": self = .inProgress
        case "completed", "done": self = .completed
        default: self = .pending
        }
    }
}

struct AgentPlanEntry: Sendable, Equatable {
    let content: String
    let status: AgentPlanStatus
    let priority: String?
}

enum AgentSlashCommandKind: String, Sendable, Equatable, Hashable {
    case command
    case skill
}

struct AgentSlashCommand: Sendable, Equatable, Hashable {
    let name: String
    let description: String?
    let inputHint: String?
    let kind: AgentSlashCommandKind
    let insertionText: String?

    init(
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

    var isSkill: Bool { kind == .skill }

    /// Clean display title without leading `/` or `skill:` namespace prefix.
    var displayName: String {
        var stripped = name.hasPrefix("/") ? String(name.dropFirst()) : name
        if kind == .skill, stripped.lowercased().hasPrefix("skill:") {
            stripped = String(stripped.dropFirst("skill:".count))
        }
        return stripped
    }

    /// Exact slash token inserted into the Composer when selected.
    var resolvedInsertionText: String {
        if let insertionText, !insertionText.isEmpty {
            return insertionText
        }
        let raw = name.hasPrefix("/") ? String(name.dropFirst()) : name
        return "/\(raw) "
    }
}

enum AgentStopReason: String, Codable, Sendable, Equatable {
    case endTurn
    case maxTokens
    case maxTurnRequests
    case refusal
    case cancelled
    case unknown

    init(rawACPValue: String?) {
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

struct AgentTokenUsage: Sendable, Equatable {
    let inputTokens: Int?
    let outputTokens: Int?
    let cachedTokens: Int?
    let costUSD: Double?
}

/// Unified event stream emitted by every provider adapter (ACP, Codex app-server, Pi RPC).
enum AgentSessionEvent: Sendable, Equatable {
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
    case modelChanged(modelID: String, reasoningEffort: String?)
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
    case approvalResolved(requestID: String, decision: AgentApprovalDecision)
    case questionRequested(AgentQuestionRequest)
    case questionResolved(requestID: String, resolution: AgentQuestionResolution)
    case planUpdated(turnID: String?, entries: [AgentPlanEntry])
    case turnCompleted(turnID: String?, stopReason: AgentStopReason, usage: AgentTokenUsage?)
    case notice(String)
    case error(message: String, recoverable: Bool)
    case disconnected(reason: String?)
}
