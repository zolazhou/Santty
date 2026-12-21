import Foundation
import SanttyAgentClient

struct AgentShellCommandSegment: Sendable, Equatable {
    enum Connector: String, Sendable, Equatable {
        case none
        case and
        case or
        case sequence
        case pipe
        case background
    }

    let rawText: String
    let tokens: [String]
    let connectorAfter: Connector
}

struct AgentNormalizedShellCommand: Sendable, Equatable {
    /// Original command before any unwrapping or boilerplate stripping.
    let rawCommand: String
    /// Command after unwrapping outer shell launchers (e.g. `/bin/zsh -lc "..."`).
    let unwrappedCommand: String
    /// Single-line display command with outer shell wrappers and leading setup boilerplate
    /// (`cd ... &&`, `export ... &&`, `set -e &&`, `source ... &&`) stripped.
    let displayCommand: String
    /// Parsed top-level command segments of `unwrappedCommand`.
    let segments: [AgentShellCommandSegment]
    /// Normalized executable name of the primary command (lowercase basename without version suffix).
    let primaryExecutable: String?
    /// Raw executable token of the primary command before basename/version normalization.
    let primaryRawExecutable: String?
    /// Arguments following the primary executable after peeling transparent wrappers.
    let primaryArguments: [String]
    /// Transparent wrappers peeled while locating `primaryExecutable` (e.g. `["rtk"]`, `["uv"]`, `["sudo", "rtk"]`).
    let wrapperChain: [String]
    /// Whether an outer shell launcher (`/bin/zsh -lc`, `bash -c`, etc.) was unwrapped.
    let didUnwrapShell: Bool
}

/// Lenient POSIX-aware shell command parser, unwrapper, and normalizer for UI display
/// and semantic icon classification. Never fails closed on compound commands, pipelines,
/// heredocs, or streaming/truncated quotes.
enum AgentShellCommandNormalizer {
    private static let maxUnwrapDepth = 3
    private static let maxWrapperPeelDepth = 16

    private static let posixShellNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "ash", "ksh", "mksh", "fish", "csh", "tcsh",
    ]

    private static let powershellNames: Set<String> = [
        "pwsh", "powershell",
    ]

    private static let setupExecutables: Set<String> = [
        "cd", "pushd", "popd", "export", "unset", "set", "shopt", "umask", "source", ".", "true", ":",
    ]

    private static let rtkInternalSubcommands: Set<String> = [
        "gain", "discover", "init", "config", "verify", "cc-economics", "learn", "help", "version", "rewrite",
    ]

    struct ExtractedCommandInput: Sendable, Equatable {
        let rawString: String
        let argv: [String]?
    }

    /// Extracts a command string (and optional structured argv array) from a tool call's `rawInput`.
    static func extractCommandInput(from rawInput: AgentJSONValue?) -> ExtractedCommandInput? {
        guard let rawInput else { return nil }

        let commandKeys = ["command", "CommandLine", "commandLine", "cmd", "argv", "script"]
        for key in commandKeys {
            guard let value = rawInput[key], value != .null else { continue }
            if let str = value.stringValue {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let argValues = rawInput["args"]?.arrayValue, !argValues.isEmpty {
                    let args = argValues.compactMap(\.stringValue)
                    if args.count == argValues.count, !trimmed.contains(where: \.isWhitespace) {
                        let argv = [trimmed] + args
                        return ExtractedCommandInput(rawString: argv.joined(separator: " "), argv: argv)
                    }
                }
                return ExtractedCommandInput(rawString: trimmed, argv: nil)
            }
            if let arr = value.arrayValue, !arr.isEmpty {
                let args = arr.compactMap(\.stringValue)
                if args.count == arr.count {
                    return ExtractedCommandInput(rawString: args.joined(separator: " "), argv: args)
                }
            }
        }
        return nil
    }

    static func hasCommandInput(_ rawInput: AgentJSONValue?) -> Bool {
        extractCommandInput(from: rawInput) != nil
    }

    /// Parses and normalizes a raw shell command string.
    static func normalize(_ rawCommand: String) -> AgentNormalizedShellCommand {
        let trimmedRaw = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else {
            return AgentNormalizedShellCommand(
                rawCommand: rawCommand,
                unwrappedCommand: "",
                displayCommand: "",
                segments: [],
                primaryExecutable: nil,
                primaryRawExecutable: nil,
                primaryArguments: [],
                wrapperChain: [],
                didUnwrapShell: false
            )
        }

        let (unwrapped, didUnwrap) = unwrapShellLaunchers(trimmedRaw)
        return buildNormalizedCommand(rawCommand: trimmedRaw, unwrapped: unwrapped, didUnwrap: didUnwrap)
    }

    /// Parses and normalizes a structured `argv` command array (e.g. `["/bin/zsh", "-lc", "..."]`).
    static func normalize(argv: [String], rawFallback: String? = nil) -> AgentNormalizedShellCommand {
        let raw = rawFallback ?? argv.joined(separator: " ")
        guard !argv.isEmpty else {
            return normalize(raw)
        }
        if let inner = extractShellPayload(fromTokens: argv) {
            let (further, _) = unwrapShellLaunchers(inner, remainingDepth: maxUnwrapDepth - 1)
            return buildNormalizedCommand(rawCommand: raw, unwrapped: further, didUnwrap: true)
        }
        return normalize(raw)
    }

    /// Returns true if `raw` begins with a recognized outer shell wrapper such as `/bin/zsh -lc ...`.
    static func isShellWrapped(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lexed = lexSegments(trimmed)
        guard lexed.count == 1 else { return false }
        return extractShellPayload(fromTokens: lexed[0].tokens) != nil
    }

    // MARK: - Core Pipeline

    private static func buildNormalizedCommand(
        rawCommand: String,
        unwrapped: String,
        didUnwrap: Bool
    ) -> AgentNormalizedShellCommand {
        let effectiveUnwrapped = stripBalancedOuterSubshell(unwrapped)
        let lexed = lexSegments(effectiveUnwrapped)
        let segments = lexed.map {
            AgentShellCommandSegment(
                rawText: $0.rawText,
                tokens: $0.tokens,
                connectorAfter: $0.connectorAfter
            )
        }

        let meaningfulIndex = firstMeaningfulSegmentIndex(in: lexed)
        let displaySlice: String
        if let meaningfulIndex, lexed.indices.contains(meaningfulIndex) {
            let start = lexed[meaningfulIndex].startIndex
            displaySlice = String(effectiveUnwrapped[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            displaySlice = effectiveUnwrapped
        }

        let displayCommand = formatSingleLineDisplay(displaySlice.isEmpty ? effectiveUnwrapped : displaySlice)

        let primaryTokens: [String]
        if let meaningfulIndex, lexed.indices.contains(meaningfulIndex) {
            primaryTokens = lexed[meaningfulIndex].tokens
        } else {
            primaryTokens = lexed.first?.tokens ?? []
        }

        let peeled = peelWrappers(from: primaryTokens)

        return AgentNormalizedShellCommand(
            rawCommand: rawCommand,
            unwrappedCommand: unwrapped,
            displayCommand: displayCommand,
            segments: segments,
            primaryExecutable: peeled.normalizedExecutable,
            primaryRawExecutable: peeled.rawExecutable,
            primaryArguments: peeled.arguments,
            wrapperChain: peeled.wrapperChain,
            didUnwrapShell: didUnwrap
        )
    }

    // MARK: - Shell Launcher Unwrapping

    private static func unwrapShellLaunchers(
        _ input: String,
        remainingDepth: Int = maxUnwrapDepth
    ) -> (command: String, didUnwrap: Bool) {
        var current = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var didUnwrap = false
        var depth = 0

        while depth < remainingDepth {
            let lexed = lexSegments(current)
            guard lexed.count == 1,
                  let payload = extractShellPayload(fromTokens: lexed[0].tokens)
            else {
                break
            }
            let cleanedPayload = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedPayload.isEmpty, cleanedPayload != current else { break }
            current = cleanedPayload
            didUnwrap = true
            depth += 1
        }
        return (current, didUnwrap)
    }

    /// Extracts the inline command string if `tokens` represents `<shell> [flags] -c <payload>`.
    private static func extractShellPayload(fromTokens tokens: [String]) -> String? {
        guard !tokens.isEmpty else { return nil }
        var idx = 0

        // Skip leading inline KEY=VAL assignments
        while idx < tokens.count, isEnvAssignment(tokens[idx]) {
            idx += 1
        }
        guard idx < tokens.count else { return nil }

        // Optional leading `env` / `/usr/bin/env`
        if executableBasename(tokens[idx]) == "env" {
            idx = advancePastEnvPrefix(tokens, startingAt: idx)
        }
        guard idx < tokens.count else { return nil }

        let shellBase = stripVersionSuffix(from: executableBasename(tokens[idx]))
        if posixShellNames.contains(shellBase) {
            idx += 1
            var foundCommandFlag = false
            while idx < tokens.count {
                let arg = tokens[idx]
                if arg == "--" {
                    return nil
                }
                if arg == "-o" || arg == "+o" {
                    idx += 2
                    continue
                }
                if arg == "--command" {
                    foundCommandFlag = true
                    idx += 1
                    break
                }
                if arg.hasPrefix("--") {
                    if arg == "--login" || arg == "--noprofile" || arg == "--norc"
                        || arg == "--posix" || arg == "--interactive" || arg == "--restricted"
                        || arg == "--noediting" || arg.hasPrefix("--rcfile")
                    {
                        idx += 1
                        continue
                    }
                    return nil
                }
                if (arg.hasPrefix("-") || arg.hasPrefix("+")) && arg.count > 1 && !arg.hasPrefix("--") {
                    let flags = arg.dropFirst()
                    if flags.allSatisfy({ $0.isLetter }) {
                        let optionArgCount = flags.filter { $0 == "o" }.count
                        if flags.contains("c") {
                            foundCommandFlag = true
                            idx += 1 + optionArgCount
                            break
                        }
                        idx += 1 + optionArgCount
                        continue
                    }
                    return nil
                }
                return nil
            }
            guard foundCommandFlag, idx < tokens.count else { return nil }
            let payload = tokens[idx]
            return payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : payload
        }

        if powershellNames.contains(shellBase) {
            idx += 1
            var foundCommandFlag = false
            while idx < tokens.count {
                let lower = tokens[idx].lowercased()
                if lower == "-c" || lower == "-command" {
                    foundCommandFlag = true
                    idx += 1
                    break
                }
                if lower == "-executionpolicy" || lower == "-ep" || lower == "-inputformat" || lower == "-outputformat" {
                    idx += 2
                    continue
                }
                if lower.hasPrefix("-") {
                    idx += 1
                    continue
                }
                return nil
            }
            guard foundCommandFlag, idx < tokens.count else { return nil }
            let payload = tokens[idx...].joined(separator: " ")
            return payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : payload
        }

        return nil
    }

    // MARK: - Lenient POSIX Shell Lexer

    private struct LexedSegment {
        let startIndex: String.Index
        let rawText: String
        let tokens: [String]
        let connectorAfter: AgentShellCommandSegment.Connector
    }

    private static func lexSegments(_ source: String) -> [LexedSegment] {
        guard !source.isEmpty else { return [] }

        var segments: [LexedSegment] = []
        var currentTokens: [String] = []
        var currentToken = ""
        var hasCurrentToken = false
        var segmentStartIndex: String.Index?

        var inSingleQuote = false
        var inDoubleQuote = false
        var parenDepth = 0
        var idx = source.startIndex

        func flushToken() {
            if hasCurrentToken {
                currentTokens.append(currentToken)
                currentToken = ""
                hasCurrentToken = false
            }
        }

        func flushSegment(upTo endIndex: String.Index, connector: AgentShellCommandSegment.Connector) {
            flushToken()
            guard let start = segmentStartIndex, start <= endIndex else {
                currentTokens.removeAll(keepingCapacity: true)
                segmentStartIndex = nil
                return
            }
            let rawSlice = String(source[start..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawSlice.isEmpty || !currentTokens.isEmpty {
                segments.append(LexedSegment(
                    startIndex: start,
                    rawText: rawSlice,
                    tokens: currentTokens,
                    connectorAfter: connector
                ))
            }
            currentTokens.removeAll(keepingCapacity: true)
            segmentStartIndex = nil
        }

        while idx < source.endIndex {
            let ch = source[idx]
            let nextIdx = source.index(after: idx)
            let nextCh: Character? = nextIdx < source.endIndex ? source[nextIdx] : nil

            if inSingleQuote {
                if ch == "'" {
                    inSingleQuote = false
                } else {
                    currentToken.append(ch)
                    hasCurrentToken = true
                }
                idx = nextIdx
                continue
            }

            if inDoubleQuote {
                if ch == "\\" {
                    if let nextCh {
                        if nextCh == "\n" {
                            // Line continuation inside double quotes
                            idx = source.index(after: nextIdx)
                            continue
                        }
                        if nextCh == "\"" || nextCh == "\\" || nextCh == "$" || nextCh == "`" {
                            currentToken.append(nextCh)
                            hasCurrentToken = true
                            idx = source.index(after: nextIdx)
                            continue
                        }
                    }
                    currentToken.append(ch)
                    hasCurrentToken = true
                    idx = nextIdx
                    continue
                }
                if ch == "\"" {
                    inDoubleQuote = false
                    idx = nextIdx
                    continue
                }
                currentToken.append(ch)
                hasCurrentToken = true
                idx = nextIdx
                continue
            }

            // Unquoted state
            if ch == "\\" {
                if segmentStartIndex == nil { segmentStartIndex = idx }
                if let nextCh {
                    if nextCh == "\n" {
                        idx = source.index(after: nextIdx)
                        continue
                    }
                    currentToken.append(nextCh)
                    hasCurrentToken = true
                    idx = source.index(after: nextIdx)
                    continue
                }
                idx = nextIdx
                continue
            }

            if ch == "'" {
                if segmentStartIndex == nil { segmentStartIndex = idx }
                inSingleQuote = true
                hasCurrentToken = true
                idx = nextIdx
                continue
            }

            if ch == "\"" {
                if segmentStartIndex == nil { segmentStartIndex = idx }
                inDoubleQuote = true
                hasCurrentToken = true
                idx = nextIdx
                continue
            }

            if ch == "#" && !hasCurrentToken && parenDepth == 0 {
                // Skip shell comment until end of line
                while idx < source.endIndex && source[idx] != "\n" {
                    idx = source.index(after: idx)
                }
                continue
            }

            if ch == "(" {
                if segmentStartIndex == nil { segmentStartIndex = idx }
                parenDepth += 1
                currentToken.append(ch)
                hasCurrentToken = true
                idx = nextIdx
                continue
            }

            if ch == ")" {
                if parenDepth > 0 { parenDepth -= 1 }
                if segmentStartIndex == nil { segmentStartIndex = idx }
                currentToken.append(ch)
                hasCurrentToken = true
                idx = nextIdx
                continue
            }

            // Top-level control operators
            if parenDepth == 0 {
                if ch == "&" && nextCh == "&" {
                    flushSegment(upTo: idx, connector: .and)
                    idx = source.index(after: nextIdx)
                    continue
                }
                if ch == "|" && nextCh == "|" {
                    flushSegment(upTo: idx, connector: .or)
                    idx = source.index(after: nextIdx)
                    continue
                }
                if ch == "|" && nextCh == "&" {
                    flushSegment(upTo: idx, connector: .pipe)
                    idx = source.index(after: nextIdx)
                    continue
                }
                if ch == "|" {
                    flushSegment(upTo: idx, connector: .pipe)
                    idx = nextIdx
                    continue
                }
                if ch == ";" {
                    flushSegment(upTo: idx, connector: .sequence)
                    idx = nextIdx
                    continue
                }
                if ch == "\n" || ch == "\r" {
                    flushSegment(upTo: idx, connector: .sequence)
                    idx = nextIdx
                    continue
                }
                if ch == "&" {
                    let prevIsRedirect = currentToken.last == ">" || currentToken.last == "<"
                    let nextIsRedirect = nextCh == ">"
                    if !prevIsRedirect && !nextIsRedirect {
                        flushSegment(upTo: idx, connector: .background)
                        idx = nextIdx
                        continue
                    }
                }
            }

            if ch == " " || ch == "\t" {
                flushToken()
                idx = nextIdx
                continue
            }

            if segmentStartIndex == nil {
                segmentStartIndex = idx
            }
            currentToken.append(ch)
            hasCurrentToken = true
            idx = nextIdx
        }

        flushSegment(upTo: source.endIndex, connector: .none)
        return segments
    }

    // MARK: - Setup Segment Skipping & Display Formatting

    private static func firstMeaningfulSegmentIndex(in segments: [LexedSegment]) -> Int? {
        guard !segments.isEmpty else { return nil }
        for idx in segments.indices {
            let seg = segments[idx]
            let isLast = idx == segments.count - 1
            if !isLast,
               (seg.connectorAfter == .and || seg.connectorAfter == .sequence),
               isSetupBoilerplateSegment(seg.tokens)
            {
                continue
            }
            return idx
        }
        return segments.indices.first
    }

    private static func isSetupBoilerplateSegment(_ tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return true }
        // Pure variable assignment segment like `FOO=1 BAR=2`
        if tokens.allSatisfy({ isEnvAssignment($0) }) {
            return true
        }
        var idx = 0
        while idx < tokens.count, isEnvAssignment(tokens[idx]) {
            idx += 1
        }
        guard idx < tokens.count else { return true }
        let base = executableBasename(tokens[idx])
        return setupExecutables.contains(base)
    }

    private static func stripBalancedOuterSubshell(_ command: String) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("("), trimmed.hasSuffix(")"), trimmed.count >= 2 else {
            return trimmed
        }
        var depth = 0
        var inSingle = false
        var inDouble = false
        var escaping = false
        let endIdx = trimmed.index(before: trimmed.endIndex)
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if escaping {
                escaping = false
            } else if inSingle {
                if ch == "'" { inSingle = false }
            } else if inDouble {
                if ch == "\\" { escaping = true }
                else if ch == "\"" { inDouble = false }
            } else {
                if ch == "\\" { escaping = true }
                else if ch == "'" { inSingle = true }
                else if ch == "\"" { inDouble = true }
                else if ch == "(" { depth += 1 }
                else if ch == ")" {
                    depth -= 1
                    if depth == 0 {
                        // Outer parens only wrap the entire command if depth hits 0 at the final char.
                        if idx == endIdx {
                            let innerStart = trimmed.index(after: trimmed.startIndex)
                            return String(trimmed[innerStart..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        return trimmed
                    }
                }
            }
            idx = trimmed.index(after: idx)
        }
        return trimmed
    }

    private static func formatSingleLineDisplay(_ command: String) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // For heredoc commands (`python3 - <<'PY'\n...\nPY`), keep the first line + ellipsis.
        if let newlineIdx = trimmed.firstIndex(where: \.isNewline) {
            let firstLine = String(trimmed[..<newlineIdx]).trimmingCharacters(in: .whitespaces)
            if containsHeredocOperator(firstLine) {
                let collapsedFirst = collapseWhitespace(firstLine)
                return collapsedFirst.isEmpty ? collapseWhitespace(trimmed) : "\(collapsedFirst) …"
            }
        }
        return collapseWhitespace(trimmed)
    }

    private static func containsHeredocOperator(_ line: String) -> Bool {
        var idx = line.startIndex
        var inSingle = false
        var inDouble = false
        while idx < line.endIndex {
            let ch = line[idx]
            if inSingle {
                if ch == "'" { inSingle = false }
            } else if inDouble {
                if ch == "\"" { inDouble = false }
            } else if ch == "'" {
                inSingle = true
            } else if ch == "\"" {
                inDouble = true
            } else if ch == "<" {
                let next = line.index(after: idx)
                if next < line.endIndex, line[next] == "<" {
                    let afterNext = line.index(after: next)
                    // Exclude `<<<` here-string
                    if afterNext == line.endIndex || line[afterNext] != "<" {
                        return true
                    }
                }
            }
            idx = line.index(after: idx)
        }
        return false
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Wrapper Peeling (Primary Executable Extraction)

    private struct PeeledCommand {
        let rawExecutable: String?
        let normalizedExecutable: String?
        let arguments: [String]
        let wrapperChain: [String]
    }

    private static func peelWrappers(from tokens: [String]) -> PeeledCommand {
        guard !tokens.isEmpty else {
            return PeeledCommand(rawExecutable: nil, normalizedExecutable: nil, arguments: [], wrapperChain: [])
        }

        var idx = 0
        var wrapperChain: [String] = []
        var iterations = 0

        while idx < tokens.count && iterations < maxWrapperPeelDepth {
            iterations += 1

            // Skip inline KEY=VALUE assignments
            while idx < tokens.count, isEnvAssignment(tokens[idx]) {
                idx += 1
            }
            guard idx < tokens.count else { break }

            let rawToken = tokens[idx]
            if rawToken == "(" || rawToken == "{" || rawToken == "!" {
                idx += 1
                continue
            }

            let base = executableBasename(rawToken)
            let normalized = normalizeExecutableName(base)

            // 1. OS / Process wrappers
            if base == "env" {
                wrapperChain.append("env")
                let next = advancePastEnvPrefix(tokens, startingAt: idx)
                if next > idx && next < tokens.count {
                    idx = next
                    continue
                }
                break
            }

            if base == "sudo" || base == "doas" {
                wrapperChain.append(base)
                let next = advancePastFlaggedPrefix(
                    tokens,
                    startingAt: idx + 1,
                    flagsTakingValue: ["-u", "-g", "-C", "-p", "-r", "-t", "-h", "-a"]
                )
                if next < tokens.count {
                    idx = next
                    continue
                }
                break
            }

            if base == "timeout" || base == "gtimeout" {
                wrapperChain.append("timeout")
                var next = advancePastFlaggedPrefix(
                    tokens,
                    startingAt: idx + 1,
                    flagsTakingValue: ["-k", "-s", "--kill-after", "--signal"]
                )
                // Skip duration argument
                if next < tokens.count {
                    next += 1
                }
                if next < tokens.count {
                    idx = next
                    continue
                }
                break
            }

            if base == "nice" {
                wrapperChain.append("nice")
                let next = advancePastFlaggedPrefix(tokens, startingAt: idx + 1, flagsTakingValue: ["-n"])
                if next < tokens.count {
                    idx = next
                    continue
                }
                break
            }

            if base == "stdbuf" {
                wrapperChain.append("stdbuf")
                let next = advancePastFlaggedPrefix(
                    tokens,
                    startingAt: idx + 1,
                    flagsTakingValue: ["-i", "-o", "-e", "--input", "--output", "--error"]
                )
                if next < tokens.count {
                    idx = next
                    continue
                }
                break
            }

            if base == "caffeinate" {
                wrapperChain.append("caffeinate")
                let next = advancePastFlaggedPrefix(tokens, startingAt: idx + 1, flagsTakingValue: ["-t", "-w"])
                if next < tokens.count {
                    idx = next
                    continue
                }
                break
            }

            if base == "time" || base == "command" || base == "builtin" || base == "exec"
                || base == "nohup" || base == "ionice"
            {
                wrapperChain.append(base)
                let next = advancePastFlaggedPrefix(tokens, startingAt: idx + 1, flagsTakingValue: ["-c", "-n", "-a"])
                if next < tokens.count {
                    idx = next
                    continue
                }
                break
            }

            if base == "watch" {
                wrapperChain.append("watch")
                let next = advancePastFlaggedPrefix(tokens, startingAt: idx + 1, flagsTakingValue: ["-n", "--interval"])
                if next < tokens.count {
                    idx = next
                    continue
                }
                break
            }

            // 2. CLI output proxy: `rtk <cmd>` or `rtk proxy <cmd>`
            if base == "rtk" {
                var next = advancePastFlaggedPrefix(tokens, startingAt: idx + 1, flagsTakingValue: [])
                if next < tokens.count {
                    let sub = tokens[next].lowercased()
                    if sub == "proxy", next + 1 < tokens.count {
                        wrapperChain.append("rtk")
                        idx = next + 1
                        continue
                    }
                    if !rtkInternalSubcommands.contains(sub) {
                        wrapperChain.append("rtk")
                        idx = next
                        continue
                    }
                }
                return PeeledCommand(
                    rawExecutable: rawToken,
                    normalizedExecutable: normalized,
                    arguments: Array(tokens[(idx + 1)...]),
                    wrapperChain: wrapperChain
                )
            }

            // 3. Transparent language / environment runners
            if base == "uv" {
                if idx + 1 < tokens.count, tokens[idx + 1].lowercased() == "run" {
                    let next = advancePastFlaggedPrefix(
                        tokens,
                        startingAt: idx + 2,
                        flagsTakingValue: [
                            "--with", "--with-editable", "--with-requirements", "--python", "-p",
                            "--directory", "-C", "--project", "--extra", "--group", "--only-group",
                            "--index", "--default-index", "--env-file",
                        ]
                    )
                    if next < tokens.count {
                        wrapperChain.append("uv")
                        idx = next
                        continue
                    }
                }
            }

            if base == "uvx" {
                let next = advancePastFlaggedPrefix(
                    tokens,
                    startingAt: idx + 1,
                    flagsTakingValue: ["--from", "--with", "--python", "-p", "--index"]
                )
                if next < tokens.count {
                    wrapperChain.append("uvx")
                    idx = next
                    continue
                }
            }

            if base == "poetry" || base == "pipenv" || base == "pdm" || base == "hatch" || base == "rye" {
                if idx + 1 < tokens.count, tokens[idx + 1].lowercased() == "run" {
                    let next = advancePastFlaggedPrefix(tokens, startingAt: idx + 2, flagsTakingValue: ["-e", "--env"])
                    if next < tokens.count {
                        wrapperChain.append(base)
                        idx = next
                        continue
                    }
                }
            }

            if base == "conda" || base == "mamba" || base == "micromamba" {
                if idx + 1 < tokens.count, tokens[idx + 1].lowercased() == "run" {
                    let next = advancePastFlaggedPrefix(
                        tokens,
                        startingAt: idx + 2,
                        flagsTakingValue: ["-n", "--name", "-p", "--prefix", "--cwd"]
                    )
                    if next < tokens.count {
                        wrapperChain.append(base)
                        idx = next
                        continue
                    }
                }
            }

            if base == "mise" {
                if idx + 1 < tokens.count {
                    let sub = tokens[idx + 1].lowercased()
                    if sub == "exec" || sub == "x" {
                        if let sep = tokens[(idx + 2)...].firstIndex(of: "--"), sep + 1 < tokens.count {
                            wrapperChain.append("mise")
                            idx = sep + 1
                            continue
                        }
                        var scan = advancePastFlaggedPrefix(tokens, startingAt: idx + 2, flagsTakingValue: ["-C", "--cd"])
                        // Skip tool@version specs before command
                        while scan < tokens.count, tokens[scan].contains("@") {
                            scan += 1
                        }
                        if scan < tokens.count {
                            wrapperChain.append("mise")
                            idx = scan
                            continue
                        }
                    }
                }
            }

            if base == "direnv" {
                if idx + 2 < tokens.count, tokens[idx + 1].lowercased() == "exec" {
                    wrapperChain.append("direnv")
                    idx = idx + 3
                    continue
                }
            }

            if base == "npx" || base == "pnpx" || base == "bunx" {
                let next = advancePastFlaggedPrefix(
                    tokens,
                    startingAt: idx + 1,
                    flagsTakingValue: ["-p", "--package", "-c", "--call"]
                )
                if next < tokens.count {
                    wrapperChain.append(base)
                    idx = next
                    continue
                }
            }

            if base == "npm" || base == "pnpm" || base == "yarn" || base == "bun" {
                if idx + 1 < tokens.count {
                    let sub = tokens[idx + 1].lowercased()
                    if sub == "exec" || sub == "dlx" || sub == "x" {
                        let next = advancePastFlaggedPrefix(
                            tokens,
                            startingAt: idx + 2,
                            flagsTakingValue: ["-p", "--package", "--filter", "-F", "-C", "--dir"]
                        )
                        if next < tokens.count {
                            wrapperChain.append(base)
                            idx = next
                            continue
                        }
                    }
                }
            }

            if base == "bundle" || base == "bundler" {
                if idx + 1 < tokens.count, tokens[idx + 1].lowercased() == "exec" {
                    let next = advancePastFlaggedPrefix(tokens, startingAt: idx + 2, flagsTakingValue: [])
                    if next < tokens.count {
                        wrapperChain.append("bundle")
                        idx = next
                        continue
                    }
                }
            }

            if base == "xcrun" {
                let next = advancePastFlaggedPrefix(
                    tokens,
                    startingAt: idx + 1,
                    flagsTakingValue: ["--sdk", "--toolchain"]
                )
                if next < tokens.count {
                    wrapperChain.append("xcrun")
                    idx = next
                    continue
                }
            }

            if base == "nix" {
                if idx + 1 < tokens.count {
                    let sub = tokens[idx + 1].lowercased()
                    if (sub == "develop" || sub == "shell"),
                       let cFlag = tokens[(idx + 2)...].firstIndex(where: { $0 == "-c" || $0 == "--command" }),
                       cFlag + 1 < tokens.count
                    {
                        wrapperChain.append("nix")
                        idx = cFlag + 1
                        continue
                    }
                }
            }

            return PeeledCommand(
                rawExecutable: rawToken,
                normalizedExecutable: normalized,
                arguments: Array(tokens[(idx + 1)...]),
                wrapperChain: wrapperChain
            )
        }

        return PeeledCommand(rawExecutable: nil, normalizedExecutable: nil, arguments: [], wrapperChain: wrapperChain)
    }

    private static func advancePastEnvPrefix(_ tokens: [String], startingAt envIndex: Int) -> Int {
        var idx = envIndex + 1
        while idx < tokens.count {
            let tok = tokens[idx]
            if tok == "--" {
                idx += 1
                break
            }
            if tok == "-u" || tok == "-C" || tok == "-P" || tok == "--unset" || tok == "--chdir" {
                idx += 2
                continue
            }
            if tok.hasPrefix("-") && tok.count > 1 {
                idx += 1
                continue
            }
            if isEnvAssignment(tok) {
                idx += 1
                continue
            }
            break
        }
        return idx
    }

    private static func advancePastFlaggedPrefix(
        _ tokens: [String],
        startingAt start: Int,
        flagsTakingValue: Set<String>
    ) -> Int {
        var idx = start
        while idx < tokens.count {
            let tok = tokens[idx]
            if tok == "--" {
                idx += 1
                break
            }
            if flagsTakingValue.contains(tok) {
                idx += 2
                continue
            }
            if tok.hasPrefix("-") && tok.count > 1 {
                idx += 1
                continue
            }
            break
        }
        return idx
    }

    // MARK: - Token Helpers

    static func executableBasename(_ token: String) -> String {
        var trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("(") || trimmed.hasPrefix("{") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return "" }
        let base: String
        if let lastSlash = trimmed.lastIndex(of: "/") {
            base = String(trimmed[trimmed.index(after: lastSlash)...])
        } else {
            base = trimmed
        }
        let lower = base.lowercased()
        if lower.hasSuffix(".exe") {
            return String(lower.dropLast(4))
        }
        return lower
    }

    static func normalizeExecutableName(_ basename: String) -> String {
        let lower = basename.lowercased()
        switch lower {
        case "nodejs": return "node"
        case "gmake": return "make"
        case "ggrep": return "grep"
        case "gsed": return "sed"
        case "gfind": return "find"
        case "gawk": return "awk"
        case "gradlew": return "gradle"
        case "mvnw": return "mvn"
        default:
            return stripVersionSuffix(from: lower)
        }
    }

    private static func stripVersionSuffix(from name: String) -> String {
        let versionedPrefixes = ["python", "pypy", "pip", "pytest", "node", "ruby", "php", "perl", "bash", "clang", "gcc"]
        for prefix in versionedPrefixes where name.hasPrefix(prefix) && name.count > prefix.count {
            let suffix = name.dropFirst(prefix.count)
            let cleaned = suffix.hasPrefix("-") ? suffix.dropFirst() : suffix
            if !cleaned.isEmpty, cleaned.first?.isNumber == true,
               cleaned.allSatisfy({ $0.isNumber || $0 == "." })
            {
                return prefix
            }
        }
        return name
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let eqIdx = token.firstIndex(of: "="), eqIdx > token.startIndex else { return false }
        let name = token[..<eqIdx]
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}
