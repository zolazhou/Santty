import Foundation

/// Universal Agent Client Protocol (ACP) adapter supporting Antigravity (`agy acp`),
/// OpenCode, Copilot CLI, Gemini CLI, and any custom ACP stdio server.
actor ACPAdapter: AgentProviderAdapter {
    typealias TransportFactory = @Sendable (_ workingDirectory: String) async throws -> any AgentLineTransport

    nonisolated let providerID: NativeAgentProviderID
    nonisolated let events: AsyncStream<AgentSessionEvent>

    private let continuation: AsyncStream<AgentSessionEvent>.Continuation
    private let transportFactory: TransportFactory

    private var rpcClient: JSONRPCClient?
    private var sessionID: String?
    private var knownSkillNames: Set<String> = []
    private var capabilities = NativeAgentCapabilities()
    private var knownModels: [NativeAgentModelInfo] = []
    private var permissionMode: NativeAgentPermissionMode = .ask
    private var activeTurnID: String?
    private var isSuppressingReplay = false
    private var pendingApprovals: [String: CheckedContinuation<AgentApprovalDecision, Never>] = [:]
    private var approvalCounter: UInt64 = 0
    private var isStopped = false

    init(
        providerID: NativeAgentProviderID = .antigravity,
        transportFactory: @escaping TransportFactory
    ) {
        self.providerID = providerID
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = continuation
        self.transportFactory = transportFactory
    }

    /// Convenience factory for spawning a local ACP CLI executable via `StdioLineTransport`.
    static func localProcess(
        descriptor: NativeAgentProviderDescriptor = .antigravity,
        executableOverridePath: String? = nil,
        extraArguments: [String] = [],
        extraEnvironment: [String: String] = [:]
    ) -> ACPAdapter {
        ACPAdapter(providerID: descriptor.id) { workingDirectory in
            try await Task.detached {
                let resolved = try LoginShellEnvironment.resolveExecutable(
                    named: descriptor.executableName,
                    overridePath: executableOverridePath
                )
                var env = resolved.environment
                for (key, value) in extraEnvironment {
                    env[key] = value
                }
                let config = StdioLineTransport.Configuration(
                    executableURL: resolved.url,
                    arguments: descriptor.defaultArguments + extraArguments,
                    workingDirectoryURL: URL(fileURLWithPath: workingDirectory),
                    environment: env
                )
                return try StdioLineTransport(configuration: config)
            }.value
        }
    }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        guard !isStopped else {
            throw AgentTransportError("ACP adapter has been stopped", kind: .closed)
        }
        self.permissionMode = request.permissionMode
        let workingDirectory = request.workingDirectory
        self.knownSkillNames = await Task.detached(priority: .utility) {
            LocalSkillNameIndex.discoverSkillNames(workingDirectory: workingDirectory)
        }.value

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
                params: ACPProtocol.initializeParams(),
                timeout: .seconds(20)
            )
            let initResult = try ACPProtocol.parseInitializeResult(initRaw)
            self.capabilities = initResult.capabilities

            let openResult: ACPProtocol.SessionOpenResult
            var didFallbackToNewSession = false

            if let resumeID = request.resumeSessionID, !resumeID.isEmpty, initResult.capabilities.supportsResume {
                do {
                    if request.suppressHistoryReplay, initResult.supportsSessionResumeMethod {
                        let resumeRaw = try await client.call(
                            method: "session/resume",
                            params: .object([
                                "sessionId": .string(resumeID),
                                "cwd": .string(request.workingDirectory),
                                "mcpServers": .array([]),
                            ]),
                            timeout: .seconds(30)
                        )
                        openResult = try ACPProtocol.parseSessionOpenResult(resumeRaw, fallbackSessionID: resumeID)
                    } else {
                        isSuppressingReplay = request.suppressHistoryReplay
                        defer { isSuppressingReplay = false }
                        let loadRaw = try await client.call(
                            method: "session/load",
                            params: .object([
                                "sessionId": .string(resumeID),
                                "cwd": .string(request.workingDirectory),
                                "mcpServers": .array([]),
                            ]),
                            timeout: .seconds(30)
                        )
                        openResult = try ACPProtocol.parseSessionOpenResult(loadRaw, fallbackSessionID: resumeID)
                    }
                } catch {
                    isSuppressingReplay = false
                    didFallbackToNewSession = true
                    let newRaw = try await client.call(
                        method: "session/new",
                        params: .object([
                            "cwd": .string(request.workingDirectory),
                            "mcpServers": .array([]),
                        ]),
                        timeout: .seconds(30)
                    )
                    openResult = try ACPProtocol.parseSessionOpenResult(newRaw)
                }
            } else {
                if let resumeID = request.resumeSessionID, !resumeID.isEmpty {
                    didFallbackToNewSession = true
                }
                let newRaw = try await client.call(
                    method: "session/new",
                    params: .object([
                        "cwd": .string(request.workingDirectory),
                        "mcpServers": .array([]),
                    ]),
                    timeout: .seconds(30)
                )
                openResult = try ACPProtocol.parseSessionOpenResult(newRaw)
            }

            self.sessionID = openResult.sessionID
            self.knownModels = openResult.models
            if !openResult.models.isEmpty {
                self.capabilities.supportsModelSelection = true
            }

            var effectiveModelID = openResult.selectedModelID
            var effectiveReasoning = openResult.selectedReasoningEffort
            if let requestedModel = request.modelID, !requestedModel.isEmpty,
               (requestedModel != openResult.selectedModelID || request.reasoningEffort != openResult.selectedReasoningEffort) {
                try? await setModel(requestedModel, reasoningEffort: request.reasoningEffort)
                effectiveModelID = requestedModel
                effectiveReasoning = request.reasoningEffort ?? effectiveReasoning
            }

            let startResult = AgentSessionStartResult(
                sessionID: openResult.sessionID,
                serverName: initResult.serverName,
                serverVersion: initResult.serverVersion,
                capabilities: self.capabilities,
                models: openResult.models,
                selectedModelID: effectiveModelID,
                selectedReasoningEffort: effectiveReasoning,
                didFallbackToNewSession: didFallbackToNewSession
            )
            continuation.yield(.sessionReady(
                sessionID: startResult.sessionID,
                serverName: startResult.serverName,
                serverVersion: startResult.serverVersion,
                capabilities: startResult.capabilities,
                models: startResult.models,
                selectedModelID: startResult.selectedModelID,
                selectedReasoningEffort: startResult.selectedReasoningEffort
            ))
            return startResult
        } catch {
            await client.close()
            self.rpcClient = nil
            throw error
        }
    }

    func sendPrompt(_ request: AgentPromptRequest) async throws {
        guard let client = rpcClient, let sessionID else {
            throw AgentTransportError("ACP session is not connected", kind: .closed)
        }
        guard activeTurnID == nil else {
            throw AgentTransportError("A prompt turn is already running", kind: .protocolError)
        }

        activeTurnID = request.turnID
        continuation.yield(.turnStarted(turnID: request.turnID))

        do {
            var promptBlocks: [AgentJSONValue] = [
                .object([
                    "type": .string("text"),
                    "text": .string(request.text),
                ]),
            ]
            if capabilities.supportsImageInput {
                let maxImageBytes = 10 * 1024 * 1024
                for attachment in request.attachments where attachment.isImage {
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: attachment.url.path),
                       let fileSize = attrs[.size] as? Int,
                       fileSize > 0,
                       fileSize <= maxImageBytes,
                       let data = try? Data(contentsOf: attachment.url) {
                        promptBlocks.append(.object([
                            "type": .string("image"),
                            "data": .string(data.base64EncodedString()),
                            "mimeType": .string(attachment.mimeType ?? "image/png"),
                        ]))
                    }
                }
            }

            // Prompt turns can execute arbitrarily long tool loops; do not impose a short RPC timeout.
            let raw = try await client.call(
                method: "session/prompt",
                params: .object([
                    "sessionId": .string(sessionID),
                    "prompt": .array(promptBlocks),
                ]),
                timeout: nil
            )
            let stopReason = AgentStopReason(rawACPValue: raw["stopReason"]?.stringValue ?? raw["stop_reason"]?.stringValue)
            let usage = parseUsage(raw["usage"])
            activeTurnID = nil
            continuation.yield(.turnCompleted(turnID: request.turnID, stopReason: stopReason, usage: usage))
        } catch {
            activeTurnID = nil
            if let transportError = error as? AgentTransportError, transportError.kind == .closed {
                continuation.yield(.disconnected(reason: transportError.message))
            } else {
                continuation.yield(.error(message: error.localizedDescription, recoverable: true))
            }
            throw error
        }
    }

    func cancelTurn() async throws {
        guard let client = rpcClient, let sessionID else { return }
        cancelAllPendingApprovals()
        try await client.notify(
            method: "session/cancel",
            params: .object(["sessionId": .string(sessionID)])
        )
    }

    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {
        guard let waiting = pendingApprovals.removeValue(forKey: requestID) else {
            return
        }
        continuation.yield(.approvalResolved(requestID: requestID, decision: decision))
        waiting.resume(returning: decision)
    }

    func setModel(_ modelID: String, reasoningEffort: String?) async throws {
        guard let client = rpcClient, let sessionID else {
            throw AgentTransportError("ACP session is not connected", kind: .closed)
        }
        let wireModelID: String
        if let group = knownModels.first(where: { $0.id == modelID }) {
            wireModelID = group.wireModelID(forReasoning: reasoningEffort)
        } else {
            wireModelID = modelID
        }
        _ = try await client.call(
            method: "session/set_model",
            params: .object([
                "sessionId": .string(sessionID),
                "modelId": .string(wireModelID),
            ]),
            timeout: .seconds(15)
        )
        continuation.yield(.modelChanged(modelID: modelID, reasoningEffort: reasoningEffort))
    }

    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {
        permissionMode = mode
    }

    func stop() async {
        guard !isStopped else { return }
        isStopped = true
        cancelAllPendingApprovals()
        if let client = rpcClient {
            await client.close()
            rpcClient = nil
        }
        activeTurnID = nil
        continuation.finish()
    }

    private func handleNotification(_ notification: JSONRPCNotification) {
        switch notification.method {
        case "session/update":
            if let event = ACPProtocol.parseSessionUpdate(
                notification.params,
                activeTurnID: activeTurnID,
                knownSkillNames: knownSkillNames
            ) {
                if isSuppressingReplay {
                    // Preserve command discovery during replay suppression, skip historical message/tool replay.
                    if case .commandsUpdated = event {
                        continuation.yield(event)
                    }
                    return
                }
                continuation.yield(event)
            }
        default:
            break
        }
    }

    private func handleServerRequest(_ request: JSONRPCIncomingRequest) async -> Result<AgentJSONValue, JSONRPCErrorObject> {
        switch request.method {
        case "session/request_permission", "request_permission":
            return await handlePermissionRequest(request.params)
        default:
            return .failure(
                JSONRPCErrorObject(
                    code: -32601,
                    message: "Santty ACP client does not implement method '\(request.method)'"
                )
            )
        }
    }

    private func handlePermissionRequest(_ params: AgentJSONValue?) async -> Result<AgentJSONValue, JSONRPCErrorObject> {
        approvalCounter &+= 1
        let requestID = "acp-perm-\(approvalCounter)"
        guard let parsed = ACPProtocol.parsePermissionRequest(requestID: requestID, params: params) else {
            return .failure(JSONRPCErrorObject(code: -32602, message: "Malformed permission request"))
        }

        if let autoDecision = automaticDecision(for: parsed) {
            continuation.yield(.approvalRequested(parsed))
            continuation.yield(.approvalResolved(requestID: parsed.id, decision: autoDecision))
            return .success(ACPProtocol.encodePermissionResponse(autoDecision))
        }

        continuation.yield(.approvalRequested(parsed))
        let decision = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AgentApprovalDecision, Never>) in
                if isStopped {
                    cont.resume(returning: .cancelled)
                } else {
                    pendingApprovals[parsed.id] = cont
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPendingApproval(requestID: parsed.id)
            }
        }
        return .success(ACPProtocol.encodePermissionResponse(decision))
    }

    private func automaticDecision(for request: AgentApprovalRequest) -> AgentApprovalDecision? {
        switch permissionMode {
        case .ask:
            return nil
        case .autoEdit:
            let autoAllowedKinds: Set<AgentToolCallKind> = [.read, .search, .edit]
            guard autoAllowedKinds.contains(request.kind) else { return nil }
            if let option = request.options.first(where: { $0.kind == .allowOnce })
                ?? request.options.first(where: { $0.kind == .allowAlways }) {
                return .selected(optionID: option.id)
            }
            return nil
        case .fullAccess:
            if let option = request.options.first(where: { $0.kind == .allowAlways })
                ?? request.options.first(where: { $0.kind == .allowOnce }) {
                return .selected(optionID: option.id)
            }
            return nil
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

    private func parseUsage(_ value: AgentJSONValue?) -> AgentTokenUsage? {
        guard let value, value.objectValue != nil else { return nil }
        let input = value["inputTokens"]?.intValue ?? value["input_tokens"]?.intValue
        let output = value["outputTokens"]?.intValue ?? value["output_tokens"]?.intValue
        let cached = value["cachedReadTokens"]?.intValue ?? value["cached_tokens"]?.intValue
        let cost = value["costUsd"]?.doubleValue ?? value["cost_usd"]?.doubleValue
        guard input != nil || output != nil || cached != nil || cost != nil else { return nil }
        return AgentTokenUsage(inputTokens: input, outputTokens: output, cachedTokens: cached, costUSD: cost)
    }
}
