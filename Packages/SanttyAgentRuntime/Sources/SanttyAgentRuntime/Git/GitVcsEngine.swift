import Foundation

public struct PreparedCommitContext: Sendable, Equatable {
    public let stagedSummary: String
    public let stagedPatch: String

    public init(stagedSummary: String, stagedPatch: String) {
        self.stagedSummary = stagedSummary
        self.stagedPatch = stagedPatch
    }
}

public struct GitRangeContext: Sendable, Equatable {
    public let commitSummary: String
    public let diffSummary: String
    public let diffPatch: String

    public init(commitSummary: String, diffSummary: String, diffPatch: String) {
        self.commitSummary = commitSummary
        self.diffSummary = diffSummary
        self.diffPatch = diffPatch
    }
}

public struct GitCommitExecutionResult: Sendable, Equatable {
    public let commitSha: String
    public let indexSyncFailed: Bool

    public init(commitSha: String, indexSyncFailed: Bool = false) {
        self.commitSha = commitSha
        self.indexSyncFailed = indexSyncFailed
    }
}

/// Pure Foundation + POSIX Git engine (macOS & Linux) mirroring T3 Code's `GitVcsDriverCore`:
/// - Zero-pollution scratch index + private object directory for `prepareCommitContext`
/// - Snapshot/restore of real `.git/index` on failed commits / failing hooks
/// - Safe partial commits (`--only`) preserving excluded files' existing staging state
/// - Conflict-marker verification that blocks real conflicts without false-positiving on lone `=======`
/// - Expected-branch guards against concurrent checkout switches
public enum GitVcsEngine {
    public static let preparedCommitPatchMaxBytes = 49_000
    public static let rangeCommitSummaryMaxBytes = 19_000
    public static let rangeDiffSummaryMaxBytes = 19_000
    public static let rangeDiffPatchMaxBytes = 59_000
    public static let commitTimeoutSeconds: TimeInterval = 10 * 60
    public static let repositoryInstructionMaxBytes = 20_000

    private static let emptyTreeHash = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    // MARK: - Repository Inspection & Status

    public static func repositoryRoot(in workingDirectory: String) async -> String? {
        let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed) else { return nil }
        guard let result = try? await GitProcessRunner.runGit(
            ["rev-parse", "--show-toplevel"],
            workingDirectory: trimmed,
            timeoutSeconds: 10
        ), result.exitCode == 0 else {
            return nil
        }
        let root = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return root.isEmpty ? nil : root
    }

    public static func currentBranch(in workingDirectory: String) async throws -> String? {
        let result = try await GitProcessRunner.runGit(
            ["symbolic-ref", "--quiet", "--short", "HEAD"],
            workingDirectory: workingDirectory,
            timeoutSeconds: 10
        )
        if result.exitCode == 0 {
            let branch = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            return branch.isEmpty ? nil : branch
        }
        return nil
    }

    public static func resolveCommitSha(_ revision: String, in workingDirectory: String) async -> String? {
        guard let result = try? await GitProcessRunner.runGit(
            ["rev-parse", "--verify", "--quiet", "\(revision)^{commit}"],
            workingDirectory: workingDirectory,
            timeoutSeconds: 10
        ), result.exitCode == 0 else {
            return nil
        }
        let sha = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    public static func readStatus(
        in workingDirectory: String,
        includeRemotePRLookup: Bool = false
    ) async throws -> GitWorkingTreeStatus {
        guard let repoRoot = await repositoryRoot(in: workingDirectory) else {
            return .nonRepository
        }

        let statusResult = try await GitProcessRunner.runGit(
            ["-c", "status.relativePaths=false", "status", "--porcelain=v2", "--branch", "--untracked-files=all", "-z"],
            workingDirectory: repoRoot,
            timeoutSeconds: 15
        )
        guard statusResult.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(statusResult, fallback: "Failed to read Git status."))
        }

        var branch: String?
        var isDetachedHead = false
        var isUnbornHead = false
        var upstreamRef: String?
        var aheadCount = 0
        var behindCount = 0
        var parsedEntries: [ParsedPorcelainEntry] = []

        let records = splitNullTerminatedRecords(statusResult.stdoutData)
        var idx = 0
        while idx < records.count {
            let record = records[idx]
            idx += 1
            if record.isEmpty { continue }

            if record.hasPrefix("# ") {
                if record.hasPrefix("# branch.oid ") {
                    let oid = String(record.dropFirst("# branch.oid ".count))
                    if oid == "(initial)" {
                        isUnbornHead = true
                    }
                } else if record.hasPrefix("# branch.head ") {
                    let head = String(record.dropFirst("# branch.head ".count))
                    if head == "(detached)" {
                        isDetachedHead = true
                        branch = nil
                    } else {
                        branch = head
                    }
                } else if record.hasPrefix("# branch.upstream ") {
                    let up = String(record.dropFirst("# branch.upstream ".count))
                    upstreamRef = up.isEmpty ? nil : up
                } else if record.hasPrefix("# branch.ab ") {
                    let parts = record.dropFirst("# branch.ab ".count).split(separator: " ")
                    for part in parts {
                        if part.hasPrefix("+"), let val = Int(part.dropFirst()) {
                            aheadCount = val
                        } else if part.hasPrefix("-"), let val = Int(part.dropFirst()) {
                            behindCount = val
                        }
                    }
                }
            } else if record.hasPrefix("1 ") {
                // 1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>
                if let entry = parseOrdinaryEntry(record) {
                    parsedEntries.append(entry)
                }
            } else if record.hasPrefix("2 ") {
                // 2 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <X><score> <path>\0<origPath>
                let origPath = idx < records.count ? records[idx] : nil
                if origPath != nil { idx += 1 }
                if let entry = parseRenameEntry(record, origPath: origPath) {
                    parsedEntries.append(entry)
                }
            } else if record.hasPrefix("u ") {
                // u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>
                if let entry = parseUnmergedEntry(record) {
                    parsedEntries.append(entry)
                }
            } else if record.hasPrefix("? ") {
                let path = String(record.dropFirst(2))
                if !path.isEmpty {
                    parsedEntries.append(
                        ParsedPorcelainEntry(
                            path: path,
                            previousPath: nil,
                            kind: .added,
                            isStaged: false,
                            isUnstaged: false,
                            isUntracked: true,
                            isUnmerged: false
                        )
                    )
                }
            }
        }

        let numstats = await readWorkingTreeNumstat(in: repoRoot, isUnbornHead: isUnbornHead)
        let inProgress = await detectInProgressOperation(in: repoRoot)
        let primaryRemote = await resolvePrimaryRemoteName(in: repoRoot)
        let defaultBranch = await resolveDefaultBranchName(in: repoRoot, remoteName: primaryRemote)
        let hostKind = await GitChangeRequestProvider.detectHostKind(in: repoRoot, remoteName: primaryRemote)

        var files: [GitChangedFile] = []
        files.reserveCapacity(parsedEntries.count)
        for entry in parsedEntries {
            let stat = numstats[entry.path]
            var added = stat?.added ?? 0
            let removed = stat?.removed ?? 0
            var isBinary = stat?.isBinary ?? false

            if entry.isUntracked && stat == nil {
                let counted = countUntrackedFileLines(repoRoot: repoRoot, relativePath: entry.path)
                added = counted.lines
                isBinary = counted.isBinary
            }

            files.append(
                GitChangedFile(
                    path: entry.path,
                    previousPath: entry.previousPath,
                    kind: entry.kind,
                    isStaged: entry.isStaged,
                    isUnstaged: entry.isUnstaged,
                    isUntracked: entry.isUntracked,
                    isUnmerged: entry.isUnmerged,
                    addedLines: added,
                    removedLines: removed,
                    isBinary: isBinary
                )
            )
        }

        let hasMergeConflicts = files.contains(where: \.isUnmerged)

        var existingPR: GitPullRequestSummary?
        if includeRemotePRLookup, let branch, let hostKind, !isUnbornHead {
            existingPR = await GitChangeRequestProvider.findOpenChangeRequest(
                in: repoRoot,
                hostKind: hostKind,
                headBranch: branch
            )
        }

        return GitWorkingTreeStatus(
            isGitRepository: true,
            repoRoot: repoRoot,
            branch: branch,
            isDetachedHead: isDetachedHead,
            isUnbornHead: isUnbornHead,
            upstreamRef: upstreamRef,
            aheadCount: aheadCount,
            behindCount: behindCount,
            defaultBranch: defaultBranch,
            inProgressOperation: inProgress,
            hasMergeConflicts: hasMergeConflicts,
            files: files,
            hostKind: hostKind,
            existingPullRequest: existingPR
        )
    }

    // MARK: - Zero-Pollution Temporary Commit Context

    public static func prepareCommitContext(
        in workingDirectory: String,
        filePaths: [String]? = nil,
        includePatch: Bool = true
    ) async throws -> PreparedCommitContext? {
        guard let repoRoot = await repositoryRoot(in: workingDirectory) else {
            throw GitWorkflowError(.notAGitRepository, "Not inside a Git repository: \(workingDirectory)")
        }

        let physicalRoot = URL(fileURLWithPath: repoRoot).resolvingSymlinksInPath().path
        let gitPathsResult = try await GitProcessRunner.runGit(
            ["rev-parse", "--git-path", "index", "--git-path", "objects"],
            workingDirectory: physicalRoot,
            timeoutSeconds: 10
        )
        guard gitPathsResult.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(gitPathsResult, fallback: "Failed to resolve Git paths."))
        }
        let pathLines = gitPathsResult.stdoutText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard pathLines.count >= 2 else {
            throw GitWorkflowError(.commandFailed, "Unexpected git rev-parse output.")
        }
        let realIndexPath = resolveGitRelativePath(pathLines[0], base: physicalRoot)
        let realObjectsPath = resolveGitRelativePath(pathLines[1], base: physicalRoot)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-commit-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tempIndexPath = tempDir.appendingPathComponent("index").path
        let tempObjectsPath = tempDir.appendingPathComponent("objects", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: tempObjectsPath, withIntermediateDirectories: true)

        let countObjects = try await GitProcessRunner.runGit(
            ["count-objects", "-v"],
            workingDirectory: physicalRoot,
            timeoutSeconds: 10
        )
        let alternateEnv = buildPrivateObjectDirectoryEnv(
            tempObjectsPath: tempObjectsPath,
            realObjectsPath: realObjectsPath,
            countObjectsOutput: countObjects.stdoutText
        )

        var scratchEnv: [String: String] = ["GIT_INDEX_FILE": tempIndexPath]
        for (k, v) in alternateEnv { scratchEnv[k] = v }

        let splitConfig = ["-c", "core.splitIndex=false", "-c", "splitIndex.sharedIndexExpire=never"]
        if FileManager.default.fileExists(atPath: realIndexPath) {
            try copyIndexPreservingMtime(from: realIndexPath, to: tempIndexPath)
            let expandResult = try await GitProcessRunner.runGit(
                splitConfig + ["update-index", "--no-split-index"],
                workingDirectory: physicalRoot,
                extraEnvironment: scratchEnv,
                timeoutSeconds: 15
            )
            guard expandResult.exitCode == 0 else {
                throw GitWorkflowError(.commandFailed, gitErrorMessage(expandResult, fallback: "Failed to prepare temporary index."))
            }
        } else {
            let emptyResult = try await GitProcessRunner.runGit(
                splitConfig + ["read-tree", "--empty"],
                workingDirectory: physicalRoot,
                extraEnvironment: scratchEnv,
                timeoutSeconds: 15
            )
            guard emptyResult.exitCode == 0 else {
                throw GitWorkflowError(.commandFailed, gitErrorMessage(emptyResult, fallback: "Failed to initialize empty temporary index."))
            }
        }

        try await stageChanges(
            in: physicalRoot,
            filePaths: filePaths,
            scratchEnv: scratchEnv
        )

        let summaryResult = try await GitProcessRunner.runGit(
            ["-c", "diff.relative=false", "diff", "--cached", "--name-status"],
            workingDirectory: physicalRoot,
            extraEnvironment: scratchEnv,
            timeoutSeconds: 20
        )
        guard summaryResult.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(summaryResult, fallback: "Failed to inspect staged changes."))
        }
        let stagedSummary = summaryResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        if stagedSummary.isEmpty {
            // Like `git commit`, a merge resolved to HEAD's tree still records a merge commit.
            if !(await hasMergeHead(in: physicalRoot)) {
                return nil
            }
        }

        if !includePatch {
            return PreparedCommitContext(stagedSummary: stagedSummary, stagedPatch: "")
        }

        let patchResult = try await GitProcessRunner.runGit(
            [
                "-c", "diff.relative=false",
                "diff", "--no-color", "--no-ext-diff", "--no-textconv",
                "--cached", "--patch", "--minimal",
            ],
            workingDirectory: physicalRoot,
            extraEnvironment: scratchEnv,
            timeoutSeconds: 30,
            maxStdoutBytes: preparedCommitPatchMaxBytes,
            appendTruncationMarker: true
        )
        guard patchResult.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(patchResult, fallback: "Failed to generate staged patch."))
        }

        let collapsedPatch = GitProcessRunner.collapseBinaryFormatPatches(patchResult.stdoutText)
        return PreparedCommitContext(stagedSummary: stagedSummary, stagedPatch: collapsedPatch)
    }

    // MARK: - Repository Conventions Reader

    public static func readRepositoryConventions(
        in workingDirectory: String,
        includeClaudeMd: Bool
    ) async -> String {
        guard let repoRoot = await repositoryRoot(in: workingDirectory) else { return "" }

        var sections: [String] = []

        if let logResult = try? await GitProcessRunner.runGit(
            ["log", "-n", "20", "--no-merges", "--no-show-signature", "--pretty=format:%s"],
            workingDirectory: repoRoot,
            timeoutSeconds: 10
        ), logResult.exitCode == 0 {
            let subjects = logResult.stdoutText
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !subjects.isEmpty {
                sections.append((["Recent commit subjects from this repository:"] + subjects).joined(separator: "\n"))
            }
        }

        let agentsInstructions = readBoundedRootFile(repoRoot: repoRoot, filename: "AGENTS.md")
        if !agentsInstructions.isEmpty {
            sections.append("Local AGENTS.md:\n\(agentsInstructions)")
        }

        if includeClaudeMd {
            let claudeInstructions = readBoundedRootFile(repoRoot: repoRoot, filename: "CLAUDE.md")
            // CLAUDE.md is often a symlink or copy of AGENTS.md; skip duplicates.
            if !claudeInstructions.isEmpty && claudeInstructions != agentsInstructions {
                sections.append("Local CLAUDE.md:\n\(claudeInstructions)")
            }
        }

        return sections.joined(separator: "\n\n")
    }

    // MARK: - Safe Commit Execution

    public static func commit(
        in workingDirectory: String,
        subject: String,
        body: String,
        filePaths: [String]? = nil,
        expectedBranch: String? = nil,
        onHookOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> GitCommitExecutionResult {
        guard let repoRoot = await repositoryRoot(in: workingDirectory) else {
            throw GitWorkflowError(.notAGitRepository, "Not inside a Git repository: \(workingDirectory)")
        }
        let physicalRoot = URL(fileURLWithPath: repoRoot).resolvingSymlinksInPath().path

        try await requireExpectedBranch(expectedBranch, in: physicalRoot, context: "Nothing was committed.")

        let selectedPaths = normalizedFilePaths(filePaths)
        let snapshot = try await snapshotRealIndex(in: physicalRoot)
        defer { snapshot.cleanup() }

        do {
            try await stageChanges(in: physicalRoot, filePaths: selectedPaths, scratchEnv: nil)

            let hasStaged: Bool
            if let selectedPaths {
                let pathspec = buildPathspecSelection(selectedPaths)
                let dryRun = try await GitProcessRunner.runGit(
                    ["commit", "--dry-run", "--short", "--untracked-files=no", "--only"] + pathspec.args,
                    workingDirectory: physicalRoot,
                    stdinData: pathspec.stdinData,
                    timeoutSeconds: 15
                )
                if dryRun.exitCode == 0 {
                    hasStaged = true
                } else if dryRun.exitCode == 1 {
                    hasStaged = false
                } else {
                    throw GitWorkflowError(.commandFailed, gitErrorMessage(dryRun, fallback: "Failed to verify staged selection."))
                }
            } else {
                let diffCheck = try await GitProcessRunner.runGit(
                    ["-c", "diff.relative=false", "diff", "--no-ext-diff", "--no-textconv", "--cached", "--quiet"],
                    workingDirectory: physicalRoot,
                    timeoutSeconds: 15
                )
                hasStaged = diffCheck.exitCode != 0
            }

            if !hasStaged {
                if !(await hasMergeHead(in: physicalRoot)) {
                    throw GitWorkflowError(.nothingToCommit, "Staging found no changes to commit.")
                }
            }

            // Re-check branch right before commit in case another process switched branches during staging.
            try await requireExpectedBranch(expectedBranch, in: physicalRoot, context: "Nothing was committed.")

            var commitArgs: [String] = []
            if selectedPaths != nil {
                commitArgs.append(contentsOf: ["-c", "core.abbrev=no"])
            }
            commitArgs.append(contentsOf: ["commit", "-m", subject])
            let trimmedBody = trimLeadingBlankLinesAndTrailingWhitespace(body)
            if !trimmedBody.isEmpty {
                commitArgs.append(contentsOf: ["-m", trimmedBody])
            }

            var pathspecSelection: PathspecSelection?
            if let selectedPaths {
                let selection = buildPathspecSelection(selectedPaths)
                pathspecSelection = selection
                commitArgs.append("--only")
                commitArgs.append(contentsOf: selection.args)
            }

            let hookOutputHandler: (@Sendable (String) -> Void)? = onHookOutput.map { callback in
                { @Sendable rawLine in
                    let cleaned = GitProcessRunner.stripANSIControlSequences(rawLine)
                    if !cleaned.isEmpty {
                        callback(cleaned)
                    }
                }
            }
            let commitResult = try await GitProcessRunner.runGit(
                commitArgs,
                workingDirectory: physicalRoot,
                stdinData: pathspecSelection?.stdinData,
                timeoutSeconds: commitTimeoutSeconds,
                onOutputLine: hookOutputHandler
            )
            guard commitResult.exitCode == 0 else {
                throw GitWorkflowError(.commandFailed, gitErrorMessage(commitResult, fallback: "git commit failed."))
            }

            let headResult = try await GitProcessRunner.runGit(
                ["rev-parse", "--verify", "HEAD"],
                workingDirectory: physicalRoot,
                timeoutSeconds: 10
            )
            let commitSha = headResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)

            var indexSyncFailed = false
            if let pathspecSelection {
                // Sync selected paths in the real index back to HEAD while keeping excluded files' staged entries intact.
                let syncResult = try? await GitProcessRunner.runGit(
                    ["reset", "--quiet", "HEAD"] + pathspecSelection.args,
                    workingDirectory: physicalRoot,
                    stdinData: pathspecSelection.stdinData,
                    timeoutSeconds: 15
                )
                if syncResult?.exitCode != 0 {
                    indexSyncFailed = true
                }
            }

            return GitCommitExecutionResult(commitSha: commitSha, indexSyncFailed: indexSyncFailed)
        } catch {
            snapshot.restoreBestEffort()
            throw error
        }
    }

    // MARK: - Feature Branch & Push

    public static func listLocalBranchNames(in workingDirectory: String) async throws -> [String] {
        let result = try await GitProcessRunner.runGit(
            ["for-each-ref", "--format=%(refname:short)", "refs/heads"],
            workingDirectory: workingDirectory,
            timeoutSeconds: 10
        )
        guard result.exitCode == 0 else { return [] }
        return result.stdoutText
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public static func sanitizeFeatureBranchName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Strip conventional commit prefix if caller passed a commit subject as fallback.
        let withoutPrefix: String
        if let range = lower.range(of: #"^[a-z]+(?:\([^)]*\))?!?:\s*"#, options: .regularExpression) {
            withoutPrefix = String(lower[range.upperBound...])
        } else {
            withoutPrefix = lower
        }

        var slug = ""
        var previousWasDash = false
        for scalar in withoutPrefix.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "/" || scalar == "_" {
                slug.unicodeScalars.append(scalar)
                previousWasDash = false
            } else if !previousWasDash && !slug.isEmpty {
                slug.append("-")
                previousWasDash = true
            }
        }
        // Clean slashes and leading/trailing punctuation.
        let cleaned = slug
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-._")) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .joined(separator: "/")
            .replacingOccurrences(of: ".lock", with: "")

        let bounded = String(cleaned.prefix(64)).trimmingCharacters(in: CharacterSet(charactersIn: "-./"))
        return bounded.isEmpty ? "update-changes" : bounded
    }

    public static func resolveUniqueBranchName(preferred: String, existing: [String]) -> String {
        let base = sanitizeFeatureBranchName(preferred)
        let existingSet = Set(existing)
        if !existingSet.contains(base) {
            return base
        }
        var suffix = 2
        while existingSet.contains("\(base)-\(suffix)") {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }

    public static func createAndSwitchFeatureBranch(
        in workingDirectory: String,
        preferredName: String,
        expectedStartBranch: String?,
        expectedStartCommit: String?
    ) async throws -> String {
        guard let repoRoot = await repositoryRoot(in: workingDirectory) else {
            throw GitWorkflowError(.notAGitRepository, "Not inside a Git repository: \(workingDirectory)")
        }

        let current = try await currentBranch(in: repoRoot)
        let currentCommit = await resolveCommitSha("HEAD", in: repoRoot)
        if current != expectedStartBranch || currentCommit != expectedStartCommit {
            throw GitWorkflowError(
                .branchMismatch,
                "\(expectedStartBranch ?? "The starting commit") is no longer checked out at \(repoRoot). Nothing was changed."
            )
        }

        let existing = try await listLocalBranchNames(in: repoRoot)
        let resolvedName = resolveUniqueBranchName(preferred: preferredName, existing: existing)

        let args: [String]
        if let startPoint = expectedStartCommit {
            args = ["checkout", "-b", resolvedName, startPoint]
        } else {
            // Unborn repository (no commits yet): create orphan branch.
            args = ["checkout", "-b", resolvedName]
        }

        let result = try await GitProcessRunner.runGit(
            args,
            workingDirectory: repoRoot,
            timeoutSeconds: 20
        )
        guard result.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(result, fallback: "Failed to create branch '\(resolvedName)'."))
        }
        return resolvedName
    }

    public static func pushCurrentBranch(
        in workingDirectory: String,
        expectedBranch: String? = nil,
        onOutputLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> GitPushStepResult {
        guard let repoRoot = await repositoryRoot(in: workingDirectory) else {
            throw GitWorkflowError(.notAGitRepository, "Not inside a Git repository: \(workingDirectory)")
        }

        try await requireExpectedBranch(expectedBranch, in: repoRoot, context: "Nothing was pushed.")

        guard let branch = try await currentBranch(in: repoRoot) else {
            throw GitWorkflowError(.detachedHead, "Cannot push from detached HEAD.")
        }

        let status = try await readStatus(in: repoRoot, includeRemotePRLookup: false)
        let remoteName: String
        let pushArgs: [String]
        if let upstream = status.upstreamRef, let slashIdx = upstream.firstIndex(of: "/") {
            remoteName = String(upstream[..<slashIdx])
            let upstreamBranch = String(upstream[upstream.index(after: slashIdx)...])
            if upstreamBranch == branch {
                pushArgs = ["push", remoteName, "refs/heads/\(branch):refs/heads/\(upstreamBranch)"]
            } else {
                pushArgs = ["push", "-u", remoteName, "refs/heads/\(branch):refs/heads/\(branch)"]
            }
        } else {
            guard let primaryRemote = await resolvePrimaryRemoteName(in: repoRoot) else {
                throw GitWorkflowError(.commandFailed, "No Git remote configured to push branch '\(branch)'.")
            }
            remoteName = primaryRemote
            pushArgs = ["push", "-u", remoteName, "refs/heads/\(branch):refs/heads/\(branch)"]
        }

        let pushOutputHandler: (@Sendable (String) -> Void)? = onOutputLine.map { callback in
            { @Sendable rawLine in
                let cleaned = GitProcessRunner.stripANSIControlSequences(rawLine)
                if !cleaned.isEmpty { callback(cleaned) }
            }
        }
        let result = try await GitProcessRunner.runGit(
            pushArgs,
            workingDirectory: repoRoot,
            timeoutSeconds: 180,
            onOutputLine: pushOutputHandler
        )
        guard result.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(result, fallback: "git push failed."))
        }

        return GitPushStepResult(
            status: .pushed,
            remoteName: remoteName,
            branchName: branch,
            upstreamRef: "\(remoteName)/\(branch)"
        )
    }

    // MARK: - Range Context (for PR Generation)

    public static func resolvePrimaryRemoteName(in workingDirectory: String) async -> String? {
        guard let result = try? await GitProcessRunner.runGit(
            ["remote"],
            workingDirectory: workingDirectory,
            timeoutSeconds: 10
        ), result.exitCode == 0 else {
            return nil
        }
        let remotes = result.stdoutText
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if remotes.contains("origin") { return "origin" }
        return remotes.first
    }

    public static func resolveDefaultBranchName(
        in workingDirectory: String,
        remoteName: String? = nil
    ) async -> String? {
        let remote: String?
        if let remoteName {
            remote = remoteName
        } else {
            remote = await resolvePrimaryRemoteName(in: workingDirectory)
        }
        if let remote,
           let sym = try? await GitProcessRunner.runGit(
               ["symbolic-ref", "--quiet", "--short", "refs/remotes/\(remote)/HEAD"],
               workingDirectory: workingDirectory,
               timeoutSeconds: 10
           ),
           sym.exitCode == 0 {
            let value = sym.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("\(remote)/") {
                return String(value.dropFirst(remote.count + 1))
            }
            if !value.isEmpty { return value }
        }

        for candidate in ["main", "master"] {
            if let remote, await resolveCommitSha("refs/remotes/\(remote)/\(candidate)", in: workingDirectory) != nil {
                return candidate
            }
            if await resolveCommitSha("refs/heads/\(candidate)", in: workingDirectory) != nil {
                return candidate
            }
        }
        return nil
    }

    public static func resolveBaseRangeRef(
        in workingDirectory: String,
        baseBranch: String
    ) async -> String {
        if let remote = await resolvePrimaryRemoteName(in: workingDirectory),
           let remoteSha = await resolveCommitSha("refs/remotes/\(remote)/\(baseBranch)", in: workingDirectory) {
            return remoteSha
        }
        if let localSha = await resolveCommitSha("refs/heads/\(baseBranch)", in: workingDirectory) {
            return localSha
        }
        return baseBranch
    }

    public static func readRangeContext(
        in workingDirectory: String,
        baseRef: String
    ) async throws -> GitRangeContext {
        let commitRange = "\(baseRef)..HEAD"
        let diffRange = "\(baseRef)...HEAD"

        async let logTask = GitProcessRunner.runGit(
            ["log", "--oneline", "--no-color", "--no-decorate", "--no-show-signature", "--end-of-options", commitRange],
            workingDirectory: workingDirectory,
            timeoutSeconds: 20,
            maxStdoutBytes: rangeCommitSummaryMaxBytes,
            appendTruncationMarker: true
        )
        async let statTask = GitProcessRunner.runGit(
            ["-c", "diff.relative=false", "diff", "--stat", "--no-color", "--end-of-options", diffRange],
            workingDirectory: workingDirectory,
            timeoutSeconds: 20,
            maxStdoutBytes: rangeDiffSummaryMaxBytes,
            appendTruncationMarker: true
        )
        async let patchTask = GitProcessRunner.runGit(
            [
                "-c", "diff.relative=false",
                "diff", "--no-color", "--no-ext-diff", "--no-textconv",
                "--patch", "--minimal", "--end-of-options", diffRange,
            ],
            workingDirectory: workingDirectory,
            timeoutSeconds: 30,
            maxStdoutBytes: rangeDiffPatchMaxBytes,
            appendTruncationMarker: true
        )

        let (logResult, statResult, patchResult) = try await (logTask, statTask, patchTask)
        guard logResult.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(logResult, fallback: "Failed to read branch commits."))
        }
        guard statResult.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(statResult, fallback: "Failed to read branch diff stat."))
        }
        guard patchResult.exitCode == 0 else {
            throw GitWorkflowError(.commandFailed, gitErrorMessage(patchResult, fallback: "Failed to read branch diff patch."))
        }

        return GitRangeContext(
            commitSummary: logResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines),
            diffSummary: statResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines),
            diffPatch: GitProcessRunner.collapseBinaryFormatPatches(patchResult.stdoutText)
        )
    }

    // MARK: - Internal Staging, Conflict Checks & Index Snapshot

    private struct PathspecSelection {
        let args: [String]
        let stdinData: Data
    }

    private static func normalizedFilePaths(_ filePaths: [String]?) -> [String]? {
        guard let filePaths else { return nil }
        let cleaned = Array(Set(filePaths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func buildPathspecSelection(_ filePaths: [String]) -> PathspecSelection {
        var data = Data()
        for path in filePaths {
            data.append(contentsOf: ":(top,literal)\(path)".utf8)
            data.append(0)
        }
        return PathspecSelection(
            args: ["--pathspec-from-file=-", "--pathspec-file-nul"],
            stdinData: data
        )
    }

    private static func stageChanges(
        in repoRoot: String,
        filePaths: [String]?,
        scratchEnv: [String: String]?
    ) async throws {
        let extraEnv = scratchEnv ?? [:]
        let splitConfig = scratchEnv != nil
            ? ["-c", "core.splitIndex=false", "-c", "splitIndex.sharedIndexExpire=never"]
            : []

        if let selected = normalizedFilePaths(filePaths) {
            let selection = buildPathspecSelection(selected)
            if scratchEnv != nil {
                let hasHead = (await resolveCommitSha("HEAD", in: repoRoot)) != nil
                let readTreeResult = try await GitProcessRunner.runGit(
                    splitConfig + ["read-tree", hasHead ? "HEAD" : "--empty"],
                    workingDirectory: repoRoot,
                    extraEnvironment: extraEnv,
                    timeoutSeconds: 15
                )
                guard readTreeResult.exitCode == 0 else {
                    throw GitWorkflowError(.commandFailed, gitErrorMessage(readTreeResult, fallback: "Failed to prepare partial commit tree."))
                }
            } else {
                if let op = await detectInProgressOperation(in: repoRoot) {
                    throw GitWorkflowError(
                        .inProgressOperation,
                        "Cannot commit selected files during a \(op.displayName). Commit all files to finish the \(op.displayName)."
                    )
                }
                // Restore index entry for already-staged deletions so `git add -A` stages the exact selection.
                _ = try await GitProcessRunner.runGit(
                    ["reset", "--quiet"] + selection.args,
                    workingDirectory: repoRoot,
                    stdinData: selection.stdinData,
                    timeoutSeconds: 15
                )
            }

            let addResult = try await GitProcessRunner.runGit(
                splitConfig + ["add", "-A"] + selection.args,
                workingDirectory: repoRoot,
                extraEnvironment: extraEnv,
                stdinData: selection.stdinData,
                timeoutSeconds: 30
            )
            guard addResult.exitCode == 0 else {
                throw GitWorkflowError(.commandFailed, gitErrorMessage(addResult, fallback: "Failed to stage selected files."))
            }
        } else {
            // `git add -A` marks unmerged paths as resolved, so refuse while real conflict markers remain.
            try await rejectUnresolvedMergeConflicts(in: repoRoot, extraEnvironment: extraEnv)

            let addAllResult = try await GitProcessRunner.runGit(
                splitConfig + ["add", "-A"],
                workingDirectory: repoRoot,
                extraEnvironment: extraEnv,
                timeoutSeconds: 30
            )
            guard addAllResult.exitCode == 0 else {
                throw GitWorkflowError(.commandFailed, gitErrorMessage(addAllResult, fallback: "Failed to stage working tree changes."))
            }
        }
    }

    private static func rejectUnresolvedMergeConflicts(
        in repoRoot: String,
        extraEnvironment: [String: String]
    ) async throws {
        let unmergedResult = try await GitProcessRunner.runGit(
            ["-c", "diff.relative=false", "diff", "--name-only", "--diff-filter=U", "-z"],
            workingDirectory: repoRoot,
            extraEnvironment: extraEnvironment,
            timeoutSeconds: 15
        )
        guard unmergedResult.exitCode == 0 else { return }
        let unmergedPaths = splitNullTerminatedRecords(unmergedResult.stdoutData).filter { !$0.isEmpty }
        guard !unmergedPaths.isEmpty else { return }

        let checkArgs = ["-c", "diff.relative=false", "diff", "--check", "--no-color", "--"]
            + unmergedPaths.map { ":(top,literal)\($0)" }
        let checkResult = try await GitProcessRunner.runGit(
            checkArgs,
            workingDirectory: repoRoot,
            extraEnvironment: extraEnvironment,
            timeoutSeconds: 15
        )
        let reports = checkResult.stdoutText.split(separator: "\n").map(String.init)
        var conflictedFiles: [String] = []

        for file in unmergedPaths {
            var markerLineIndices = Set<Int>()
            let prefix = "\(file):"
            for line in reports where line.hasPrefix(prefix) {
                let remainder = String(line.dropFirst(prefix.count))
                if let range = remainder.range(of: #"^(\d+): leftover conflict marker$"#, options: .regularExpression),
                   let colonIdx = remainder[range].firstIndex(of: ":"),
                   let lineNo = Int(remainder[..<colonIdx]), lineNo > 0 {
                    markerLineIndices.insert(lineNo - 1)
                }
            }
            guard !markerLineIndices.isEmpty else { continue }

            // Verify both `<` and `>` markers exist (Git also reports lone `=======`, valid in Markdown).
            let fileDiff = try await GitProcessRunner.runGit(
                [
                    "-c", "diff.relative=false",
                    "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--text",
                    emptyTreeHash, "--", ":(top,literal)\(file)",
                ],
                workingDirectory: repoRoot,
                extraEnvironment: extraEnvironment,
                timeoutSeconds: 20,
                maxStdoutBytes: 16 * 1024 * 1024
            )
            let diffLines = fileDiff.stdoutText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if let hunkIdx = diffLines.firstIndex(where: { $0.hasPrefix("@@") }) {
                let contentLines = diffLines[(hunkIdx + 1)...]
                    .filter { $0.hasPrefix("+") }
                    .map { String($0.dropFirst()) }
                let hasStart = contentLines.enumerated().contains { markerLineIndices.contains($0.offset) && $0.element.hasPrefix("<") }
                let hasEnd = contentLines.enumerated().contains { markerLineIndices.contains($0.offset) && $0.element.hasPrefix(">") }
                if hasStart && hasEnd {
                    conflictedFiles.append(file)
                }
            }
        }

        if !conflictedFiles.isEmpty {
            throw GitWorkflowError(
                .mergeConflicts,
                "Cannot commit with unresolved merge conflicts in \(conflictedFiles.joined(separator: ", ")). Resolve them, then commit."
            )
        }
    }

    private struct IndexSnapshot {
        let realIndexPath: String
        let backupPath: String?
        let tempDir: URL
        let existedOriginally: Bool

        func restoreBestEffort() {
            if existedOriginally, let backupPath, FileManager.default.fileExists(atPath: backupPath) {
                try? FileManager.default.removeItem(atPath: realIndexPath)
                try? copyIndexPreservingMtime(from: backupPath, to: realIndexPath)
            } else if !existedOriginally {
                try? FileManager.default.removeItem(atPath: realIndexPath)
            }
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private static func snapshotRealIndex(in repoRoot: String) async throws -> IndexSnapshot {
        let indexPathRes = try await GitProcessRunner.runGit(
            ["rev-parse", "--git-path", "index"],
            workingDirectory: repoRoot,
            timeoutSeconds: 10
        )
        let realIndexPath = resolveGitRelativePath(indexPathRes.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines), base: repoRoot)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-index-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: realIndexPath) {
            let backupPath = tempDir.appendingPathComponent("index.bak").path
            try copyIndexPreservingMtime(from: realIndexPath, to: backupPath)
            return IndexSnapshot(realIndexPath: realIndexPath, backupPath: backupPath, tempDir: tempDir, existedOriginally: true)
        }
        return IndexSnapshot(realIndexPath: realIndexPath, backupPath: nil, tempDir: tempDir, existedOriginally: false)
    }

    private static func copyIndexPreservingMtime(from source: String, to destination: String) throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: source)
        try FileManager.default.copyItem(atPath: source, toPath: destination)
        if let modDate = attrs?[.modificationDate] as? Date {
            try? FileManager.default.setAttributes([.modificationDate: modDate], ofItemAtPath: destination)
        }
    }

    private static func requireExpectedBranch(
        _ expectedBranch: String?,
        in repoRoot: String,
        context: String
    ) async throws {
        guard let expectedBranch else { return }
        let current = try await currentBranch(in: repoRoot)
        if current != expectedBranch {
            throw GitWorkflowError(
                .branchMismatch,
                "\(expectedBranch) is no longer checked out at \(repoRoot). \(context)"
            )
        }
    }

    private static func hasMergeHead(in repoRoot: String) async -> Bool {
        guard let res = try? await GitProcessRunner.runGit(
            ["rev-parse", "--git-path", "MERGE_HEAD"],
            workingDirectory: repoRoot,
            timeoutSeconds: 10
        ), res.exitCode == 0 else {
            return false
        }
        let path = resolveGitRelativePath(res.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines), base: repoRoot)
        return FileManager.default.fileExists(atPath: path)
    }

    private static func detectInProgressOperation(in repoRoot: String) async -> GitInProgressOperation? {
        let candidates: [(head: String, op: GitInProgressOperation)] = [
            ("MERGE_HEAD", .merge),
            ("CHERRY_PICK_HEAD", .cherryPick),
            ("REVERT_HEAD", .revert),
            ("sequencer", .sequencer),
        ]
        let args = ["rev-parse"] + candidates.flatMap { ["--git-path", $0.head] }
        guard let res = try? await GitProcessRunner.runGit(
            args,
            workingDirectory: repoRoot,
            timeoutSeconds: 10
        ), res.exitCode == 0 else {
            return nil
        }
        let paths = res.stdoutText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for (index, candidate) in candidates.enumerated() where index < paths.count {
            let fullPath = resolveGitRelativePath(paths[index], base: repoRoot)
            if FileManager.default.fileExists(atPath: fullPath) {
                return candidate.op
            }
        }
        return nil
    }

    // MARK: - Porcelain & Numstat Parsing Helpers

    private struct ParsedPorcelainEntry {
        let path: String
        let previousPath: String?
        let kind: AgentTurnFileChangeKind
        let isStaged: Bool
        let isUnstaged: Bool
        let isUntracked: Bool
        let isUnmerged: Bool
    }

    private struct FileNumstat {
        let added: Int
        let removed: Int
        let isBinary: Bool
    }

    private static func parseOrdinaryEntry(_ record: String) -> ParsedPorcelainEntry? {
        // Format: 1 XY sub mH mI mW hH hI path (8 space-separated fields before path)
        guard let pathStart = nthSpaceSeparatedFieldStart(in: record, fieldIndex: 8) else { return nil }
        let xyStart = record.index(record.startIndex, offsetBy: 2)
        let xyEnd = record.index(xyStart, offsetBy: 2)
        let xy = String(record[xyStart..<xyEnd])
        let x = xy.first ?? "."
        let y = xy.last ?? "."
        let path = String(record[pathStart...])
        return ParsedPorcelainEntry(
            path: path,
            previousPath: nil,
            kind: classifyKind(x: x, y: y),
            isStaged: x != ".",
            isUnstaged: y != ".",
            isUntracked: false,
            isUnmerged: false
        )
    }

    private static func parseRenameEntry(_ record: String, origPath: String?) -> ParsedPorcelainEntry? {
        // Format: 2 XY sub mH mI mW hH hI Xscore path (9 space-separated fields before path)
        guard let pathStart = nthSpaceSeparatedFieldStart(in: record, fieldIndex: 9) else { return nil }
        let xyStart = record.index(record.startIndex, offsetBy: 2)
        let xyEnd = record.index(xyStart, offsetBy: 2)
        let xy = String(record[xyStart..<xyEnd])
        let x = xy.first ?? "."
        let y = xy.last ?? "."
        let path = String(record[pathStart...])
        return ParsedPorcelainEntry(
            path: path,
            previousPath: origPath,
            kind: .renamed,
            isStaged: x != ".",
            isUnstaged: y != ".",
            isUntracked: false,
            isUnmerged: false
        )
    }

    private static func parseUnmergedEntry(_ record: String) -> ParsedPorcelainEntry? {
        // Format: u XY sub m1 m2 m3 mW h1 h2 h3 path (10 space-separated fields before path)
        guard let pathStart = nthSpaceSeparatedFieldStart(in: record, fieldIndex: 10) else { return nil }
        let path = String(record[pathStart...])
        return ParsedPorcelainEntry(
            path: path,
            previousPath: nil,
            kind: .modified,
            isStaged: false,
            isUnstaged: true,
            isUntracked: false,
            isUnmerged: true
        )
    }

    private static func nthSpaceSeparatedFieldStart(in text: String, fieldIndex: Int) -> String.Index? {
        var spacesSeen = 0
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == " " {
                spacesSeen += 1
                let next = text.index(after: idx)
                if spacesSeen == fieldIndex {
                    return next < text.endIndex ? next : nil
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func classifyKind(x: Character, y: Character) -> AgentTurnFileChangeKind {
        if x == "R" || y == "R" || x == "C" || y == "C" { return .renamed }
        if x == "D" || y == "D" { return .deleted }
        if x == "A" || y == "A" { return .added }
        return .modified
    }

    private static func readWorkingTreeNumstat(in repoRoot: String, isUnbornHead: Bool) async -> [String: FileNumstat] {
        var result: [String: FileNumstat] = [:]
        if !isUnbornHead {
            if let diff = try? await GitProcessRunner.runGit(
                ["-c", "diff.relative=false", "diff", "--numstat", "-M", "-z", "HEAD"],
                workingDirectory: repoRoot,
                timeoutSeconds: 15
            ), diff.exitCode == 0 {
                result = parseNumstatZ(diff.stdoutData)
            }
        } else {
            if let staged = try? await GitProcessRunner.runGit(
                ["-c", "diff.relative=false", "diff", "--cached", "--numstat", "-M", "-z"],
                workingDirectory: repoRoot,
                timeoutSeconds: 15
            ), staged.exitCode == 0 {
                result = parseNumstatZ(staged.stdoutData)
            }
        }
        return result
    }

    private static func parseNumstatZ(_ data: Data) -> [String: FileNumstat] {
        let records = splitNullTerminatedRecords(data)
        var map: [String: FileNumstat] = [:]
        var idx = 0
        while idx < records.count {
            let record = records[idx]
            idx += 1
            if record.isEmpty { continue }
            let parts = record.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let addRaw = parts[0]
            let remRaw = parts[1]
            let pathPart = String(parts[2])
            let isBinary = addRaw == "-" || remRaw == "-"
            let added = Int(addRaw) ?? 0
            let removed = Int(remRaw) ?? 0

            let finalPath: String
            if pathPart.isEmpty {
                // Rename entry: empty path followed by origPath\0newPath\0
                guard idx + 1 < records.count else { break }
                finalPath = records[idx + 1]
                idx += 2
            } else {
                finalPath = pathPart
            }
            if !finalPath.isEmpty {
                map[finalPath] = FileNumstat(added: added, removed: removed, isBinary: isBinary)
            }
        }
        return map
    }

    private static func countUntrackedFileLines(repoRoot: String, relativePath: String) -> (lines: Int, isBinary: Bool) {
        let fullPath = URL(fileURLWithPath: repoRoot).appendingPathComponent(relativePath).path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fullPath),
              let size = attrs[.size] as? NSNumber else {
            return (0, false)
        }
        if size.intValue == 0 { return (0, false) }
        if size.intValue > 2 * 1024 * 1024 { return (0, true) }
        guard let data = FileManager.default.contents(atPath: fullPath) else { return (0, false) }
        if data.prefix(8192).contains(0) {
            return (0, true)
        }
        var newlineCount = 0
        for byte in data where byte == 0x0A {
            newlineCount += 1
        }
        let lines = data.last == 0x0A ? newlineCount : newlineCount + 1
        return (lines, false)
    }

    private static func readBoundedRootFile(repoRoot: String, filename: String) -> String {
        let path = URL(fileURLWithPath: repoRoot).appendingPathComponent(filename).path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular || fileType == .typeSymbolicLink,
              let size = attrs[.size] as? NSNumber,
              size.intValue <= repositoryInstructionMaxBytes,
              let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func buildPrivateObjectDirectoryEnv(
        tempObjectsPath: String,
        realObjectsPath: String,
        countObjectsOutput: String
    ) -> [String: String] {
        var alternates: [String] = [realObjectsPath]
        for line in countObjectsOutput.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("alternate: ") {
                let alt = String(trimmed.dropFirst("alternate: ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !alt.isEmpty && !alternates.contains(alt) {
                    alternates.append(alt)
                }
            }
        }
        return [
            "GIT_OBJECT_DIRECTORY": tempObjectsPath,
            "GIT_ALTERNATE_OBJECT_DIRECTORIES": alternates.joined(separator: ":"),
        ]
    }

    private static func resolveGitRelativePath(_ rawPath: String, base: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
        return URL(fileURLWithPath: base)
            .appendingPathComponent(trimmed)
            .standardizedFileURL
            .path
    }

    private static func splitNullTerminatedRecords(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        var records: [String] = []
        var start = data.startIndex
        for idx in data.indices where data[idx] == 0 {
            let slice = data[start..<idx]
            records.append(String(data: Data(slice), encoding: .utf8) ?? String(decoding: slice, as: UTF8.self))
            start = data.index(after: idx)
        }
        if start < data.endIndex {
            let slice = data[start..<data.endIndex]
            records.append(String(data: Data(slice), encoding: .utf8) ?? String(decoding: slice, as: UTF8.self))
        }
        return records
    }

    private static func trimLeadingBlankLinesAndTrailingWhitespace(_ raw: String) -> String {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        var startIdx = 0
        while startIdx < lines.count && lines[startIdx].trimmingCharacters(in: .whitespaces).isEmpty {
            startIdx += 1
        }
        guard startIdx < lines.count else { return "" }
        let joined = lines[startIdx...].joined(separator: "\n")
        return joined.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
    }

    private static func gitErrorMessage(_ result: SubprocessExecutionResult, fallback: String) -> String {
        let stderr = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderr.isEmpty { return stderr }
        let stdout = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdout.isEmpty { return stdout }
        return fallback
    }
}
