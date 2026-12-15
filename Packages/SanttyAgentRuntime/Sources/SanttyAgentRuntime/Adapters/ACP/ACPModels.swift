import Foundation

/// Wire-level ACP (Agent Client Protocol) parsing helpers.
/// Tolerates both camelCase and snake_case field variants seen across ACP servers
/// (e.g., Antigravity `agy acp`, OpenCode, Copilot CLI, Gemini CLI).
public enum ACPProtocol {
    public static let supportedProtocolVersion: Int64 = 1

    public struct InitializeResult: Sendable, Equatable {
        public let protocolVersion: Int
        public let serverName: String?
        public let serverVersion: String?
        public let capabilities: NativeAgentCapabilities
        public let supportsSessionResumeMethod: Bool
        public let supportsQuota: Bool
        public let authMethodNames: [String]
    }

    public struct SessionModeState: Sendable, Equatable {
        public let configOptionID: String?
        public let currentModeID: String?
        public let availableModeIDs: [String]

        public static let empty = SessionModeState(configOptionID: nil, currentModeID: nil, availableModeIDs: [])

        public var supportsNativeAuto: Bool {
            availableModeIDs.contains { $0.lowercased() == "auto" }
        }

        public func matchingModeID(in candidates: [String]) -> String? {
            for candidate in candidates {
                if let matched = availableModeIDs.first(where: { $0.lowercased() == candidate.lowercased() }) {
                    return matched
                }
            }
            return nil
        }

        public func withCurrentModeID(_ modeID: String?) -> SessionModeState {
            SessionModeState(
                configOptionID: configOptionID,
                currentModeID: modeID,
                availableModeIDs: availableModeIDs
            )
        }
    }

    public enum ChangedPaths: Sendable, Equatable {
        case known([String])
        case unknown
    }

    /// Safe command prefix extracted from a single, non-compound shell command for
    /// client-side session-scoped approvals when an ACP server omits `allow_always`.
    public struct CommandPrefix: Sendable, Equatable, Hashable {
        public let tokens: [String]

        public var displayText: String {
            tokens.joined(separator: " ")
        }

        private static let blockedExecutables: Set<String> = [
            // Shells and wrapper binaries that can dispatch arbitrary commands
            "sh", "bash", "zsh", "dash", "fish", "ksh", "csh", "tcsh",
            "env", "sudo", "su", "doas", "eval", "exec", "xargs",
            "nohup", "timeout", "gtimeout", "command", "builtin", "caffeinate", "npx",
            // General-purpose script/automation interpreters
            "osascript", "python", "python3", "node", "deno", "ruby", "perl", "php",
            // Destructive file/system utilities
            "rm", "rmdir", "dd", "mkfs", "diskutil", "kill", "killall", "pkill",
            "launchctl", "chmod", "chown",
        ]

        private static let subcommandExecutables: Set<String> = [
            "git", "gh", "jj",
            "cargo", "rustup", "swift", "go",
            "npm", "pnpm", "yarn", "bun",
            "mise", "tuist", "flowdeck", "hc", "agy",
            "docker", "podman", "kubectl", "helm",
            "brew", "uv", "pip", "pip3", "poetry",
            "xcrun", "bazel", "blaze", "make", "just", "cmake",
            "gcloud", "aws", "az", "terraform",
        ]

        private static let scriptRunnerExecutables: Set<String> = [
            "npm", "pnpm", "yarn", "bun", "mise", "uv",
        ]

        private static let scriptRunnerSubcommands: Set<String> = [
            "run", "exec", "x",
        ]

        private static let unsafeFindFlags: Set<String> = [
            "-exec", "-execdir", "-ok", "-okdir", "-delete",
        ]

        public static func extract(from commandLine: String) -> CommandPrefix? {
            guard let tokens = tokenizeSimpleShellCommand(commandLine) else {
                return nil
            }
            return extract(fromArguments: tokens)
        }

        public static func extract(fromArguments tokens: [String]) -> CommandPrefix? {
            guard let executable = tokens.first, isValidExecutableToken(executable) else {
                return nil
            }
            let basename = executableBasename(executable)
            guard !basename.isEmpty, !blockedExecutables.contains(basename) else {
                return nil
            }

            if basename == "find",
               tokens.dropFirst().contains(where: { unsafeFindFlags.contains($0.lowercased()) })
            {
                return nil
            }

            if subcommandExecutables.contains(basename) {
                guard tokens.count >= 2 else { return nil }
                let subcommand = tokens[1]
                guard isValidSubcommandToken(subcommand),
                      !blockedExecutables.contains(subcommand.lowercased())
                else {
                    return nil
                }

                if scriptRunnerExecutables.contains(basename),
                   scriptRunnerSubcommands.contains(subcommand.lowercased())
                {
                    guard tokens.count >= 3 else { return nil }
                    let target = tokens[2]
                    guard isValidSubcommandToken(target),
                          !blockedExecutables.contains(target.lowercased())
                    else {
                        return nil
                    }
                    return CommandPrefix(tokens: [executable, subcommand, target])
                }

                return CommandPrefix(tokens: [executable, subcommand])
            }

            return CommandPrefix(tokens: [executable])
        }

        private static func executableBasename(_ executable: String) -> String {
            let trimmed = executable.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            if let lastSlash = trimmed.lastIndex(of: "/") {
                return String(trimmed[trimmed.index(after: lastSlash)...]).lowercased()
            }
            return trimmed.lowercased()
        }

        private static func isValidExecutableToken(_ token: String) -> Bool {
            guard !token.isEmpty, token.count <= 256 else { return false }
            guard !token.hasPrefix("-") else { return false }
            let forbidden: Set<Character> = ["=", "$", "*", "?", "[", "]", "{", "}", "~", "\0"]
            return !token.contains(where: { forbidden.contains($0) || $0.isWhitespace })
        }

        private static func isValidSubcommandToken(_ token: String) -> Bool {
            guard !token.isEmpty, token.count <= 64 else { return false }
            guard let first = token.unicodeScalars.first,
                  (first >= "a" && first <= "z")
                  || (first >= "A" && first <= "Z")
                  || (first >= "0" && first <= "9")
            else {
                return false
            }
            return token.unicodeScalars.allSatisfy { scalar in
                (scalar >= "a" && scalar <= "z")
                    || (scalar >= "A" && scalar <= "Z")
                    || (scalar >= "0" && scalar <= "9")
                    || scalar == "-" || scalar == "_" || scalar == "." || scalar == ":"
            }
        }

        /// Tokenizes a single simple shell command, failing closed (`nil`) on pipelines,
        /// chaining (`&&`, `||`, `;`, `&`), redirections (`>`, `<`), subshells (`(...)`),
        /// command substitutions (`$(...)`, backticks), comments, multiline strings, or unclosed quotes.
        private static func tokenizeSimpleShellCommand(_ raw: String) -> [String]? {
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard !trimmed.isEmpty else { return nil }

            let scalars = Array(trimmed.unicodeScalars)
            var tokens: [String] = []
            var current = ""
            var hasCurrentToken = false
            var inSingleQuote = false
            var inDoubleQuote = false
            var escaping = false

            var idx = 0
            while idx < scalars.count {
                let s = scalars[idx]
                let next: UnicodeScalar? = (idx + 1 < scalars.count) ? scalars[idx + 1] : nil

                if s == "\0" || s == "\n" || s == "\r" {
                    return nil
                }

                if inSingleQuote {
                    if s == "'" {
                        inSingleQuote = false
                    } else {
                        current.unicodeScalars.append(s)
                        hasCurrentToken = true
                    }
                    idx += 1
                    continue
                }

                if inDoubleQuote {
                    if escaping {
                        current.unicodeScalars.append(s)
                        escaping = false
                        hasCurrentToken = true
                        idx += 1
                        continue
                    }
                    if s == "\\" {
                        escaping = true
                        idx += 1
                        continue
                    }
                    if s == "\"" {
                        inDoubleQuote = false
                        idx += 1
                        continue
                    }
                    if s == "`" || (s == "$" && next == "(") {
                        return nil
                    }
                    current.unicodeScalars.append(s)
                    hasCurrentToken = true
                    idx += 1
                    continue
                }

                // Unquoted
                if escaping {
                    current.unicodeScalars.append(s)
                    escaping = false
                    hasCurrentToken = true
                    idx += 1
                    continue
                }
                if s == "\\" {
                    escaping = true
                    idx += 1
                    continue
                }
                if s == "'" {
                    inSingleQuote = true
                    hasCurrentToken = true
                    idx += 1
                    continue
                }
                if s == "\"" {
                    inDoubleQuote = true
                    hasCurrentToken = true
                    idx += 1
                    continue
                }
                if s == " " || s == "\t" {
                    if hasCurrentToken {
                        tokens.append(current)
                        current = ""
                        hasCurrentToken = false
                    }
                    idx += 1
                    continue
                }
                if s == "#" && !hasCurrentToken {
                    return nil
                }
                if s == ";" || s == "|" || s == "&" || s == ">" || s == "<" || s == "(" || s == ")" || s == "`" {
                    return nil
                }
                if s == "$" && next == "(" {
                    return nil
                }

                current.unicodeScalars.append(s)
                hasCurrentToken = true
                idx += 1
            }

            guard !inSingleQuote, !inDoubleQuote, !escaping else {
                return nil
            }
            if hasCurrentToken {
                tokens.append(current)
            }
            return tokens.isEmpty ? nil : tokens
        }
    }

    public struct SessionOpenResult: Sendable, Equatable {
        public let sessionID: String
        public let models: [NativeAgentModelInfo]
        public let selectedModelID: String?
        public let selectedReasoningEffort: String?
        let modelConfigID: String?
        public let modeState: SessionModeState
    }

    public static func initializeParams(clientName: String = "Santty", clientVersion: String = "1.3.0") -> AgentJSONValue {
        .object([
            "protocolVersion": .int(supportedProtocolVersion),
            "clientCapabilities": .object([
                "elicitation": .object([
                    "form": .object([:]),
                ]),
            ]),
            "clientInfo": .object([
                "name": .string(clientName),
                "version": .string(clientVersion),
            ]),
        ])
    }

    public static func parseInitializeResult(_ value: AgentJSONValue) throws -> InitializeResult {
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
            supportsQuota: capsObj?["quota"]?.objectValue != nil,
            authMethodNames: authNames
        )
    }

    public static func parseSessionOpenResult(_ value: AgentJSONValue, fallbackSessionID: String? = nil) throws -> SessionOpenResult {
        guard let sessionID = value["sessionId"]?.stringValue
            ?? value["session_id"]?.stringValue
            ?? fallbackSessionID,
              !sessionID.isEmpty
        else {
            throw AgentTransportError("ACP session response did not include a sessionId", kind: .protocolError)
        }

        var rawEntries: [(id: String, name: String, detail: String?)] = []
        var selectedRawID: String?
        var modelConfigID: String?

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
                modelConfigID = option["id"]?.stringValue ?? "model"
                selectedRawID = option["currentValue"]?.stringValue ?? selectedRawID
                for choice in option["options"]?.arrayValue ?? [] {
                    if let val = choice["value"]?.stringValue {
                        let name = choice["name"]?.stringValue ?? val
                        let desc = choice["description"]?.stringValue
                        rawEntries.append((id: val, name: name, detail: desc))
                    }
                }
                if !rawEntries.isEmpty { break }
            }
        }

        let grouped = NativeAgentModelInfo.groupedFromVariantEntries(rawEntries, selectedRawID: selectedRawID)
        let modeState = parseSessionModeState(from: value)

        return SessionOpenResult(
            sessionID: sessionID,
            models: grouped.models,
            selectedModelID: grouped.selectedModelID,
            selectedReasoningEffort: grouped.selectedReasoningID,
            modelConfigID: modelConfigID,
            modeState: modeState
        )
    }

    public static func parseSessionModeState(from value: AgentJSONValue) -> SessionModeState {
        var configOptionID: String?
        var currentModeID: String?
        var availableIDs: [String] = []
        var seen = Set<String>()

        func appendModeID(_ raw: String?) {
            guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return }
            if seen.insert(id).inserted {
                availableIDs.append(id)
            }
        }

        if let configOptions = (value["configOptions"] ?? value["config_options"])?.arrayValue {
            for option in configOptions {
                let category = option["category"]?.stringValue?.lowercased()
                let optionID = option["id"]?.stringValue
                let optionType = option["type"]?.stringValue?.lowercased()
                guard category == "mode" || optionID?.lowercased() == "mode" else { continue }
                guard optionType == nil || optionType == "select" else { continue }
                configOptionID = optionID ?? "mode"
                currentModeID = option["currentValue"]?.stringValue ?? option["current_value"]?.stringValue ?? currentModeID
                for entry in option["options"]?.arrayValue ?? [] {
                    if let val = entry["value"]?.stringValue {
                        appendModeID(val)
                    } else if let nested = entry["options"]?.arrayValue {
                        for choice in nested {
                            appendModeID(choice["value"]?.stringValue)
                        }
                    }
                }
                break
            }
        }

        if let modesObj = value["modes"] {
            if currentModeID == nil {
                currentModeID = modesObj["currentModeId"]?.stringValue ?? modesObj["current_mode_id"]?.stringValue
            }
            let list = modesObj["availableModes"]?.arrayValue ?? modesObj["available_modes"]?.arrayValue ?? []
            for entry in list {
                appendModeID(entry["id"]?.stringValue ?? entry["modeId"]?.stringValue ?? entry["mode_id"]?.stringValue)
            }
        }

        return SessionModeState(
            configOptionID: configOptionID,
            currentModeID: currentModeID,
            availableModeIDs: availableIDs
        )
    }

    public static func parseSessionUpdate(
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
            let toolKind = resolveToolCallKind(from: update, title: title)
            let status = AgentToolCallStatus(rawACPValue: update["status"]?.stringValue)
            let rawInput = update["rawInput"] ?? update["raw_input"]
            let locations = extractLocations(update["locations"], rawInput: rawInput)
            let (outputText, contentDiffs) = extractToolContent(update["content"], rawOutput: update["rawOutput"] ?? update["raw_output"])
            let diffs = contentDiffs.isEmpty
                ? extractDiffsFromRawInput(rawInput, locations: locations, kind: toolKind)
                : contentDiffs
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
            let toolKind: AgentToolCallKind? = {
                if update["kind"]?.stringValue != nil {
                    return resolveToolCallKind(from: update, title: title)
                }
                if isMCPToolPayload(update, title: title) {
                    return .mcp
                }
                return nil
            }()
            let status = update["status"]?.stringValue.map { AgentToolCallStatus(rawACPValue: $0) }
            let rawInput = update["rawInput"] ?? update["raw_input"]
            let extractedLocations: [String]? = {
                if update["locations"] != nil {
                    return extractLocations(update["locations"], rawInput: rawInput)
                }
                let inferred = extractLocations(nil, rawInput: rawInput)
                return inferred.isEmpty ? nil : inferred
            }()
            let (outputText, contentDiffs) = extractToolContent(update["content"], rawOutput: update["rawOutput"] ?? update["raw_output"])
            let diffs = contentDiffs.isEmpty
                ? extractDiffsFromRawInput(rawInput, locations: extractedLocations ?? [], kind: toolKind)
                : contentDiffs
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

        case "usage_update":
            guard let usage = parseUsageUpdate(update) else { return nil }
            return .contextUsageUpdated(usage)

        default:
            return nil
        }
    }

    public static func parseUsageUpdate(_ update: AgentJSONValue) -> AgentContextUsage? {
        let used = update["used"]?.intValue
            ?? update["usedTokens"]?.intValue
            ?? update["used_tokens"]?.intValue
        let size = update["size"]?.intValue
            ?? update["contextWindow"]?.intValue
            ?? update["context_window"]?.intValue
            ?? update["limit"]?.intValue
        guard used != nil || size != nil else { return nil }
        let costUSD: Double? = {
            if let costObj = update["cost"], costObj.objectValue != nil {
                let currency = costObj["currency"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                if currency == nil || currency?.uppercased() == "USD" {
                    return costObj["amount"]?.doubleValue
                }
                return nil
            }
            return update["costUsd"]?.doubleValue ?? update["cost_usd"]?.doubleValue
        }()
        let usage = AgentContextUsage(
            usedTokens: used ?? 0,
            contextWindow: size ?? 0,
            costUSD: costUSD
        )
        return usage.hasMeaningfulData ? usage : nil
    }

    public static func classifySlashCommandKind(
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

    public static func parsePermissionRequest(requestID: String, params: AgentJSONValue?) -> AgentApprovalRequest? {
        parsePermissionRequestWithPaths(requestID: requestID, params: params)?.request
    }

    public static func parsePermissionRequestWithPaths(
        requestID: String,
        params: AgentJSONValue?
    ) -> (request: AgentApprovalRequest, changedPaths: ChangedPaths, commandPrefix: CommandPrefix?)? {
        guard let params else { return nil }
        let toolCall = params["toolCall"] ?? params["tool_call"]
        let toolCallID = toolCall?["toolCallId"]?.stringValue ?? toolCall?["tool_call_id"]?.stringValue
        let title = toolCall?["title"]?.stringValue ?? "Permission required"
        let kind = toolCall.map { resolveToolCallKind(from: $0, title: title) } ?? .other
        let rawInput = toolCall?["rawInput"] ?? toolCall?["raw_input"]
        let changedPaths = extractChangedPaths(from: toolCall)
        let commandPrefix: CommandPrefix? = {
            guard kind == .execute, let rawInput else { return nil }
            if let command = rawInput["command"]?.stringValue
                ?? rawInput["CommandLine"]?.stringValue
                ?? rawInput["commandLine"]?.stringValue
                ?? rawInput["cmd"]?.stringValue
            {
                if let argValues = rawInput["args"]?.arrayValue, !argValues.isEmpty {
                    let args = argValues.compactMap(\.stringValue)
                    if args.count == argValues.count,
                       !command.contains(where: \.isWhitespace)
                    {
                        return CommandPrefix.extract(fromArguments: [command] + args)
                    }
                }
                return CommandPrefix.extract(from: command)
            }
            if let argValues = (rawInput["command"] ?? rawInput["cmd"] ?? rawInput["argv"])?.arrayValue {
                let args = argValues.compactMap(\.stringValue)
                if args.count == argValues.count, !args.isEmpty {
                    return CommandPrefix.extract(fromArguments: args)
                }
            }
            return nil
        }()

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

        let locations = extractLocations(toolCall?["locations"], rawInput: rawInput)
        let (contentText, contentDiffs) = extractToolContent(toolCall?["content"], rawOutput: nil)
        let diffs = contentDiffs.isEmpty
            ? extractDiffsFromRawInput(rawInput, locations: locations, kind: kind)
            : contentDiffs

        let subtitle: String? = {
            let paramsMeta = params["_meta"] ?? params["meta"]
            let toolMeta = toolCall?["_meta"] ?? toolCall?["meta"]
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

        let request = AgentApprovalRequest(
            id: requestID,
            toolCallID: toolCallID,
            title: title,
            subtitle: subtitle,
            detail: detail,
            kind: kind,
            options: options,
            diffs: diffs
        )
        return (request, changedPaths, commandPrefix)
    }

    /// Extracts every file path a tool call mutates from its `locations`, `content` diffs, and `rawInput`.
    /// Returns `.unknown` (fail-closed) when any path field is uncheckable or an unknown content/change entry appears.
    public static func extractChangedPaths(from toolCall: AgentJSONValue?) -> ChangedPaths {
        guard let toolCall else { return .known([]) }
        var paths: [String] = []
        var seen = Set<String>()
        var complete = true

        func requirePath(_ value: AgentJSONValue?) {
            guard let raw = value?.stringValue, NativeAgentWorkspacePathPolicy.isCheckablePath(raw) else {
                complete = false
                return
            }
            if seen.insert(raw).inserted {
                paths.append(raw)
            }
        }

        if let locationsValue = toolCall["locations"], locationsValue != .null {
            if let locations = locationsValue.arrayValue {
                for location in locations {
                    if location.stringValue != nil {
                        requirePath(location)
                    } else {
                        requirePath(location["path"] ?? location["uri"])
                    }
                }
            } else {
                complete = false
            }
        }

        if let contentValue = toolCall["content"], contentValue != .null {
            if let items = contentValue.arrayValue {
                for entry in items {
                    let entryType = entry["type"]?.stringValue?.lowercased()
                    if entryType == "content" || entryType == "terminal" || entryType == "text" {
                        continue
                    }
                    guard entryType == "diff" else {
                        complete = false
                        continue
                    }
                    let changesValue = entry["changes"]
                    if changesValue == nil || changesValue == .null {
                        requirePath(entry["path"])
                        continue
                    }
                    guard let changes = changesValue?.arrayValue else {
                        complete = false
                        continue
                    }
                    if let basePath = entry["path"], basePath != .null {
                        requirePath(basePath)
                    }
                    for change in changes {
                        switch change["operation"]?.stringValue?.lowercased() {
                        case "move":
                            requirePath(change["oldPath"] ?? change["old_path"])
                            requirePath(change["path"])
                        case "add", "delete", "modify", "copy":
                            requirePath(change["path"])
                        default:
                            complete = false
                        }
                    }
                }
            } else if contentValue["text"] == nil, contentValue["content"] == nil, contentValue.stringValue == nil {
                complete = false
            }
        }

        if let rawInput = toolCall["rawInput"] ?? toolCall["raw_input"], rawInput != .null {
            let pathKeys = [
                "path", "file_path", "filePath", "Path", "TargetFile", "AbsolutePath", "file",
                "oldPath", "old_path", "newPath", "new_path", "destination", "source",
            ]
            for key in pathKeys {
                if let value = rawInput[key], value != .null {
                    requirePath(value)
                }
            }
        }

        guard complete, paths.count <= NativeAgentWorkspacePathPolicy.maxCheckedPaths else {
            return .unknown
        }
        return .known(paths)
    }

    public static func encodePermissionResponse(_ decision: AgentApprovalDecision) -> AgentJSONValue {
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

    public static func extractFilePath(from rawInput: AgentJSONValue?) -> String? {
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

    public static func extractLineRange(from rawInput: AgentJSONValue?) -> (start: Int, end: Int?)? {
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

    public static func formatLocation(path: String, startLine: Int?, endLine: Int?) -> String {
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
                if itemType == "diff" {
                    let parsedDiffs = parseDiffContentItem(item)
                    if !parsedDiffs.isEmpty {
                        diffs.append(contentsOf: parsedDiffs)
                        continue
                    }
                }
                if let text = extractContentText(item) {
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

    private static func parseDiffContentItem(_ item: AgentJSONValue) -> [AgentFileDiff] {
        // ACP v2 structured `changes` array (with optional `git_patch` or `oldText`/`newText`)
        if let changes = item["changes"]?.arrayValue, !changes.isEmpty {
            let basePath = item["path"]?.stringValue
            var result: [AgentFileDiff] = []
            for change in changes {
                let path = change["path"]?.stringValue
                    ?? change["newPath"]?.stringValue
                    ?? change["new_path"]?.stringValue
                    ?? change["oldPath"]?.stringValue
                    ?? change["old_path"]?.stringValue
                    ?? basePath
                guard let path, !path.isEmpty else { continue }
                if let patch = change["git_patch"]?.stringValue
                    ?? change["gitPatch"]?.stringValue
                    ?? change["patch"]?.stringValue
                    ?? change["diff"]?.stringValue,
                   !patch.isEmpty
                {
                    result.append(AgentFileDiff(path: path, oldText: nil, newText: "", unifiedPatch: patch))
                } else if let newText = change["newText"]?.stringValue ?? change["new_text"]?.stringValue {
                    let oldText = change["oldText"]?.stringValue ?? change["old_text"]?.stringValue
                    result.append(AgentFileDiff(path: path, oldText: oldText, newText: newText))
                } else if let oldText = change["oldText"]?.stringValue ?? change["old_text"]?.stringValue {
                    result.append(AgentFileDiff(path: path, oldText: oldText, newText: ""))
                }
            }
            if !result.isEmpty {
                return result
            }
        }

        // ACP v1 diff block: { type: "diff", path, oldText?, newText } or { type: "diff", path, patch/git_patch }
        guard let path = item["path"]?.stringValue, !path.isEmpty else { return [] }
        if let patch = item["git_patch"]?.stringValue
            ?? item["gitPatch"]?.stringValue
            ?? item["patch"]?.stringValue,
           !patch.isEmpty
        {
            return [AgentFileDiff(path: path, oldText: nil, newText: "", unifiedPatch: patch)]
        }
        if let newText = item["newText"]?.stringValue ?? item["new_text"]?.stringValue {
            let oldText = item["oldText"]?.stringValue ?? item["old_text"]?.stringValue
            return [AgentFileDiff(path: path, oldText: oldText, newText: newText)]
        }
        return []
    }

    private static let targetFieldKeys = [
        "Target", "target", "TargetContent", "target_content",
        "old_string", "oldString", "old_text", "oldText", "search",
    ]
    private static let replacementFieldKeys = [
        "Replacement", "replacement", "ReplacementContent", "replacement_content",
        "new_string", "newString", "new_text", "newText", "replace",
    ]
    private static let patchFieldKeys = [
        "patch", "diff", "unified_diff", "unifiedDiff",
    ]
    private static let contentFieldKeys = [
        "Content", "content", "CodeContent", "file_text", "fileText",
    ]

    private static func firstString(in object: AgentJSONValue, keys: [String]) -> String? {
        for key in keys {
            if let value = object[key]?.stringValue {
                return value
            }
        }
        return nil
    }

    /// Fallback extractor when an ACP server omits `content[type="diff"]` and only provides
    /// edit arguments in `rawInput` (e.g., Antigravity `edit_file` Target/Replacement/Edits,
    /// Claude `old_string`/`new_string`, multi-chunk edits, or new-file `Content`).
    public static func extractDiffsFromRawInput(
        _ rawInput: AgentJSONValue?,
        locations: [String] = [],
        kind: AgentToolCallKind? = nil
    ) -> [AgentFileDiff] {
        guard let rawInput else { return [] }
        if let kind, kind == .read || kind == .execute || kind == .search || kind == .fetch || kind == .think || kind == .mcp {
            return []
        }

        let resolvedPath: String? = {
            if let path = extractFilePath(from: rawInput) {
                return path
            }
            guard let firstLoc = locations.first else { return nil }
            return stripLineAnchor(from: firstLoc)
        }()
        guard let path = resolvedPath, !path.isEmpty else { return [] }

        let baseStartLine = extractLineRange(from: rawInput)?.start

        // 1. Unified patch directly inside rawInput
        if let patch = firstString(in: rawInput, keys: patchFieldKeys),
           !patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return [AgentFileDiff(path: path, oldText: nil, newText: "", unifiedPatch: patch)]
        }

        // 2. Multi-edit array: `Edits` / `edits` / `ReplacementChunks` / `replacement_chunks`
        let editsArray = rawInput["Edits"]?.arrayValue
            ?? rawInput["edits"]?.arrayValue
            ?? rawInput["ReplacementChunks"]?.arrayValue
            ?? rawInput["replacement_chunks"]?.arrayValue
        if let editsArray, !editsArray.isEmpty {
            var result: [AgentFileDiff] = []
            for entry in editsArray {
                let target = firstString(in: entry, keys: targetFieldKeys)
                let replacement = firstString(in: entry, keys: replacementFieldKeys)
                guard target != nil || replacement != nil else { continue }
                let chunkStart = entry["StartLine"]?.intValue
                    ?? entry["startLine"]?.intValue
                    ?? entry["start_line"]?.intValue
                result.append(AgentFileDiff(
                    path: path,
                    oldText: target,
                    newText: replacement ?? "",
                    startLine: chunkStart
                ))
            }
            if !result.isEmpty {
                return result
            }
        }

        // 3. Single replacement edit: Target/Replacement, old_string/new_string, etc.
        let singleTarget = firstString(in: rawInput, keys: targetFieldKeys)
        let singleReplacement = firstString(in: rawInput, keys: replacementFieldKeys)
        if singleTarget != nil || singleReplacement != nil {
            return [AgentFileDiff(
                path: path,
                oldText: singleTarget,
                newText: singleReplacement ?? "",
                startLine: baseStartLine
            )]
        }

        // 4. Whole-file creation / overwrite (`write_file` style `Content`/`content`/`CodeContent`)
        if let written = firstString(in: rawInput, keys: contentFieldKeys) {
            return [AgentFileDiff(
                path: path,
                oldText: nil,
                newText: written,
                startLine: 1
            )]
        }

        return []
    }

    private static func resolveToolCallKind(from payload: AgentJSONValue, title: String?) -> AgentToolCallKind {
        let baseKind = AgentToolCallKind(rawACPValue: payload["kind"]?.stringValue)
        if baseKind == .other, isMCPToolPayload(payload, title: title) {
            return .mcp
        }
        return baseKind
    }

    private static func isMCPToolPayload(_ payload: AgentJSONValue, title: String?) -> Bool {
        let meta = payload["_meta"] ?? payload["meta"]
        if meta?["mcpServer"]?.stringValue != nil
            || meta?["mcp_server"]?.stringValue != nil
            || meta?["serverName"]?.stringValue != nil
            || meta?["server_name"]?.stringValue != nil
            || payload["mcpServer"]?.stringValue != nil
            || payload["mcp_server"]?.stringValue != nil
            || payload["server"]?.stringValue != nil
        {
            return true
        }
        let source = (meta?["source"]?.stringValue ?? meta?["type"]?.stringValue ?? payload["source"]?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if source == "mcp" || source == "mcp_tool" || source == "mcptool" {
            return true
        }
        if let toolName = meta?["toolName"]?.stringValue ?? meta?["tool_name"]?.stringValue ?? payload["toolName"]?.stringValue,
           AgentToolCallKind.isExplicitMCPToolName(toolName)
        {
            return true
        }
        if let title, AgentToolCallKind.isExplicitMCPToolName(title) {
            return true
        }
        return false
    }

    private static func stripLineAnchor(from location: String) -> String {
        if let hashIdx = location.range(of: "#L", options: .backwards) {
            return String(location[..<hashIdx.lowerBound])
        }
        if let colonIdx = location.lastIndex(of: ":") {
            let suffix = location[location.index(after: colonIdx)...]
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber || $0 == "-" }) {
                return String(location[..<colonIdx])
            }
        }
        return location
    }
}
