import AppKit

enum PaletteItemKind: String, CaseIterable {
    case agent = "Agent"
    case workspace = "Workspace"
    case tab = "Tab"
    case pane = "Pane"
    case command = "Command"
}

enum AppCommandBadgeStyle: String, Equatable, Sendable {
    case skill
    case file
    case folder
}

struct AppCommandBadge: Equatable, Sendable {
    let text: String
    let style: AppCommandBadgeStyle

    static let skill = Self(text: "Skill", style: .skill)
    static let file = Self(text: "File", style: .file)
    static let folder = Self(text: "Folder", style: .folder)
}

struct AppCommand {
    let id: String
    let title: String
    let shortcut: String?
    let isEnabled: Bool
    var kind: PaletteItemKind = .command
    var subtitle: String? = nil
    var symbol: String? = nil
    var brandIcon: BrandIcon? = nil
    var badge: AppCommandBadge? = nil
    var isCurrent: Bool = false
    var isInCurrentWorkspace: Bool = false
    /// When set, selecting this command pushes the returned page onto the Command Palette stack
    /// instead of dismissing the palette.
    var opensSubpage: (@MainActor () -> CommandPalettePage)? = nil
    let perform: @MainActor () -> Void
}

struct AppCommandSnapshot: Equatable {
    let id: String
    let title: String
    let shortcut: String?
    let isEnabled: Bool
    var kind: PaletteItemKind = .command
    var subtitle: String? = nil
    var symbol: String? = nil
    var brandIcon: BrandIcon? = nil
    var badge: AppCommandBadge? = nil
    var isCurrent: Bool = false
    var isInCurrentWorkspace: Bool = false
}

extension AppCommand {
    var paletteSnapshot: AppCommandSnapshot {
        .init(
            id: id, title: title, shortcut: shortcut, isEnabled: isEnabled, kind: kind,
            subtitle: subtitle, symbol: symbol, brandIcon: brandIcon, badge: badge,
            isCurrent: isCurrent, isInCurrentWorkspace: isInCurrentWorkspace)
    }
}

enum CommandPaletteFilter {
    static func results(_ items: [AppCommand], query: String, kind: PaletteItemKind?)
        -> [AppCommand]
    {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.enumerated().compactMap { index, item -> (Int, Int, AppCommand)? in
            guard item.isEnabled, kind == nil || kind == item.kind else { return nil }
            if query.isEmpty {
                guard
                    kind != nil || item.kind == .workspace
                        || item.kind == .command
                        || (item.kind == .tab && item.isInCurrentWorkspace)
                else { return nil }
                return (0, index, item)
            }
            let fields = [item.title, item.subtitle ?? "", item.badge?.text ?? ""].joined(separator: " ").lowercased()
            guard
                query.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy({
                    matches(query: String($0), title: fields)
                })
            else { return nil }
            let title = item.title.lowercased()
            let normalized = query.lowercased()
            let rank =
                title == normalized
                ? 0 : title.hasPrefix(normalized) ? 1 : title.contains(normalized) ? 2 : 3
            return (rank * 2 + (item.isInCurrentWorkspace ? 0 : 1), index, item)
        }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    }

    static func matches(query: String, title: String) -> Bool {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedQuery.isEmpty else {
            return true
        }

        let normalizedTitle = title.lowercased()
        if normalizedTitle.contains(normalizedQuery) {
            return true
        }

        var titleIndex = normalizedTitle.startIndex
        for queryCharacter in normalizedQuery {
            guard let matchIndex = normalizedTitle[titleIndex...].firstIndex(of: queryCharacter)
            else {
                return false
            }

            titleIndex = normalizedTitle.index(after: matchIndex)
        }

        return true
    }
}
