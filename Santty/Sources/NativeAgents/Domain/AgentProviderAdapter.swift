import Foundation
import UniformTypeIdentifiers

struct AgentSessionStartRequest: Sendable, Equatable {
    let workingDirectory: String
    let resumeSessionID: String?
    let suppressHistoryReplay: Bool
    let modelID: String?
    let reasoningEffort: String?
    let permissionMode: NativeAgentPermissionMode

    init(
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

struct AgentSessionStartResult: Sendable, Equatable {
    let sessionID: String
    let serverName: String?
    let serverVersion: String?
    let capabilities: NativeAgentCapabilities
    let models: [NativeAgentModelInfo]
    let selectedModelID: String?
    let selectedReasoningEffort: String?
    let didFallbackToNewSession: Bool

    init(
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

enum AgentPromptDelivery: String, Sendable, Equatable {
    case standard
    case steer
    case followUp
}

struct AgentPromptAttachment: Sendable, Equatable, Identifiable {
    let id: UUID
    let url: URL
    let displayName: String
    let isImage: Bool
    let mimeType: String?

    init(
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
        let detectedType = UTType(filenameExtension: standardized.pathExtension)
        let resolvedIsImage = isImage ?? (detectedType?.conforms(to: .image) ?? false)
        self.isImage = resolvedIsImage
        self.mimeType = mimeType ?? (resolvedIsImage
            ? (detectedType?.preferredMIMEType ?? "image/png")
            : detectedType?.preferredMIMEType)
    }

    func displayPath(relativeTo workingDirectory: String) -> String {
        let filePath = url.path
        let normalizedRoot = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        if normalizedRoot != "/", filePath.hasPrefix(normalizedRoot + "/") {
            return String(filePath.dropFirst(normalizedRoot.count + 1))
        }
        return filePath
    }
}

struct AgentPromptRequest: Sendable, Equatable {
    let turnID: String
    let text: String
    let attachments: [AgentPromptAttachment]
    let delivery: AgentPromptDelivery

    init(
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
protocol AgentProviderAdapter: AnyObject, Sendable {
    var providerID: NativeAgentProviderID { get }
    var events: AsyncStream<AgentSessionEvent> { get }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult
    func sendPrompt(_ request: AgentPromptRequest) async throws
    func cancelTurn() async throws
    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws
    func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) async throws
    func setModel(_ modelID: String, reasoningEffort: String?) async throws
    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws
    func stop() async
}

extension AgentProviderAdapter {
    func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) async throws {}
}
