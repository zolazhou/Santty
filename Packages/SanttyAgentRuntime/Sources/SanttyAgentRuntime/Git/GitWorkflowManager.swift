import Foundation

/// High-level Git stacked-action orchestrator (`branch → commit → push → pr`) running inside `santtyd`
/// or `InProcessAgentSessionService`. Coordinates `GitVcsEngine`, `CLITextGenerationRunner`,
/// `GitChangeRequestProvider`, and `AgentThreadStore` (for PR thread context & attribution metadata).
public actor GitWorkflowManager {
    private static let prThreadContextBudgetBytes = 16_000
    private static let gitManagerStagedSummaryCapChars = 8_000
    private static let gitManagerStagedPatchCapChars = 50_000
    private static let gitManagerPRCommitSummaryCapChars = 20_000
    private static let gitManagerPRDiffSummaryCapChars = 20_000
    private static let gitManagerPRDiffPatchCapChars = 60_000

    private let threadStore: AgentThreadStore?
    private let textGenerator: CLITextGenerationRunner
    private let changeRequestCLIOverridePath: String?
    private var activeTasks: [String: Task<GitStackedActionResult, Error>] = [:]

    public init(
        threadStore: AgentThreadStore? = nil,
        textGenerator: CLITextGenerationRunner = CLITextGenerationRunner(),
        changeRequestCLIOverridePath: String? = nil
    ) {
        self.threadStore = threadStore
        self.textGenerator = textGenerator
        self.changeRequestCLIOverridePath = changeRequestCLIOverridePath
    }

    // MARK: - Status

    public func status(
        workingDirectory: String,
        includeRemotePRLookup: Bool = false
    ) async throws -> GitWorkingTreeStatus {
        try await GitVcsEngine.readStatus(
            in: workingDirectory,
            includeRemotePRLookup: includeRemotePRLookup
        )
    }

    // MARK: - Commit Suggestion (Preview & Edit)

    private struct GeneratedCommitPayload: Decodable, Sendable {
        let subject: String
        let body: String
        let branch: String?
    }

    private struct GeneratedPRPayload: Decodable, Sendable {
        let title: String
        let body: String
    }

    public func generateCommitSuggestion(
        _ request: GitGenerateCommitRequest
    ) async throws -> GitCommitSuggestion {
        let branch = try await GitVcsEngine.currentBranch(in: request.workingDirectory)
        guard let context = try await GitVcsEngine.prepareCommitContext(
            in: request.workingDirectory,
            filePaths: request.filePaths,
            includePatch: true
        ) else {
            throw GitWorkflowError(.nothingToCommit, "No changes available to generate a commit message.")
        }

        let driver = try textGenerator.resolveDriver(
            settings: request.settings,
            preferredProviderID: request.preferredProviderID
        )
        let policy = await resolvePolicy(
            in: request.workingDirectory,
            settings: request.settings,
            includeClaudeMd: driver.isClaude
        )
        let promptPayload = GitWritingPrompts.buildCommitMessagePrompt(
            branch: branch,
            stagedSummary: limitContext(context.stagedSummary, maxChars: Self.gitManagerStagedSummaryCapChars),
            stagedPatch: limitContext(context.stagedPatch, maxChars: Self.gitManagerStagedPatchCapChars),
            includeBranch: request.includeBranch,
            policy: policy
        )

        let generated = try await textGenerator.generate(
            GeneratedCommitPayload.self,
            payload: promptPayload,
            workingDirectory: request.workingDirectory,
            driver: driver,
            modelOverride: request.settings.modelOverride
        )

        let subject = GitWritingPrompts.sanitizeCommitSubject(
            generated.value.subject,
            conventionalCommits: policy.mode == .conventionalCommits
        )
        let body = generated.value.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let branchFragment: String? = request.includeBranch
            ? GitVcsEngine.sanitizeFeatureBranchName(
                (generated.value.branch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? (generated.value.branch ?? subject)
                    : subject
            )
            : nil

        return GitCommitSuggestion(
            subject: subject,
            body: body,
            branch: branchFragment,
            commitMessage: GitWritingPrompts.formatCommitMessage(subject: subject, body: body),
            writerUsed: generated.writerUsed
        )
    }

    // MARK: - Stacked Action Execution & Cancellation

    public func cancelAction(actionID: String) {
        activeTasks[actionID]?.cancel()
    }

    public func runStackedAction(
        _ request: GitRunStackedActionRequest,
        onProgress: (@Sendable (GitActionProgressEvent) -> Void)? = nil
    ) async throws -> GitStackedActionResult {
        let task = Task<GitStackedActionResult, Error> {
            try await executeStackedAction(request, onProgress: onProgress)
        }
        activeTasks[request.actionID] = task
        defer { activeTasks.removeValue(forKey: request.actionID) }
        return try await task.value
    }

    private func executeStackedAction(
        _ request: GitRunStackedActionRequest,
        onProgress: (@Sendable (GitActionProgressEvent) -> Void)?
    ) async throws -> GitStackedActionResult {
        @Sendable func emit(_ event: GitActionProgressEvent) {
            onProgress?(event)
        }

        let initialStatus = try await GitVcsEngine.readStatus(
            in: request.workingDirectory,
            includeRemotePRLookup: false
        )
        guard initialStatus.isGitRepository, let repoRoot = initialStatus.repoRoot else {
            throw GitWorkflowError(.notAGitRepository, "Directory is not a Git repository.")
        }

        let wantsPush = request.action.includesPush
        let wantsPR = request.action.includesPR

        var phases: [GitActionPhase] = []
        if request.featureBranch { phases.append(.branch) }
        phases.append(.commit)
        if wantsPush { phases.append(.push) }
        if wantsPR { phases.append(.pr) }

        emit(
            GitActionProgressEvent(
                actionID: request.actionID,
                workingDirectory: repoRoot,
                action: request.action,
                kind: .actionStarted,
                phases: phases
            )
        )

        var currentPhase: GitActionPhase?
        var createdBranchName: String?

        do {
            if !request.featureBranch && wantsPush && initialStatus.branch == nil {
                throw GitWorkflowError(.detachedHead, "Cannot push from detached HEAD. Enable 'Create new feature branch' or check out a branch first.")
            }
            if !request.featureBranch && wantsPR && initialStatus.branch == nil {
                throw GitWorkflowError(.detachedHead, "Cannot create a pull request from detached HEAD.")
            }
            if let expectedBranch = request.expectedBranch, initialStatus.branch != expectedBranch {
                throw GitWorkflowError(
                    .branchMismatch,
                    "\(expectedBranch) is no longer checked out at \(repoRoot). Nothing was changed."
                )
            }

            // Pre-flight PR base check when not creating a feature branch so we don't commit & push onto base.
            let hostKind = initialStatus.hostKind
            if wantsPR && !request.featureBranch,
               let branch = initialStatus.branch,
               let defaultBranch = initialStatus.defaultBranch,
               branch == defaultBranch {
                let existing = hostKind != nil
                    ? await GitChangeRequestProvider.findOpenChangeRequest(
                        in: repoRoot,
                        hostKind: hostKind!,
                        headBranch: branch,
                        baseBranch: defaultBranch,
                        cliOverridePath: changeRequestCLIOverridePath
                    )
                    : nil
                if existing == nil {
                    let label = hostKind?.singularLabel ?? "pull request"
                    throw GitWorkflowError(
                        .headIsBase,
                        "\(defaultBranch) is the base branch. Check out a feature branch or enable 'Create new feature branch' to create a \(label)."
                    )
                }
            }

            var branchStep = GitBranchStepResult(status: .skippedNotRequested)
            var resolvedSuggestion: GitCommitSuggestion?
            let customCommit = GitWritingPrompts.parseCustomCommitMessage(request.commitMessage ?? "")
            let customBranch = request.customBranchName?.trimmingCharacters(in: .whitespacesAndNewlines)

            // Phase 1: Optional Feature Branch
            if request.featureBranch {
                currentPhase = .branch
                emit(
                    GitActionProgressEvent(
                        actionID: request.actionID,
                        workingDirectory: repoRoot,
                        action: request.action,
                        kind: .phaseStarted,
                        phase: .branch,
                        label: "Preparing feature branch..."
                    )
                )

                let startCommit = await GitVcsEngine.resolveCommitSha("HEAD", in: repoRoot)
                let preferredBranch: String
                if let customBranch, !customBranch.isEmpty {
                    preferredBranch = customBranch
                } else if let customCommit {
                    preferredBranch = GitVcsEngine.sanitizeFeatureBranchName(customCommit.subject)
                } else {
                    emit(
                        GitActionProgressEvent(
                            actionID: request.actionID,
                            workingDirectory: repoRoot,
                            action: request.action,
                            kind: .phaseStarted,
                            phase: .branch,
                            label: "Generating branch & commit message..."
                        )
                    )
                    let suggestion = try await generateCommitSuggestion(
                        GitGenerateCommitRequest(
                            workingDirectory: repoRoot,
                            filePaths: request.filePaths,
                            includeBranch: true,
                            settings: request.settings,
                            preferredProviderID: request.preferredProviderID
                        )
                    )
                    resolvedSuggestion = suggestion
                    preferredBranch = suggestion.branch ?? GitVcsEngine.sanitizeFeatureBranchName(suggestion.subject)
                }

                let branchName = try await GitVcsEngine.createAndSwitchFeatureBranch(
                    in: repoRoot,
                    preferredName: preferredBranch,
                    expectedStartBranch: initialStatus.branch,
                    expectedStartCommit: startCommit
                )
                createdBranchName = branchName
                branchStep = GitBranchStepResult(status: .created, name: branchName)
            }

            let activeBranch = createdBranchName ?? initialStatus.branch
            let stepExpectedBranch = request.featureBranch ? createdBranchName : request.expectedBranch

            // Phase 2: Commit
            currentPhase = .commit
            let finalSubject: String
            let finalBody: String

            if let pre = resolvedSuggestion {
                finalSubject = pre.subject
                finalBody = pre.body
            } else if let customCommit {
                finalSubject = customCommit.subject
                finalBody = customCommit.body
            } else {
                emit(
                    GitActionProgressEvent(
                        actionID: request.actionID,
                        workingDirectory: repoRoot,
                        action: request.action,
                        kind: .phaseStarted,
                        phase: .commit,
                        label: "Generating commit message..."
                    )
                )
                do {
                    let generated = try await generateCommitSuggestion(
                        GitGenerateCommitRequest(
                            workingDirectory: repoRoot,
                            filePaths: request.filePaths,
                            includeBranch: false,
                            settings: request.settings,
                            preferredProviderID: request.preferredProviderID
                        )
                    )
                    finalSubject = generated.subject
                    finalBody = generated.body
                } catch let error as GitWorkflowError where error.code == .nothingToCommit {
                    // Nothing to commit: allow commit_push / commit_push_pr to proceed if commits already exist.
                    return try await finishAfterSkippedCommit(
                        request: request,
                        repoRoot: repoRoot,
                        branchStep: branchStep,
                        activeBranch: activeBranch,
                        stepExpectedBranch: stepExpectedBranch,
                        defaultBranch: initialStatus.defaultBranch,
                        hostKind: hostKind,
                        emit: emit
                    )
                }
            }

            emit(
                GitActionProgressEvent(
                    actionID: request.actionID,
                    workingDirectory: repoRoot,
                    action: request.action,
                    kind: .phaseStarted,
                    phase: .commit,
                    label: "Committing..."
                )
            )

            let commitStep: GitCommitStepResult
            do {
                let committed = try await GitVcsEngine.commit(
                    in: repoRoot,
                    subject: finalSubject,
                    body: finalBody,
                    filePaths: request.filePaths,
                    expectedBranch: stepExpectedBranch,
                    onHookOutput: { line in
                        emit(
                            GitActionProgressEvent(
                                actionID: request.actionID,
                                workingDirectory: repoRoot,
                                action: request.action,
                                kind: .hookOutput,
                                phase: .commit,
                                outputLine: line
                            )
                        )
                    }
                )
                commitStep = GitCommitStepResult(
                    status: .created,
                    commitSha: committed.commitSha,
                    subject: finalSubject,
                    indexSyncFailed: committed.indexSyncFailed
                )
            } catch let error as GitWorkflowError where error.code == .nothingToCommit {
                commitStep = GitCommitStepResult(status: .skippedNoChanges)
            }

            // Phase 3: Push
            let pushStep: GitPushStepResult
            if wantsPush {
                currentPhase = .push
                emit(
                    GitActionProgressEvent(
                        actionID: request.actionID,
                        workingDirectory: repoRoot,
                        action: request.action,
                        kind: .phaseStarted,
                        phase: .push,
                        label: "Pushing..."
                    )
                )
                pushStep = try await GitVcsEngine.pushCurrentBranch(
                    in: repoRoot,
                    expectedBranch: stepExpectedBranch ?? activeBranch,
                    onOutputLine: { line in
                        emit(
                            GitActionProgressEvent(
                                actionID: request.actionID,
                                workingDirectory: repoRoot,
                                action: request.action,
                                kind: .hookOutput,
                                phase: .push,
                                outputLine: line
                            )
                        )
                    }
                )
            } else {
                pushStep = GitPushStepResult(status: .skippedNotRequested)
            }

            // Phase 4: Pull Request / Merge Request
            let prStep: GitPRStepResult
            if wantsPR {
                currentPhase = .pr
                prStep = try await runPRStep(
                    request: request,
                    repoRoot: repoRoot,
                    headBranch: pushStep.branchName ?? activeBranch,
                    defaultBranch: initialStatus.defaultBranch,
                    hostKind: hostKind,
                    emit: emit
                )
            } else {
                prStep = GitPRStepResult(status: .skippedNotRequested)
            }

            let summary = buildSummary(
                branch: branchStep,
                commit: commitStep,
                push: pushStep,
                pr: prStep
            )
            let result = GitStackedActionResult(
                action: request.action,
                branch: branchStep,
                commit: commitStep,
                push: pushStep,
                pr: prStep,
                summaryTitle: summary.title,
                summaryDetail: summary.detail
            )
            emit(
                GitActionProgressEvent(
                    actionID: request.actionID,
                    workingDirectory: repoRoot,
                    action: request.action,
                    kind: .actionFinished,
                    phase: currentPhase,
                    label: summary.title,
                    createdBranch: createdBranchName
                )
            )
            return result
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            emit(
                GitActionProgressEvent(
                    actionID: request.actionID,
                    workingDirectory: repoRoot,
                    action: request.action,
                    kind: .actionFailed,
                    phase: currentPhase,
                    errorMessage: message,
                    createdBranch: createdBranchName
                )
            )
            throw error
        }
    }

    private func finishAfterSkippedCommit(
        request: GitRunStackedActionRequest,
        repoRoot: String,
        branchStep: GitBranchStepResult,
        activeBranch: String?,
        stepExpectedBranch: String?,
        defaultBranch: String?,
        hostKind: GitChangeRequestHostKind?,
        emit: @Sendable (GitActionProgressEvent) -> Void
    ) async throws -> GitStackedActionResult {
        let commitStep = GitCommitStepResult(status: .skippedNoChanges)
        let pushStep: GitPushStepResult
        if request.action.includesPush {
            emit(
                GitActionProgressEvent(
                    actionID: request.actionID,
                    workingDirectory: repoRoot,
                    action: request.action,
                    kind: .phaseStarted,
                    phase: .push,
                    label: "Pushing..."
                )
            )
            pushStep = try await GitVcsEngine.pushCurrentBranch(
                in: repoRoot,
                expectedBranch: stepExpectedBranch ?? activeBranch
            )
        } else {
            pushStep = GitPushStepResult(status: .skippedNotRequested)
        }

        let prStep: GitPRStepResult
        if request.action.includesPR {
            prStep = try await runPRStep(
                request: request,
                repoRoot: repoRoot,
                headBranch: pushStep.branchName ?? activeBranch,
                defaultBranch: defaultBranch,
                hostKind: hostKind,
                emit: emit
            )
        } else {
            prStep = GitPRStepResult(status: .skippedNotRequested)
        }

        let summary = buildSummary(branch: branchStep, commit: commitStep, push: pushStep, pr: prStep)
        let result = GitStackedActionResult(
            action: request.action,
            branch: branchStep,
            commit: commitStep,
            push: pushStep,
            pr: prStep,
            summaryTitle: summary.title,
            summaryDetail: summary.detail
        )
        emit(
            GitActionProgressEvent(
                actionID: request.actionID,
                workingDirectory: repoRoot,
                action: request.action,
                kind: .actionFinished,
                label: summary.title
            )
        )
        return result
    }

    private func runPRStep(
        request: GitRunStackedActionRequest,
        repoRoot: String,
        headBranch: String?,
        defaultBranch: String?,
        hostKind: GitChangeRequestHostKind?,
        emit: @Sendable (GitActionProgressEvent) -> Void
    ) async throws -> GitPRStepResult {
        guard let headBranch else {
            throw GitWorkflowError(.detachedHead, "Cannot create a pull request from detached HEAD.")
        }
        let resolvedHost = hostKind ?? .github
        let baseBranch = defaultBranch ?? "main"
        let shortLabel = resolvedHost.shortLabel

        emit(
            GitActionProgressEvent(
                actionID: request.actionID,
                workingDirectory: repoRoot,
                action: request.action,
                kind: .phaseStarted,
                phase: .pr,
                label: "Preparing \(shortLabel)..."
            )
        )

        if let existing = await GitChangeRequestProvider.findOpenChangeRequest(
            in: repoRoot,
            hostKind: resolvedHost,
            headBranch: headBranch,
            baseBranch: baseBranch,
            cliOverridePath: changeRequestCLIOverridePath
        ) {
            return GitPRStepResult(
                status: .openedExisting,
                url: existing.url,
                number: existing.number,
                title: existing.title,
                baseBranch: existing.baseBranch,
                headBranch: existing.headBranch,
                hostKind: resolvedHost
            )
        }

        if headBranch == baseBranch {
            throw GitWorkflowError(
                .headIsBase,
                "\(baseBranch) is the base branch. Check out a feature branch to create a \(resolvedHost.singularLabel)."
            )
        }

        emit(
            GitActionProgressEvent(
                actionID: request.actionID,
                workingDirectory: repoRoot,
                action: request.action,
                kind: .phaseStarted,
                phase: .pr,
                label: "Generating \(shortLabel) content..."
            )
        )

        let baseRangeRef = await GitVcsEngine.resolveBaseRangeRef(in: repoRoot, baseBranch: baseBranch)
        let rangeContext = try await GitVcsEngine.readRangeContext(in: repoRoot, baseRef: baseRangeRef)
        let driver = try textGenerator.resolveDriver(
            settings: request.settings,
            preferredProviderID: request.preferredProviderID
        )
        let policy = await resolvePolicy(
            in: repoRoot,
            settings: request.settings,
            includeClaudeMd: driver.isClaude
        )

        let template: String?
        if request.settings.followChangeRequestTemplates {
            template = await GitChangeRequestProvider.readChangeRequestTemplate(
                in: repoRoot,
                hostKind: resolvedHost,
                treeish: baseRangeRef
            )
        } else {
            template = nil
        }

        let (threadContext, producedBy) = await buildThreadContextForPR(threadID: request.threadID)

        let promptPayload = GitWritingPrompts.buildPrContentPrompt(
            baseBranch: baseBranch,
            headBranch: headBranch,
            commitSummary: limitContext(rangeContext.commitSummary, maxChars: Self.gitManagerPRCommitSummaryCapChars),
            diffSummary: limitContext(rangeContext.diffSummary, maxChars: Self.gitManagerPRDiffSummaryCapChars),
            diffPatch: limitContext(rangeContext.diffPatch, maxChars: Self.gitManagerPRDiffPatchCapChars),
            changeRequestTemplate: template,
            threadContext: threadContext,
            producedBy: producedBy,
            policy: policy
        )

        let generated = try await textGenerator.generate(
            GeneratedPRPayload.self,
            payload: promptPayload,
            workingDirectory: repoRoot,
            driver: driver,
            modelOverride: request.settings.modelOverride
        )

        let title = GitWritingPrompts.sanitizePRTitle(generated.value.title)
        let body = generated.value.body.trimmingCharacters(in: .whitespacesAndNewlines)

        emit(
            GitActionProgressEvent(
                actionID: request.actionID,
                workingDirectory: repoRoot,
                action: request.action,
                kind: .phaseStarted,
                phase: .pr,
                label: "Creating \(resolvedHost.singularLabel)..."
            )
        )

        let created = try await GitChangeRequestProvider.createChangeRequest(
            in: repoRoot,
            hostKind: resolvedHost,
            baseBranch: baseBranch,
            headBranch: headBranch,
            title: title,
            body: body,
            cliOverridePath: changeRequestCLIOverridePath
        )

        return GitPRStepResult(
            status: .created,
            url: created.url,
            number: created.number > 0 ? created.number : nil,
            title: created.title,
            baseBranch: created.baseBranch,
            headBranch: created.headBranch,
            hostKind: resolvedHost
        )
    }

    // MARK: - Helpers

    private func resolvePolicy(
        in workingDirectory: String,
        settings: GitWritingSettings,
        includeClaudeMd: Bool
    ) async -> GitResolvedWritingPolicy {
        guard settings.styleMode == .repoConventions else {
            return GitWritingPrompts.resolvePolicy(settings: settings)
        }
        let examples = await GitVcsEngine.readRepositoryConventions(
            in: workingDirectory,
            includeClaudeMd: includeClaudeMd
        )
        return GitWritingPrompts.resolvePolicy(settings: settings, repositoryExamples: examples)
    }

    private func buildThreadContextForPR(
        threadID: UUID?
    ) async -> (context: String?, producedBy: [GitChangeProducer]) {
        guard let threadID, let threadStore,
              let thread = await threadStore.loadThread(id: threadID) else {
            return (nil, [])
        }

        // Collect deduplicated producers (model + harness) across turns.
        var producers: [GitChangeProducer] = []
        var seen = Set<GitChangeProducer>()
        for turn in thread.turns {
            if let model = turn.modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
                let providerID = turn.providerID ?? thread.summary.activeProviderID
                let harness = harnessDisplayName(for: providerID)
                let producer = GitChangeProducer(model: model, harness: harness)
                if seen.insert(producer).inserted {
                    producers.append(producer)
                }
            }
        }
        if producers.isEmpty,
           let model = thread.summary.activeModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !model.isEmpty {
            producers.append(
                GitChangeProducer(
                    model: model,
                    harness: harnessDisplayName(for: thread.summary.activeProviderID)
                )
            )
        }

        // Build chronological bounded digest (oldest first, capped at 16 KB).
        var renderedTurns: [String] = []
        var usedBytes = 0
        for (index, turn) in thread.turns.enumerated() {
            var parts: [String] = []
            let user = turn.userText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !user.isEmpty {
                parts.append("User: \(GitWritingPrompts.limitSection(user, maxChars: 1_500))")
            }
            var assistantBlocks: [String] = []
            var toolTitles: [String] = []
            for item in turn.items {
                switch item {
                case let .assistantText(_, text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { assistantBlocks.append(trimmed) }
                case let .toolCall(call):
                    if !call.title.isEmpty { toolTitles.append(call.title) }
                default:
                    break
                }
            }
            if !toolTitles.isEmpty {
                let uniqueTools = Array(toolTitles.prefix(10)).joined(separator: ", ")
                parts.append("Tools: \(uniqueTools)")
            }
            if !assistantBlocks.isEmpty {
                let combined = assistantBlocks.joined(separator: "\n")
                parts.append("Assistant: \(GitWritingPrompts.limitSection(combined, maxChars: 2_000))")
            }
            guard !parts.isEmpty else { continue }
            let block = "Turn \(index + 1):\n" + parts.joined(separator: "\n")
            let byteCount = block.utf8.count
            if usedBytes + byteCount > Self.prThreadContextBudgetBytes {
                if renderedTurns.isEmpty {
                    renderedTurns.append(GitWritingPrompts.limitSection(block, maxChars: Self.prThreadContextBudgetBytes))
                }
                break
            }
            renderedTurns.append(block)
            usedBytes += byteCount + 2
        }

        let digest = renderedTurns.isEmpty ? nil : renderedTurns.joined(separator: "\n\n")
        return (digest, producers)
    }

    private func harnessDisplayName(for providerID: NativeAgentProviderID) -> String {
        switch providerID.rawValue.lowercased() {
        case "codex": "Codex"
        case "pi": "Pi"
        case "antigravity": "Antigravity"
        case let value where value.contains("claude"): "Claude Code"
        case "opencode": "OpenCode"
        case "copilot": "GitHub Copilot"
        case "gemini": "Gemini CLI"
        default: NativeAgentProviderDescriptor.builtIn(for: providerID)?.displayName ?? providerID.rawValue
        }
    }

    private func limitContext(_ value: String, maxChars: Int) -> String {
        GitWritingPrompts.limitSection(value, maxChars: maxChars)
    }

    private func buildSummary(
        branch: GitBranchStepResult,
        commit: GitCommitStepResult,
        push: GitPushStepResult,
        pr: GitPRStepResult
    ) -> (title: String, detail: String?) {
        if pr.status == .created {
            let label = pr.hostKind?.shortLabel ?? "PR"
            let numPart = pr.number.map { " #\($0)" } ?? ""
            return ("Created \(label)\(numPart)", pr.title ?? commit.subject)
        }
        if pr.status == .openedExisting {
            let label = pr.hostKind?.shortLabel ?? "PR"
            let numPart = pr.number.map { " #\($0)" } ?? ""
            return ("Existing \(label)\(numPart) updated", pr.title ?? commit.subject)
        }
        if push.status == .pushed {
            let sha = commit.commitSha.map { " \(String($0.prefix(7)))" } ?? ""
            let branchPart = push.branchName.map { " to \($0)" } ?? ""
            return ("Pushed\(sha)\(branchPart)", commit.subject)
        }
        if commit.status == .created {
            let sha = commit.commitSha.map { " \(String($0.prefix(7)))" } ?? ""
            let detail = commit.indexSyncFailed
                ? "Commit succeeded, but synchronizing the partial index failed."
                : commit.subject
            return ("Committed\(sha)", detail)
        }
        if branch.status == .created, let name = branch.name {
            return ("Switched to \(name)", "No changes to commit.")
        }
        return ("Nothing to commit", nil)
    }
}
