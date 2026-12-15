import Foundation

public enum SanttyDaemonPaths {
    public static let socketEnvVar = "SANTTY_DAEMON_SOCKET"
    public static let dataDirEnvVar = "SANTTY_DAEMON_DATA_DIR"

    public static func defaultRuntimeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        SanttyHomePaths.runDirectory(environment: environment)
    }

    public static func defaultSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let override = environment[socketEnvVar]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return defaultRuntimeDirectory(environment: environment)
            .appendingPathComponent("santtyd.sock")
            .path
    }

    public static func lockPath(forSocketPath socketPath: String) -> String {
        let dir = (socketPath as NSString).deletingLastPathComponent
        let base = ((socketPath as NSString).lastPathComponent as NSString).deletingPathExtension
        let name = base.isEmpty ? "santtyd" : base
        return (dir as NSString).appendingPathComponent("\(name).lock")
    }

    public static func defaultThreadStoreDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment[dataDirEnvVar]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return SanttyHomePaths.threadsDirectory(environment: environment)
    }
}

public enum SanttyDaemonMethod {
    public static let daemonHello = "daemon.hello"
    public static let daemonDrain = "daemon.drain"

    public static let threadList = "thread.list"
    public static let threadRead = "thread.read"
    public static let threadGet = "thread.get"
    public static let threadFork = "thread.fork"
    public static let threadSave = "thread.save"
    public static let threadDelete = "thread.delete"
    public static let threadTogglePin = "thread.togglePin"
    public static let attachmentArchiveImage = "attachment.archiveImage"
    public static let attachmentUpload = "attachment.upload"
    public static let attachmentGet = "attachment.get"
    public static let workspaceListFiles = "workspace.listFiles"
    public static let workspaceReadFile = "workspace.readFile"
    public static let workspaceOpenInNeovim = "workspace.openInNeovim"
    public static let providersList = "providers.list"

    public static let sessionList = "session.list"
    public static let sessionsSubscribe = "sessions.subscribe"
    public static let sessionsUnsubscribe = "sessions.unsubscribe"

    public static let sessionEnsure = "session.ensure"
    public static let sessionSubscribe = "session.subscribe"
    public static let sessionUnsubscribe = "session.unsubscribe"
    public static let turnSend = "turn.send"
    public static let turnCancel = "turn.cancel"
    public static let approvalRespond = "approval.respond"
    public static let questionRespond = "question.respond"
    public static let sessionRefreshSubscriptionUsage = "session.refreshSubscriptionUsage"
    public static let sessionSetModel = "session.setModel"
    public static let sessionSetPermissionMode = "session.setPermissionMode"
    public static let sessionSwitchProvider = "session.switchProvider"
    public static let sessionStop = "session.stop"

    // Git workflow
    public static let gitStatus = "git.status"
    public static let gitGenerateCommitMessage = "git.generateCommitMessage"
    public static let gitRunStackedAction = "git.runStackedAction"
    public static let gitCancelAction = "git.cancelAction"

    // Server -> Client push notifications
    public static let notifySessionEvent = "session.event"
    public static let notifySessionsUpdated = "sessions.updated"
    public static let notifyHeartbeat = "daemon.heartbeat"
    public static let notifyGitProgress = "git.progress"
}

// MARK: - Wire Envelopes

public struct SanttyDaemonRPCRequest: Codable, Sendable {
    public let jsonrpc: String
    public let id: UInt64
    public let method: String
    public let params: AgentJSONValue?

    public init(id: UInt64, method: String, params: AgentJSONValue? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct SanttyDaemonRPCError: Codable, Sendable, Equatable {
    public let code: Int
    public let message: String
    public let kind: String?

    public init(code: Int = -32000, message: String, kind: String? = nil) {
        self.code = code
        self.message = message
        self.kind = kind
    }
}

// Keep large results typed all the way to the JSON encoder and decoder.
struct SanttyDaemonRPCSuccess<Value: Codable>: Codable {
    let jsonrpc: String
    let id: UInt64
    let result: Value
}

public struct SanttyDaemonRPCResponse: Codable, Sendable {
    public let jsonrpc: String
    public let id: UInt64
    public let result: AgentJSONValue?
    public let error: SanttyDaemonRPCError?

    public init(id: UInt64, result: AgentJSONValue? = nil, error: SanttyDaemonRPCError? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = error
    }
}

public struct SanttyDaemonRPCNotification: Codable, Sendable {
    public let jsonrpc: String
    public let method: String
    public let params: AgentJSONValue?

    public init(method: String, params: AgentJSONValue? = nil) {
        self.jsonrpc = "2.0"
        self.method = method
        self.params = params
    }
}

// MARK: - Typed Method Payloads

public struct DaemonThreadListParams: Codable, Sendable {
    public let workingDirectory: String?
    public let includeAllDirectories: Bool
    public let query: String

    public init(workingDirectory: String?, includeAllDirectories: Bool, query: String) {
        self.workingDirectory = workingDirectory
        self.includeAllDirectories = includeAllDirectories
        self.query = query
    }
}

struct DaemonThreadForkParams: Codable, Sendable {
    let threadID: UUID
    let throughTurnID: String
}

public struct DaemonThreadIDParams: Codable, Sendable {
    public let threadID: UUID

    public init(threadID: UUID) {
        self.threadID = threadID
    }
}

public struct DaemonArchiveImageParams: Codable, Sendable {
    public let path: String

    public init(path: String) {
        self.path = path
    }
}

public struct DaemonArchiveImageResult: Codable, Sendable {
    public let path: String?

    public init(path: String?) {
        self.path = path
    }
}

public struct DaemonUploadAttachmentParams: Codable, Sendable {
    public let filename: String
    public let base64Data: String

    public init(filename: String, base64Data: String) {
        self.filename = filename
        self.base64Data = base64Data
    }
}

public struct DaemonUploadAttachmentResult: Codable, Sendable {
    public let attachment: AgentUploadedAttachment?

    public init(attachment: AgentUploadedAttachment?) {
        self.attachment = attachment
    }
}

public struct DaemonGetAttachmentParams: Codable, Sendable {
    public let pathOrID: String

    public init(pathOrID: String) {
        self.pathOrID = pathOrID
    }
}

public struct DaemonGetAttachmentResult: Codable, Sendable {
    public let attachmentID: String?
    public let mimeType: String?
    public let base64Data: String?

    public init(attachmentID: String?, mimeType: String?, base64Data: String?) {
        self.attachmentID = attachmentID
        self.mimeType = mimeType
        self.base64Data = base64Data
    }
}

public struct DaemonListWorkspaceFilesParams: Codable, Sendable {
    public let workingDirectory: String
    public let query: String
    public let limit: Int

    public init(workingDirectory: String, query: String, limit: Int) {
        self.workingDirectory = workingDirectory
        self.query = query
        self.limit = limit
    }
}

public struct DaemonListWorkspaceFilesResult: Codable, Sendable {
    public let files: [String]

    public init(files: [String]) {
        self.files = files
    }
}

public struct DaemonReadWorkspaceFileParams: Codable, Sendable {
    public let workingDirectory: String
    public let path: String
    public let maxBytes: Int

    public init(workingDirectory: String, path: String, maxBytes: Int) {
        self.workingDirectory = workingDirectory
        self.path = path
        self.maxBytes = maxBytes
    }
}

public struct DaemonReadWorkspaceFileResult: Codable, Sendable {
    public let file: AgentWorkspaceFileContent?

    public init(file: AgentWorkspaceFileContent?) {
        self.file = file
    }
}

public struct DaemonOpenInNeovimParams: Codable, Sendable {
    public let workingDirectory: String
    public let path: String
    public let line: Int?
    public let column: Int?
    public let preferredPIDs: [Int32]

    public init(
        workingDirectory: String,
        path: String,
        line: Int?,
        column: Int?,
        preferredPIDs: [Int32] = []
    ) {
        self.workingDirectory = workingDirectory
        self.path = path
        self.line = line
        self.column = column
        self.preferredPIDs = preferredPIDs
    }
}

public struct DaemonSubscribeSessionParams: Codable, Sendable {
    public let threadID: UUID
    public let epoch: UInt64?
    public let afterSeq: UInt64?

    public init(threadID: UUID, epoch: UInt64?, afterSeq: UInt64?) {
        self.threadID = threadID
        self.epoch = epoch
        self.afterSeq = afterSeq
    }
}

public struct DaemonApprovalRespondParams: Codable, Sendable {
    public let threadID: UUID
    public let requestID: String
    public let decision: AgentApprovalDecision

    public init(threadID: UUID, requestID: String, decision: AgentApprovalDecision) {
        self.threadID = threadID
        self.requestID = requestID
        self.decision = decision
    }
}

public struct DaemonQuestionRespondParams: Codable, Sendable {
    public let threadID: UUID
    public let requestID: String
    public let resolution: AgentQuestionResolution

    public init(threadID: UUID, requestID: String, resolution: AgentQuestionResolution) {
        self.threadID = threadID
        self.requestID = requestID
        self.resolution = resolution
    }
}

public struct DaemonInteractionRespondResult: Codable, Sendable {
    public let status: AgentInteractionRespondStatus

    public init(status: AgentInteractionRespondStatus) {
        self.status = status
    }
}

public struct DaemonSetModelParams: Codable, Sendable {
    public let threadID: UUID
    public let modelID: String
    public let reasoningEffort: String?

    public init(threadID: UUID, modelID: String, reasoningEffort: String?) {
        self.threadID = threadID
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
    }
}

public struct DaemonSetPermissionModeParams: Codable, Sendable {
    public let threadID: UUID
    public let mode: NativeAgentPermissionMode

    public init(threadID: UUID, mode: NativeAgentPermissionMode) {
        self.threadID = threadID
        self.mode = mode
    }
}

public struct DaemonDrainResult: Codable, Sendable {
    public let drainedImmediately: Bool

    public init(drainedImmediately: Bool) {
        self.drainedImmediately = drainedImmediately
    }
}

public struct DaemonEmptyResult: Codable, Sendable {
    public let ok: Bool

    public init(ok: Bool = true) {
        self.ok = ok
    }
}

public struct DaemonGitStatusParams: Codable, Sendable {
    public let workingDirectory: String
    public let includeRemotePRLookup: Bool

    public init(workingDirectory: String, includeRemotePRLookup: Bool = false) {
        self.workingDirectory = workingDirectory
        self.includeRemotePRLookup = includeRemotePRLookup
    }
}

public struct DaemonGitCancelParams: Codable, Sendable {
    public let actionID: String

    public init(actionID: String) {
        self.actionID = actionID
    }
}

public enum SanttyDaemonWireCodec {
    // Live snapshots include full tool output that is shortened in persisted history.
    static let maxResponseBytes = 128 * 1024 * 1024

    public static func encodeValue<T: Encodable>(_ value: T) throws -> AgentJSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(AgentJSONValue.self, from: data)
    }

    public static func decodeValue<T: Decodable>(_ type: T.Type, from value: AgentJSONValue?) throws -> T {
        guard let value else {
            throw AgentTransportError("Missing RPC parameters", kind: .protocolError)
        }
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }
}
