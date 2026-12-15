import Foundation

/// Native direct adapter for OpenAI Codex (`codex app-server`), using bidirectional
/// JSON-RPC 2.0 over stdio without requiring any external Node/ACP wrapper.
public actor CodexAppServerAdapter: AgentProviderAdapter {
    public typealias TransportFactory = @Sendable (_ workingDirectory: String) async throws -> any AgentLineTransport

    public nonisolated let providerID: NativeAgentProviderID = .codex
    public nonisolated let events: AsyncStream<AgentSessionEvent>

    private let continuation: AsyncStream<AgentSessionEvent>.Continuation
    private let transportFactory: TransportFactory

    private var subscriptionMonitor: SubscriptionMonitor?
    private var rpcClient: JSONRPCClient?
    private var threadID: String?
    private var workingDirectory: String = ""
    private var knownSkills: [CodexAppServerProtocol.SkillEntry] = []
    private var selectedModelID: String?
    private var selectedReasoningEffort: String?
    private var permissionMode: NativeAgentPermissionMode = .ask
    private var activeClientTurnID: String?
    private var activeServerTurnID: String?
    private var accumulatedToolOutputs: [String: String] = [:]
    private var latestUsage: AgentTokenUsage?
    private var turnCompletionWaiter: CheckedContinuation<Void, Error>?
    private var pendingApprovals: [String: CheckedContinuation<AgentApprovalDecision, Never>] = [:]
    private var pendingQuestions: [String: CheckedContinuation<AgentQuestionResolution, Never>] = [:]
    private var approvalCounter: UInt64 = 0
    private var questionCounter: UInt64 = 0
    private var isStopped = false

    public init(transportFactory: @escaping TransportFactory) {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = continuation
        self.transportFactory = transportFactory
    }

    public static func localProcess(
        executableOverridePath: String? = nil,
        extraArguments: [String] = [],
        extraEnvironment: [String: String] = [:]
    ) -> CodexAppServerAdapter {
        CodexAppServerAdapter { workingDirectory in
            try await Task.detached {
                let resolved = try LoginShellEnvironment.resolveExecutable(
                    named: NativeAgentProviderDescriptor.codex.executableName,
                    overridePath: executableOverridePath
                )
                var env = LoginShellEnvironment.applyingLocalCLIContext(to: resolved.environment)
                for (key, value) in extraEnvironment {
                    env[key] = value
                }
                let config = StdioLineTransport.Configuration(
                    executableURL: resolved.url,
                    arguments: ["app-server", "--stdio"] + extraArguments,
                    workingDirectoryURL: URL(fileURLWithPath: workingDirectory),
                    environment: env
                )
                return try StdioLineTransport(configuration: config)
            }.value
        }
    }

    public func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        guard !isStopped else {
            throw AgentTransportError("Codex adapter has been stopped", kind: .closed)
        }
        self.workingDirectory = request.workingDirectory
        self.permissionMode = request.permissionMode
        self.selectedModelID = request.modelID
        self.selectedReasoningEffort = request.reasoningEffort

        let transport = try await transportFactory(request.workingDirectory)
        let client = JSONRPCClient(transport: transport)
        await client.setHandlers(
            onNotification: { [weak self] notification in
                await self?.handleNotification(notification)
            },
            onServerRequest: { [weak self] incoming in
                guard let self else {
                    return .failure(JSONRPCErrorObject(code: -32000, message: "Client deallocated"))
                }
                return await self.handleServerRequest(incoming)
            }
        )
        await client.start()
        self.rpcClient = client

        do {
            let initRaw = try await client.call(
                method: "initialize",
                params: CodexAppServerProtocol.initializeParams(),
                timeout: .seconds(20)
            )
            try await client.notify(method: "initialized", params: .object([:]))

            let serverVersion = initRaw["userAgent"]?.stringValue ?? initRaw["version"]?.stringValue

            // Best-effort model discovery
            var models: [NativeAgentModelInfo] = []
            var defaultModel: String?
            var defaultReasoning: String?
            if let modelRaw = try? await client.call(method: "model/list", params: .object([:]), timeout: .seconds(10)) {
                let parsed = CodexAppServerProtocol.parseModels(modelRaw)
                models = parsed.models
                defaultModel = parsed.defaultModelID
                defaultReasoning = parsed.defaultReasoningEffort
            }

            let resolvedRequested = NativeAgentModelInfo.resolveSelection(
                requestedModelID: request.modelID,
                requestedReasoningEffort: request.reasoningEffort,
                in: models
            )
            let effectiveModel: String?
            let effectiveReasoning: String?
            if let resolvedRequested {
                effectiveModel = resolvedRequested.modelID
                effectiveReasoning = resolvedRequested.reasoningEffort
            } else {
                effectiveModel = defaultModel
                effectiveReasoning = models.first(where: { $0.id == defaultModel })?.defaultReasoningID
                    ?? defaultReasoning
            }
            self.selectedModelID = effectiveModel
            self.selectedReasoningEffort = effectiveReasoning

            let policy = CodexAppServerProtocol.policyConfig(for: self.permissionMode)
            var threadParams: [String: AgentJSONValue] = [
                "cwd": .string(request.workingDirectory),
                "approvalPolicy": policy.approvalPolicy,
                "sandbox": .string(policy.threadSandbox),
                "approvalsReviewer": .string(policy.approvalsReviewer),
            ]
            if let effectiveModel, !effectiveModel.isEmpty {
                threadParams["model"] = .string(effectiveModel)
            }

            let threadRaw: AgentJSONValue
            var didFallbackToNewSession = false
            if let resumeID = request.resumeSessionID, !resumeID.isEmpty {
                threadParams["threadId"] = .string(resumeID)
                do {
                    threadRaw = try await client.call(
                        method: "thread/resume",
                        params: .object(threadParams),
                        timeout: .seconds(20)
                    )
                } catch {
                    // Fall back to starting a fresh thread if the saved thread no longer exists.
                    didFallbackToNewSession = true
                    threadParams.removeValue(forKey: "threadId")
                    threadRaw = try await client.call(
                        method: "thread/start",
                        params: .object(threadParams),
                        timeout: .seconds(20)
                    )
                }
            } else {
                threadRaw = try await client.call(
                    method: "thread/start",
                    params: .object(threadParams),
                    timeout: .seconds(20)
                )
            }

            let resolvedThreadID = try CodexAppServerProtocol.parseThreadID(threadRaw)
            self.threadID = resolvedThreadID

            let skillCommands: [AgentSlashCommand]
            if let skillsRaw = try? await client.call(
                method: "skills/list",
                params: .object(["cwds": .array([.string(request.workingDirectory)])]),
                timeout: .seconds(15)
            ) {
                let parsedSkills = CodexAppServerProtocol.parseSkills(skillsRaw)
                self.knownSkills = parsedSkills
                skillCommands = CodexAppServerProtocol.slashCommands(from: parsedSkills)
            } else {
                self.knownSkills = []
                skillCommands = []
            }

            let capabilities = NativeAgentCapabilities(
                supportsResume: true,
                supportsSessionList: true,
                supportsImageInput: true,
                supportsModelSelection: !models.isEmpty,
                supportsPermissionModes: true,
                supportedPermissionModes: NativeAgentPermissionMode.allCases,
                supportsSteering: true,
                supportsSlashCommands: !skillCommands.isEmpty
            )

            let result = AgentSessionStartResult(
                sessionID: resolvedThreadID,
                serverName: "Codex App Server",
                serverVersion: serverVersion,
                capabilities: capabilities,
                models: models,
                selectedModelID: effectiveModel,
                selectedReasoningEffort: effectiveReasoning,
                didFallbackToNewSession: didFallbackToNewSession
            )
            continuation.yield(.sessionReady(
                sessionID: result.sessionID,
                serverName: result.serverName,
                serverVersion: result.serverVersion,
                capabilities: result.capabilities,
                models: result.models,
                selectedModelID: result.selectedModelID,
                selectedReasoningEffort: result.selectedReasoningEffort
            ))
            if !skillCommands.isEmpty {
                continuation.yield(.commandsUpdated(skillCommands))
            }
            subscriptionMonitor = SubscriptionMonitor(.codex(client), events: continuation)
            await refreshSubscriptionUsage()
            return result
        } catch {
            await client.close()
            self.rpcClient = nil
            throw error
        }
    }

    public func sendPrompt(_ request: AgentPromptRequest) async throws {
        guard let client = rpcClient, let threadID else {
            throw AgentTransportError("Codex session is not connected", kind: .closed)
        }
        guard activeClientTurnID == nil else {
            throw AgentTransportError("A Codex turn is already running", kind: .protocolError)
        }

        activeClientTurnID = request.turnID
        activeServerTurnID = nil
        accumulatedToolOutputs.removeAll()
        latestUsage = nil
        continuation.yield(.turnStarted(turnID: request.turnID))

        let policy = CodexAppServerProtocol.policyConfig(for: permissionMode)
        let matchedSkill = CodexAppServerProtocol.extractLeadingSkillInvocation(
            from: request.text,
            skills: knownSkills
        )
        var inputItems: [AgentJSONValue] = [
            .object([
                "type": .string("text"),
                "text": .string(matchedSkill?.rewrittenText ?? request.text),
            ]),
        ]
        if let skill = matchedSkill?.skill {
            inputItems.append(.object([
                "type": .string("skill"),
                "name": .string(skill.name),
                "path": .string(skill.path),
            ]))
        }
        for attachment in request.attachments where attachment.isImage {
            inputItems.append(.object([
                "type": .string("localImage"),
                "path": .string(attachment.url.path),
            ]))
        }
        var params: [String: AgentJSONValue] = [
            "threadId": .string(threadID),
            "cwd": .string(workingDirectory),
            "approvalPolicy": policy.approvalPolicy,
            "approvalsReviewer": .string(policy.approvalsReviewer),
            "sandboxPolicy": policy.turnSandboxPolicy,
            "input": .array(inputItems),
        ]
        if let selectedModelID, !selectedModelID.isEmpty {
            params["model"] = .string(selectedModelID)
        }
        if let selectedReasoningEffort, !selectedReasoningEffort.isEmpty {
            params["effort"] = .string(selectedReasoningEffort)
        }

        do {
            let startReply = try await client.call(method: "turn/start", params: .object(params), timeout: .seconds(30))
            if let serverTurnID = startReply["turn"]?["id"]?.stringValue ?? startReply["turnId"]?.stringValue {
                activeServerTurnID = serverTurnID
            }

            // Wait until `turn/completed` arrives (or cancellation/disconnect).
            if activeClientTurnID == request.turnID {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if activeClientTurnID != request.turnID {
                        cont.resume()
                    } else if isStopped {
                        cont.resume(throwing: AgentTransportError("Codex session closed", kind: .closed))
                    } else {
                        turnCompletionWaiter = cont
                    }
                }
            }
        } catch {
            activeClientTurnID = nil
            activeServerTurnID = nil
            finishTurnWaiter(with: .success(()))
            if let transportError = error as? AgentTransportError, transportError.kind == .closed {
                continuation.yield(.disconnected(reason: transportError.message))
            } else {
                continuation.yield(.error(message: error.localizedDescription, recoverable: true))
            }
            throw error
        }
    }

    public func cancelTurn() async throws {
        guard let client = rpcClient, let threadID else { return }
        cancelAllPendingApprovals()
        cancelAllPendingQuestions()
        guard let serverTurnID = activeServerTurnID else { return }
        _ = try? await client.call(
            method: "turn/interrupt",
            params: .object([
                "threadId": .string(threadID),
                "turnId": .string(serverTurnID),
            ]),
            timeout: .seconds(10)
        )
    }

    public func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {
        guard let waiting = pendingApprovals.removeValue(forKey: requestID) else { return }
        continuation.yield(.approvalResolved(requestID: requestID, decision: decision))
        waiting.resume(returning: decision)
    }

    public func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) async throws {
        guard let waiting = pendingQuestions.removeValue(forKey: requestID) else { return }
        continuation.yield(.questionResolved(requestID: requestID, resolution: resolution))
        waiting.resume(returning: resolution)
    }

    public func setModel(_ modelID: String, reasoningEffort: String?) async throws {
        selectedModelID = modelID
        selectedReasoningEffort = reasoningEffort
        continuation.yield(.modelChanged(modelID: modelID, reasoningEffort: reasoningEffort))
    }

    public func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {
        permissionMode = mode
    }

    public func refreshSubscriptionUsage() async {
        await subscriptionMonitor?.refresh()
    }

    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        await subscriptionMonitor?.stop()
        subscriptionMonitor = nil
        cancelAllPendingApprovals()
        cancelAllPendingQuestions()
        finishTurnWaiter(with: .failure(AgentTransportError("Codex session stopped", kind: .closed)))
        if let client = rpcClient {
            await client.close()
            rpcClient = nil
        }
        activeClientTurnID = nil
        activeServerTurnID = nil
        continuation.finish()
    }

    // MARK: - Notifications & Server Requests

    private func handleNotification(_ notification: JSONRPCNotification) async {
        let params = notification.params
        let turnID = activeClientTurnID

        switch notification.method {
        case "account/updated", "account/rateLimits/updated":
            await subscriptionMonitor?.receive(notification)

        case "turn/started":
            if let serverID = params?["turn"]?["id"]?.stringValue ?? params?["turnId"]?.stringValue {
                activeServerTurnID = serverID
            }

        case "item/agentMessage/delta":
            if let delta = params?["delta"]?.stringValue, !delta.isEmpty {
                let itemID = params?["itemId"]?.stringValue
                continuation.yield(.textDelta(turnID: turnID, itemID: itemID, delta: delta))
            }

        case "item/reasoning/textDelta", "item/reasoning/summaryTextDelta":
            if let delta = params?["delta"]?.stringValue, !delta.isEmpty {
                let itemID = params?["itemId"]?.stringValue
                continuation.yield(.thinkingDelta(turnID: turnID, itemID: itemID, delta: delta))
            }

        case "item/commandExecution/outputDelta", "item/fileChange/outputDelta":
            if let itemID = params?["itemId"]?.stringValue,
               let delta = params?["delta"]?.stringValue, !delta.isEmpty {
                let updated = (accumulatedToolOutputs[itemID] ?? "") + delta
                accumulatedToolOutputs[itemID] = updated
                continuation.yield(.toolCallUpdated(
                    turnID: turnID,
                    callID: itemID,
                    title: nil,
                    kind: nil,
                    status: .inProgress,
                    locations: nil,
                    rawInput: nil,
                    outputText: updated,
                    diffs: nil
                ))
            }

        case "item/started":
            if let item = params?["item"],
               let snapshot = CodexAppServerProtocol.parseToolCall(from: item, fallbackStatus: .inProgress) {
                continuation.yield(.toolCallStarted(turnID: turnID, call: snapshot))
            }

        case "item/completed":
            if let item = params?["item"],
               let snapshot = CodexAppServerProtocol.parseToolCall(from: item, fallbackStatus: .completed) {
                let mergedOutput = snapshot.outputText ?? accumulatedToolOutputs[snapshot.id]
                continuation.yield(.toolCallUpdated(
                    turnID: turnID,
                    callID: snapshot.id,
                    title: snapshot.title,
                    kind: snapshot.kind,
                    status: snapshot.status,
                    locations: snapshot.locations.isEmpty ? nil : snapshot.locations,
                    rawInput: snapshot.rawInput,
                    outputText: mergedOutput,
                    diffs: snapshot.diffs.isEmpty ? nil : snapshot.diffs
                ))
            }

        case "turn/plan/updated":
            let entries = CodexAppServerProtocol.parsePlanEntries(params)
            if !entries.isEmpty {
                continuation.yield(.planUpdated(turnID: turnID, entries: entries))
            }

        case "thread/tokenUsage/updated":
            if let usage = params?["tokenUsage"]?["last"] ?? params?["tokenUsage"]?["total"] ?? params?["usage"] {
                latestUsage = AgentTokenUsage(
                    inputTokens: usage["inputTokens"]?.intValue,
                    outputTokens: usage["outputTokens"]?.intValue,
                    cachedTokens: usage["cachedInputTokens"]?.intValue,
                    costUSD: nil
                )
            }
            if let contextUsage = CodexAppServerProtocol.parseContextUsage(params) {
                continuation.yield(.contextUsageUpdated(contextUsage))
            }

        case "turn/completed":
            let turnObj = params?["turn"]
            let rawStatus = turnObj?["status"]?.stringValue?.lowercased()
            let errorMessage = turnObj?["error"]?["message"]?.stringValue
            let completedTurnID = activeClientTurnID
            activeClientTurnID = nil
            activeServerTurnID = nil

            if rawStatus == "failed", let errorMessage, !errorMessage.isEmpty {
                continuation.yield(.error(message: errorMessage, recoverable: true))
            } else {
                let stopReason: AgentStopReason
                switch rawStatus {
                case "interrupted", "cancelled", "canceled": stopReason = .cancelled
                default: stopReason = .endTurn
                }
                continuation.yield(.turnCompleted(turnID: completedTurnID, stopReason: stopReason, usage: latestUsage))
            }
            finishTurnWaiter(with: .success(()))

        case "error":
            if let message = params?["error"]?["message"]?.stringValue ?? params?["message"]?.stringValue {
                let willRetry = params?["willRetry"]?.boolValue ?? false
                if willRetry {
                    continuation.yield(.notice("Retrying: \(message)"))
                } else {
                    continuation.yield(.error(message: message, recoverable: true))
                }
            }

        default:
            break
        }
    }

    private func handleServerRequest(_ request: JSONRPCIncomingRequest) async -> Result<AgentJSONValue, JSONRPCErrorObject> {
        switch request.method {
        case "item/commandExecution/requestApproval",
             "item/fileChange/requestApproval",
             "execCommandApproval",
             "applyPatchApproval",
             "item/permissions/requestApproval":
            return await handleApproval(method: request.method, params: request.params)
        case "item/tool/requestUserInput":
            return await handleUserInputRequest(params: request.params)
        case "mcpServer/elicitation/request":
            return await handleMCPElicitationRequest(params: request.params)
        default:
            return .failure(
                JSONRPCErrorObject(code: -32601, message: "Santty Codex client does not handle '\(request.method)'")
            )
        }
    }

    private func handleUserInputRequest(params: AgentJSONValue?) async -> Result<AgentJSONValue, JSONRPCErrorObject> {
        questionCounter &+= 1
        let requestID = "codex-q-\(UUID().uuidString.prefix(8))-\(questionCounter)"
        guard let questionRequest = AgentQuestionProtocol.parseStructuredQuestions(requestID: requestID, params: params) else {
            return .failure(JSONRPCErrorObject(code: -32602, message: "Malformed user input question request"))
        }
        let resolution = await awaitQuestionResolution(for: questionRequest)
        return .success(AgentQuestionProtocol.encodeCodexUserInputResponse(resolution))
    }

    private func handleMCPElicitationRequest(params: AgentJSONValue?) async -> Result<AgentJSONValue, JSONRPCErrorObject> {
        questionCounter &+= 1
        let requestID = "codex-elicit-\(UUID().uuidString.prefix(8))-\(questionCounter)"
        if let approval = CodexAppServerProtocol.parseMCPToolApproval(requestID: requestID, params: params) {
            // Codex explicitly requested user confirmation, even in Full Access mode.
            switch await awaitApprovalDecision(for: approval) {
            case .selected(optionID: "accept"):
                return .success(["action": "accept", "content": .object([:])])
            case .selected(optionID: "decline"):
                return .success(["action": "decline"])
            default:
                return .success(["action": "cancel"])
            }
        }
        guard let parsed = AgentQuestionProtocol.parseFormElicitation(requestID: requestID, params: params) else {
            return .failure(JSONRPCErrorObject(code: -32602, message: "Unsupported or malformed MCP elicitation request"))
        }
        let resolution = await awaitQuestionResolution(for: parsed.request)
        return .success(AgentQuestionProtocol.encodeElicitationResponse(
            resolution,
            fieldTypes: parsed.fieldTypes,
            otherFieldKeys: parsed.otherFieldKeys
        ))
    }

    private func awaitQuestionResolution(for request: AgentQuestionRequest) async -> AgentQuestionResolution {
        continuation.yield(.questionRequested(request))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AgentQuestionResolution, Never>) in
                if isStopped {
                    cont.resume(returning: .cancelled)
                } else {
                    pendingQuestions[request.id] = cont
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPendingQuestion(requestID: request.id)
            }
        }
    }

    private func handleApproval(method: String, params: AgentJSONValue?) async -> Result<AgentJSONValue, JSONRPCErrorObject> {
        approvalCounter &+= 1
        let requestID = "codex-appr-\(UUID().uuidString.prefix(8))-\(approvalCounter)"
        let approval = CodexAppServerProtocol.parseApprovalRequest(requestID: requestID, method: method, params: params)

        if let autoDecision = automaticDecision(for: approval) {
            continuation.yield(.approvalAutoApproved(approval, decision: autoDecision))
            return .success(CodexAppServerProtocol.encodeApprovalResponse(decision: autoDecision, method: method))
        }

        let decision = await awaitApprovalDecision(for: approval)
        return .success(CodexAppServerProtocol.encodeApprovalResponse(decision: decision, method: method))
    }

    private func awaitApprovalDecision(for approval: AgentApprovalRequest) async -> AgentApprovalDecision {
        continuation.yield(.approvalRequested(approval))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AgentApprovalDecision, Never>) in
                if isStopped {
                    cont.resume(returning: .cancelled)
                } else {
                    pendingApprovals[approval.id] = cont
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPendingApproval(requestID: approval.id)
            }
        }
    }

    private func automaticDecision(for request: AgentApprovalRequest) -> AgentApprovalDecision? {
        switch permissionMode {
        case .ask:
            return nil
        case .auto:
            // Codex's `auto_review` reviewer already evaluates routine approvals; anything escalated asks the user.
            return nil
        case .autoEdit:
            guard request.kind == .edit else { return nil }
            if let grantRoot = request.detail,
               !NativeAgentWorkspacePathPolicy.isWithinWorkspace(path: grantRoot, workingDirectory: workingDirectory) {
                return nil
            }
            return .selected(optionID: "accept")
        case .fullAccess:
            return .selected(optionID: "acceptForSession")
        }
    }

    private func cancelPendingApproval(requestID: String) {
        guard let waiting = pendingApprovals.removeValue(forKey: requestID) else { return }
        continuation.yield(.approvalResolved(requestID: requestID, decision: .cancelled))
        waiting.resume(returning: .cancelled)
    }

    private func cancelAllPendingApprovals() {
        let all = pendingApprovals
        pendingApprovals.removeAll()
        for (requestID, waiting) in all {
            continuation.yield(.approvalResolved(requestID: requestID, decision: .cancelled))
            waiting.resume(returning: .cancelled)
        }
    }

    private func cancelPendingQuestion(requestID: String) {
        guard let waiting = pendingQuestions.removeValue(forKey: requestID) else { return }
        continuation.yield(.questionResolved(requestID: requestID, resolution: .cancelled))
        waiting.resume(returning: .cancelled)
    }

    private func cancelAllPendingQuestions() {
        let all = pendingQuestions
        pendingQuestions.removeAll()
        for (requestID, waiting) in all {
            continuation.yield(.questionResolved(requestID: requestID, resolution: .cancelled))
            waiting.resume(returning: .cancelled)
        }
    }

    private func finishTurnWaiter(with result: Result<Void, Error>) {
        guard let waiter = turnCompletionWaiter else { return }
        turnCompletionWaiter = nil
        waiter.resume(with: result)
    }
}
