import Foundation

public struct CLITextGenerationResult<Value: Sendable>: Sendable {
    public let value: Value
    public let writerUsed: String

    public init(value: Value, writerUsed: String) {
        self.value = value
        self.writerUsed = writerUsed
    }
}

/// One-shot, tool-disabled, JSON-schema-constrained text generation reusing installed CLIs
/// (`claude`, `codex`, `pi`) directly on the target host — zero extra API keys required.
public struct CLITextGenerationRunner: Sendable {
    public static let defaultTimeoutSeconds: TimeInterval = 180

    public typealias ExecutableResolver = @Sendable (
        _ command: String,
        _ overridePath: String?
    ) throws -> (url: URL, environment: [String: String])

    private let resolveExecutable: ExecutableResolver
    private let timeoutSeconds: TimeInterval

    public init(
        timeoutSeconds: TimeInterval = defaultTimeoutSeconds,
        resolveExecutable: @escaping ExecutableResolver = { command, overridePath in
            try LoginShellEnvironment.resolveExecutable(named: command, overridePath: overridePath)
        }
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.resolveExecutable = resolveExecutable
    }

    public enum ResolvedDriver: Sendable {
        case claude(url: URL, environment: [String: String])
        case codex(url: URL, environment: [String: String])
        case pi(url: URL, environment: [String: String])

        public var cliKind: GitTextGeneratorCLI {
            switch self {
            case .claude: .claude
            case .codex: .codex
            case .pi: .pi
            }
        }

        public var displayName: String {
            switch self {
            case .claude: "Claude CLI"
            case .codex: "Codex CLI"
            case .pi: "Pi CLI"
            }
        }

        public var isClaude: Bool {
            if case .claude = self { return true }
            return false
        }
    }

    /// Resolves which installed CLI driver will be used on this host.
    public func resolveDriver(
        settings: GitWritingSettings,
        preferredProviderID: NativeAgentProviderID?
    ) throws -> ResolvedDriver {
        switch settings.writerCLI {
        case .claude:
            let resolved = try resolveOrFail("claude", overridePath: settings.executableOverridePath)
            return .claude(url: resolved.url, environment: resolved.environment)
        case .codex:
            let resolved = try resolveOrFail("codex", overridePath: settings.executableOverridePath)
            return .codex(url: resolved.url, environment: resolved.environment)
        case .pi:
            let resolved = try resolveOrFail("pi", overridePath: settings.executableOverridePath)
            return .pi(url: resolved.url, environment: resolved.environment)
        case .auto:
            var order: [GitTextGeneratorCLI] = []
            if let preferred = preferredCLI(for: preferredProviderID) {
                order.append(preferred)
            }
            for fallback in [GitTextGeneratorCLI.claude, .codex, .pi] where !order.contains(fallback) {
                order.append(fallback)
            }
            for candidate in order {
                if let driver = tryResolve(candidate, overridePath: nil) {
                    return driver
                }
            }
            throw GitWorkflowError(
                .cliNotInstalled,
                "No supported CLI found for commit message generation. Install Claude Code (`claude`), Codex (`codex`), or Pi (`pi`) and ensure it is available on PATH."
            )
        }
    }

    public func generate<T: Decodable & Sendable>(
        _ type: T.Type,
        payload: GitPromptPayload,
        workingDirectory: String,
        driver: ResolvedDriver,
        modelOverride: String?
    ) async throws -> CLITextGenerationResult<T> {
        let model = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = (model?.isEmpty == false) ? model : nil

        let value: T
        switch driver {
        case let .claude(url, environment):
            value = try await runClaude(
                type,
                url: url,
                environment: environment,
                payload: payload,
                workingDirectory: workingDirectory,
                model: effectiveModel
            )
        case let .codex(url, environment):
            value = try await runCodex(
                type,
                url: url,
                environment: environment,
                payload: payload,
                workingDirectory: workingDirectory,
                model: effectiveModel
            )
        case let .pi(url, environment):
            value = try await runPi(
                type,
                url: url,
                environment: environment,
                payload: payload,
                workingDirectory: workingDirectory,
                model: effectiveModel
            )
        }
        return CLITextGenerationResult(value: value, writerUsed: driver.displayName)
    }

    // MARK: - Claude Code CLI (`claude -p --tools "" --json-schema ...`)

    private struct ClaudeEnvelope: Decodable {
        let structured_output: AgentJSONValue?
        let result: String?
        let is_error: Bool?
        let errors: [String]?
        let type: String?
    }

    private func runClaude<T: Decodable>(
        _ type: T.Type,
        url: URL,
        environment: [String: String],
        payload: GitPromptPayload,
        workingDirectory: String,
        model: String?
    ) async throws -> T {
        let settingsJSON = #"{"disableAllHooks":true}"#

        func makeArgs(noSessionPersistence: Bool) -> [String] {
            var args = [
                "-p",
                "--output-format", "json",
                "--json-schema", payload.jsonSchema,
                "--settings", settingsJSON,
                "--tools", "",
                "--disable-slash-commands",
                "--strict-mcp-config",
                "--permission-mode", "dontAsk",
            ]
            if noSessionPersistence {
                args.append("--no-session-persistence")
            }
            if let model {
                args.append(contentsOf: ["--model", model])
            }
            return args
        }

        let promptData = Data(payload.prompt.utf8)
        var result = try await GitProcessRunner.run(
            executableURL: url,
            arguments: makeArgs(noSessionPersistence: true),
            workingDirectory: workingDirectory,
            environment: environment,
            stdinData: promptData,
            timeoutSeconds: timeoutSeconds
        )

        // Older Claude Code versions reject `--no-session-persistence`; retry once without it.
        if result.exitCode != 0 && result.stderrText.contains("unknown option '--no-session-persistence'") {
            result = try await GitProcessRunner.run(
                executableURL: url,
                arguments: makeArgs(noSessionPersistence: false),
                workingDirectory: workingDirectory,
                environment: environment,
                stdinData: promptData,
                timeoutSeconds: timeoutSeconds
            )
        }

        guard result.exitCode == 0 else {
            let detail = extractClaudeError(stdout: result.stdoutText, stderr: result.stderrText)
            throw GitWorkflowError(.textGenerationFailed, "Claude CLI failed: \(detail)")
        }

        return try decodeClaudeOutput(type, data: result.stdoutData)
    }

    private func decodeClaudeOutput<T: Decodable>(_ type: T.Type, data: Data) throws -> T {
        let decoder = JSONDecoder()
        let envelope: ClaudeEnvelope?
        if let single = try? decoder.decode(ClaudeEnvelope.self, from: data) {
            envelope = single
        } else if let array = try? decoder.decode([ClaudeEnvelope].self, from: data) {
            envelope = array.last(where: { $0.type == "result" }) ?? array.last
        } else {
            envelope = nil
        }

        if let structured = envelope?.structured_output {
            let encoded = try JSONEncoder().encode(structured)
            return try decoder.decode(type, from: encoded)
        }

        if let textResult = envelope?.result,
           let extracted = GitWritingPrompts.extractJSONObject(from: textResult),
           let decoded = try? decoder.decode(type, from: Data(extracted.utf8)) {
            return decoded
        }

        // Last resort: try decoding raw stdout as JSON object directly.
        let rawText = String(data: data, encoding: .utf8) ?? ""
        if let extracted = GitWritingPrompts.extractJSONObject(from: rawText),
           let decoded = try? decoder.decode(type, from: Data(extracted.utf8)) {
            return decoded
        }

        throw GitWorkflowError(.textGenerationFailed, "Claude CLI returned unexpected structured output format.")
    }

    private func extractClaudeError(stdout: String, stderr: String) -> String {
        if let data = stdout.data(using: .utf8),
           let env = try? JSONDecoder().decode(ClaudeEnvelope.self, from: data),
           env.is_error == true {
            if let result = env.result?.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty {
                return result
            }
            if let errors = env.errors, !errors.isEmpty {
                return errors.joined(separator: "; ")
            }
        }
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !err.isEmpty { return err }
        let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty { return out }
        return "Non-zero exit status."
    }

    // MARK: - Codex CLI (`codex exec --output-schema ... --output-last-message ...`)

    private func runCodex<T: Decodable>(
        _ type: T.Type,
        url: URL,
        environment: [String: String],
        payload: GitPromptPayload,
        workingDirectory: String,
        model: String?
    ) async throws -> T {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-codex-textgen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let schemaURL = tempDir.appendingPathComponent("schema.json")
        let outputURL = tempDir.appendingPathComponent("output.json")
        try payload.jsonSchema.write(to: schemaURL, atomically: true, encoding: .utf8)
        try "".write(to: outputURL, atomically: true, encoding: .utf8)

        var args = [
            "exec",
            "--sandbox", "read-only",
            "--ephemeral",
            "--skip-git-repo-check",
            "--color", "never",
            "--config", "features.hooks=false",
            "--config", "mcp_servers={}",
            "--output-schema", schemaURL.path,
            "--output-last-message", outputURL.path,
        ]
        if let model {
            args.append(contentsOf: ["--model", model])
        }
        args.append("-")

        let result = try await GitProcessRunner.run(
            executableURL: url,
            arguments: args,
            workingDirectory: workingDirectory,
            environment: environment,
            stdinData: Data(payload.prompt.utf8),
            timeoutSeconds: timeoutSeconds
        )
        guard result.exitCode == 0 else {
            let detail = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitWorkflowError(
                .textGenerationFailed,
                "Codex CLI failed: \(!detail.isEmpty ? detail : (!fallback.isEmpty ? fallback : "exit code \(result.exitCode)"))"
            )
        }

        let fileText = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
        let rawReply = fileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? result.stdoutText
            : fileText

        guard let jsonStr = GitWritingPrompts.extractJSONObject(from: rawReply) else {
            throw GitWorkflowError(.textGenerationFailed, "Codex CLI did not return a JSON object.")
        }
        do {
            return try JSONDecoder().decode(type, from: Data(jsonStr.utf8))
        } catch {
            throw GitWorkflowError(.textGenerationFailed, "Codex CLI returned invalid structured output: \(error.localizedDescription)")
        }
    }

    // MARK: - Pi CLI fallback (`pi -p --no-tools --no-session`)

    private func runPi<T: Decodable>(
        _ type: T.Type,
        url: URL,
        environment: [String: String],
        payload: GitPromptPayload,
        workingDirectory: String,
        model: String?
    ) async throws -> T {
        var args = ["-p", "--no-tools", "--no-session"]
        if let model {
            args.append(contentsOf: ["--model", model])
        }
        let result = try await GitProcessRunner.run(
            executableURL: url,
            arguments: args,
            workingDirectory: workingDirectory,
            environment: environment,
            stdinData: Data(payload.prompt.utf8),
            timeoutSeconds: timeoutSeconds
        )
        guard result.exitCode == 0 else {
            let detail = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitWorkflowError(
                .textGenerationFailed,
                "Pi CLI failed: \(detail.isEmpty ? "exit code \(result.exitCode)" : detail)"
            )
        }
        guard let jsonStr = GitWritingPrompts.extractJSONObject(from: result.stdoutText) else {
            throw GitWorkflowError(.textGenerationFailed, "Pi CLI did not return a JSON object.")
        }
        do {
            return try JSONDecoder().decode(type, from: Data(jsonStr.utf8))
        } catch {
            throw GitWorkflowError(.textGenerationFailed, "Pi CLI returned invalid structured output: \(error.localizedDescription)")
        }
    }

    // MARK: - Resolution Helpers

    private func preferredCLI(for providerID: NativeAgentProviderID?) -> GitTextGeneratorCLI? {
        guard let raw = providerID?.rawValue.lowercased() else { return nil }
        if raw.contains("claude") { return .claude }
        if raw == "codex" { return .codex }
        if raw == "pi" { return .pi }
        return nil
    }

    private func tryResolve(_ cli: GitTextGeneratorCLI, overridePath: String?) -> ResolvedDriver? {
        switch cli {
        case .auto:
            return nil
        case .claude:
            guard let res = try? resolveExecutable("claude", overridePath) else { return nil }
            return .claude(url: res.url, environment: res.environment)
        case .codex:
            guard let res = try? resolveExecutable("codex", overridePath) else { return nil }
            return .codex(url: res.url, environment: res.environment)
        case .pi:
            guard let res = try? resolveExecutable("pi", overridePath) else { return nil }
            return .pi(url: res.url, environment: res.environment)
        }
    }

    private func resolveOrFail(
        _ command: String,
        overridePath: String?
    ) throws -> (url: URL, environment: [String: String]) {
        do {
            return try resolveExecutable(command, overridePath)
        } catch {
            throw GitWorkflowError(
                .cliNotInstalled,
                "`\(command)` CLI is required but was not found on PATH."
            )
        }
    }
}
