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
        beforeLoad: (@MainActor () async -> Void)? = nil,
        onSelectThread: @escaping @MainActor (AgentThreadSummary) -> Void,
        onDeleteThread: (@MainActor (UUID) async -> Void)? = nil
    ) -> CommandPalettePage {
        let folderName = URL(fileURLWithPath: workingDirectory).lastPathComponent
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
                let summaries = await threadStore.listSummaries(
                    workingDirectory: workingDirectory,
                    includeAllDirectories: includeAll,
                    query: query
                )
                return summaries.map { summary in
                    let descriptor = NativeAgentSettingsStore.shared.descriptor(for: summary.activeProviderID)
                    let providerName = descriptor?.displayName ?? summary.activeProviderID.rawValue
                    let turnWord = summary.turnCount == 1 ? "turn" : "turns"

                    var metaParts: [String] = [providerName, "\(summary.turnCount) \(turnWord)"]
                    if includeAll {
                        let folder = URL(fileURLWithPath: summary.workingDirectory).lastPathComponent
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
                        try? await threadStore.togglePin(id: threadID)
                        return true
                    }
                }
                // ⌘⌫ -> Delete session
                if mods == .command, event.keyCode == 51 || event.keyCode == 117 {
                    return {
                        try? await threadStore.deleteThread(id: threadID)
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
        onOpenAgentPicker: @escaping @MainActor () -> Void,
        onOpenModelPicker: @escaping @MainActor () -> Void,
        onOpenPermissionPicker: @escaping @MainActor () -> Void,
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
                id: "composer.agent",
                title: "agent",
                shortcut: "⇧⌘A",
                isEnabled: !isBusy,
                kind: .command,
                subtitle: "Switch agent in this pane while carrying over context.",
                symbol: "arrow.triangle.2.circlepath",
                perform: onOpenAgentPicker
            ),
            AppCommand(
                id: "composer.model",
                title: "model",
                shortcut: "⌘/",
                isEnabled: true,
                kind: .command,
                subtitle: "Choose the active model and reasoning effort.",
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
