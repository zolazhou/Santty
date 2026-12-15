import AppKit
import Foundation

/// Builds the Raycast-style `Agent Sessions` sub-page for Santty's unified Command Palette.
/// Backed by SQLite FTS5 + CJK full-text search in `AgentThreadStore`.
@MainActor
enum AgentSessionsPalettePage {
    static let pageID = "agent.sessions"
    static let commandIDPrefix = "agent.session."

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func makePage(
        workingDirectory: String,
        activeThreadID: UUID? = nil,
        threadStore: AgentThreadStore = .shared,
        sessionService: (any AgentSessionService)? = nil,
        allowLocalFallback: Bool = true,
        beforeLoad: (@MainActor () async -> Void)? = nil,
        onSelectThread: @escaping @MainActor (AgentThreadSummary) -> Void,
        onDeleteThread: (@MainActor (UUID) async -> Void)? = nil
    ) -> CommandPalettePage {
        let folderName = (workingDirectory as NSString).lastPathComponent
        let currentLabel: String = {
            if folderName.isEmpty { return "Current Folder" }
            return folderName.count > 18 ? String(folderName.prefix(16)) + "…" : folderName
        }()

        return CommandPalettePage(
            id: pageID,
            title: "Agent Sessions",
            searchPlaceholder: "Search sessions (title, messages, agent)…",
            filterControl: .segmented(labels: [currentLabel, "All Folders"], initialIndex: 0),
            footerHints: "⏎ Open · Tab Scope · ⌘P Pin · ⌘⌫ Delete · Esc Back",
            emptyMessage: { query, filterIndex in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return "No sessions matching \"\(trimmed)\""
                }
                if filterIndex == 0 {
                    return "No saved sessions in \(folderName.isEmpty ? "this folder" : folderName).\nPress Tab to view All Folders."
                }
                return "No saved sessions yet."
            },
            loadItems: { query, filterIndex in
                await beforeLoad?()
                let includeAll = filterIndex == 1
                let summaries: [AgentThreadSummary]
                if let sessionService,
                   let remote = try? await sessionService.listThreads(
                       workingDirectory: workingDirectory,
                       includeAllDirectories: includeAll,
                       query: query
                   ) {
                    summaries = remote
                } else if allowLocalFallback {
                    summaries = await threadStore.listSummaries(
                        workingDirectory: workingDirectory,
                        includeAllDirectories: includeAll,
                        query: query
                    )
                } else {
                    summaries = []
                }
                let liveSessionMap: [UUID: AgentRuntimeSessionSummary]
                if let sessionService,
                   let live = try? await sessionService.listRuntimeSessions() {
                    liveSessionMap = Dictionary(uniqueKeysWithValues: live.map { ($0.threadID, $0) })
                } else {
                    liveSessionMap = [:]
                }
                return summaries.map { summary in
                    let descriptor = NativeAgentSettingsStore.shared.descriptor(for: summary.activeProviderID)
                    let providerName = descriptor?.displayName ?? summary.activeProviderID.rawValue
                    let turnWord = summary.turnCount == 1 ? "turn" : "turns"

                    var metaParts: [String] = [providerName, "\(summary.turnCount) \(turnWord)"]
                    if let liveSession = liveSessionMap[summary.id] {
                        if liveSession.hasPendingApproval || liveSession.hasPendingQuestion {
                            metaParts.insert("Waiting for user", at: 0)
                        } else if liveSession.isBusy {
                            metaParts.insert("Running in background", at: 0)
                        }
                    }
                    if includeAll {
                        let folder = (summary.workingDirectory as NSString).lastPathComponent
                        if !folder.isEmpty { metaParts.append(folder) }
                    }
                    if !summary.lastPreview.isEmpty {
                        metaParts.append(summary.lastPreview)
                    }

                    let isActive = summary.id == activeThreadID
                    let relative = relativeFormatter.localizedString(for: summary.updatedAt, relativeTo: Date())
                    let badge = isActive ? "✓ \(relative)" : relative
                    let title = (summary.isPinned ? "★ " : "") + summary.title

                    return AppCommand(
                        id: "\(commandIDPrefix)\(summary.id.uuidString)",
                        title: title,
                        shortcut: badge,
                        isEnabled: true,
                        kind: .agent,
                        subtitle: metaParts.joined(separator: " · "),
                        symbol: descriptor?.brandIcon == nil ? "sparkles" : nil,
                        brandIcon: descriptor?.brandIcon,
                        isCurrent: isActive,
                        perform: {
                            onSelectThread(summary)
                        }
                    )
                }
            },
            keyAction: { event, selectedItem in
                guard let selectedItem,
                      let threadID = threadID(fromCommandID: selectedItem.id)
                else { return nil }

                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

                // ⌘P -> Toggle pin
                if mods == .command, ch == "p" {
                    return {
                        if let sessionService {
                            try? await sessionService.togglePinThread(id: threadID)
                        } else {
                            try? await threadStore.togglePin(id: threadID)
                        }
                        return true
                    }
                }
                // ⌘⌫ -> Delete session
                if mods == .command, event.keyCode == 51 || event.keyCode == 117 {
                    return {
                        if let sessionService {
                            try? await sessionService.deleteThread(id: threadID)
                        } else {
                            try? await threadStore.deleteThread(id: threadID)
                        }
                        await onDeleteThread?(threadID)
                        return true
                    }
                }
                return nil
            }
        )
    }

    static func emptyPlaceholder() -> CommandPalettePage {
        CommandPalettePage(
            id: pageID,
            title: "Agent Sessions",
            searchPlaceholder: "Search sessions…",
            loadItems: { _, _ in [] }
        )
    }

    static func threadID(fromCommandID commandID: String) -> UUID? {
        guard commandID.hasPrefix(commandIDPrefix) else { return nil }
        return UUID(uuidString: String(commandID.dropFirst(commandIDPrefix.count)))
    }
}

/// Builds the Composer `/` Commands initial page for Santty's unified multi-level Command Palette.
/// Positioned directly above the Composer card; selecting `sessions` drills down in-place into
/// `AgentSessionsPalettePage`.
@MainActor
enum AgentComposerCommandsPalettePage {
    static let pageID = "agent.composer.commands"

    static func makePage(
        providerName: String,
        isBusy: Bool,
        supportsPermissionModes: Bool = true,
        availableCommands: [AgentSlashCommand],
        makeSessionsPage: @escaping @MainActor () -> CommandPalettePage,
        onOpenModelPicker: @escaping @MainActor () -> Void,
        onOpenPermissionPicker: @escaping @MainActor () -> Void,
        onOpenUsage: (@MainActor () -> Void)? = nil,
        onNewSession: @escaping @MainActor () -> Void,
        onStopTurn: @escaping @MainActor () -> Void,
        onInsertSlashCommand: @escaping @MainActor (String) -> Void
    ) -> CommandPalettePage {
        var allItems: [AppCommand] = [
            AppCommand(
                id: "composer.sessions",
                title: "sessions",
                shortcut: nil,
                isEnabled: true,
                kind: .command,
                subtitle: "Browse, search, or resume past conversations.",
                symbol: "clock.arrow.circlepath",
                opensSubpage: makeSessionsPage,
                perform: {}
            ),
            AppCommand(
                id: "composer.model",
                title: "model",
                shortcut: "⌘/",
                isEnabled: true,
                kind: .command,
                subtitle: "Choose agent, model, and thinking level.",
                symbol: "cpu",
                perform: onOpenModelPicker
            ),
            AppCommand(
                id: "composer.mode",
                title: "mode",
                shortcut: "⇧⌘L",
                isEnabled: supportsPermissionModes,
                kind: .command,
                subtitle: "Change tool and command approval permissions.",
                symbol: "lock",
                perform: onOpenPermissionPicker
            ),
            AppCommand(
                id: "composer.new",
                title: "new",
                shortcut: "⌘N",
                isEnabled: true,
                kind: .command,
                subtitle: "Save the current thread and start a fresh conversation.",
                symbol: "plus.bubble",
                perform: onNewSession
            ),
        ]

        if let onOpenUsage {
            allItems.append(AppCommand(
                id: "composer.usage",
                title: "usage",
                shortcut: nil,
                isEnabled: true,
                subtitle: "Show remaining subscription quota and reset times.",
                symbol: "chart.bar.fill",
                perform: onOpenUsage
            ))
        }

        if isBusy {
            allItems.append(AppCommand(
                id: "composer.stop",
                title: "stop",
                shortcut: "Esc",
                isEnabled: true,
                kind: .command,
                subtitle: "Cancel the currently running turn.",
                symbol: "stop.circle",
                perform: onStopTurn
            ))
        }

        for cmd in availableCommands {
            let displayName = cmd.displayName
            if onOpenUsage != nil, !cmd.isSkill, displayName.lowercased() == "usage" { continue }
            let slashText = cmd.resolvedInsertionText
            let itemID = cmd.isSkill ? "composer.skill.\(displayName)" : "composer.slash.\(displayName)"
            allItems.append(AppCommand(
                id: itemID,
                title: displayName,
                shortcut: nil,
                isEnabled: true,
                kind: .command,
                subtitle: cmd.description,
                symbol: cmd.isSkill ? "sparkles" : "command",
                badge: cmd.isSkill ? .skill : nil,
                perform: { onInsertSlashCommand(slashText) }
            ))
        }

        return CommandPalettePage(
            id: pageID,
            title: "\(providerName) Commands",
            searchPlaceholder: "Search commands…",
            filterControl: .none,
            footerHints: "⏎ Run · ↑↓ Navigate · Esc Close",
            emptyMessage: { query, _ in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "No commands available" : "No commands matching \"\(trimmed)\""
            },
            loadItems: { query, _ in
                CommandPaletteFilter.results(allItems, query: query, kind: nil)
            }
        )
    }
}

/// Builds the Composer `$` Skills page for Santty's unified Command Palette,
/// listing only skills exposed by the active agent.
@MainActor
enum AgentComposerSkillsPalettePage {
    static let pageID = "agent.composer.skills"

    static func makePage(
        providerName: String,
        availableCommands: [AgentSlashCommand],
        onInsertSlashCommand: @escaping @MainActor (String) -> Void
    ) -> CommandPalettePage {
        let skillItems: [AppCommand] = availableCommands
            .filter(\.isSkill)
            .map { cmd in
                let displayName = cmd.displayName
                let slashText = cmd.resolvedInsertionText
                return AppCommand(
                    id: "composer.skill.\(displayName)",
                    title: displayName,
                    shortcut: nil,
                    isEnabled: true,
                    kind: .command,
                    subtitle: cmd.description,
                    symbol: "sparkles",
                    badge: .skill,
                    perform: { onInsertSlashCommand(slashText) }
                )
            }

        return CommandPalettePage(
            id: pageID,
            title: "\(providerName) Skills",
            searchPlaceholder: "Search skills…",
            filterControl: .none,
            footerHints: "⏎ Insert · ↑↓ Navigate · Esc Close",
            emptyMessage: { query, _ in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "No skills available" : "No skills matching \"\(trimmed)\""
            },
            loadItems: { query, _ in
                CommandPaletteFilter.results(skillItems, query: query, kind: nil)
            }
        )
    }
}

/// Builds the Composer `@` Files page for Santty's unified Command Palette,
/// backed by `WorkspaceFileIndex` fuzzy file and directory search.
@MainActor
enum AgentComposerFilesPalettePage {
    static let pageID = "agent.composer.files"

    static func makePage(
        workingDirectory: String,
        fileIndex: WorkspaceFileIndex,
        remoteListFiles: (@Sendable (String, Int) async -> [String])? = nil,
        limit: Int = 50,
        onInsertFileMention: @escaping @MainActor (String) -> Void
    ) -> CommandPalettePage {
        let folderName = (workingDirectory as NSString).lastPathComponent
        let title = folderName.isEmpty ? "Workspace Files" : "\(folderName) Files"

        return CommandPalettePage(
            id: pageID,
            title: title,
            searchPlaceholder: "Search files…",
            filterControl: .none,
            footerHints: "⏎ Insert · ↑↓ Navigate · Esc Close",
            emptyMessage: { query, _ in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "No files found" : "No files matching \"\(trimmed)\""
            },
            loadItems: { query, _ in
                if let remoteListFiles {
                    let paths = await remoteListFiles(query, limit)
                    return paths.map { relativePath in
                        let displayName = (relativePath as NSString).lastPathComponent
                        let parent = (relativePath as NSString).deletingLastPathComponent
                        let insertion = relativePath.contains(where: \.isWhitespace)
                            ? "@\"\(relativePath)\" "
                            : "@\(relativePath) "
                        return AppCommand(
                            id: "composer.remote.file.\(relativePath)",
                            title: displayName,
                            shortcut: nil,
                            isEnabled: true,
                            kind: .command,
                            subtitle: parent.isEmpty ? "./" : parent,
                            symbol: "doc.text",
                            badge: .file,
                            perform: { onInsertFileMention(insertion) }
                        )
                    }
                }
                let entries = await fileIndex.searchEntries(
                    in: workingDirectory,
                    query: query,
                    limit: limit,
                    includeDirectories: true
                )
                return entries.map { entry in
                    let displayName = (entry.path as NSString).lastPathComponent
                    let parent = (entry.path as NSString).deletingLastPathComponent
                    let insertion = entry.isDirectory ? "@\(entry.path)/ " : "@\(entry.path) "
                    return AppCommand(
                        id: entry.isDirectory ? "composer.folder.\(entry.path)" : "composer.file.\(entry.path)",
                        title: entry.isDirectory ? "\(displayName)/" : displayName,
                        shortcut: nil,
                        isEnabled: true,
                        kind: .command,
                        subtitle: parent.isEmpty ? "./" : parent,
                        symbol: entry.isDirectory ? "folder" : "doc.text",
                        badge: entry.isDirectory ? .folder : .file,
                        perform: { onInsertFileMention(insertion) }
                    )
                }
            }
        )
    }
}
