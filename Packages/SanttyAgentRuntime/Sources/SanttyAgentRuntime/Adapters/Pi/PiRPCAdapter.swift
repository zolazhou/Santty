import Foundation

/// Native direct adapter for `pi --mode rpc` (LF-delimited bidirectional JSONL over stdio).
/// Zero external adapter package required; directly drives the user's installed `pi` CLI.
public actor PiRPCAdapter: AgentProviderAdapter {
    public typealias TransportFactory = @Sendable (_ workingDirectory: String) async throws -> any AgentLineTransport

    public nonisolated let providerID: NativeAgentProviderID = .pi
    public nonisolated let events: AsyncStream<AgentSessionEvent>

    private let continuation: AsyncStream<AgentSessionEvent>.Continuation
    private let transportFactory: TransportFactory
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var transport: (any AgentLineTransport)?
    private var readerTask: Task<Void, Never>?
    private var nextCommandID: UInt64 = 0
    private var pendingCommands: [String: CheckedContinuation<AgentJSONValue, Error>] = [:]
    private var pendingUIRequests: [String: CheckedContinuation<AgentApprovalDecision, Never>] = [:]
    private var pendingQuestionRequests: [String: CheckedContinuation<AgentQuestionResolution, Never>] = [:]
    private var knownModels: [PiRPCProtocol.ModelEntry] = []
    private var activeContextWindow: Int?
    private var contextStatsTask: Task<Void, Never>?
    private var activeToolCalls: [String: (name: String, args: AgentJSONValue?, locations: [String])] = [:]
    private var activeTurnID: String?
    private var turnWaiter: CheckedContinuation<Void, Error>?
    private var sessionIdentifier: String?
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
    ) -> PiRPCAdapter {
        PiRPCAdapter { workingDirectory in
            try await Task.detached {
                let resolved = try LoginShellEnvironment.resolveExecutable(
                    named: NativeAgentProviderDescriptor.pi.executableName,
                    overridePath: executableOverridePath
                )
                var env = LoginShellEnvironment.applyingLocalCLIContext(to: resolved.environment)
                for (key, value) in extraEnvironment {
                    env[key] = value
                }
                let config = StdioLineTransport.Configuration(
                    executableURL: resolved.url,
                    arguments: ["--mode", "rpc"] + extraArguments,
                    workingDirectoryURL: URL(fileURLWithPath: workingDirectory),
                    environment: env
                )
                return try StdioLineTransport(configuration: config)
            }.value
        }
    }

    public func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        guard !isStopped else {
            throw AgentTransportError("Pi adapter has been stopped", kind: .closed)
        }

        let transport = try await transportFactory(request.workingDirectory)
        self.transport = transport
        startReaderLoop(on: transport)

        do {
            // Optional resume if a previous session file path was persisted.
            var didFallbackToNewSession = false
            if let resumePath = request.resumeSessionID, !resumePath.isEmpty {
                if resumePath.hasPrefix("/"), FileManager.default.fileExists(atPath: resumePath) {
                    do {
                        _ = try await sendCommand(
                            type: "switch_session",
                            extra: ["sessionPath": .string(resumePath)],
                            timeout: .seconds(15)
                        )
                    } catch {
                        didFallbackToNewSession = true
                    }
                } else {
                    didFallbackToNewSession = true
                }
            }

            let stateData = try await sendCommand(type: "get_state", extra: [:], timeout: .seconds(15))
            let stateSnapshot = PiRPCProtocol.parseState(stateData)
            self.sessionIdentifier = stateSnapshot.sessionFile ?? stateSnapshot.sessionID
            self.activeContextWindow = stateSnapshot.contextWindow

            if let modelsData = try? await sendCommand(type: "get_available_models", extra: [:], timeout: .seconds(10)) {
                self.knownModels = PiRPCProtocol.parseAvailableModels(modelsData)
            }

            let availableCommands: [AgentSlashCommand]
            if let commandsData = try? await sendCommand(type: "get_commands", extra: [:], timeout: .seconds(10)) {
                availableCommands = PiRPCProtocol.parseAvailableCommands(commandsData)
            } else {
                availableCommands = []
            }

            let modelInfos = knownModels.map {
                NativeAgentModelInfo(
                    id: $0.compositeID,
                    displayName: $0.displayName,
                    detail: $0.provider,
                    reasoningOptions: $0.supportsReasoning ? NativeAgentReasoningOption.standardPiThinkingLevels : [],
                    defaultReasoningID: $0.supportsReasoning ? (stateSnapshot.thinkingLevel ?? "medium") : nil
                )
            }
            var selectedModel = stateSnapshot.activeModelID
            var selectedReasoning = stateSnapshot.thinkingLevel
            if let resolved = NativeAgentModelInfo.resolveSelection(
                requestedModelID: request.modelID,
                requestedReasoningEffort: request.reasoningEffort,
                in: modelInfos
            ),
               (resolved.modelID != selectedModel || resolved.reasoningEffort != selectedReasoning) {
                do {
                    try await setModel(resolved.modelID, reasoningEffort: resolved.reasoningEffort)
                    selectedModel = resolved.modelID
                    selectedReasoning = resolved.reasoningEffort
                } catch {
                    // Keep Pi's active model/thinking level if applying the requested model fails.
                }
            }

            let capabilities = NativeAgentCapabilities(
                supportsResume: true,
                supportsSessionList: false,
                supportsImageInput: false,
                supportsModelSelection: !modelInfos.isEmpty,
                supportsPermissionModes: false,
                supportsSteering: true,
                supportsSlashCommands: !availableCommands.isEmpty
            )

            let result = AgentSessionStartResult(
                sessionID: self.sessionIdentifier ?? stateSnapshot.sessionID,
                serverName: "pi RPC",
                serverVersion: nil,
                capabilities: capabilities,
                models: modelInfos,
                selectedModelID: selectedModel,
                selectedReasoningEffort: selectedReasoning,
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
            if !availableCommands.isEmpty {
                continuation.yield(.commandsUpdated(availableCommands))
            }
            scheduleContextUsageRefresh()
            return result
        } catch {
            await stop()
            throw error
        }
    }

    public func sendPrompt(_ request: AgentPromptRequest) async throws {
        guard transport != nil, !isStopped else {
            throw AgentTransportError("Pi session is not connected", kind: .closed)
        }

        if activeTurnID != nil {
            switch request.delivery {
            case .steer:
                _ = try await sendCommand(type: "steer", extra: ["message": .string(request.text)], timeout: .seconds(15))
                return
            case .followUp:
                _ = try await sendCommand(type: "follow_up", extra: ["message": .string(request.text)], timeout: .seconds(15))
                return
            case .standard:
                throw AgentTransportError("A Pi turn is already running", kind: .protocolError)
            }
        }

        activeTurnID = request.turnID
        continuation.yield(.turnStarted(turnID: request.turnID))

        do {
            _ = try await sendCommand(
                type: "prompt",
                extra: ["message": .string(request.text)],
                timeout: .seconds(30)
            )

            // Wait for `agent_end` event to signal turn completion.
            if activeTurnID == request.turnID {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if activeTurnID != request.turnID {
                        cont.resume()
                    } else if isStopped {
                        cont.resume(throwing: AgentTransportError("Pi session closed", kind: .closed))
                    } else {
                        turnWaiter = cont
                    }
                }
            }
        } catch {
            activeTurnID = nil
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
        guard transport != nil else { return }
        cancelAllPendingUIRequests()
        _ = try? await sendCommand(type: "abort", extra: [:], timeout: .seconds(10))
    }

    public func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {
        guard let waiting = pendingUIRequests.removeValue(forKey: requestID) else { return }
        continuation.yield(.approvalResolved(requestID: requestID, decision: decision))
        waiting.resume(returning: decision)
    }

    public func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) async throws {
        guard let waiting = pendingQuestionRequests.removeValue(forKey: requestID) else { return }
        continuation.yield(.questionResolved(requestID: requestID, resolution: resolution))
        waiting.resume(returning: resolution)
    }

    public func setModel(_ modelID: String, reasoningEffort: String?) async throws {
        guard transport != nil else {
            throw AgentTransportError("Pi session is not connected", kind: .closed)
        }
        let provider: String
        let rawModel: String
        if let known = knownModels.first(where: { $0.compositeID == modelID || $0.modelID == modelID }) {
            provider = known.provider
            rawModel = known.modelID
            if let window = known.contextWindow {
                activeContextWindow = window
            }
        } else if let slash = modelID.firstIndex(of: "/") {
            provider = String(modelID[..<slash])
            rawModel = String(modelID[modelID.index(after: slash)...])
        } else {
            provider = ""
            rawModel = modelID
        }

        var params: [String: AgentJSONValue] = ["modelId": .string(rawModel)]
        if !provider.isEmpty {
            params["provider"] = .string(provider)
        }
        _ = try await sendCommand(type: "set_model", extra: params, timeout: .seconds(15))
        if let reasoningEffort, !reasoningEffort.isEmpty {
            _ = try? await sendCommand(type: "set_thinking_level", extra: ["level": .string(reasoningEffort)], timeout: .seconds(10))
        }
        continuation.yield(.modelChanged(modelID: modelID, reasoningEffort: reasoningEffort))
        scheduleContextUsageRefresh()
    }

    public func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {
        // Pi permissions are managed by pi extensions; mode is preserved in thread state.
    }

    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        cancelAllPendingUIRequests()
        let closedError = AgentTransportError("Pi session closed", kind: .closed)
        failAllPendingCommands(with: closedError)
        finishTurnWaiter(with: .failure(closedError))
        if let transport {
            await transport.close()
            self.transport = nil
        }
        readerTask?.cancel()
        readerTask = nil
        contextStatsTask?.cancel()
        contextStatsTask = nil
        activeToolCalls.removeAll()
        activeTurnID = nil
        continuation.finish()
    }

    // MARK: - Wire Loop

    private func startReaderLoop(on transport: any AgentLineTransport) {
        let stream = transport.incomingLines
        readerTask = Task { [weak self] in
            for await line in stream {
                guard let self else { break }
                await self.handleIncomingLine(line)
            }
            guard let self else { return }
            await self.handleTransportEOF()
        }
    }

    private func sendCommand(
        type: String,
        extra: [String: AgentJSONValue],
        timeout: Duration
    ) async throws -> AgentJSONValue {
        guard let transport, !isStopped else {
            throw AgentTransportError("Pi session is closed", kind: .closed)
        }

        nextCommandID &+= 1
        let commandID = "pi-\(nextCommandID)"
        var payload = extra
        payload["id"] = .string(commandID)
        payload["type"] = .string(type)

        let data = try encoder.encode(AgentJSONValue.object(payload))

        let timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.failPendingCommand(
                id: commandID,
                error: AgentTransportError("Pi RPC command '\(type)' timed out", kind: .timeout)
            )
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AgentJSONValue, Error>) in
                if isStopped {
                    cont.resume(throwing: AgentTransportError("Pi session is closed", kind: .closed))
                    return
                }
                pendingCommands[commandID] = cont
                Task { [weak self] in
                    do {
                        try await transport.sendLine(data)
                    } catch {
                        await self?.failPendingCommand(id: commandID, error: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPendingCommand(id: commandID, error: CancellationError())
            }
        }
    }

    private func handleIncomingLine(_ line: Data) async {
        guard let obj = try? decoder.decode(AgentJSONValue.self, from: line),
              let type = obj["type"]?.stringValue
        else { return }

        let turnID = activeTurnID

        switch type {
        case "response":
            guard let id = obj["id"]?.stringValue,
                  let cont = pendingCommands.removeValue(forKey: id)
            else { return }
            let success = obj["success"]?.boolValue ?? true
            if success {
                cont.resume(returning: obj["data"] ?? .null)
            } else {
                let message = obj["error"]?.stringValue ?? "Pi RPC command failed"
                cont.resume(throwing: AgentTransportError(message, kind: .remoteError))
            }

        case "message_update":
            guard let event = obj["assistantMessageEvent"],
                  let subType = event["type"]?.stringValue
            else { return }
            if subType == "text_delta", let delta = event["delta"]?.stringValue, !delta.isEmpty {
                continuation.yield(.textDelta(turnID: turnID, itemID: nil, delta: delta))
            } else if subType == "thinking_delta", let delta = event["delta"]?.stringValue, !delta.isEmpty {
                continuation.yield(.thinkingDelta(turnID: turnID, itemID: nil, delta: delta))
            }

        case "text_delta":
            if let delta = obj["delta"]?.stringValue, !delta.isEmpty {
                continuation.yield(.textDelta(turnID: turnID, itemID: nil, delta: delta))
            }

        case "thinking_delta":
            if let delta = obj["delta"]?.stringValue, !delta.isEmpty {
                continuation.yield(.thinkingDelta(turnID: turnID, itemID: nil, delta: delta))
            }

        case "tool_execution_start":
            let callID = obj["toolCallId"]?.stringValue ?? UUID().uuidString
            let toolName = obj["toolName"]?.stringValue ?? "tool"
            let args = obj["args"]
            let kind = PiRPCProtocol.toolKind(for: toolName)
            let locations: [String]
            if let path = ACPProtocol.extractFilePath(from: args) {
                let range = ACPProtocol.extractLineRange(from: args)
                locations = [ACPProtocol.formatLocation(path: path, startLine: range?.start, endLine: range?.end)]
            } else {
                locations = []
            }
            let diffs = PiRPCProtocol.extractToolDiffs(
                toolName: toolName,
                args: args,
                locations: locations
            )
            activeToolCalls[callID] = (name: toolName, args: args, locations: locations)
            let snapshot = AgentToolCallSnapshot(
                id: callID,
                title: PiRPCProtocol.summarizeToolTitle(name: toolName, args: args),
                kind: kind,
                status: .inProgress,
                locations: locations,
                rawInput: args,
                diffs: diffs
            )
            continuation.yield(.toolCallStarted(turnID: turnID, call: snapshot))

        case "tool_execution_update":
            guard let callID = obj["toolCallId"]?.stringValue else { return }
            let output = PiRPCProtocol.extractToolOutput(obj["partialResult"])
            continuation.yield(.toolCallUpdated(
                turnID: turnID,
                callID: callID,
                title: nil,
                kind: nil,
                status: .inProgress,
                locations: nil,
                rawInput: nil,
                outputText: output,
                diffs: nil
            ))

        case "tool_execution_end":
            guard let callID = obj["toolCallId"]?.stringValue else { return }
            let isError = obj["isError"]?.boolValue ?? false
            let resultValue = obj["result"]
            let output = PiRPCProtocol.extractToolOutput(resultValue)
            let started = activeToolCalls.removeValue(forKey: callID)
            let updatedDiffs: [AgentFileDiff]? = {
                guard !isError, let started else { return nil }
                let enriched = PiRPCProtocol.extractToolDiffs(
                    toolName: started.name,
                    args: started.args,
                    locations: started.locations,
                    result: resultValue
                )
                return enriched.isEmpty ? nil : enriched
            }()
            continuation.yield(.toolCallUpdated(
                turnID: turnID,
                callID: callID,
                title: nil,
                kind: nil,
                status: isError ? .failed : .completed,
                locations: nil,
                rawInput: nil,
                outputText: output,
                diffs: updatedDiffs
            ))

        case "turn_end", "auto_compaction_end":
            scheduleContextUsageRefresh()

        case "agent_end":
            let completedTurnID = activeTurnID
            let usage = PiRPCProtocol.extractUsage(from: obj)
            activeToolCalls.removeAll()
            activeTurnID = nil
            continuation.yield(.turnCompleted(turnID: completedTurnID, stopReason: .endTurn, usage: usage))
            finishTurnWaiter(with: .success(()))
            scheduleContextUsageRefresh()

        case "extension_ui_request":
            let requestID = obj["id"]?.stringValue ?? UUID().uuidString
            let method = obj["method"]?.stringValue ?? ""
            if method == "confirm" {
                let title = obj["title"]?.stringValue ?? "Confirmation required"
                let message = obj["message"]?.stringValue
                Task { [weak self] in
                    await self?.handleConfirmUIRequest(requestID: requestID, title: title, detail: message)
                }
            } else if let questionRequest = AgentQuestionProtocol.parsePiUIQuestion(
                requestID: requestID,
                method: method,
                payload: obj
            ) {
                Task { [weak self] in
                    await self?.handleQuestionUIRequest(questionRequest)
                }
            } else if method == "notify", let msg = obj["message"]?.stringValue {
                continuation.yield(.notice(msg))
            }

        default:
            break
        }
    }

    private func handleConfirmUIRequest(requestID: String, title: String, detail: String?) async {
        let approval = AgentApprovalRequest(
            id: requestID,
            toolCallID: nil,
            title: title,
            detail: detail,
            kind: .other,
            options: [
                AgentApprovalOption(id: "confirm", label: "Allow", kind: .allowOnce),
                AgentApprovalOption(id: "cancel", label: "Cancel", kind: .rejectOnce),
            ]
        )
        continuation.yield(.approvalRequested(approval))

        let decision = await withCheckedContinuation { (cont: CheckedContinuation<AgentApprovalDecision, Never>) in
            if isStopped {
                cont.resume(returning: .cancelled)
            } else {
                pendingUIRequests[requestID] = cont
            }
        }

        guard let transport, !isStopped else { return }
        let confirmed: Bool
        if case let .selected(optionID) = decision, optionID == "confirm" {
            confirmed = true
        } else {
            confirmed = false
        }
        let reply: AgentJSONValue = .object([
            "type": .string("extension_ui_response"),
            "id": .string(requestID),
            "confirmed": .bool(confirmed),
        ])
        if let data = try? encoder.encode(reply) {
            try? await transport.sendLine(data)
        }
    }

    private func handleQuestionUIRequest(_ request: AgentQuestionRequest) async {
        continuation.yield(.questionRequested(request))

        let resolution = await withCheckedContinuation { (cont: CheckedContinuation<AgentQuestionResolution, Never>) in
            if isStopped {
                cont.resume(returning: .cancelled)
            } else {
                pendingQuestionRequests[request.id] = cont
            }
        }

        guard let transport, !isStopped else { return }
        let reply = AgentQuestionProtocol.encodePiUIResponse(requestID: request.id, resolution: resolution)
        if let data = try? encoder.encode(reply) {
            try? await transport.sendLine(data)
        }
    }

    private func scheduleContextUsageRefresh() {
        guard !isStopped, transport != nil else { return }
        contextStatsTask?.cancel()
        contextStatsTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshContextUsage()
        }
    }

    private func refreshContextUsage() async {
        guard !isStopped, transport != nil else { return }
        do {
            let statsData = try await sendCommand(type: "get_session_stats", extra: [:], timeout: .seconds(5))
            guard !Task.isCancelled, !isStopped else { return }
            if let contextUsage = PiRPCProtocol.parseSessionStatsContextUsage(
                statsData,
                fallbackContextWindow: activeContextWindow
            ) {
                if contextUsage.contextWindow > 0 {
                    activeContextWindow = contextUsage.contextWindow
                }
                continuation.yield(.contextUsageUpdated(contextUsage))
            }
        } catch {
            // Best-effort telemetry; ignore if backend does not support `get_session_stats` or session closed.
        }
    }

    private func handleTransportEOF() async {
        guard !isStopped else { return }
        isStopped = true
        contextStatsTask?.cancel()
        contextStatsTask = nil
        let stderr = (await transport?.recentStderr() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let message = stderr.isEmpty ? "pi process exited unexpectedly." : "pi exited: \(stderr.suffix(400))"
        let error = AgentTransportError(message, kind: .closed)
        cancelAllPendingUIRequests()
        failAllPendingCommands(with: error)
        finishTurnWaiter(with: .failure(error))
        activeTurnID = nil
        continuation.yield(.disconnected(reason: message))
        continuation.finish()
    }

    private func failPendingCommand(id: String, error: Error) {
        guard let cont = pendingCommands.removeValue(forKey: id) else { return }
        cont.resume(throwing: error)
    }

    private func failAllPendingCommands(with error: Error) {
        let all = pendingCommands.values
        pendingCommands.removeAll()
        for cont in all { cont.resume(throwing: error) }
    }

    private func cancelAllPendingUIRequests() {
        let all = pendingUIRequests
        pendingUIRequests.removeAll()
        for (id, cont) in all {
            continuation.yield(.approvalResolved(requestID: id, decision: .cancelled))
            cont.resume(returning: .cancelled)
        }
        let allQuestions = pendingQuestionRequests
        pendingQuestionRequests.removeAll()
        for (id, cont) in allQuestions {
            continuation.yield(.questionResolved(requestID: id, resolution: .cancelled))
            cont.resume(returning: .cancelled)
        }
    }

    private func finishTurnWaiter(with result: Result<Void, Error>) {
        guard let waiter = turnWaiter else { return }
        turnWaiter = nil
        waiter.resume(with: result)
    }
}
