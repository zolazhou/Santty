import Foundation

public struct AgentSessionStartRequest: Codable, Sendable, Equatable {
    public let workingDirectory: String
    public let resumeSessionID: String?
    public let suppressHistoryReplay: Bool
    public let modelID: String?
    public let reasoningEffort: String?
    public let permissionMode: NativeAgentPermissionMode

    public init(
        workingDirectory: String,
        resumeSessionID: String? = nil,
        suppressHistoryReplay: Bool = false,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: NativeAgentPermissionMode = .ask
    ) {
        self.workingDirectory = workingDirectory
        self.resumeSessionID = resumeSessionID
        self.suppressHistoryReplay = suppressHistoryReplay
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.permissionMode = permissionMode
    }
}

public struct AgentSessionStartResult: Codable, Sendable, Equatable {
    public let sessionID: String
    public let serverName: String?
    public let serverVersion: String?
    public let capabilities: NativeAgentCapabilities
    public let models: [NativeAgentModelInfo]
    public let selectedModelID: String?
    public let selectedReasoningEffort: String?
    public let didFallbackToNewSession: Bool

    public init(
        sessionID: String,
        serverName: String?,
        serverVersion: String?,
        capabilities: NativeAgentCapabilities,
        models: [NativeAgentModelInfo],
        selectedModelID: String?,
        selectedReasoningEffort: String? = nil,
        didFallbackToNewSession: Bool = false
    ) {
        self.sessionID = sessionID
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.capabilities = capabilities
        self.models = models
        self.selectedModelID = selectedModelID
        self.selectedReasoningEffort = selectedReasoningEffort
        self.didFallbackToNewSession = didFallbackToNewSession
    }
}

public enum AgentPromptDelivery: String, Codable, Sendable, Equatable {
    case standard
    case steer
    case followUp
}

public struct AgentPromptAttachment: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let url: URL
    public let displayName: String
    public let isImage: Bool
    public let mimeType: String?

    public init(
        id: UUID = UUID(),
        url: URL,
        displayName: String? = nil,
        isImage: Bool? = nil,
        mimeType: String? = nil
    ) {
        let standardized = url.standardizedFileURL
        self.id = id
        self.url = standardized
        self.displayName = displayName ?? standardized.lastPathComponent
        let detected = AgentMimeTypeResolver.detect(pathExtension: standardized.pathExtension)
        let resolvedIsImage = isImage ?? detected.isImage
        self.isImage = resolvedIsImage
        self.mimeType = mimeType ?? (resolvedIsImage
            ? (detected.mimeType ?? "image/png")
            : detected.mimeType)
    }

    public func displayPath(relativeTo workingDirectory: String) -> String {
        let filePath = url.path
        let normalizedRoot = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        if normalizedRoot != "/", filePath.hasPrefix(normalizedRoot + "/") {
            return String(filePath.dropFirst(normalizedRoot.count + 1))
        }
        return filePath
    }
}

public struct AgentPromptRequest: Codable, Sendable, Equatable {
    public let turnID: String
    public let text: String
    public let attachments: [AgentPromptAttachment]
    public let delivery: AgentPromptDelivery

    public init(
        turnID: String = UUID().uuidString,
        text: String,
        attachments: [AgentPromptAttachment] = [],
        delivery: AgentPromptDelivery = .standard
    ) {
        self.turnID = turnID
        self.text = text
        self.attachments = attachments
        self.delivery = delivery
    }
}

/// Protocol implemented by each backend driver (`ACPAdapter`, `CodexAppServerAdapter`, `PiRPCAdapter`).
public protocol AgentProviderAdapter: AnyObject, Sendable {
    var providerID: NativeAgentProviderID { get }
    var events: AsyncStream<AgentSessionEvent> { get }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult
    func sendPrompt(_ request: AgentPromptRequest) async throws
    func cancelTurn() async throws
    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws
    func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) async throws
    func setModel(_ modelID: String, reasoningEffort: String?) async throws
    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws
    func refreshSubscriptionUsage() async
    func stop() async
}

public extension AgentProviderAdapter {
    func refreshSubscriptionUsage() async {}
    func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) async throws {}
}
