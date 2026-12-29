import Foundation
import SanttyAgentClient

enum MobileComposerPaletteBadge: Equatable, Sendable {
    case skill
    case file
    case folder

    var text: String {
        switch self {
        case .skill: "Skill"
        case .file: "File"
        case .folder: "Folder"
        }
    }
}

@MainActor
struct MobileComposerPaletteItem: Identifiable {
    struct ContextAction: Identifiable {
        let id: String
        let title: String
        let systemImage: String
        let isDestructive: Bool
        /// Returns `true` when the palette page should reload its items afterward.
        let perform: @MainActor () async -> Bool

        init(
            id: String,
            title: String,
            systemImage: String,
            isDestructive: Bool = false,
            perform: @escaping @MainActor () async -> Bool
        ) {
            self.id = id
            self.title = title
            self.systemImage = systemImage
            self.isDestructive = isDestructive
            self.perform = perform
        }
    }

    enum Kind {
        case action(@MainActor () -> Void)
        case insertText(String)
        case subpage(@MainActor () -> MobileComposerPalettePage)
    }

    let id: String
    let title: String
    let subtitle: String?
    let symbolName: String?
    let providerIconID: NativeAgentProviderID?
    let badge: MobileComposerPaletteBadge?
    let trailingText: String?
    let keywords: [String]
    let isSelected: Bool
    let isEnabled: Bool
    let isDestructive: Bool
    let kind: Kind
    let contextActions: [ContextAction]

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        symbolName: String? = nil,
        providerIconID: NativeAgentProviderID? = nil,
        badge: MobileComposerPaletteBadge? = nil,
        trailingText: String? = nil,
        keywords: [String] = [],
        isSelected: Bool = false,
        isEnabled: Bool = true,
        isDestructive: Bool = false,
        kind: Kind,
        contextActions: [ContextAction] = []
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.providerIconID = providerIconID
        self.badge = badge
        self.trailingText = trailingText
        self.keywords = keywords
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.isDestructive = isDestructive
        self.kind = kind
        self.contextActions = contextActions
    }

    var opensSubpage: Bool {
        if case .subpage = kind { return true }
        return false
    }
}

@MainActor
struct MobileComposerPalettePage: Identifiable {
    let id: String
    let title: String
    let placeholder: String
    let scopeLabels: [String]
    let initialScopeIndex: Int
    let isAsync: Bool
    let emptyMessage: @MainActor (_ query: String, _ scopeIndex: Int) -> String
    let loadItems: @MainActor (_ query: String, _ scopeIndex: Int) async -> [MobileComposerPaletteItem]

    init(
        id: String,
        title: String,
        placeholder: String,
        scopeLabels: [String] = [],
        initialScopeIndex: Int = 0,
        isAsync: Bool = false,
        emptyMessage: @escaping @MainActor (_ query: String, _ scopeIndex: Int) -> String = { query, _ in
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "No items available" : "No matches for \"\(trimmed)\""
        },
        loadItems: @escaping @MainActor (_ query: String, _ scopeIndex: Int) async -> [MobileComposerPaletteItem]
    ) {
        self.id = id
        self.title = title
        self.placeholder = placeholder
        self.scopeLabels = scopeLabels
        self.initialScopeIndex = initialScopeIndex
        self.isAsync = isAsync
        self.emptyMessage = emptyMessage
        self.loadItems = loadItems
    }
}

/// Fast fuzzy & prefix scorer for iOS Composer Command Palette pages.
enum MobileComposerPaletteFilter {
    @MainActor
    static func filter(
        _ items: [MobileComposerPaletteItem],
        query: String
    ) -> [MobileComposerPaletteItem] {
        let enabled = items.filter(\.isEnabled)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return enabled }

        let needle = trimmed.lowercased()
        let tokens = needle.split(whereSeparator: \.isWhitespace).map(String.init)
        var scored: [(index: Int, score: Int, item: MobileComposerPaletteItem)] = []
        scored.reserveCapacity(enabled.count)

        for (index, item) in enabled.enumerated() {
            if let score = matchScore(item: item, needle: needle, tokens: tokens) {
                scored.append((index, score, item))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }
        return scored.map(\.item)
    }

    @MainActor
    private static func matchScore(
        item: MobileComposerPaletteItem,
        needle: String,
        tokens: [String]
    ) -> Int? {
        let title = item.title.lowercased()
        let subtitle = (item.subtitle ?? "").lowercased()
        let badge = (item.badge?.text ?? "").lowercased()
        let keywords = item.keywords.joined(separator: " ").lowercased()
        let combined = [title, subtitle, badge, keywords].filter { !$0.isEmpty }.joined(separator: " ")

        if title == needle { return 1000 }
        if title.hasPrefix(needle) { return 850 }
        if wordPrefixMatch(in: title, needle: needle) { return 750 }
        if title.contains(needle) { return 650 }
        if !subtitle.isEmpty, subtitle.contains(needle) { return 520 }
        if !keywords.isEmpty, keywords.contains(needle) { return 480 }

        if tokens.count > 1, tokens.allSatisfy({ combined.contains($0) }) {
            return 420
        }

        if let fuzzyTitle = subsequenceScore(needle: needle, haystack: title) {
            return 300 + fuzzyTitle
        }
        if let fuzzyCombined = subsequenceScore(needle: needle, haystack: combined) {
            return 150 + fuzzyCombined
        }
        return nil
    }

    private static func wordPrefixMatch(in text: String, needle: String) -> Bool {
        let words = text.split { !$0.isLetter && !$0.isNumber }
        return words.contains { $0.hasPrefix(needle) }
    }

    private static func subsequenceScore(needle: String, haystack: String) -> Int? {
        var needleIdx = needle.startIndex
        var hayIdx = haystack.startIndex
        var consecutive = 0
        var bonus = 0
        while needleIdx < needle.endIndex, hayIdx < haystack.endIndex {
            if needle[needleIdx] == haystack[hayIdx] {
                consecutive += 1
                bonus += consecutive * 4
                needleIdx = needle.index(after: needleIdx)
            } else {
                consecutive = 0
            }
            hayIdx = haystack.index(after: hayIdx)
        }
        guard needleIdx == needle.endIndex else { return nil }
        return max(1, bonus - max(0, haystack.count - needle.count))
    }
}

/// Builds the 4 macOS-aligned Composer Command Palette pages (`Commands`, `Skills`, `Files`, `Sessions`,
/// plus `Permissions` subpage) for `MobileAgentPaneView`.
@MainActor
enum MobileComposerPaletteBuilder {
    static let commandsPageID = "composer.commands"
    static let skillsPageID = "composer.skills"
    static let filesPageID = "composer.files"
    static let sessionsPageID = "composer.sessions"
    static let permissionsPageID = "composer.permissions"

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func formatFileMention(_ relativePath: String) -> String {
        if relativePath.contains(where: \.isWhitespace) {
            return "@\"\(relativePath)\" "
        }
        return "@\(relativePath) "
    }

    static func permissionSymbol(for mode: NativeAgentPermissionMode) -> String {
        switch mode {
        case .ask: "lock"
        case .autoEdit: "lock.open"
        case .auto: "checkmark.shield"
        case .fullAccess: "bolt.shield"
        }
    }

    static func makeCommandsPage(
        providerName: String,
        providerID: NativeAgentProviderID? = nil,
        isBusy: Bool,
        permissionMode: NativeAgentPermissionMode,
        availablePermissionModes: [NativeAgentPermissionMode],
        hasSubscriptionUsage: Bool,
        availableCommands: [AgentSlashCommand],
        makeSessionsPage: @escaping @MainActor () -> MobileComposerPalettePage,
        onOpenModelPicker: @escaping @MainActor () -> Void,
        onSelectPermissionMode: @escaping @MainActor (NativeAgentPermissionMode) -> Void,
        onOpenUsage: (@MainActor () -> Void)? = nil,
        onNewSession: (@MainActor () -> Void)?,
        onStopTurn: @escaping @MainActor () -> Void
    ) -> MobileComposerPalettePage {
        var allItems: [MobileComposerPaletteItem] = [
            MobileComposerPaletteItem(
                id: "composer.sessions",
                title: "sessions",
                subtitle: "Browse, search, or resume past conversations.",
                symbolName: "clock.arrow.circlepath",
                keywords: ["history", "threads", "resume", "switch"],
                kind: .subpage(makeSessionsPage)
            ),
            MobileComposerPaletteItem(
                id: "composer.model",
                title: "model",
                subtitle: "Choose agent, model, and thinking level.",
                symbolName: "cpu",
                keywords: ["agent", "provider", "reasoning", "thinking"],
                kind: .action(onOpenModelPicker)
            ),
        ]

        if !availablePermissionModes.isEmpty {
            allItems.append(MobileComposerPaletteItem(
                id: "composer.mode",
                title: "mode",
                subtitle: "Change tool and command approval permissions.",
                symbolName: permissionSymbol(for: permissionMode),
                trailingText: permissionMode.displayName,
                keywords: ["permission", "permissions", "approval", "auto"],
                kind: .subpage {
                    makePermissionModePage(
                        providerID: providerID,
                        currentMode: permissionMode,
                        availableModes: availablePermissionModes,
                        onSelect: onSelectPermissionMode
                    )
                }
            ))
        }

        if let onNewSession {
            allItems.append(MobileComposerPaletteItem(
                id: "composer.new",
                title: "new",
                subtitle: "Save the current thread and start a fresh conversation.",
                symbolName: "plus.bubble",
                keywords: ["reset", "clear", "fresh", "thread", "session"],
                kind: .action(onNewSession)
            ))
        }

        let showBuiltInUsage = hasSubscriptionUsage && onOpenUsage != nil
        if let onOpenUsage, hasSubscriptionUsage {
            allItems.append(MobileComposerPaletteItem(
                id: "composer.usage",
                title: "usage",
                subtitle: "Show remaining subscription quota and reset times.",
                symbolName: "chart.bar.fill",
                keywords: ["quota", "limits", "subscription", "remaining"],
                kind: .action(onOpenUsage)
            ))
        }

        if isBusy {
            allItems.append(MobileComposerPaletteItem(
                id: "composer.stop",
                title: "stop",
                subtitle: "Cancel the currently running turn.",
                symbolName: "stop.circle",
                keywords: ["cancel", "abort", "interrupt"],
                isDestructive: true,
                kind: .action(onStopTurn)
            ))
        }

        for cmd in availableCommands {
            let displayName = cmd.displayName
            if showBuiltInUsage, !cmd.isSkill, displayName.lowercased() == "usage" { continue }
            let slashText = cmd.resolvedInsertionText
            let itemID = cmd.isSkill ? "composer.skill.\(displayName)" : "composer.slash.\(displayName)"
            allItems.append(MobileComposerPaletteItem(
                id: itemID,
                title: displayName,
                subtitle: cmd.description,
                symbolName: cmd.isSkill ? "sparkles" : "command",
                badge: cmd.isSkill ? .skill : nil,
                keywords: [cmd.name, cmd.inputHint ?? ""].filter { !$0.isEmpty },
                kind: .insertText(slashText)
            ))
        }

        return MobileComposerPalettePage(
            id: commandsPageID,
            title: "\(providerName) Commands",
            placeholder: "Search commands…",
            emptyMessage: { query, _ in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "No commands available" : "No commands matching \"\(trimmed)\""
            },
            loadItems: { query, _ in
                MobileComposerPaletteFilter.filter(allItems, query: query)
            }
        )
    }

    static func makeSkillsPage(
        providerName: String,
        availableCommands: [AgentSlashCommand]
    ) -> MobileComposerPalettePage {
        let skillItems = availableCommands
            .filter(\.isSkill)
            .map { cmd in
                let displayName = cmd.displayName
                return MobileComposerPaletteItem(
                    id: "composer.skill.\(displayName)",
                    title: displayName,
                    subtitle: cmd.description,
                    symbolName: "sparkles",
                    badge: .skill,
                    keywords: [cmd.name, cmd.inputHint ?? ""].filter { !$0.isEmpty },
                    kind: .insertText(cmd.resolvedInsertionText)
                )
            }

        return MobileComposerPalettePage(
            id: skillsPageID,
            title: "\(providerName) Skills",
            placeholder: "Search skills…",
            emptyMessage: { query, _ in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "No skills available" : "No skills matching \"\(trimmed)\""
            },
            loadItems: { query, _ in
                MobileComposerPaletteFilter.filter(skillItems, query: query)
            }
        )
    }

    static func makeFilesPage(
        workingDirectory: String,
        limit: Int = 50,
        fetchFiles: @escaping @MainActor (_ query: String, _ limit: Int) async -> [String]
    ) -> MobileComposerPalettePage {
        let folderName = (workingDirectory as NSString).lastPathComponent
        let title = folderName.isEmpty ? "Workspace Files" : "\(folderName) Files"

        return MobileComposerPalettePage(
            id: filesPageID,
            title: title,
            placeholder: "Search files…",
            isAsync: true,
            emptyMessage: { query, _ in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "No files found" : "No files matching \"\(trimmed)\""
            },
            loadItems: { query, _ in
                let paths = await fetchFiles(query, limit)
                return paths.map { relativePath in
                    let isDir = relativePath.hasSuffix("/")
                    let trimmedPath = isDir ? String(relativePath.dropLast()) : relativePath
                    let displayName = (trimmedPath as NSString).lastPathComponent
                    let parent = (trimmedPath as NSString).deletingLastPathComponent
                    return MobileComposerPaletteItem(
                        id: "composer.file.\(relativePath)",
                        title: isDir ? "\(displayName)/" : displayName,
                        subtitle: parent.isEmpty ? "./" : parent,
                        symbolName: isDir ? "folder" : "doc.text",
                        badge: isDir ? .folder : .file,
                        keywords: [relativePath],
                        kind: .insertText(formatFileMention(relativePath))
                    )
                }
            }
        )
    }

    static func makeSessionsPage(
        workingDirectory: String,
        activeThreadID: UUID,
        runtimeSessions: @escaping @MainActor () -> [AgentRuntimeSessionSummary],
        fetchThreads: @escaping @MainActor (_ includeAllDirectories: Bool, _ query: String) async -> [AgentThreadSummary],
        onSelectThread: @escaping @MainActor (AgentThreadSummary) -> Void,
        onTogglePin: @escaping @MainActor (UUID) async -> Void,
        onDeleteThread: @escaping @MainActor (UUID) async -> Void
    ) -> MobileComposerPalettePage {
        let folderName = (workingDirectory as NSString).lastPathComponent
        let currentLabel: String = {
            if folderName.isEmpty { return "Current Folder" }
            return folderName.count > 16 ? String(folderName.prefix(14)) + "…" : folderName
        }()

        return MobileComposerPalettePage(
            id: sessionsPageID,
            title: "Agent Sessions",
            placeholder: "Search sessions…",
            scopeLabels: [currentLabel, "All Folders"],
            initialScopeIndex: 0,
            isAsync: true,
            emptyMessage: { query, scopeIndex in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return "No sessions matching \"\(trimmed)\""
                }
                if scopeIndex == 0 {
                    return "No saved sessions in \(folderName.isEmpty ? "this folder" : folderName). Switch to All Folders to browse others."
                }
                return "No saved sessions yet."
            },
            loadItems: { query, scopeIndex in
                let includeAll = scopeIndex == 1
                let summaries = await fetchThreads(includeAll, query)
                let liveMap = Dictionary(uniqueKeysWithValues: runtimeSessions().map { ($0.threadID, $0) })

                return summaries.map { summary in
                    let providerName = NativeAgentProviderDescriptor.builtIn(for: summary.activeProviderID)?.displayName
                        ?? summary.activeProviderID.rawValue.capitalized
                    let turnWord = summary.turnCount == 1 ? "turn" : "turns"

                    var metaParts: [String] = [providerName, "\(summary.turnCount) \(turnWord)"]
                    if let live = liveMap[summary.id] {
                        if live.hasPendingApproval || live.hasPendingQuestion {
                            metaParts.insert("Waiting for user", at: 0)
                        } else if live.isBusy {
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
                    let baseTitle = summary.title.isEmpty ? "Untitled Session" : summary.title
                    let title = (summary.isPinned ? "★ " : "") + baseTitle

                    let actions: [MobileComposerPaletteItem.ContextAction] = [
                        .init(
                            id: "pin.\(summary.id.uuidString)",
                            title: summary.isPinned ? "Unpin" : "Pin",
                            systemImage: summary.isPinned ? "pin.slash" : "pin",
                            perform: {
                                await onTogglePin(summary.id)
                                return true
                            }
                        ),
                        .init(
                            id: "delete.\(summary.id.uuidString)",
                            title: "Delete",
                            systemImage: "trash",
                            isDestructive: true,
                            perform: {
                                await onDeleteThread(summary.id)
                                return true
                            }
                        ),
                    ]

                    return MobileComposerPaletteItem(
                        id: "composer.session.\(summary.id.uuidString)",
                        title: title,
                        subtitle: metaParts.joined(separator: " · "),
                        providerIconID: summary.activeProviderID,
                        trailingText: relative,
                        isSelected: isActive,
                        kind: .action {
                            onSelectThread(summary)
                        },
                        contextActions: actions
                    )
                }
            }
        )
    }

    static func makePermissionModePage(
        providerID: NativeAgentProviderID? = nil,
        currentMode: NativeAgentPermissionMode,
        availableModes: [NativeAgentPermissionMode],
        onSelect: @escaping @MainActor (NativeAgentPermissionMode) -> Void
    ) -> MobileComposerPalettePage {
        let items = availableModes.map { mode in
            MobileComposerPaletteItem(
                id: "composer.permission.\(mode.rawValue)",
                title: mode.displayName,
                subtitle: providerID == .hermes ? mode.subtitle(for: providerID) : permissionSubtitle(for: mode),
                symbolName: permissionSymbol(for: mode),
                isSelected: mode == currentMode,
                kind: .action {
                    onSelect(mode)
                }
            )
        }
        return MobileComposerPalettePage(
            id: permissionsPageID,
            title: "Permission Mode",
            placeholder: "Filter permission modes…",
            loadItems: { query, _ in
                MobileComposerPaletteFilter.filter(items, query: query)
            }
        )
    }

    private static func permissionSubtitle(for mode: NativeAgentPermissionMode) -> String {
        switch mode {
        case .ask: "Prompt before edits and shell commands."
        case .autoEdit: "Approve file edits automatically; prompt for commands."
        case .auto: "Run tools automatically within workspace boundaries."
        case .fullAccess: "Allow tools and commands without confirmation."
        }
    }
}
