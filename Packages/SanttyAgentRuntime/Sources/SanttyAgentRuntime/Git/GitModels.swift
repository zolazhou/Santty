import Foundation

// MARK: - Actions & Writing Policies

public enum GitStackedAction: String, Codable, Sendable, Equatable, CaseIterable {
    case commit
    case commitPush = "commit_push"
    case commitPushPR = "commit_push_pr"

    public var displayTitle: String {
        switch self {
        case .commit: "Commit"
        case .commitPush: "Commit & Push"
        case .commitPushPR: "Commit, Push & Create PR"
        }
    }

    public var includesPush: Bool {
        self == .commitPush || self == .commitPushPR
    }

    public var includesPR: Bool {
        self == .commitPushPR
    }
}

public enum GitWritingStyleMode: String, Codable, Sendable, Equatable, CaseIterable {
    case conventionalCommits = "conventional_commits"
    case repoConventions = "repo_conventions"
    case custom

    public var displayName: String {
        switch self {
        case .conventionalCommits: "Conventional Commits"
        case .repoConventions: "Repository Conventions"
        case .custom: "Custom Instructions"
        }
    }

    public var shortLabel: String {
        switch self {
        case .conventionalCommits: "Conventional"
        case .repoConventions: "Repo Style"
        case .custom: "Custom"
        }
    }
}

public enum GitTextGeneratorCLI: String, Codable, Sendable, Equatable, CaseIterable {
    case auto
    case claude
    case codex
    case pi

    public var displayName: String {
        switch self {
        case .auto: "Auto (Installed CLI)"
        case .claude: "Claude Code CLI"
        case .codex: "Codex CLI"
        case .pi: "Pi CLI"
        }
    }
}

public struct GitWritingSettings: Codable, Sendable, Equatable {
    public let styleMode: GitWritingStyleMode
    public let customInstructions: String?
    public let followChangeRequestTemplates: Bool
    public let writerCLI: GitTextGeneratorCLI
    public let modelOverride: String?
    /// Local-only explicit binary path override. Cleared automatically for remote workspaces.
    public let executableOverridePath: String?

    public init(
        styleMode: GitWritingStyleMode = .conventionalCommits,
        customInstructions: String? = nil,
        followChangeRequestTemplates: Bool = true,
        writerCLI: GitTextGeneratorCLI = .auto,
        modelOverride: String? = nil,
        executableOverridePath: String? = nil
    ) {
        self.styleMode = styleMode
        self.customInstructions = customInstructions
        self.followChangeRequestTemplates = followChangeRequestTemplates
        self.writerCLI = writerCLI
        self.modelOverride = modelOverride
        self.executableOverridePath = executableOverridePath
    }

    public func sanitizedForRemote() -> GitWritingSettings {
        GitWritingSettings(
            styleMode: styleMode,
            customInstructions: customInstructions,
            followChangeRequestTemplates: followChangeRequestTemplates,
            writerCLI: writerCLI,
            modelOverride: modelOverride,
            executableOverridePath: nil
        )
    }
}

// MARK: - Working Tree Status

public enum GitInProgressOperation: String, Codable, Sendable, Equatable {
    case merge
    case cherryPick = "cherry_pick"
    case revert
    case sequencer

    public var displayName: String {
        switch self {
        case .merge: "merge"
        case .cherryPick: "cherry-pick"
        case .revert: "revert"
        case .sequencer: "cherry-pick or revert"
        }
    }
}

public struct GitChangedFile: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    public let previousPath: String?
    public let kind: AgentTurnFileChangeKind
    public let isStaged: Bool
    public let isUnstaged: Bool
    public let isUntracked: Bool
    public let isUnmerged: Bool
    public let addedLines: Int
    public let removedLines: Int
    public let isBinary: Bool

    public init(
        path: String,
        previousPath: String? = nil,
        kind: AgentTurnFileChangeKind,
        isStaged: Bool = false,
        isUnstaged: Bool = false,
        isUntracked: Bool = false,
        isUnmerged: Bool = false,
        addedLines: Int = 0,
        removedLines: Int = 0,
        isBinary: Bool = false
    ) {
        self.path = path
        self.previousPath = previousPath
        self.kind = kind
        self.isStaged = isStaged
        self.isUnstaged = isUnstaged
        self.isUntracked = isUntracked
        self.isUnmerged = isUnmerged
        self.addedLines = max(0, addedLines)
        self.removedLines = max(0, removedLines)
        self.isBinary = isBinary
    }

    public var shortBadge: String {
        if isUnmerged { return "U" }
        if isUntracked { return "A" }
        return kind.shortBadge
    }
}

public enum GitChangeRequestHostKind: String, Codable, Sendable, Equatable {
    case github
    case gitlab

    public var shortLabel: String {
        switch self {
        case .github: "PR"
        case .gitlab: "MR"
        }
    }

    public var singularLabel: String {
        switch self {
        case .github: "pull request"
        case .gitlab: "merge request"
        }
    }
}

public struct GitPullRequestSummary: Codable, Sendable, Equatable {
    public let number: Int
    public let title: String
    public let url: String
    public let baseBranch: String
    public let headBranch: String
    public let hostKind: GitChangeRequestHostKind

    public init(
        number: Int,
        title: String,
        url: String,
        baseBranch: String,
        headBranch: String,
        hostKind: GitChangeRequestHostKind = .github
    ) {
        self.number = number
        self.title = title
        self.url = url
        self.baseBranch = baseBranch
        self.headBranch = headBranch
        self.hostKind = hostKind
    }
}

public struct GitWorkingTreeStatus: Codable, Sendable, Equatable {
    public let isGitRepository: Bool
    public let repoRoot: String?
    public let branch: String?
    public let isDetachedHead: Bool
    public let isUnbornHead: Bool
    public let upstreamRef: String?
    public let aheadCount: Int
    public let behindCount: Int
    public let defaultBranch: String?
    public let inProgressOperation: GitInProgressOperation?
    public let hasMergeConflicts: Bool
    public let files: [GitChangedFile]
    public let hostKind: GitChangeRequestHostKind?
    public let existingPullRequest: GitPullRequestSummary?

    public init(
        isGitRepository: Bool,
        repoRoot: String? = nil,
        branch: String? = nil,
        isDetachedHead: Bool = false,
        isUnbornHead: Bool = false,
        upstreamRef: String? = nil,
        aheadCount: Int = 0,
        behindCount: Int = 0,
        defaultBranch: String? = nil,
        inProgressOperation: GitInProgressOperation? = nil,
        hasMergeConflicts: Bool = false,
        files: [GitChangedFile] = [],
        hostKind: GitChangeRequestHostKind? = nil,
        existingPullRequest: GitPullRequestSummary? = nil
    ) {
        self.isGitRepository = isGitRepository
        self.repoRoot = repoRoot
        self.branch = branch
        self.isDetachedHead = isDetachedHead
        self.isUnbornHead = isUnbornHead
        self.upstreamRef = upstreamRef
        self.aheadCount = max(0, aheadCount)
        self.behindCount = max(0, behindCount)
        self.defaultBranch = defaultBranch
        self.inProgressOperation = inProgressOperation
        self.hasMergeConflicts = hasMergeConflicts
        self.files = files
        self.hostKind = hostKind
        self.existingPullRequest = existingPullRequest
    }

    public static let nonRepository = GitWorkingTreeStatus(isGitRepository: false)

    public var hasChanges: Bool {
        !files.isEmpty || inProgressOperation == .merge
    }
}

// MARK: - Requests & Results

public struct GitGenerateCommitRequest: Codable, Sendable, Equatable {
    public let workingDirectory: String
    public let filePaths: [String]?
    public let includeBranch: Bool
    public let settings: GitWritingSettings
    /// Active Native Agent provider ID in the pane, used as tie-breaker when `writerCLI == .auto`.
    public let preferredProviderID: NativeAgentProviderID?

    public init(
        workingDirectory: String,
        filePaths: [String]? = nil,
        includeBranch: Bool = false,
        settings: GitWritingSettings = GitWritingSettings(),
        preferredProviderID: NativeAgentProviderID? = nil
    ) {
        self.workingDirectory = workingDirectory
        self.filePaths = filePaths
        self.includeBranch = includeBranch
        self.settings = settings
        self.preferredProviderID = preferredProviderID
    }
}

public struct GitCommitSuggestion: Codable, Sendable, Equatable {
    public let subject: String
    public let body: String
    public let branch: String?
    public let commitMessage: String
    public let writerUsed: String

    public init(
        subject: String,
        body: String,
        branch: String? = nil,
        commitMessage: String,
        writerUsed: String
    ) {
        self.subject = subject
        self.body = body
        self.branch = branch
        self.commitMessage = commitMessage
        self.writerUsed = writerUsed
    }
}

public struct GitRunStackedActionRequest: Codable, Sendable, Equatable {
    public let actionID: String
    public let workingDirectory: String
    public let action: GitStackedAction
    public let commitMessage: String?
    public let filePaths: [String]?
    public let featureBranch: Bool
    public let customBranchName: String?
    public let expectedBranch: String?
    public let threadID: UUID?
    public let settings: GitWritingSettings
    public let preferredProviderID: NativeAgentProviderID?

    public init(
        actionID: String = UUID().uuidString,
        workingDirectory: String,
        action: GitStackedAction,
        commitMessage: String? = nil,
        filePaths: [String]? = nil,
        featureBranch: Bool = false,
        customBranchName: String? = nil,
        expectedBranch: String? = nil,
        threadID: UUID? = nil,
        settings: GitWritingSettings = GitWritingSettings(),
        preferredProviderID: NativeAgentProviderID? = nil
    ) {
        self.actionID = actionID
        self.workingDirectory = workingDirectory
        self.action = action
        self.commitMessage = commitMessage
        self.filePaths = filePaths
        self.featureBranch = featureBranch
        self.customBranchName = customBranchName
        self.expectedBranch = expectedBranch
        self.threadID = threadID
        self.settings = settings
        self.preferredProviderID = preferredProviderID
    }
}

public enum GitActionPhase: String, Codable, Sendable, Equatable {
    case branch
    case commit
    case push
    case pr
}

public enum GitActionProgressKind: String, Codable, Sendable, Equatable {
    case actionStarted = "action_started"
    case phaseStarted = "phase_started"
    case hookOutput = "hook_output"
    case actionFinished = "action_finished"
    case actionFailed = "action_failed"
}

public struct GitActionProgressEvent: Codable, Sendable, Equatable {
    public let actionID: String
    public let workingDirectory: String
    public let action: GitStackedAction
    public let kind: GitActionProgressKind
    public let phase: GitActionPhase?
    public let phases: [GitActionPhase]?
    public let label: String?
    public let outputLine: String?
    public let errorMessage: String?
    public let createdBranch: String?

    public init(
        actionID: String,
        workingDirectory: String,
        action: GitStackedAction,
        kind: GitActionProgressKind,
        phase: GitActionPhase? = nil,
        phases: [GitActionPhase]? = nil,
        label: String? = nil,
        outputLine: String? = nil,
        errorMessage: String? = nil,
        createdBranch: String? = nil
    ) {
        self.actionID = actionID
        self.workingDirectory = workingDirectory
        self.action = action
        self.kind = kind
        self.phase = phase
        self.phases = phases
        self.label = label
        self.outputLine = outputLine
        self.errorMessage = errorMessage
        self.createdBranch = createdBranch
    }
}

public struct GitBranchStepResult: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case created
        case skippedNotRequested = "skipped_not_requested"
    }

    public let status: Status
    public let name: String?

    public init(status: Status, name: String? = nil) {
        self.status = status
        self.name = name
    }
}

public struct GitCommitStepResult: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case created
        case skippedNoChanges = "skipped_no_changes"
        case skippedNotRequested = "skipped_not_requested"
    }

    public let status: Status
    public let commitSha: String?
    public let subject: String?
    public let indexSyncFailed: Bool

    public init(
        status: Status,
        commitSha: String? = nil,
        subject: String? = nil,
        indexSyncFailed: Bool = false
    ) {
        self.status = status
        self.commitSha = commitSha
        self.subject = subject
        self.indexSyncFailed = indexSyncFailed
    }
}

public struct GitPushStepResult: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case pushed
        case skippedNotRequested = "skipped_not_requested"
    }

    public let status: Status
    public let remoteName: String?
    public let branchName: String?
    public let upstreamRef: String?

    public init(
        status: Status,
        remoteName: String? = nil,
        branchName: String? = nil,
        upstreamRef: String? = nil
    ) {
        self.status = status
        self.remoteName = remoteName
        self.branchName = branchName
        self.upstreamRef = upstreamRef
    }
}

public struct GitPRStepResult: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case created
        case openedExisting = "opened_existing"
        case skippedNotRequested = "skipped_not_requested"
    }

    public let status: Status
    public let url: String?
    public let number: Int?
    public let title: String?
    public let baseBranch: String?
    public let headBranch: String?
    public let hostKind: GitChangeRequestHostKind?

    public init(
        status: Status,
        url: String? = nil,
        number: Int? = nil,
        title: String? = nil,
        baseBranch: String? = nil,
        headBranch: String? = nil,
        hostKind: GitChangeRequestHostKind? = nil
    ) {
        self.status = status
        self.url = url
        self.number = number
        self.title = title
        self.baseBranch = baseBranch
        self.headBranch = headBranch
        self.hostKind = hostKind
    }
}

public struct GitStackedActionResult: Codable, Sendable, Equatable {
    public let action: GitStackedAction
    public let branch: GitBranchStepResult
    public let commit: GitCommitStepResult
    public let push: GitPushStepResult
    public let pr: GitPRStepResult
    public let summaryTitle: String
    public let summaryDetail: String?

    public init(
        action: GitStackedAction,
        branch: GitBranchStepResult,
        commit: GitCommitStepResult,
        push: GitPushStepResult,
        pr: GitPRStepResult,
        summaryTitle: String,
        summaryDetail: String? = nil
    ) {
        self.action = action
        self.branch = branch
        self.commit = commit
        self.push = push
        self.pr = pr
        self.summaryTitle = summaryTitle
        self.summaryDetail = summaryDetail
    }
}

// MARK: - Errors

public struct GitWorkflowError: LocalizedError, Sendable, Equatable {
    public enum Code: String, Codable, Sendable, Equatable {
        case notAGitRepository
        case nothingToCommit
        case mergeConflicts
        case inProgressOperation
        case branchMismatch
        case detachedHead
        case headIsBase
        case textGenerationFailed
        case cliNotInstalled
        case commandFailed
        case cancelled
        case timedOut
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}
