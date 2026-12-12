import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public struct SubprocessExecutionResult: Sendable {
    public let exitCode: Int32
    public let stdoutData: Data
    public let stderrData: Data
    public let stdoutTruncated: Bool
    public let stderrTruncated: Bool

    public var stdoutText: String {
        String(data: stdoutData, encoding: .utf8) ?? String(decoding: stdoutData, as: UTF8.self)
    }

    public var stderrText: String {
        String(data: stderrData, encoding: .utf8) ?? String(decoding: stderrData, as: UTF8.self)
    }
}

/// Async subprocess runner for Git, PR CLIs (`gh`/`glab`), and one-shot text-generation CLIs.
/// Safe under Swift 6 strict concurrency, supports bounded output capture, stdin streaming,
/// real-time line callbacks (for hook output), timeouts, and structured task cancellation.
public enum GitProcessRunner {
    public static let defaultMaxOutputBytes = 4 * 1024 * 1024
    public static let truncationMarker = Data("\n\n[truncated]".utf8)

    private final class BoundedStreamBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let maxBytes: Int
        private let appendTruncationMarker: Bool
        private let onLine: (@Sendable (String) -> Void)?
        private var data = Data()
        private var truncated = false
        private var lineRemainder = Data()

        init(
            maxBytes: Int,
            appendTruncationMarker: Bool,
            onLine: (@Sendable (String) -> Void)?
        ) {
            self.maxBytes = maxBytes
            self.appendTruncationMarker = appendTruncationMarker
            self.onLine = onLine
        }

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            var completedLines: [String] = []
            lock.withLock {
                if data.count < maxBytes {
                    let remaining = maxBytes - data.count
                    if chunk.count <= remaining {
                        data.append(chunk)
                    } else {
                        data.append(chunk.prefix(remaining))
                        truncated = true
                    }
                } else {
                    truncated = true
                }

                if onLine != nil {
                    lineRemainder.append(chunk)
                    while let newlineIndex = lineRemainder.firstIndex(of: 0x0A) {
                        let lineData = lineRemainder[..<newlineIndex]
                        lineRemainder.removeSubrange(...newlineIndex)
                        let text = String(data: Data(lineData), encoding: .utf8)
                            ?? String(decoding: Data(lineData), as: UTF8.self)
                        completedLines.append(text.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
                    }
                    // Prevent unbounded memory growth on lines without newlines.
                    if lineRemainder.count > 16_384 {
                        let flushed = String(data: lineRemainder, encoding: .utf8)
                            ?? String(decoding: lineRemainder, as: UTF8.self)
                        lineRemainder.removeAll(keepingCapacity: true)
                        completedLines.append(flushed)
                    }
                }
            }
            if let onLine {
                for line in completedLines {
                    onLine(line)
                }
            }
        }

        func finish() -> (data: Data, truncated: Bool) {
            var trailingLine: String?
            let result: (Data, Bool) = lock.withLock {
                if onLine != nil, !lineRemainder.isEmpty {
                    let text = String(data: lineRemainder, encoding: .utf8)
                        ?? String(decoding: lineRemainder, as: UTF8.self)
                    trailingLine = text.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                    lineRemainder.removeAll(keepingCapacity: false)
                }
                if truncated && appendTruncationMarker {
                    var finalData = data
                    finalData.append(GitProcessRunner.truncationMarker)
                    return (finalData, true)
                }
                return (data, truncated)
            }
            if let trailingLine, !trailingLine.isEmpty {
                onLine?(trailingLine)
            }
            return result
        }
    }

    private final class ProcessStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var didCancel = false
        private var didTimeout = false

        func attach(_ process: Process) -> Bool {
            lock.withLock {
                self.process = process
                return didCancel || didTimeout
            }
        }

        func markCancelled() -> Process? {
            lock.withLock {
                didCancel = true
                return process
            }
        }

        func markTimedOut() -> Process? {
            lock.withLock {
                didTimeout = true
                return process
            }
        }

        var state: (cancelled: Bool, timedOut: Bool) {
            lock.withLock { (didCancel, didTimeout) }
        }
    }

    public static func run(
        executableURL: URL,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String],
        stdinData: Data? = nil,
        timeoutSeconds: TimeInterval = 30,
        maxStdoutBytes: Int = defaultMaxOutputBytes,
        maxStderrBytes: Int = defaultMaxOutputBytes,
        appendTruncationMarker: Bool = false,
        onOutputLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> SubprocessExecutionResult {
        try Task.checkCancellation()

        let box = ProcessStateBox()

        @Sendable func terminateProcess(_ proc: Process) {
            guard proc.isRunning else { return }
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                if proc.isRunning && pid > 0 {
                    _ = kill(pid, SIGKILL)
                }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = executableURL
                    process.arguments = arguments
                    process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
                    process.environment = environment

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    let stdinPipe: Pipe? = stdinData != nil ? Pipe() : nil
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe
                    process.standardInput = stdinPipe ?? FileHandle.nullDevice

                    let stdoutBuffer = BoundedStreamBuffer(
                        maxBytes: maxStdoutBytes,
                        appendTruncationMarker: appendTruncationMarker,
                        onLine: onOutputLine
                    )
                    let stderrBuffer = BoundedStreamBuffer(
                        maxBytes: maxStderrBytes,
                        appendTruncationMarker: appendTruncationMarker,
                        onLine: onOutputLine
                    )

                    let timeoutWorkItem = DispatchWorkItem {
                        if let proc = box.markTimedOut() {
                            terminateProcess(proc)
                        }
                    }

                    if box.attach(process) {
                        continuation.resume(throwing: GitWorkflowError(.cancelled, "Operation cancelled."))
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        continuation.resume(
                            throwing: GitWorkflowError(
                                .commandFailed,
                                "Failed to launch \(executableURL.lastPathComponent): \(error.localizedDescription)"
                            )
                        )
                        return
                    }

                    if timeoutSeconds > 0 {
                        DispatchQueue.global(qos: .utility).asyncAfter(
                            deadline: .now() + timeoutSeconds,
                            execute: timeoutWorkItem
                        )
                    }

                    let group = DispatchGroup()

                    if let stdinPipe, let stdinData {
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            defer {
                                try? stdinPipe.fileHandleForWriting.close()
                                group.leave()
                            }
                            if !stdinData.isEmpty {
                                try? stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
                            }
                        }
                    }

                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { group.leave() }
                        let handle = stdoutPipe.fileHandleForReading
                        while true {
                            let chunk = handle.availableData
                            if chunk.isEmpty { break }
                            stdoutBuffer.append(chunk)
                        }
                    }

                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { group.leave() }
                        let handle = stderrPipe.fileHandleForReading
                        while true {
                            let chunk = handle.availableData
                            if chunk.isEmpty { break }
                            stderrBuffer.append(chunk)
                        }
                    }

                    process.waitUntilExit()
                    timeoutWorkItem.cancel()
                    group.wait()

                    let (cancelled, timedOut) = box.state
                    if cancelled {
                        continuation.resume(throwing: GitWorkflowError(.cancelled, "Operation cancelled."))
                        return
                    }
                    if timedOut {
                        continuation.resume(
                            throwing: GitWorkflowError(
                                .timedOut,
                                "\(executableURL.lastPathComponent) timed out after \(Int(timeoutSeconds))s."
                            )
                        )
                        return
                    }

                    let stdoutFinal = stdoutBuffer.finish()
                    let stderrFinal = stderrBuffer.finish()
                    continuation.resume(
                        returning: SubprocessExecutionResult(
                            exitCode: process.terminationStatus,
                            stdoutData: stdoutFinal.data,
                            stderrData: stderrFinal.data,
                            stdoutTruncated: stdoutFinal.truncated,
                            stderrTruncated: stderrFinal.truncated
                        )
                    )
                }
            }
        } onCancel: {
            if let proc = box.markCancelled() {
                terminateProcess(proc)
            }
        }
    }

    /// Runs `git` using the resolved login shell PATH and non-interactive defaults.
    public static func runGit(
        _ arguments: [String],
        workingDirectory: String,
        extraEnvironment: [String: String] = [:],
        stdinData: Data? = nil,
        timeoutSeconds: TimeInterval = 30,
        maxStdoutBytes: Int = defaultMaxOutputBytes,
        appendTruncationMarker: Bool = false,
        onOutputLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> SubprocessExecutionResult {
        let resolved: (url: URL, environment: [String: String])
        do {
            resolved = try LoginShellEnvironment.resolveExecutable(named: "git")
        } catch {
            throw GitWorkflowError(.cliNotInstalled, "Git is required but was not found on PATH.")
        }

        var env = resolved.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GCM_INTERACTIVE"] = "never"
        env["LC_ALL"] = env["LC_ALL"] ?? "C"
        for (key, value) in extraEnvironment {
            env[key] = value
        }

        return try await run(
            executableURL: resolved.url,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: env,
            stdinData: stdinData,
            timeoutSeconds: timeoutSeconds,
            maxStdoutBytes: maxStdoutBytes,
            appendTruncationMarker: appendTruncationMarker,
            onOutputLine: onOutputLine
        )
    }

    /// Strips ANSI / VT escape sequences from hook progress lines so UI labels remain plain text.
    public static func stripANSIControlSequences(_ raw: String) -> String {
        guard raw.contains("\u{001B}") else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // CSI: ESC [ ... final byte 0x40-0x7E; OSC: ESC ] ... BEL or ST
        let pattern = #"\u001B(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001B]*(?:\u0007|\u001B\\)|[@-Z\\-_])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let stripped = regex.stringByReplacingMatches(in: raw, options: [], range: range, withTemplate: "")
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Collapses binary/hex diff hunks to avoid wasting prompt token budget on non-text diffs.
    public static func collapseBinaryFormatPatches(_ patch: String) -> String {
        guard !patch.isEmpty else { return patch }
        let sections = patch.components(separatedBy: "\ndiff --git ")
        if sections.count == 1 {
            return collapseSinglePatchSection(patch)
        }
        var rebuilt: [String] = [collapseSinglePatchSection(sections[0])]
        rebuilt.reserveCapacity(sections.count)
        for section in sections.dropFirst() {
            rebuilt.append("diff --git " + collapseSinglePatchSection(section))
        }
        return rebuilt.joined(separator: "\n")
    }

    private static func collapseSinglePatchSection(_ section: String) -> String {
        if section.contains("\nGIT binary patch\n") {
            let lines = section.split(separator: "\n", omittingEmptySubsequences: false)
            var kept: [Substring] = []
            for line in lines {
                if line == "GIT binary patch" {
                    kept.append("Binary files differ (binary patch omitted)")
                    break
                }
                kept.append(line)
            }
            return kept.joined(separator: "\n")
        }
        return section
    }
}
