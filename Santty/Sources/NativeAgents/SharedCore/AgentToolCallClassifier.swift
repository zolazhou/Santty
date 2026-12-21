import Foundation
import SanttyAgentClient

enum AgentToolIconKind: Equatable, Hashable, Sendable {
    case file(AgentFileIconKind)
    case terminal
    case mcp
    case python
    case node
    case typescript
    case swift
    case rust
    case go
    case ruby
    case java
    case kotlin
    case php
    case git
    case docker
    case database
    case vite
    case vitest
    case search
    case web
    case agent
    case tool

    static let allActionCases: [AgentToolIconKind] = [
        .terminal, .mcp, .python, .node, .typescript, .swift, .rust, .go,
        .ruby, .java, .kotlin, .php, .git, .docker, .database, .vite, .vitest,
        .search, .web, .agent, .tool,
    ]
}

struct AgentMCPToolReference: Sendable, Equatable {
    let server: String?
    let tool: String

    var displayName: String {
        if let server, !server.isEmpty {
            return "\(server)/\(tool)"
        }
        return tool
    }

    /// Returns true if a raw tool name unambiguously uses MCP naming conventions
    /// (`mcp__<server>__<tool>`, `mcp:<server>/<tool>`, `mcp/<server>/<tool>`).
    static func isExplicitMCPToolName(_ rawName: String) -> Bool {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("mcp__") {
            return splitDoubleUnderscoreMCP(trimmed) != nil
        }
        if lower.hasPrefix("mcp:") || lower.hasPrefix("mcp/") {
            let rest = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            return !rest.isEmpty
        }
        return false
    }

    static func parse(from call: AgentToolCallSnapshot) -> AgentMCPToolReference? {
        let cleaned = stripMCPVerbPrefix(from: call.title)

        if call.kind == .mcp {
            return parseExplicitOrSlash(cleaned) ?? AgentMCPToolReference(server: nil, tool: cleaned.isEmpty ? "mcp" : cleaned)
        }

        // Only infer MCP for `.other` calls that carry no file locations, diffs, or shell command inputs.
        guard call.kind == .other,
              call.locations.isEmpty,
              call.diffs.isEmpty,
              !AgentShellCommandNormalizer.hasCommandInput(call.rawInput)
        else {
            return nil
        }

        if let explicit = parseExplicitPrefix(cleaned) {
            return explicit
        }

        // Legacy persisted Codex `mcpToolCall` or ACP `<server>/<tool>` rows:
        // Strictly require `<server>/<tool>` with no whitespace, no path prefix, and no file-like basename.
        return parseImplicitSlashMCP(cleaned)
    }

    private static func stripMCPVerbPrefix(from title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        for prefix in ["called ", "calling ", "call ", "mcp tool: ", "mcp: "] where lower.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return rest }
        }
        return trimmed
    }

    private static func parseExplicitOrSlash(_ text: String) -> AgentMCPToolReference? {
        if let explicit = parseExplicitPrefix(text) {
            return explicit
        }
        if let slash = text.firstIndex(of: "/") {
            let server = String(text[..<slash]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tool = String(text[text.index(after: slash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !server.isEmpty && !tool.isEmpty {
                return AgentMCPToolReference(server: server, tool: tool)
            }
        }
        if let colon = text.firstIndex(of: ":") {
            let server = String(text[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tool = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !server.isEmpty && !tool.isEmpty {
                return AgentMCPToolReference(server: server, tool: tool)
            }
        }
        return nil
    }

    private static func parseExplicitPrefix(_ text: String) -> AgentMCPToolReference? {
        let lower = text.lowercased()
        if lower.hasPrefix("mcp__") {
            return splitDoubleUnderscoreMCP(text)
        }
        if lower.hasPrefix("mcp:") || lower.hasPrefix("mcp/") {
            let rest = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { return nil }
            if let slash = rest.firstIndex(of: "/") {
                let server = String(rest[..<slash]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tool = String(rest[rest.index(after: slash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !server.isEmpty && !tool.isEmpty {
                    return AgentMCPToolReference(server: server, tool: tool)
                }
            }
            if let sep = rest.range(of: "__") {
                let server = String(rest[..<sep.lowerBound])
                let tool = String(rest[sep.upperBound...])
                if !server.isEmpty && !tool.isEmpty {
                    return AgentMCPToolReference(server: server, tool: tool)
                }
            }
            return AgentMCPToolReference(server: nil, tool: rest)
        }
        return nil
    }

    private static func splitDoubleUnderscoreMCP(_ text: String) -> AgentMCPToolReference? {
        let remainder = String(text.dropFirst(5))
        guard !remainder.isEmpty else { return nil }
        if let sep = remainder.range(of: "__") {
            let server = String(remainder[..<sep.lowerBound])
            let tool = String(remainder[sep.upperBound...])
            if !server.isEmpty && !tool.isEmpty {
                return AgentMCPToolReference(server: server, tool: tool)
            }
        }
        return AgentMCPToolReference(server: nil, tool: remainder)
    }

    private static func parseImplicitSlashMCP(_ text: String) -> AgentMCPToolReference? {
        guard !text.isEmpty,
              !text.contains(where: \.isWhitespace),
              !text.hasPrefix("/"),
              !text.hasPrefix("."),
              !text.hasPrefix("~")
        else {
            return nil
        }

        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let server = String(parts[0])
        let tool = String(parts[1])
        guard isValidIdentifier(server), isValidIdentifier(tool) else { return nil }

        // Reject file paths such as `src/index.ts`, `docs/Makefile`, `app/Dockerfile`.
        if tool.contains(".") || AgentFileIconKind.resolve(for: tool) != .generic {
            return nil
        }
        let commonSourceDirs: Set<String> = [
            "src", "app", "lib", "pkg", "cmd", "docs", "test", "tests", "scripts", "bin", "sources",
        ]
        if commonSourceDirs.contains(server.lowercased()), tool.allSatisfy({ $0.isUppercase || $0 == "_" }) {
            return nil
        }
        return AgentMCPToolReference(server: server, tool: tool)
    }

    private static func isValidIdentifier(_ token: String) -> Bool {
        guard !token.isEmpty, token.count <= 128,
              let first = token.first, first.isLetter || first.isNumber
        else {
            return false
        }
        return token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
    }
}

struct AgentToolCallClassification: Sendable, Equatable {
    let iconKind: AgentToolIconKind
    let mcpReference: AgentMCPToolReference?
    let normalizedCommand: AgentNormalizedShellCommand?
    let isCommandBacked: Bool
}

enum AgentToolCallClassifier {
    static func classify(
        call: AgentToolCallSnapshot,
        strippedTitle: String,
        approvedToolCallIDs: Set<String> = []
    ) -> AgentToolCallClassification {
        // 1. MCP tool calls (explicit `.mcp` or recognized MCP naming)
        if let mcpRef = AgentMCPToolReference.parse(from: call) {
            return AgentToolCallClassification(
                iconKind: .mcp,
                mcpReference: mcpRef,
                normalizedCommand: nil,
                isCommandBacked: false
            )
        }

        // 2. Command-backed tool calls (`.execute`, `rawInput` command fields, or shell-wrapped title)
        let extractedInput = AgentShellCommandNormalizer.extractCommandInput(from: call.rawInput)
        let titleLooksShellWrapped = AgentShellCommandNormalizer.isShellWrapped(strippedTitle)
        let isCommandBacked = call.kind == .execute
            || extractedInput != nil
            || titleLooksShellWrapped
            || approvedToolCallIDs.contains(call.id)

        if isCommandBacked {
            let normalized: AgentNormalizedShellCommand
            if let extractedInput {
                if let argv = extractedInput.argv {
                    normalized = AgentShellCommandNormalizer.normalize(argv: argv, rawFallback: extractedInput.rawString)
                } else {
                    normalized = AgentShellCommandNormalizer.normalize(extractedInput.rawString)
                }
            } else {
                normalized = AgentShellCommandNormalizer.normalize(strippedTitle)
            }
            let icon = iconKind(for: normalized)
            return AgentToolCallClassification(
                iconKind: icon,
                mcpReference: nil,
                normalizedCommand: normalized,
                isCommandBacked: true
            )
        }

        // 3. Non-command semantic tool kinds
        switch call.kind {
        case .search:
            return AgentToolCallClassification(
                iconKind: .search,
                mcpReference: nil,
                normalizedCommand: nil,
                isCommandBacked: false
            )
        case .fetch:
            let lower = strippedTitle.lowercased()
            let icon: AgentToolIconKind = (lower.hasPrefix("search:") || lower.hasPrefix("web search")) ? .web : .web
            return AgentToolCallClassification(
                iconKind: icon,
                mcpReference: nil,
                normalizedCommand: nil,
                isCommandBacked: false
            )
        case .think:
            return AgentToolCallClassification(
                iconKind: .agent,
                mcpReference: nil,
                normalizedCommand: nil,
                isCommandBacked: false
            )
        case .read, .edit, .delete, .move:
            return AgentToolCallClassification(
                iconKind: .file(.generic),
                mcpReference: nil,
                normalizedCommand: nil,
                isCommandBacked: false
            )
        case .mcp:
            return AgentToolCallClassification(
                iconKind: .mcp,
                mcpReference: AgentMCPToolReference(server: nil, tool: strippedTitle),
                normalizedCommand: nil,
                isCommandBacked: false
            )
        case .execute:
            return AgentToolCallClassification(
                iconKind: .terminal,
                mcpReference: nil,
                normalizedCommand: nil,
                isCommandBacked: true
            )
        case .other:
            let icon = classifyOtherToolIcon(title: strippedTitle)
            return AgentToolCallClassification(
                iconKind: icon,
                mcpReference: nil,
                normalizedCommand: nil,
                isCommandBacked: false
            )
        }
    }

    /// Resolves the semantic icon for a normalized shell command using Strategy A
    /// (first meaningful command segment after peeling setup boilerplate and transparent wrappers).
    static func iconKind(for command: AgentNormalizedShellCommand) -> AgentToolIconKind {
        if let exe = command.primaryExecutable {
            if let matched = iconKind(forExecutable: exe, arguments: command.primaryArguments) {
                return matched
            }
        }

        if let rawExe = command.primaryRawExecutable,
           let scriptIcon = iconKind(forScriptPath: rawExe)
        {
            return scriptIcon
        }

        // Fall back to the innermost ecosystem runner in the wrapper chain (e.g. `uv run custom_cli` -> Python).
        for wrapper in command.wrapperChain.reversed() {
            if let wrapperIcon = iconKind(forRunnerWrapper: wrapper) {
                return wrapperIcon
            }
        }

        return .terminal
    }

    private static func iconKind(forExecutable exe: String, arguments: [String]) -> AgentToolIconKind? {
        switch exe {
        // Python ecosystem
        case "python", "pypy", "pytest", "pip", "uv", "uvx", "poetry", "pipenv",
             "pdm", "hatch", "rye", "conda", "mamba", "micromamba",
             "ruff", "mypy", "flake8", "black", "isort", "pylint",
             "ipython", "jupyter", "uvicorn", "gunicorn", "flask", "django-admin", "celery":
            return .python

        // Node / JS package managers (inspect first subcommand for Vite/Vitest/TS)
        case "npm", "pnpm", "yarn", "bun":
            if let firstArg = arguments.first(where: { !$0.hasPrefix("-") })?.lowercased() {
                if firstArg == "vitest" { return .vitest }
                if firstArg == "vite" { return .vite }
                if firstArg == "tsc" || firstArg == "tsx" || firstArg == "ts-node" { return .typescript }
            }
            return .node

        case "node", "npx", "pnpx", "bunx", "deno", "nvm", "fnm", "volta",
             "nodemon", "pm2", "esbuild", "webpack", "rollup",
             "next", "nuxt", "astro", "eslint", "prettier", "biome",
             "jest", "mocha", "playwright", "cypress", "turbo", "nx", "storybook":
            return .node

        // TypeScript
        case "tsc", "tsx", "ts-node", "tsup":
            return .typescript

        // Vite / Vitest
        case "vite":
            return .vite
        case "vitest":
            return .vitest

        // Git / VCS
        case "git", "gh", "glab", "jj", "lazygit", "tig", "git-lfs":
            return .git

        // Docker / Containers / Kubernetes
        case "docker", "docker-compose", "podman", "nerdctl", "colima", "orb", "orbctl",
             "kubectl", "helm", "k9s", "minikube", "kind":
            return .docker

        // Swift / Apple toolchain
        case "swift", "swiftc", "swift-format", "swiftformat", "swiftlint",
             "xcodebuild", "tuist", "flowdeck", "xcrun", "xcode-select", "simctl":
            return .swift

        // Rust
        case "cargo", "rustc", "rustup", "rustfmt", "clippy-driver", "cargo-clippy", "cargo-nextest":
            return .rust

        // Go
        case "go", "gofmt", "goimports", "golangci-lint", "dlv", "air":
            return .go

        // Ruby
        case "ruby", "bundle", "bundler", "rake", "gem", "rails", "rspec", "rubocop", "pod", "fastlane":
            return .ruby

        // Java / Kotlin / PHP
        case "java", "javac", "mvn", "gradle", "jar", "jshell":
            return .java
        case "kotlin", "kotlinc":
            return .kotlin
        case "php", "composer", "artisan", "phpunit":
            return .php

        // Databases
        case "sqlite3", "sqlite", "psql", "pg_dump", "pg_restore",
             "mysql", "mysqldump", "mariadb", "mongosh", "mongo",
             "redis-cli", "prisma", "drizzle-kit", "duckdb", "clickhouse-client":
            return .database

        // Search utilities
        case "rg", "grep", "egrep", "fgrep", "ag", "ack", "fd", "fdfind", "find", "fzf", "sg", "ast-grep":
            return .search

        // Network / Web utilities
        case "curl", "wget", "http", "https", "xh", "httpie":
            return .web

        default:
            return nil
        }
    }

    private static func iconKind(forScriptPath rawPath: String) -> AgentToolIconKind? {
        guard rawPath.contains(".") else { return nil }
        let ext = (rawPath as NSString).pathExtension.lowercased()
        switch ext {
        case "py", "pyw", "pyi": return .python
        case "js", "mjs", "cjs": return .node
        case "ts", "mts", "cts": return .typescript
        case "swift": return .swift
        case "rb": return .ruby
        case "go": return .go
        case "php": return .php
        case "sh", "zsh", "bash", "fish", "ksh": return .terminal
        default: return nil
        }
    }

    private static func iconKind(forRunnerWrapper wrapper: String) -> AgentToolIconKind? {
        switch wrapper {
        case "uv", "uvx", "poetry", "pipenv", "pdm", "hatch", "rye", "conda", "mamba", "micromamba":
            return .python
        case "npx", "pnpx", "bunx", "npm", "pnpm", "yarn", "bun":
            return .node
        case "bundle":
            return .ruby
        case "xcrun":
            return .swift
        default:
            return nil
        }
    }

    private static func classifyOtherToolIcon(title: String) -> AgentToolIconKind {
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("subagent")
            || lower.contains("collab")
            || lower == "agent"
            || lower == "task"
            || lower.hasPrefix("spawn_agent")
            || lower.hasPrefix("invoke_subagent")
        {
            return .agent
        }
        if lower.contains("search") || lower.contains("grep") || lower.contains("glob") || lower.contains("find") {
            return .search
        }
        if lower.contains("fetch") || lower.contains("browser") || lower.contains("http") || lower.contains("url") {
            return .web
        }
        return .tool
    }
}
