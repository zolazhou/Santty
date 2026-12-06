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

    static func parseSessionUpdate(
        _ params: AgentJSONValue?,
        activeTurnID: String?,
        knownSkillNames: Set<String> = []
    ) -> AgentSessionEvent? {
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
            let rawInput = update["rawInput"] ?? update["raw_input"]
            let locations = extractLocations(update["locations"], rawInput: rawInput)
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
            let rawInput = update["rawInput"] ?? update["raw_input"]
            let extractedLocations: [String]? = {
                if update["locations"] != nil {
                    return extractLocations(update["locations"], rawInput: rawInput)
                }
                let inferred = extractLocations(nil, rawInput: rawInput)
                return inferred.isEmpty ? nil : inferred
            }()
            let (outputText, diffs) = extractToolContent(update["content"], rawOutput: update["rawOutput"] ?? update["raw_output"])
            return .toolCallUpdated(
                turnID: activeTurnID,
                callID: callID,
                title: title,
                kind: toolKind,
                status: status,
                locations: extractedLocations,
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
                let kind = classifySlashCommandKind(cmd, name: name, knownSkillNames: knownSkillNames)
                return AgentSlashCommand(
                    name: name,
                    description: cmd["description"]?.stringValue,
                    inputHint: hint,
                    kind: kind
                )
            }
            return .commandsUpdated(commands)

        default:
            return nil
        }
    }

    static func classifySlashCommandKind(
        _ cmd: AgentJSONValue,
        name: String,
        knownSkillNames: Set<String>
    ) -> AgentSlashCommandKind {
        let meta = cmd["_meta"] ?? cmd["meta"]
        if cmd["isSkill"]?.boolValue == true
            || cmd["is_skill"]?.boolValue == true
            || meta?["isSkill"]?.boolValue == true
            || meta?["is_skill"]?.boolValue == true
        {
            return .skill
        }

        let explicitTags = [
            cmd["kind"]?.stringValue,
            cmd["type"]?.stringValue,
            cmd["source"]?.stringValue,
            cmd["category"]?.stringValue,
            meta?["kind"]?.stringValue,
            meta?["type"]?.stringValue,
            meta?["source"]?.stringValue,
            meta?["category"]?.stringValue,
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

        if explicitTags.contains("skill") {
            return .skill
        }

        let stripped = (name.hasPrefix("/") ? String(name.dropFirst()) : name)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if stripped.hasPrefix("skill:") {
            return .skill
        }
        if knownSkillNames.contains(stripped) {
            return .skill
        }
        return .command
    }

    static func parsePermissionRequest(requestID: String, params: AgentJSONValue?) -> AgentApprovalRequest? {
        guard let params else { return nil }
        let toolCall = params["toolCall"] ?? params["tool_call"]
        let toolCallID = toolCall?["toolCallId"]?.stringValue ?? toolCall?["tool_call_id"]?.stringValue
        let title = toolCall?["title"]?.stringValue ?? "Permission required"
        let kind = AgentToolCallKind(rawACPValue: toolCall?["kind"]?.stringValue)
        let rawInput = toolCall?["rawInput"] ?? toolCall?["raw_input"]

        let detail: String? = {
            if let rawInput {
                if let command = rawInput["command"]?.stringValue
                    ?? rawInput["CommandLine"]?.stringValue
                    ?? rawInput["commandLine"]?.stringValue
                    ?? rawInput["cmd"]?.stringValue
                {
                    return command
                }
                if let path = rawInput["path"]?.stringValue
                    ?? rawInput["file_path"]?.stringValue
                    ?? rawInput["Path"]?.stringValue
                    ?? rawInput["TargetFile"]?.stringValue
                {
                    return path
                }
                let pretty = rawInput.prettyPrintedString()
                return pretty.isEmpty ? nil : pretty
            }
            let locations = extractLocations(toolCall?["locations"])
            return locations.isEmpty ? nil : locations.joined(separator: ", ")
        }()

        let subtitle: String? = {
            let paramsMeta = params["_meta"] ?? params["meta"]
            let toolMeta = toolCall?["_meta"] ?? toolCall?["meta"]
            let contentText = extractToolContent(toolCall?["content"], rawOutput: nil).0
            let candidates: [String?] = [
                params["reason"]?.stringValue,
                params["subtitle"]?.stringValue,
                params["description"]?.stringValue,
                params["message"]?.stringValue,
                toolCall?["reason"]?.stringValue,
                toolCall?["subtitle"]?.stringValue,
                toolCall?["description"]?.stringValue,
                contentText,
                rawInput?["reason"]?.stringValue,
                rawInput?["explanation"]?.stringValue,
                paramsMeta?["reason"]?.stringValue,
                paramsMeta?["safetyReason"]?.stringValue,
                toolMeta?["reason"]?.stringValue,
                toolMeta?["safetyReason"]?.stringValue,
            ]
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            for candidate in candidates {
                guard let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty,
                      text != trimmedTitle,
                      text != trimmedDetail
                else { continue }
                return text
            }
            return nil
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
            subtitle: subtitle,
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

    private static func extractLocations(_ value: AgentJSONValue?, rawInput: AgentJSONValue? = nil) -> [String] {
        let inputRange = extractLineRange(from: rawInput)

        if let array = value?.arrayValue, !array.isEmpty {
            let singleEntry = array.count == 1
            return array.compactMap { entry in
                if let path = entry["path"]?.stringValue ?? entry["uri"]?.stringValue, !path.isEmpty {
                    let start = entry["startLine"]?.intValue
                        ?? entry["start_line"]?.intValue
                        ?? entry["line"]?.intValue
                        ?? (singleEntry ? inputRange?.start : nil)
                    let end = entry["endLine"]?.intValue
                        ?? entry["end_line"]?.intValue
                        ?? (singleEntry ? inputRange?.end : nil)
                    return formatLocation(path: path, startLine: start, endLine: end)
                }
                return entry.stringValue
            }
        }

        if let path = extractFilePath(from: rawInput) {
            return [formatLocation(path: path, startLine: inputRange?.start, endLine: inputRange?.end)]
        }

        return []
    }

    static func extractFilePath(from rawInput: AgentJSONValue?) -> String? {
        guard let rawInput else { return nil }
        let candidates = [
            rawInput["Path"]?.stringValue,
            rawInput["path"]?.stringValue,
            rawInput["file_path"]?.stringValue,
            rawInput["filePath"]?.stringValue,
            rawInput["TargetFile"]?.stringValue,
            rawInput["AbsolutePath"]?.stringValue,
            rawInput["file"]?.stringValue,
        ]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    static func extractLineRange(from rawInput: AgentJSONValue?) -> (start: Int, end: Int?)? {
        guard let rawInput else { return nil }
        let start = rawInput["StartLine"]?.intValue
            ?? rawInput["startLine"]?.intValue
            ?? rawInput["start_line"]?.intValue
            ?? rawInput["from_line"]?.intValue
            ?? rawInput["line"]?.intValue
        let end = rawInput["EndLine"]?.intValue
            ?? rawInput["endLine"]?.intValue
            ?? rawInput["end_line"]?.intValue
            ?? rawInput["to_line"]?.intValue

        if let start, start > 0 {
            if let end, end >= start {
                return (start, end)
            }
            if let limit = rawInput["limit"]?.intValue ?? rawInput["num_lines"]?.intValue ?? rawInput["line_count"]?.intValue,
               limit > 0 {
                return (start, start + limit - 1)
            }
            return (start, nil)
        }

        if let offset = rawInput["offset"]?.intValue, offset > 0 {
            if let limit = rawInput["limit"]?.intValue, limit > 0 {
                return (offset, offset + limit - 1)
            }
            return (offset, nil)
        }

        if let limit = rawInput["limit"]?.intValue, limit > 0 {
            return (1, limit)
        }

        return nil
    }

    static func formatLocation(path: String, startLine: Int?, endLine: Int?) -> String {
        if let startLine, startLine > 0 {
            if let endLine, endLine > startLine {
                return "\(path):\(startLine)-\(endLine)"
            }
            return "\(path):\(startLine)"
        }
        return path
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
