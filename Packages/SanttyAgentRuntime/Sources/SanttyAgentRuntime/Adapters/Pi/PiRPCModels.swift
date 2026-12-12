import Foundation

/// Wire-level protocol helpers for `pi --mode rpc` (LF-delimited bidirectional JSONL over stdio).
public enum PiRPCProtocol {
    public struct StateSnapshot: Sendable, Equatable {
        public let sessionID: String
        public let sessionFile: String?
        public let activeModelID: String?
        public let activeProvider: String?
        public let thinkingLevel: String?
        public let contextWindow: Int?
    }

    public struct ModelEntry: Sendable, Equatable {
        public let compositeID: String
        public let provider: String
        public let modelID: String
        public let displayName: String
        public let supportsReasoning: Bool
        public let contextWindow: Int?
    }

    public static func parseState(_ data: AgentJSONValue?) -> StateSnapshot {
        let sessionFile = data?["sessionFile"]?.stringValue ?? data?["sessionPath"]?.stringValue
        let sessionID = data?["sessionId"]?.stringValue
            ?? sessionFile
            ?? UUID().uuidString

        let modelObj = data?["model"]
        let provider = modelObj?["provider"]?.stringValue
        let modelID = modelObj?["id"]?.stringValue ?? modelObj?["modelId"]?.stringValue
        let contextWindow = modelObj?["contextWindow"]?.intValue
        let composite: String? = {
            guard let modelID, !modelID.isEmpty else { return nil }
            if let provider, !provider.isEmpty { return "\(provider)/\(modelID)" }
            return modelID
        }()

        let thinkingLevel = data?["thinkingLevel"]?.stringValue
        return StateSnapshot(
            sessionID: sessionID,
            sessionFile: sessionFile,
            activeModelID: composite,
            activeProvider: provider,
            thinkingLevel: thinkingLevel,
            contextWindow: contextWindow
        )
    }

    public static func parseAvailableModels(_ data: AgentJSONValue?) -> [ModelEntry] {
        let rawList = data?["models"]?.arrayValue ?? data?.arrayValue ?? []
        var entries: [ModelEntry] = []
        for item in rawList {
            guard let modelID = item["id"]?.stringValue ?? item["modelId"]?.stringValue, !modelID.isEmpty else {
                continue
            }
            let provider = item["provider"]?.stringValue ?? ""
            let composite = provider.isEmpty ? modelID : "\(provider)/\(modelID)"
            let name = item["name"]?.stringValue ?? composite
            let reasoning = item["reasoning"]?.boolValue ?? true
            let contextWindow = item["contextWindow"]?.intValue
            entries.append(ModelEntry(
                compositeID: composite,
                provider: provider,
                modelID: modelID,
                displayName: name,
                supportsReasoning: reasoning,
                contextWindow: contextWindow
            ))
        }
        return entries
    }

    public static func parseAvailableCommands(_ data: AgentJSONValue?) -> [AgentSlashCommand] {
        let rawList = data?["commands"]?.arrayValue ?? data?.arrayValue ?? []
        var commands: [AgentSlashCommand] = []
        var seen = Set<String>()
        for item in rawList {
            guard let name = item["name"]?.stringValue, !name.isEmpty else { continue }
            let normalized = name.lowercased()
            guard seen.insert(normalized).inserted else { continue }
            let source = item["source"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isSkill = source == "skill" || normalized.hasPrefix("skill:")
            let rawToken = name.hasPrefix("/") ? String(name.dropFirst()) : name
            commands.append(AgentSlashCommand(
                name: name,
                description: item["description"]?.stringValue,
                inputHint: nil,
                kind: isSkill ? .skill : .command,
                insertionText: "/\(rawToken) "
            ))
        }
        return commands
    }

    public static func toolKind(for toolName: String) -> AgentToolCallKind {
        let lower = toolName.lowercased()
        switch lower {
        case "read", "read_file", "view": return .read
        case "edit", "write", "write_file", "edit_file", "patch": return .edit
        case "delete", "remove": return .delete
        case "bash", "shell", "exec", "run", "command": return .execute
        case "grep", "find", "ls", "search", "glob": return .search
        case "fetch", "web_search", "web": return .fetch
        default:
            return AgentToolCallKind.isExplicitMCPToolName(toolName) ? .mcp : .other
        }
    }

    public static func extractToolOutput(_ value: AgentJSONValue?) -> String? {
        guard let value, value != .null else { return nil }
        if let str = value.stringValue {
            return str.isEmpty ? nil : str
        }
        if let contentArray = value["content"]?.arrayValue {
            let parts = contentArray.compactMap { block -> String? in
                block["text"]?.stringValue ?? block.stringValue
            }.filter { !$0.isEmpty }
            if !parts.isEmpty { return parts.joined(separator: "\n") }
        }
        if let text = value["text"]?.stringValue, !text.isEmpty {
            return text
        }
        let pretty = value.prettyPrintedString()
        return pretty.isEmpty ? nil : pretty
    }

    public static func extractUsage(from agentEndObject: AgentJSONValue) -> AgentTokenUsage? {
        let messages = agentEndObject["messages"]?.arrayValue ?? []
        guard let lastAssistant = messages.last(where: { $0["role"]?.stringValue == "assistant" }),
              let usage = lastAssistant["usage"]
        else { return nil }

        let input = usage["input"]?.intValue ?? usage["inputTokens"]?.intValue
        let output = usage["output"]?.intValue ?? usage["outputTokens"]?.intValue
        let cached = usage["cacheRead"]?.intValue ?? usage["cachedTokens"]?.intValue
        let cost = usage["cost"]?["total"]?.doubleValue ?? usage["costUSD"]?.doubleValue
        guard input != nil || output != nil || cached != nil || cost != nil else { return nil }
        return AgentTokenUsage(inputTokens: input, outputTokens: output, cachedTokens: cached, costUSD: cost)
    }

    /// Parses active context window occupancy from `get_session_stats` response data.
    public static func parseSessionStatsContextUsage(
        _ data: AgentJSONValue?,
        fallbackContextWindow: Int? = nil
    ) -> AgentContextUsage? {
        guard let data else { return nil }
        guard let contextObj = data["contextUsage"], contextObj.objectValue != nil else { return nil }
        guard let usedTokens = contextObj["tokens"]?.intValue else { return nil }
        let contextWindow = contextObj["contextWindow"]?.intValue ?? fallbackContextWindow ?? 0
        guard contextWindow > 0 || usedTokens > 0 else { return nil }
        let costUSD = data["cost"]?.doubleValue
        return AgentContextUsage(
            usedTokens: usedTokens,
            contextWindow: contextWindow,
            costUSD: costUSD
        )
    }

    public static func extractToolDiffs(
        toolName: String,
        args: AgentJSONValue?,
        locations: [String],
        result: AgentJSONValue? = nil
    ) -> [AgentFileDiff] {
        let kind = toolKind(for: toolName)
        var diffs = ACPProtocol.extractDiffsFromRawInput(args, locations: locations, kind: kind)
        let firstChangedLine = result?["details"]?["firstChangedLine"]?.intValue

        if !diffs.isEmpty {
            if let firstChangedLine, firstChangedLine > 0, diffs.count == 1, diffs[0].startLine == nil {
                let only = diffs[0]
                diffs[0] = AgentFileDiff(
                    path: only.path,
                    oldText: only.oldText,
                    newText: only.newText,
                    unifiedPatch: only.unifiedPatch,
                    startLine: firstChangedLine
                )
            }
            return diffs
        }

        // Fallback if a Pi tool omits edit text in `args` and returns a standard unified diff in `result.details.diff`.
        guard kind == .edit || kind == .delete || kind == .move,
              let patch = result?["details"]?["diff"]?.stringValue,
              patch.contains("@@")
        else {
            return []
        }
        let path = ACPProtocol.extractFilePath(from: args)
            ?? locations.first
            ?? ""
        guard !path.isEmpty else { return [] }
        return [AgentFileDiff(
            path: path,
            oldText: nil,
            newText: "",
            unifiedPatch: patch,
            startLine: firstChangedLine
        )]
    }

    public static func summarizeToolTitle(name: String, args: AgentJSONValue?) -> String {
        if let command = args?["command"]?.stringValue, !command.isEmpty {
            return "\(name): \(command)"
        }
        if let path = args?["path"]?.stringValue ?? args?["file_path"]?.stringValue, !path.isEmpty {
            return "\(name) \(path)"
        }
        if let pattern = args?["pattern"]?.stringValue ?? args?["query"]?.stringValue, !pattern.isEmpty {
            return "\(name) \(pattern)"
        }
        return name
    }
}
