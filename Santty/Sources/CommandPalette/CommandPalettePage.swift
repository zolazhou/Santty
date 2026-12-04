import AppKit
import Foundation

/// Controls the size and screen placement when presenting `CommandPaletteWindowController`.
@MainActor
struct CommandPalettePresentation {
    enum Anchor {
        /// Default Command Palette placement centered in the upper portion of `parentWindow`.
        case centeredInWindow
        /// Explicit bottom-left origin in screen coordinates (clamped inside visible screen frame).
        case screenOrigin(NSPoint)
        /// Placed directly above `view`, aligned horizontally with `view` and separated by `spacing`.
        case aboveView(NSView, spacing: CGFloat = 8)
    }

    var size: NSSize?
    var anchor: Anchor

    static let centered = CommandPalettePresentation(size: nil, anchor: .centeredInWindow)

    static func frame(origin: NSPoint, size: NSSize) -> CommandPalettePresentation {
        CommandPalettePresentation(size: size, anchor: .screenOrigin(origin))
    }

    static func above(
        _ view: NSView,
        width: CGFloat? = nil,
        height: CGFloat = 360,
        spacing: CGFloat = 8
    ) -> CommandPalettePresentation {
        let resolvedWidth = width ?? max(340, view.bounds.width)
        return CommandPalettePresentation(
            size: NSSize(width: resolvedWidth, height: height),
            anchor: .aboveView(view, spacing: spacing)
        )
    }
}

/// A single level in Santty's Raycast-style multi-level Command Palette navigation stack.
/// Future levels (e.g., Model+Reasoning picker, Switch Agent, Action menus, Workspace switcher)
/// can push onto the same stack with uniform keyboard navigation and focus restoration.
@MainActor
struct CommandPalettePage {
    enum FilterControl: Equatable {
        case none
        case segmented(labels: [String], initialIndex: Int)
    }

    typealias AsyncReloadAction = @MainActor () async -> Bool

    let id: String
    let title: String
    let searchPlaceholder: String
    let filterControl: FilterControl
    let footerHints: String?
    let emptyMessage: @MainActor (_ query: String, _ filterIndex: Int) -> String
    let loadItems: @MainActor (_ query: String, _ filterIndex: Int) async -> [AppCommand]
    /// Synchronously inspects a key event for page-specific secondary shortcuts (e.g. `⌘P` pin, `⌘⌫` delete).
    /// Return `nil` if the event is not handled (so normal typing passes into the search field),
    /// or return an async closure whose `Bool` return value indicates whether the page should reload.
    let keyAction: (@MainActor (_ event: NSEvent, _ selectedItem: AppCommand?) -> AsyncReloadAction?)?

    init(
        id: String,
        title: String,
        searchPlaceholder: String = "Search…",
        filterControl: FilterControl = .none,
        footerHints: String? = nil,
        emptyMessage: @escaping @MainActor (_ query: String, _ filterIndex: Int) -> String = { query, _ in
            query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "No items"
                : "No matches for \"\(query)\""
        },
        loadItems: @escaping @MainActor (_ query: String, _ filterIndex: Int) async -> [AppCommand],
        keyAction: (@MainActor (_ event: NSEvent, _ selectedItem: AppCommand?) -> AsyncReloadAction?)? = nil
    ) {
        self.id = id
        self.title = title
        self.searchPlaceholder = searchPlaceholder
        self.filterControl = filterControl
        self.footerHints = footerHints
        self.emptyMessage = emptyMessage
        self.loadItems = loadItems
        self.keyAction = keyAction
    }
}
