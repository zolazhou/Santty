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
