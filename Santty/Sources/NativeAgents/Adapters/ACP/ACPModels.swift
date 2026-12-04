import Foundation

/// Wire-level ACP (Agent Client Protocol) parsing helpers.
/// Tolerates both camelCase and snake_case field variants seen across ACP servers
/// (e.g., Antigravity `agy acp`, OpenCode, Copilot CLI, Gemini CLI).
enum ACPProtocol {
    static let supportedProtocolVersion: Int64 = 1

    struct InitializeResult: Sendable, Equatable {
        let protocolVersion: Int
        let serverName: String?
        let serverVersion: String?
        let capabilities: NativeAgentCapabilities
        let supportsSessionResumeMethod: Bool
        let authMethodNames: [String]
    }

    struct SessionOpenResult: Sendable, Equatable {
        let sessionID: String
        let models: [NativeAgentModelInfo]
        let selectedModelID: String?
        let selectedReasoningEffort: String?
    }

    static func initializeParams(clientName: String = "Santty", clientVersion: String = "1.3.0") -> AgentJSONValue {
        .object([
            "protocolVersion": .int(supportedProtocolVersion),
            "clientCapabilities": .object([:]),
            "clientInfo": .object([
                "name": .string(clientName),
                "version": .string(clientVersion),
            ]),
        ])
    }

    static func parseInitializeResult(_ value: AgentJSONValue) throws -> InitializeResult {
        guard value.objectValue != nil else {
            throw AgentTransportError("ACP initialize response was not a JSON object", kind: .protocolError)
        }
        let protocolVersion = value["protocolVersion"]?.intValue
            ?? value["protocol_version"]?.intValue
            ?? 1

        let info = value["agentInfo"] ?? value["agent_info"]
        let serverName = info?["name"]?.stringValue
        let serverVersion = info?["version"]?.stringValue

        let capsObj = value["agentCapabilities"] ?? value["agent_capabilities"]
        var caps = NativeAgentCapabilities()
        let loadSession = capsObj?["loadSession"]?.boolValue ?? capsObj?["load_session"]?.boolValue ?? false
        let sessionCaps = capsObj?["sessionCapabilities"] ?? capsObj?["session_capabilities"]
        caps.supportsResume = loadSession || sessionCaps?["load"] != nil || sessionCaps?["resume"] != nil
        caps.supportsSessionList = sessionCaps?["list"] != nil

        let promptCaps = capsObj?["promptCapabilities"] ?? capsObj?["prompt_capabilities"]
        caps.supportsImageInput = promptCaps?["image"]?.boolValue ?? false
        caps.supportsPermissionModes = true
        caps.supportsSlashCommands = true

        let authMethods = (value["authMethods"] ?? value["auth_methods"])?.arrayValue ?? []
        let authNames = authMethods.compactMap { $0["name"]?.stringValue ?? $0["id"]?.stringValue }

        return InitializeResult(
            protocolVersion: protocolVersion,
            serverName: serverName,
            serverVersion: serverVersion,
            capabilities: caps,
            supportsSessionResumeMethod: sessionCaps?["resume"] != nil,
            authMethodNames: authNames
        )
    }

    static func parseSessionOpenResult(_ value: AgentJSONValue, fallbackSessionID: String? = nil) throws -> SessionOpenResult {
        guard let sessionID = value["sessionId"]?.stringValue
            ?? value["session_id"]?.stringValue
            ?? fallbackSessionID,
              !sessionID.isEmpty
        else {
            throw AgentTransportError("ACP session response did not include a sessionId", kind: .protocolError)
        }

        var rawEntries: [(id: String, name: String, detail: String?)] = []
        var selectedRawID: String?

        if let modelsObj = value["models"] {
            selectedRawID = modelsObj["currentModelId"]?.stringValue ?? modelsObj["current_model_id"]?.stringValue
            let list = modelsObj["availableModels"]?.arrayValue ?? modelsObj["available_models"]?.arrayValue ?? []
            for entry in list {
                if let id = entry["modelId"]?.stringValue ?? entry["model_id"]?.stringValue ?? entry["id"]?.stringValue {
                    let name = entry["name"]?.stringValue ?? entry["displayName"]?.stringValue ?? id
                    let desc = entry["description"]?.stringValue
                    rawEntries.append((id: id, name: name, detail: desc))
                }
            }
        }

        // Also check ACP configOptions for a model selector if `models` was not populated.
        if rawEntries.isEmpty, let configOptions = value["configOptions"]?.arrayValue {
            for option in configOptions {
                let category = option["category"]?.stringValue?.lowercased()
                let optionID = option["id"]?.stringValue?.lowercased()
                guard category == "model" || optionID == "model" else { continue }
                selectedRawID = option["currentValue"]?.stringValue ?? selectedRawID
                for choice in option["options"]?.arrayValue ?? [] {
                    if let val = choice["value"]?.stringValue {
                        let name = choice["name"]?.stringValue ?? val
                        let desc = choice["description"]?.stringValue
                        rawEntries.append((id: val, name: name, detail: desc))
                    }
                }
            }
        }

        let grouped = NativeAgentModelInfo.groupedFromVariantEntries(rawEntries, selectedRawID: selectedRawID)

        return SessionOpenResult(
            sessionID: sessionID,
            models: grouped.models,
            selectedModelID: grouped.selectedModelID,
            selectedReasoningEffort: grouped.selectedReasoningID
        )
    }

    static func parseSessionUpdate(_ params: AgentJSONValue?, activeTurnID: String?) -> AgentSessionEvent? {
        guard let params else { return nil }
        let update = params["update"] ?? params
        guard let kind = update["sessionUpdate"]?.stringValue ?? update["session_update"]?.stringValue else {
            return nil
        }

        switch kind {
        case "agent_message_chunk":
            guard let text = extractContentText(update["content"]) ?? update["text"]?.stringValue, !text.isEmpty else {
                return nil
            }
            return .textDelta(turnID: activeTurnID, itemID: nil, delta: text)

        case "agent_thought_chunk":
            guard let text = extractContentText(update["content"]) ?? update["text"]?.stringValue, !text.isEmpty else {
                return nil
            }
            return .thinkingDelta(turnID: activeTurnID, itemID: nil, delta: text)

        case "tool_call":
            guard let callID = update["toolCallId"]?.stringValue ?? update["tool_call_id"]?.stringValue else {
                return nil
            }
            let title = update["title"]?.stringValue ?? "Tool"
            let toolKind = AgentToolCallKind(rawACPValue: update["kind"]?.stringValue)
            let status = AgentToolCallStatus(rawACPValue: update["status"]?.stringValue)
            let locations = extractLocations(update["locations"])
            let rawInput = update["rawInput"] ?? update["raw_input"]
            let (outputText, diffs) = extractToolContent(update["content"], rawOutput: update["rawOutput"] ?? update["raw_output"])
            let snapshot = AgentToolCallSnapshot(
                id: callID,
                title: title,
                kind: toolKind,
                status: status,
                locations: locations,
                rawInput: rawInput,
                outputText: outputText,
                diffs: diffs
            )
            return .toolCallStarted(turnID: activeTurnID, call: snapshot)

        case "tool_call_update":
            guard let callID = update["toolCallId"]?.stringValue ?? update["tool_call_id"]?.stringValue else {
                return nil
            }
            let title = update["title"]?.stringValue
            let toolKind = update["kind"]?.stringValue.map { AgentToolCallKind(rawACPValue: $0) }
            let status = update["status"]?.stringValue.map { AgentToolCallStatus(rawACPValue: $0) }
            let locations = update["locations"] != nil ? extractLocations(update["locations"]) : nil
            let rawInput = update["rawInput"] ?? update["raw_input"]
            let (outputText, diffs) = extractToolContent(update["content"], rawOutput: update["rawOutput"] ?? update["raw_output"])
            return .toolCallUpdated(
                turnID: activeTurnID,
                callID: callID,
                title: title,
                kind: toolKind,
                status: status,
                locations: locations,
                rawInput: rawInput,
                outputText: outputText,
                diffs: diffs.isEmpty ? nil : diffs
            )

        case "plan":
            let rawEntries = update["entries"]?.arrayValue ?? []
            let entries = rawEntries.compactMap { entry -> AgentPlanEntry? in
                guard let content = entry["content"]?.stringValue, !content.isEmpty else { return nil }
                return AgentPlanEntry(
                    content: content,
                    status: AgentPlanStatus(rawACPValue: entry["status"]?.stringValue),
                    priority: entry["priority"]?.stringValue
                )
            }
            return .planUpdated(turnID: activeTurnID, entries: entries)

        case "available_commands_update":
            let rawCommands = (update["availableCommands"] ?? update["available_commands"])?.arrayValue ?? []
            let commands = rawCommands.compactMap { cmd -> AgentSlashCommand? in
                guard let name = cmd["name"]?.stringValue, !name.isEmpty else { return nil }
                let hint = cmd["input"]?["hint"]?.stringValue
                return AgentSlashCommand(
                    name: name,
                    description: cmd["description"]?.stringValue,
                    inputHint: hint
                )
            }
            return .commandsUpdated(commands)

        default:
            return nil
        }
    }

    static func parsePermissionRequest(requestID: String, params: AgentJSONValue?) -> AgentApprovalRequest? {
        guard let params else { return nil }
        let toolCall = params["toolCall"] ?? params["tool_call"]
        let toolCallID = toolCall?["toolCallId"]?.stringValue ?? toolCall?["tool_call_id"]?.stringValue
        let title = toolCall?["title"]?.stringValue ?? "Permission required"
        let kind = AgentToolCallKind(rawACPValue: toolCall?["kind"]?.stringValue)

        let detail: String? = {
            if let rawInput = toolCall?["rawInput"] ?? toolCall?["raw_input"] {
                if let command = rawInput["command"]?.stringValue {
                    return command
                }
                if let path = rawInput["path"]?.stringValue ?? rawInput["file_path"]?.stringValue {
                    return path
                }
                let pretty = rawInput.prettyPrintedString()
                return pretty.isEmpty ? nil : pretty
            }
            let locations = extractLocations(toolCall?["locations"])
            return locations.isEmpty ? nil : locations.joined(separator: ", ")
        }()

        let rawOptions = params["options"]?.arrayValue ?? []
        let options = rawOptions.compactMap { option -> AgentApprovalOption? in
            guard let id = option["optionId"]?.stringValue ?? option["option_id"]?.stringValue else { return nil }
            let label = option["name"]?.stringValue ?? id
            let optionKind = AgentApprovalOptionKind(rawACPValue: option["kind"]?.stringValue)
            return AgentApprovalOption(id: id, label: label, kind: optionKind)
        }

        return AgentApprovalRequest(
            id: requestID,
            toolCallID: toolCallID,
            title: title,
            detail: detail,
            kind: kind,
            options: options
        )
    }

    static func encodePermissionResponse(_ decision: AgentApprovalDecision) -> AgentJSONValue {
        switch decision {
        case let .selected(optionID):
            return .object([
                "outcome": .object([
                    "outcome": .string("selected"),
                    "optionId": .string(optionID),
                ]),
            ])
        case .cancelled:
            return .object([
                "outcome": .object([
                    "outcome": .string("cancelled"),
                ]),
            ])
        }
    }

    private static func extractContentText(_ content: AgentJSONValue?) -> String? {
        guard let content else { return nil }
        if let text = content["text"]?.stringValue {
            return text
        }
        if let nested = content["content"]?["text"]?.stringValue {
            return nested
        }
        if let string = content.stringValue {
            return string
        }
        return nil
    }

    private static func extractLocations(_ value: AgentJSONValue?) -> [String] {
        guard let array = value?.arrayValue else { return [] }
        return array.compactMap { entry in
            if let path = entry["path"]?.stringValue {
                if let line = entry["line"]?.intValue {
                    return "\(path):\(line)"
                }
                return path
            }
            return entry.stringValue
        }
    }

    private static func extractToolContent(_ content: AgentJSONValue?, rawOutput: AgentJSONValue?) -> (String?, [AgentFileDiff]) {
        var textParts: [String] = []
        var diffs: [AgentFileDiff] = []

        if let items = content?.arrayValue {
            for item in items {
                let itemType = item["type"]?.stringValue?.lowercased()
                if itemType == "diff", let path = item["path"]?.stringValue,
                   let newText = item["newText"]?.stringValue ?? item["new_text"]?.stringValue {
                    let oldText = item["oldText"]?.stringValue ?? item["old_text"]?.stringValue
                    diffs.append(AgentFileDiff(path: path, oldText: oldText, newText: newText))
                } else if let text = extractContentText(item) {
                    textParts.append(text)
                }
            }
        } else if let text = extractContentText(content) {
            textParts.append(text)
        }

        if textParts.isEmpty, let rawOutput {
            if let str = rawOutput.stringValue, !str.isEmpty {
                textParts.append(str)
            } else if rawOutput != .null {
                let formatted = rawOutput.prettyPrintedString()
                if !formatted.isEmpty {
                    textParts.append(formatted)
                }
            }
        }

        let joined = textParts.isEmpty ? nil : textParts.joined(separator: "\n")
        return (joined, diffs)
    }
}
