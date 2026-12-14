import Dispatch
import Foundation

public struct AgentDiffStats: Codable, Sendable, Equatable, Hashable {
    public let added: Int
    public let removed: Int

    public init(added: Int, removed: Int) {
        self.added = added
        self.removed = removed
    }

    public static let zero = AgentDiffStats(added: 0, removed: 0)

    public var isEmpty: Bool {
        added == 0 && removed == 0
    }

    public static func + (lhs: AgentDiffStats, rhs: AgentDiffStats) -> AgentDiffStats {
        AgentDiffStats(added: lhs.added + rhs.added, removed: lhs.removed + rhs.removed)
    }
}

/// Classification of a single file change captured across a Native Agent turn.
public enum AgentTurnFileChangeKind: String, Codable, Sendable, Equatable, Hashable {
    case added
    case modified
    case deleted
    case renamed

    public var shortBadge: String {
        switch self {
        case .added: "A"
        case .modified: "M"
        case .deleted: "D"
        case .renamed: "R"
        }
    }

    public var displayLabel: String {
        switch self {
        case .added: "Added"
        case .modified: "Modified"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        }
    }
}

/// Net file change produced during a single Native Agent turn in a Git workspace.
public struct AgentTurnFileChange: Codable, Sendable, Equatable, Hashable {
    public let path: String
    public let previousPath: String?
    public let kind: AgentTurnFileChangeKind
    public let addedLines: Int
    public let removedLines: Int
    public let isBinary: Bool
    public let unifiedPatch: String?

    public init(
        path: String,
        previousPath: String? = nil,
        kind: AgentTurnFileChangeKind,
        addedLines: Int,
        removedLines: Int,
        isBinary: Bool = false,
        unifiedPatch: String? = nil
    ) {
        self.path = path
        self.previousPath = previousPath
        self.kind = kind
        self.addedLines = max(0, addedLines)
        self.removedLines = max(0, removedLines)
        self.isBinary = isBinary
        self.unifiedPatch = unifiedPatch
    }

    public var stats: AgentDiffStats {
        AgentDiffStats(added: addedLines, removed: removedLines)
    }

    public func toAgentFileDiff() -> AgentFileDiff {
        AgentFileDiff(
            path: path,
            oldText: nil,
            newText: "",
            unifiedPatch: unifiedPatch
        )
    }
}

/// Aggregated net workspace changes captured between turn start and turn completion.
public struct AgentTurnChangesSummary: Codable, Sendable, Equatable, Hashable {
    public let files: [AgentTurnFileChange]
    public let totalAddedLines: Int
    public let totalRemovedLines: Int
    public let repoRootPath: String?

    public init(
        files: [AgentTurnFileChange],
        totalAddedLines: Int? = nil,
        totalRemovedLines: Int? = nil,
        repoRootPath: String? = nil
    ) {
        self.files = files
        self.totalAddedLines = totalAddedLines ?? files.reduce(0) { $0 + $1.addedLines }
        self.totalRemovedLines = totalRemovedLines ?? files.reduce(0) { $0 + $1.removedLines }
        self.repoRootPath = repoRootPath
    }

    public var isEmpty: Bool { files.isEmpty }
    public var fileCount: Int { files.count }
    public var stats: AgentDiffStats {
        AgentDiffStats(added: totalAddedLines, removed: totalRemovedLines)
    }

    public var copyablePatch: String {
        files.compactMap { change -> String? in
            guard let patch = change.unifiedPatch?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !patch.isEmpty else {
                return nil
            }
            return patch
        }.joined(separator: "\n\n")
    }

    public func trimmedForPersistence(maxFiles: Int = 64, maxPatchCharsPerFile: Int = 48_000) -> AgentTurnChangesSummary {
        let kept = files.prefix(maxFiles).map { file in
            AgentTurnFileChange(
                path: file.path,
                previousPath: file.previousPath,
                kind: file.kind,
                addedLines: file.addedLines,
                removedLines: file.removedLines,
                isBinary: file.isBinary,
                unifiedPatch: file.unifiedPatch.map { String($0.prefix(maxPatchCharsPerFile)) }
            )
        }
        return AgentTurnChangesSummary(
            files: kept,
            totalAddedLines: totalAddedLines,
            totalRemovedLines: totalRemovedLines,
            repoRootPath: repoRootPath
        )
    }
}

/// Captures zero-pollution Git shadow-index tree snapshots before and after each turn
/// to compute exact net file diffs (including edits performed by shell commands and
/// newly created untracked files) without touching the user's real `.git/index` or HEAD.
public enum AgentTurnGitTracker {
    public struct Baseline: Sendable, Equatable {
        public let repoRoot: String
        public let gitDir: String
        public let treeHash: String
    }

    private static let maxTrackedFiles = 200
    private static let maxPatchCharsPerFile = 128_000
    private static let commandTimeoutSeconds: TimeInterval = 12

    /// Captures a shadow-index tree snapshot for `workingDirectory` if it resides in a Git repository.
    /// Returns `nil` immediately for non-Git directories.
    public static func captureBaseline(workingDirectory: String) async -> Baseline? {
        let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        return await Task.detached(priority: .userInitiated) {
            captureBaselineSync(workingDirectory: trimmed)
        }.value
    }

    /// Captures the post-turn shadow-index tree snapshot and computes the net diff against `baseline`.
    /// Returns `nil` when there are no net changes or Git fails.
    public static func computeSummary(from baseline: Baseline) async -> AgentTurnChangesSummary? {
        await Task.detached(priority: .userInitiated) {
            computeSummarySync(from: baseline)
        }.value
    }

    // MARK: - Synchronous Git Helpers (Background Only)

    private static func captureBaselineSync(workingDirectory: String) -> Baseline? {
        guard let repoRoot = runGitText(["rev-parse", "--show-toplevel"], in: workingDirectory),
              !repoRoot.isEmpty,
              let rawGitDir = runGitText(["rev-parse", "--git-dir"], in: repoRoot),
              !rawGitDir.isEmpty else {
            return nil
        }

        let gitDir: String
        if rawGitDir.hasPrefix("/") {
            gitDir = URL(fileURLWithPath: rawGitDir).standardizedFileURL.path
        } else {
            gitDir = URL(fileURLWithPath: repoRoot)
                .appendingPathComponent(rawGitDir)
                .standardizedFileURL
                .path
        }

        guard let treeHash = writeShadowTree(repoRoot: repoRoot, gitDir: gitDir) else {
            return nil
        }
        return Baseline(repoRoot: repoRoot, gitDir: gitDir, treeHash: treeHash)
    }

    private static func computeSummarySync(from baseline: Baseline) -> AgentTurnChangesSummary? {
        guard let afterTree = writeShadowTree(repoRoot: baseline.repoRoot, gitDir: baseline.gitDir) else {
            return nil
        }
        guard afterTree != baseline.treeHash else {
            return nil
        }

        guard let statusData = runGitData(
            ["diff", "--name-status", "-M", "-z", baseline.treeHash, afterTree],
            in: baseline.repoRoot
        ) else {
            return nil
        }
        let statusEntries = parseNameStatusZ(statusData)
        guard !statusEntries.isEmpty else { return nil }

        let numstatData = runGitData(
            ["diff", "--numstat", "-M", "-z", baseline.treeHash, afterTree],
            in: baseline.repoRoot
        )
        let numstats = numstatData.map(parseNumstatZ) ?? [:]

        let patchData = runGitData(
            [
                "diff",
                "--patch",
                "--no-color",
                "--no-ext-diff",
                "-M",
                "-U3",
                "--src-prefix=a/",
                "--dst-prefix=b/",
                baseline.treeHash,
                afterTree,
            ],
            in: baseline.repoRoot
        )
        let patchesByPath = patchData
            .flatMap { String(data: $0, encoding: .utf8) ?? String(decoding: $0, as: UTF8.self) }
            .map(splitPerFilePatches) ?? [:]

        var files: [AgentTurnFileChange] = []
        files.reserveCapacity(min(statusEntries.count, maxTrackedFiles))
        var totalAdded = 0
        var totalRemoved = 0

        for entry in statusEntries {
            let stat = numstats[entry.path]
                ?? entry.previousPath.flatMap { numstats[$0] }
            let added = stat?.added ?? 0
            let removed = stat?.removed ?? 0
            let isBinary = stat?.isBinary ?? false
            totalAdded += added
            totalRemoved += removed

            if files.count < maxTrackedFiles {
                let rawPatch = isBinary
                    ? nil
                    : (patchesByPath[entry.path] ?? entry.previousPath.flatMap { patchesByPath[$0] })
                let boundedPatch = rawPatch.map { patch -> String in
                    if patch.count > maxPatchCharsPerFile {
                        return String(patch.prefix(maxPatchCharsPerFile))
                    }
                    return patch
                }
                files.append(AgentTurnFileChange(
                    path: entry.path,
                    previousPath: entry.previousPath,
                    kind: entry.kind,
                    addedLines: added,
                    removedLines: removed,
                    isBinary: isBinary,
                    unifiedPatch: boundedPatch
                ))
            }
        }

        guard !files.isEmpty else { return nil }
        return AgentTurnChangesSummary(
            files: files,
            totalAddedLines: totalAdded,
            totalRemovedLines: totalRemoved,
            repoRootPath: baseline.repoRoot
        )
    }

    /// Writes a Git tree representing the current working tree (tracked + non-ignored untracked)
    /// into a temporary `GIT_INDEX_FILE` so the user's real `.git/index` is never modified.
    private static func writeShadowTree(repoRoot: String, gitDir: String) -> String? {
        let fm = FileManager.default
        let tempIndexURL = fm.temporaryDirectory
            .appendingPathComponent("santty-turn-git-index-\(UUID().uuidString)")
        let tempIndexPath = tempIndexURL.path
        defer {
            try? fm.removeItem(atPath: tempIndexPath)
        }

        let realIndexPath = URL(fileURLWithPath: gitDir).appendingPathComponent("index").path
        if fm.fileExists(atPath: realIndexPath) {
            try? fm.copyItem(atPath: realIndexPath, toPath: tempIndexPath)
        }

        let shadowEnv: [String: String] = [
            "GIT_INDEX_FILE": tempIndexPath,
            "GIT_OPTIONAL_LOCKS": "0",
        ]

        guard runGitData(["add", "-A", "--", "."], in: repoRoot, extraEnv: shadowEnv) != nil,
              let treeHash = runGitText(["write-tree"], in: repoRoot, extraEnv: shadowEnv),
              !treeHash.isEmpty else {
            return nil
        }
        return treeHash
    }

    // MARK: - Git Output Parsers

    public struct ParsedNameStatus: Equatable {
        public let path: String
        public let previousPath: String?
        public let kind: AgentTurnFileChangeKind
    }

    public struct ParsedNumstat: Equatable {
        public let added: Int
        public let removed: Int
        public let isBinary: Bool
    }

    public static func parseNameStatusZ(_ data: Data) -> [ParsedNameStatus] {
        let tokens = splitNullTerminatedUTF8(data)
        var results: [ParsedNameStatus] = []
        var idx = 0
        while idx < tokens.count {
            let code = tokens[idx]
            idx += 1
            guard !code.isEmpty else { continue }
            let lead = code.first!
            switch lead {
            case "R":
                guard idx + 1 < tokens.count else { return results }
                let oldPath = tokens[idx]
                let newPath = tokens[idx + 1]
                idx += 2
                results.append(ParsedNameStatus(path: newPath, previousPath: oldPath, kind: .renamed))
            case "C":
                guard idx + 1 < tokens.count else { return results }
                let oldPath = tokens[idx]
                let newPath = tokens[idx + 1]
                idx += 2
                results.append(ParsedNameStatus(path: newPath, previousPath: oldPath, kind: .added))
            case "A":
                guard idx < tokens.count else { return results }
                let path = tokens[idx]
                idx += 1
                results.append(ParsedNameStatus(path: path, previousPath: nil, kind: .added))
            case "D":
                guard idx < tokens.count else { return results }
                let path = tokens[idx]
                idx += 1
                results.append(ParsedNameStatus(path: path, previousPath: nil, kind: .deleted))
            default:
                guard idx < tokens.count else { return results }
                let path = tokens[idx]
                idx += 1
                results.append(ParsedNameStatus(path: path, previousPath: nil, kind: .modified))
            }
        }
        return results
    }

    public static func parseNumstatZ(_ data: Data) -> [String: ParsedNumstat] {
        let tokens = splitNullTerminatedUTF8(data)
        var map: [String: ParsedNumstat] = [:]
        var idx = 0
        while idx < tokens.count {
            let entry = tokens[idx]
            idx += 1
            guard !entry.isEmpty else { continue }
            let parts = entry.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }

            let addedToken = String(parts[0])
            let removedToken = String(parts[1])
            let third = String(parts[2])

            let isBinary = (addedToken == "-" && removedToken == "-")
            let stat = ParsedNumstat(
                added: Int(addedToken) ?? 0,
                removed: Int(removedToken) ?? 0,
                isBinary: isBinary
            )

            if third.isEmpty {
                // Rename/copy format in `git diff --numstat -z`:
                // "<added>\t<removed>\t\0<oldPath>\0<newPath>\0"
                guard idx + 1 < tokens.count else { break }
                let newPath = tokens[idx + 1]
                idx += 2
                map[newPath] = stat
            } else {
                map[third] = stat
            }
        }
        return map
    }

    public static func splitPerFilePatches(_ fullPatch: String) -> [String: String] {
        guard !fullPatch.isEmpty else { return [:] }
        let lines = fullPatch.split(separator: "\n", omittingEmptySubsequences: false)
        var sections: [(header: String, body: [Substring])] = []

        for line in lines {
            if line.hasPrefix("diff --git ") {
                sections.append((header: String(line), body: [line]))
            } else if !sections.isEmpty {
                sections[sections.count - 1].body.append(line)
            }
        }

        var result: [String: String] = [:]
        result.reserveCapacity(sections.count)
        for section in sections {
            if let path = extractPath(fromPatchSection: section.body) {
                let text = section.body.joined(separator: "\n")
                result[path] = text
            }
        }
        return result
    }

    private static func extractPath(fromPatchSection lines: [Substring]) -> String? {
        var bPath: String?
        var aPath: String?
        var renameTo: String?

        for line in lines.prefix(12) {
            if line.hasPrefix("rename to ") {
                renameTo = unquoteGitPath(String(line.dropFirst("rename to ".count)))
            } else if line.hasPrefix("+++ ") {
                let raw = String(line.dropFirst(4))
                if raw != "/dev/null" {
                    bPath = stripDiffPrefix(unquoteGitPath(raw), prefix: "b/")
                }
            } else if line.hasPrefix("--- ") {
                let raw = String(line.dropFirst(4))
                if raw != "/dev/null" {
                    aPath = stripDiffPrefix(unquoteGitPath(raw), prefix: "a/")
                }
            }
        }

        if let renameTo, !renameTo.isEmpty { return renameTo }
        if let bPath, !bPath.isEmpty { return bPath }
        if let aPath, !aPath.isEmpty { return aPath }

        // Fallback for header-only diffs (e.g., empty new/deleted files or mode-only changes):
        // `diff --git a/<old> b/<new>`
        if let header = lines.first, header.hasPrefix("diff --git ") {
            let rest = String(header.dropFirst("diff --git ".count))
            if let range = rest.range(of: " b/") {
                return unquoteGitPath(String(rest[range.upperBound...]))
            }
            if let range = rest.range(of: " \"b/") {
                return stripDiffPrefix(unquoteGitPath(String(rest[range.lowerBound...].dropFirst())), prefix: "b/")
            }
        }
        return nil
    }

    private static func stripDiffPrefix(_ path: String, prefix: String) -> String {
        path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    private static func unquoteGitPath(_ raw: String) -> String {
        guard raw.count >= 2, raw.first == "\"", raw.last == "\"" else {
            return raw
        }
        let inner = raw.dropFirst().dropLast()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(inner.utf8.count)
        let scalars = Array(inner)
        var i = 0
        while i < scalars.count {
            let ch = scalars[i]
            if ch == "\\", i + 1 < scalars.count {
                let next = scalars[i + 1]
                switch next {
                case "n": bytes.append(0x0A); i += 2
                case "r": bytes.append(0x0D); i += 2
                case "t": bytes.append(0x09); i += 2
                case "\\": bytes.append(0x5C); i += 2
                case "\"": bytes.append(0x22); i += 2
                case "0"..."7":
                    if i + 3 < scalars.count,
                       let octal = UInt8(String(scalars[(i + 1)...(i + 3)]), radix: 8) {
                        bytes.append(octal)
                        i += 4
                    } else {
                        bytes.append(contentsOf: String(next).utf8)
                        i += 2
                    }
                default:
                    bytes.append(contentsOf: String(next).utf8)
                    i += 2
                }
            } else {
                bytes.append(contentsOf: String(ch).utf8)
                i += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func splitNullTerminatedUTF8(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        var result: [String] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0) ?? data.endIndex
            let slice = data[start..<end]
            result.append(String(decoding: slice, as: UTF8.self))
            start = end < data.endIndex ? data.index(after: end) : data.endIndex
        }
        if result.last == "" {
            result.removeLast()
        }
        return result
    }

    // MARK: - Process Execution

    private static func runGitText(
        _ arguments: [String],
        in directory: String,
        extraEnv: [String: String] = [:]
    ) -> String? {
        guard let data = runGitData(arguments, in: directory, extraEnv: extraEnv) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private final class GitExecutableCache: @unchecked Sendable {
        private let lock = NSLock()
        private var resolvedOnce = false
        private var cachedURL: URL?

        func executableURL() -> URL {
            let existing: (Bool, URL?) = lock.withLock { (resolvedOnce, cachedURL) }
            if existing.0, let url = existing.1 {
                return url
            }
            let discovered: URL = {
                if let fast = try? LoginShellEnvironment.resolveExecutable(named: "git", allowShellProbe: false) {
                    return fast.url
                }
                if let probed = try? LoginShellEnvironment.resolveExecutable(named: "git", allowShellProbe: true) {
                    return probed.url
                }
                return URL(fileURLWithPath: "/usr/bin/git")
            }()
            return lock.withLock {
                if !resolvedOnce {
                    cachedURL = discovered
                    resolvedOnce = true
                }
                return cachedURL ?? discovered
            }
        }
    }

    private static let gitExecutableCache = GitExecutableCache()

    private static func runGitData(
        _ arguments: [String],
        in directory: String,
        extraEnv: [String: String] = [:]
    ) -> Data? {
        let process = Process()
        process.executableURL = gitExecutableCache.executableURL()
        process.arguments = ["--no-pager", "-c", "core.fsmonitor=false", "-C", directory] + arguments
        var env = LoginShellEnvironment.enrichedEnvironment(allowShellProbe: false)
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        for (key, value) in extraEnv {
            env[key] = value
        }
        process.environment = env

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let timeout = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + commandTimeoutSeconds, execute: timeout)
        defer { timeout.cancel() }

        do {
            try process.run()
            try? stdoutPipe.fileHandleForWriting.close()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }
}
