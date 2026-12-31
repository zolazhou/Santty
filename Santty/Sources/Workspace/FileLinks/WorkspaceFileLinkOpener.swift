import AppKit
import Foundation

/// Routes local links before inspecting terminal processes for a text editor.
final class WorkspaceFileLinkOpener: Sendable {
    enum Outcome: Equatable, Sendable {
        case openedInNeovim(paneID: PaneID, socketPath: String)
        case openedInBrowser(paneID: PaneID)
        case previewedMarkdown
        case fellBackToSystem(URL)
        case failed
    }

    struct RankedCandidate: Sendable, Equatable {
        let hint: NeovimPaneProcessHint
        let instance: NeovimInstanceInfo
        let cwdMatchDepth: Int
    }

    private let discoverSockets: @Sendable (NeovimPaneProcessHint) -> [String]
    private let probeInstance: @Sendable (String) throws -> NeovimInstanceInfo
    private let openInNeovim: @Sendable (String, String, Int?, Int?) throws -> Void
    private let fallbackOpenURL: @MainActor @Sendable (URL) -> Bool

    init(
        discoverSockets: @escaping @Sendable (NeovimPaneProcessHint) -> [String] = {
            NeovimProcessLocator.discoverSockets(for: $0)
        },
        probeInstance: @escaping @Sendable (String) throws -> NeovimInstanceInfo = {
            try NeovimRPCClient.probe(socketPath: $0)
        },
        openInNeovim: @escaping @Sendable (String, String, Int?, Int?) throws -> Void = { socket, path, line, col in
            try NeovimRPCClient.openFile(socketPath: socket, path: path, line: line, column: col)
        },
        fallbackOpenURL: @escaping @MainActor @Sendable (URL) -> Bool = {
            NSWorkspace.shared.open($0)
        }
    ) {
        self.discoverSockets = discoverSockets
        self.probeInstance = probeInstance
        self.openInNeovim = openInNeovim
        self.fallbackOpenURL = fallbackOpenURL
    }

    @MainActor
    func open(
        _ link: WorkspaceFileLink,
        candidates: @autoclosure () -> [NeovimPaneProcessHint],
        openHTML: (URL) -> PaneID? = { _ in nil }
    ) async -> Outcome {
        let kind = await Task.detached(priority: .userInitiated) { link.localKind }.value
        guard !Task.isCancelled else { return .failed }
        if kind == .html {
            guard let paneID = openHTML(link.fileURL) else { return .failed }
            return .openedInBrowser(paneID: paneID)
        }
        let candidates = kind == .text ? candidates() : []
        if !candidates.isEmpty {
            let ranked = await Task.detached(priority: .userInitiated) { [discoverSockets, probeInstance] in
                let discovered = await Self.probeCandidates(
                    candidates,
                    discoverSockets: discoverSockets,
                    probeInstance: probeInstance
                )
                return Self.rankCandidates(discovered, for: link.fileURL)
            }.value

            if Task.isCancelled { return .failed }

            if !ranked.isEmpty {
                let opened: (PaneID, String)? = await Task.detached(priority: .userInitiated) { [openInNeovim] in
                    for candidate in ranked {
                        if Task.isCancelled { return nil }
                        do {
                            try openInNeovim(
                                candidate.instance.socketPath,
                                link.fileURL.path,
                                link.line,
                                link.column
                            )
                            return (candidate.hint.paneID, candidate.instance.socketPath)
                        } catch {
                            continue
                        }
                    }
                    return nil
                }.value

                if Task.isCancelled { return .failed }
                if let (paneID, socketPath) = opened {
                    return .openedInNeovim(paneID: paneID, socketPath: socketPath)
                }
            }
        }

        if Task.isCancelled { return .failed }
        let didOpen = fallbackOpenURL(link.fileURL)
        return didOpen ? .fellBackToSystem(link.fileURL) : .failed
    }

    /// Ranks reachable, non-blocking Neovim instances for `fileURL`:
    /// 1. Deepest canonical ancestor CWD match (respecting path boundaries)
    /// 2. Tiled pane over detached pane
    /// 3. Most recently focused pane
    /// 4. Layout traversal order
    static func rankCandidates(
        _ pairs: [(NeovimPaneProcessHint, NeovimInstanceInfo)],
        for fileURL: URL
    ) -> [RankedCandidate] {
        let canonicalTarget = canonicalPath(fileURL.path)
        return pairs
            .filter { !$0.1.isBlocking }
            .map { hint, instance in
                let effectiveCWD = instance.workingDirectory.isEmpty
                    ? (hint.workingDirectory ?? "")
                    : instance.workingDirectory
                let depth = ancestorMatchDepth(cwd: effectiveCWD, targetPath: canonicalTarget)
                return RankedCandidate(hint: hint, instance: instance, cwdMatchDepth: depth)
            }
            .sorted { lhs, rhs in
                if lhs.cwdMatchDepth != rhs.cwdMatchDepth {
                    return lhs.cwdMatchDepth > rhs.cwdMatchDepth
                }
                if lhs.hint.isTiled != rhs.hint.isTiled {
                    return lhs.hint.isTiled
                }
                switch (lhs.hint.focusRecency, rhs.hint.focusRecency) {
                case let (a?, b?) where a != b:
                    return a < b
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    break
                }
                return lhs.hint.traversalIndex < rhs.hint.traversalIndex
            }
    }

    static func ancestorMatchDepth(cwd: String, targetPath: String) -> Int {
        guard !cwd.isEmpty else { return 0 }
        let canonicalCWD = canonicalPath(cwd)
        let canonicalTarget = canonicalPath(targetPath)
        guard !canonicalCWD.isEmpty, !canonicalTarget.isEmpty else { return 0 }

        if canonicalCWD == "/" {
            return canonicalTarget.hasPrefix("/") ? 1 : 0
        }
        let normalizedCWD = canonicalCWD.hasSuffix("/") ? String(canonicalCWD.dropLast()) : canonicalCWD
        if canonicalTarget == normalizedCWD || canonicalTarget.hasPrefix(normalizedCWD + "/") {
            return URL(fileURLWithPath: normalizedCWD).pathComponents.count
        }
        return 0
    }

    private static func canonicalPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func probeCandidates(
        _ candidates: [NeovimPaneProcessHint],
        discoverSockets: @escaping @Sendable (NeovimPaneProcessHint) -> [String],
        probeInstance: @escaping @Sendable (String) throws -> NeovimInstanceInfo
    ) async -> [(NeovimPaneProcessHint, NeovimInstanceInfo)] {
        await withTaskGroup(of: (NeovimPaneProcessHint, NeovimInstanceInfo)?.self) { group in
            for hint in candidates {
                group.addTask {
                    let sockets = discoverSockets(hint)
                    for socket in sockets {
                        if Task.isCancelled { return nil }
                        if let info = try? probeInstance(socket), !info.isBlocking {
                            return (hint, info)
                        }
                    }
                    return nil
                }
            }
            var results: [(NeovimPaneProcessHint, NeovimInstanceInfo)] = []
            for await item in group {
                if let item {
                    results.append(item)
                }
            }
            return results
        }
    }
}
