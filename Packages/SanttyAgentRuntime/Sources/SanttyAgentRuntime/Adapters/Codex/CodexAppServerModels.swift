import Foundation

/// Wire-level protocol helpers for OpenAI `codex app-server` (JSON-RPC 2.0 over stdio).
/// Verified against `codex app-server generate-json-schema` (v2 protocol).
public enum CodexAppServerProtocol {
    public static func initializeParams(clientName: String = "Santty", clientVersion: String = "1.3.0") -> AgentJSONValue {
        .object([
            "clientInfo": .object([
                "name": .string(clientName),
                "version": .string(clientVersion),
            ]),
            "capabilities": .object([
                "experimentalApi": .bool(true),
            ]),
        ])
    }

    public struct PolicyConfig: Sendable, Equatable {
        public let approvalPolicy: AgentJSONValue
        public let approvalsReviewer: String
        public let threadSandbox: String
        public let turnSandboxPolicy: AgentJSONValue
    }

    public static func policyConfig(for mode: NativeAgentPermissionMode) -> PolicyConfig {
        switch mode {
        case .ask:
            return PolicyConfig(
                approvalPolicy: .string("untrusted"),
                approvalsReviewer: "user",
                threadSandbox: "read-only",
                turnSandboxPolicy: .object(["type": .string("readOnly")])
            )
        case .autoEdit:
            return PolicyConfig(
                approvalPolicy: .string("on-request"),
                approvalsReviewer: "user",
                threadSandbox: "workspace-write",
                turnSandboxPolicy: .object(["type": .string("workspaceWrite")])
            )
        case .auto:
            return PolicyConfig(
                approvalPolicy: .string("on-request"),
                approvalsReviewer: "auto_review",
                threadSandbox: "workspace-write",
                turnSandboxPolicy: .object(["type": .string("workspaceWrite")])
            )
        case .fullAccess:
            // Granular policy skips command/sandbox/rules/skill/permission prompts while still allowing MCP elicitations.
            return PolicyConfig(
                approvalPolicy: .object([
                    "granular": .object([
                        "mcp_elicitations": .bool(true),
                        "request_permissions": .bool(false),
                        "rules": .bool(false),
                        "sandbox_approval": .bool(false),
                        "skill_approval": .bool(false),
                    ]),
                ]),
                approvalsReviewer: "user",
                threadSandbox: "danger-full-access",
                turnSandboxPolicy: .object(["type": .string("dangerFullAccess")])
            )
        }
    }

    public static func parseThreadID(_ value: AgentJSONValue) throws -> String {
        if let id = value["thread"]?["id"]?.stringValue, !id.isEmpty {
            return id
        }
        if let id = value["threadId"]?.stringValue, !id.isEmpty {
            return id
        }
        throw AgentTransportError("Codex app-server did not return a thread id", kind: .protocolError)
    }

    public static func parseModels(_ value: AgentJSONValue) -> (models: [NativeAgentModelInfo], defaultModelID: String?, defaultReasoningEffort: String?) {
        let items = value["data"]?.arrayValue ?? value["models"]?.arrayValue ?? []
        var models: [NativeAgentModelInfo] = []
        var defaultModelID: String?
        var defaultReasoning: String?

        for entry in items {
            if entry["hidden"]?.boolValue == true { continue }
            guard let id = entry["id"]?.stringValue ?? entry["model"]?.stringValue, !id.isEmpty else { continue }
            let name = entry["displayName"]?.stringValue ?? entry["name"]?.stringValue ?? id
            let detail = entry["description"]?.stringValue
            let rawEfforts = entry["supportedReasoningEfforts"]?.arrayValue ?? []
            let reasoningOptions: [NativeAgentReasoningOption] = rawEfforts.compactMap { opt in
                let effortID = opt["reasoningEffort"]?.stringValue ?? opt.stringValue
                guard let effortID, !effortID.isEmpty else { return nil }
                return NativeAgentReasoningOption(id: effortID)
            }.sorted {
                NativeAgentReasoningOption.sortOrder(for: $0.id) < NativeAgentReasoningOption.sortOrder(for: $1.id)
            }
            let modelDefaultEffort = entry["defaultReasoningEffort"]?.stringValue ?? reasoningOptions.first?.id

            if entry["isDefault"]?.boolValue == true, defaultModelID == nil {
                defaultModelID = id
                defaultReasoning = modelDefaultEffort
            }
            models.append(NativeAgentModelInfo(
                id: id,
                displayName: name,
                detail: detail,
                reasoningOptions: reasoningOptions,
                defaultReasoningID: modelDefaultEffort
            ))
        }
        if defaultModelID == nil, let first = models.first {
            defaultModelID = first.id
            defaultReasoning = first.defaultReasoningID
        }
        return (models, defaultModelID, defaultReasoning)
    }

    public struct SkillEntry: Sendable, Equatable {
        public let name: String
        public let description: String?
        public let path: String
    }

    public static func parseSkills(_ value: AgentJSONValue) -> [SkillEntry] {
        let groups = value["data"]?.arrayValue ?? []
        var entries: [SkillEntry] = []
        var seen = Set<String>()

        func appendSkills(from rawSkills: [AgentJSONValue]) {
            for item in rawSkills {
                if item["enabled"]?.boolValue == false { continue }
                guard let name = item["name"]?.stringValue, !name.isEmpty,
                      let path = item["path"]?.stringValue, !path.isEmpty
                else { continue }
                let normalized = name.lowercased()
                guard seen.insert(normalized).inserted else { continue }
                let description = item["shortDescription"]?.stringValue
                    ?? item["description"]?.stringValue
                entries.append(SkillEntry(name: name, description: description, path: path))
            }
        }

        if !groups.isEmpty {
            for group in groups {
                appendSkills(from: group["skills"]?.arrayValue ?? [])
            }
        } else if let direct = value["skills"]?.arrayValue {
            appendSkills(from: direct)
        }
        return entries
    }

    public static func slashCommands(from skills: [SkillEntry]) -> [AgentSlashCommand] {
        skills.map { skill in
            AgentSlashCommand(
                name: skill.name,
                description: skill.description,
                inputHint: nil,
                kind: .skill,
                insertionText: "/\(skill.name) "
            )
        }
    }

    /// Detects a leading `/<skill>` or `$<skill>` invocation matching an installed Codex skill
    /// so `turn/start` can attach the structured `{"type": "skill", "name": ..., "path": ...}` input.
    public static func extractLeadingSkillInvocation(
        from text: String,
        skills: [SkillEntry]
    ) -> (skill: SkillEntry, rewrittenText: String)? {
        guard !skills.isEmpty else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first == "/" || first == "$" else { return nil }

        let afterPrefix = trimmed.dropFirst()
        let tokenEnd = afterPrefix.firstIndex(where: \.isWhitespace) ?? afterPrefix.endIndex
        let token = String(afterPrefix[..<tokenEnd])
        guard !token.isEmpty else { return nil }

        guard let matched = skills.first(where: { $0.name.caseInsensitiveCompare(token) == .orderedSame }) else {
            return nil
        }

        let remainder = String(afterPrefix[tokenEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rewritten = remainder.isEmpty ? "$\(matched.name)" : "$\(matched.name) \(remainder)"
        return (matched, rewritten)
    }

    public static func parseToolCall(from item: AgentJSONValue, fallbackStatus: AgentToolCallStatus) -> AgentToolCallSnapshot? {
        guard let id = item["id"]?.stringValue, !id.isEmpty,
              let type = item["type"]?.stringValue
        else { return nil }

        let status = item["status"]?.stringValue.map { AgentToolCallStatus(rawACPValue: $0) } ?? fallbackStatus

        switch type {
        case "commandExecution":
            let command = item["command"]?.stringValue ?? "Command"
            let cwd = item["cwd"]?.stringValue
            let output = item["aggregatedOutput"]?.stringValue
            var rawInput: [String: AgentJSONValue] = ["command": .string(command)]
            if let cwd { rawInput["cwd"] = .string(cwd) }
            return AgentToolCallSnapshot(
                id: id,
                title: command,
                kind: .execute,
                status: status,
                locations: cwd.map { [$0] } ?? [],
                rawInput: .object(rawInput),
                outputText: output
            )

        case "fileChange":
            let changes = item["changes"]?.arrayValue ?? []
            var locations: [String] = []
            var diffs: [AgentFileDiff] = []
            for change in changes {
                if let path = change["path"]?.stringValue {
                    locations.append(path)
                    if let diffText = change["diff"]?.stringValue {
                        diffs.append(AgentFileDiff(path: path, oldText: nil, newText: "", unifiedPatch: diffText))
                    }
                }
            }
            let title = locations.isEmpty ? "File changes" : "Edit \(locations.joined(separator: ", "))"
            return AgentToolCallSnapshot(
                id: id,
                title: title,
                kind: .edit,
                status: status,
                locations: locations,
                outputText: nil,
                diffs: diffs
            )

        case "mcpToolCall":
            let server = item["server"]?.stringValue ?? "mcp"
            let tool = item["tool"]?.stringValue ?? "tool"
            let output = item["error"]?["message"]?.stringValue
                ?? item["result"]?.prettyPrintedString()
            return AgentToolCallSnapshot(
                id: id,
                title: "\(server)/\(tool)",
                kind: .mcp,
                status: status,
                rawInput: item["arguments"],
                outputText: output
            )

        case "webSearch":
            let query = item["query"]?.stringValue ?? "Web search"
            return AgentToolCallSnapshot(
                id: id,
                title: "Search: \(query)",
                kind: .fetch,
                status: status
            )

        case "dynamicToolCall", "collabAgentToolCall", "subAgentActivity":
            let name = item["name"]?.stringValue ?? item["tool"]?.stringValue ?? type
            return AgentToolCallSnapshot(
                id: id,
                title: name,
                kind: .other,
                status: status,
                rawInput: item["arguments"] ?? item["input"],
                outputText: item["output"]?.stringValue ?? item["summary"]?.stringValue
            )

        default:
            return nil
        }
    }

    public static func parsePlanEntries(_ params: AgentJSONValue?) -> [AgentPlanEntry] {
        let rawSteps = params?["plan"]?.arrayValue ?? params?["steps"]?.arrayValue ?? []
        return rawSteps.compactMap { step in
            guard let text = step["step"]?.stringValue ?? step["content"]?.stringValue, !text.isEmpty else {
                return nil
            }
            return AgentPlanEntry(
                content: text,
                status: AgentPlanStatus(rawACPValue: step["status"]?.stringValue),
                priority: nil
            )
        }
    }

    /// Parses live context window occupancy from Codex `thread/tokenUsage/updated` notifications.
    public static func parseContextUsage(_ params: AgentJSONValue?) -> AgentContextUsage? {
        let tokenUsage = params?["tokenUsage"]
        let contextWindow = tokenUsage?["modelContextWindow"]?.intValue
            ?? params?["modelContextWindow"]?.intValue
        let last = tokenUsage?["last"] ?? params?["usage"]
        let usedTokens: Int? = {
            guard let last else { return nil }
            if let total = last["totalTokens"]?.intValue {
                return total
            }
            let input = last["inputTokens"]?.intValue
            let output = last["outputTokens"]?.intValue
            guard input != nil || output != nil else { return nil }
            return (input ?? 0) + (output ?? 0)
        }()
        guard usedTokens != nil || (contextWindow ?? 0) > 0 else { return nil }
        let usage = AgentContextUsage(
            usedTokens: usedTokens ?? 0,
            contextWindow: contextWindow ?? 0
        )
        return usage.hasMeaningfulData ? usage : nil
    }

    static func parseMCPToolApproval(requestID: String, params: AgentJSONValue?) -> AgentApprovalRequest? {
        guard let params, params["mode"] == "form",
              let meta = params["_meta"], meta["codex_approval_kind"] == "mcp_tool_call",
              let schema = params["requestedSchema"], schema["type"] == "object",
              schema["properties"]?.objectValue?.isEmpty == true,
              schema["required"] == nil || schema["required"] == .array([]),
              let server = params["serverName"]?.stringValue, !server.isEmpty,
              let tool = meta["tool_name"]?.stringValue, !tool.isEmpty else { return nil }

        let arguments = meta["tool_params_display"]?.arrayValue?.compactMap { field -> String? in
            guard let name = field["display_name"]?.stringValue ?? field["name"]?.stringValue,
                  let value = field["value"] else { return nil }
            return "\(name): \(value.prettyPrintedString())"
        }.joined(separator: "\n")
        return AgentApprovalRequest(
            id: requestID,
            toolCallID: params["itemId"]?.stringValue,
            title: "Allow \(server)/\(tool)?",
            detail: arguments?.isEmpty == false ? arguments : nil,
            kind: .mcp,
            options: [
                AgentApprovalOption(id: "accept", label: "Allow once", kind: .allowOnce),
                AgentApprovalOption(id: "decline", label: "Decline", kind: .rejectOnce),
            ]
        )
    }

    public static func parseApprovalRequest(
        requestID: String,
        method: String,
        params: AgentJSONValue?
    ) -> AgentApprovalRequest {
        let toolCallID = params?["itemId"]?.stringValue ?? params?["callId"]?.stringValue
        let trimmedReason = params?["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = (trimmedReason?.isEmpty == false) ? trimmedReason : nil

        let kind: AgentToolCallKind
        let title: String
        let detail: String?
        var diffs: [AgentFileDiff] = []

        switch method {
        case "item/commandExecution/requestApproval", "execCommandApproval":
            kind = .execute
            let command = params?["command"]?.stringValue ?? "Execute command"
            title = "Run command"
            detail = command

        case "item/fileChange/requestApproval", "applyPatchApproval":
            kind = .edit
            let root = params?["grantRoot"]?.stringValue
            title = "Apply file changes"
            detail = root
            if let changes = params?["changes"]?.arrayValue {
                for change in changes {
                    guard let path = change["path"]?.stringValue, !path.isEmpty else { continue }
                    if let diffText = change["diff"]?.stringValue ?? change["patch"]?.stringValue, !diffText.isEmpty {
                        diffs.append(AgentFileDiff(path: path, oldText: nil, newText: "", unifiedPatch: diffText))
                    } else if let newText = change["newText"]?.stringValue ?? change["new_text"]?.stringValue {
                        let oldText = change["oldText"]?.stringValue ?? change["old_text"]?.stringValue
                        diffs.append(AgentFileDiff(path: path, oldText: oldText, newText: newText))
                    }
                }
            } else if let patchText = params?["patch"]?.stringValue ?? params?["diff"]?.stringValue, !patchText.isEmpty {
                let path = params?["path"]?.stringValue ?? root ?? "patch"
                diffs.append(AgentFileDiff(path: path, oldText: nil, newText: "", unifiedPatch: patchText))
            }

        default:
            kind = .other
            title = "Permission request (\(method))"
            let fallback = params?.prettyPrintedString()
            detail = (fallback?.isEmpty == false && fallback != subtitle) ? fallback : nil
        }

        let options = [
            AgentApprovalOption(id: "accept", label: "Allow once", kind: .allowOnce),
            AgentApprovalOption(id: "acceptForSession", label: "Allow for session", kind: .allowAlways),
            AgentApprovalOption(id: "decline", label: "Decline", kind: .rejectOnce),
        ]

        return AgentApprovalRequest(
            id: requestID,
            toolCallID: toolCallID,
            title: title,
            subtitle: subtitle,
            detail: detail?.isEmpty == true ? nil : detail,
            kind: kind,
            options: options,
            diffs: diffs
        )
    }

    public static func encodeApprovalResponse(decision: AgentApprovalDecision, method: String) -> AgentJSONValue {
        let value: String
        switch decision {
        case let .selected(optionID):
            value = optionID
        case .cancelled:
            value = "cancel"
        }

        if method == "item/permissions/requestApproval" {
            // PermissionsRequestApprovalResponse expects permissions/scope, fallback gracefully
            return .object(["scope": .string(value == "acceptForSession" ? "session" : "turn")])
        }
        return .object(["decision": .string(value)])
    }
}
