import SwiftUI

/// Responsive layout mode aligned with `pixcall-ios`'s `BrowseSplitCoordinator`:
/// - `.compact`: single-column `NavigationStack` (iPhone portrait / folded Duo / narrow split)
/// - `.regular`: side-by-side `NavigationSplitView` (iPad / unfolded Duo / wide landscape)
enum MobileLayoutMode: Equatable, Sendable {
    case compact
    case regular

    static func resolve(horizontalSizeClass: UserInterfaceSizeClass?) -> MobileLayoutMode {
        horizontalSizeClass == .regular ? .regular : .compact
    }

    static let sidebarMinWidth: CGFloat = 280
    static let sidebarIdealWidth: CGFloat = 340
    static let sidebarMaxWidth: CGFloat = 420
}

/// Pure navigation stack split/merge helpers for preserving state across compact ↔ regular
/// size-class transitions (e.g. folding/unfolding iPhone Duo or resizing iPad Split View).
enum MobileWorkspaceSplitNavigationState {
    static func isDetailRoute(_ route: WorkspaceRoute) -> Bool {
        switch route {
        case .workspacePane, .directTerminal, .directAgent:
            true
        case .workspaceTabs, .hostAllPanes:
            false
        }
    }

    static func splitCompactPath(_ path: [WorkspaceRoute]) -> (sidebar: [WorkspaceRoute], detail: WorkspaceRoute?) {
        var sidebar: [WorkspaceRoute] = []
        var detail: WorkspaceRoute?
        for route in path {
            if isDetailRoute(route) {
                detail = route
            } else if !sidebar.contains(route) {
                sidebar.append(route)
            }
        }
        return (sidebar, detail)
    }

    static func mergeRegularState(sidebar: [WorkspaceRoute], detail: WorkspaceRoute?) -> [WorkspaceRoute] {
        var merged: [WorkspaceRoute] = []
        for route in sidebar where !isDetailRoute(route) && !merged.contains(route) {
            merged.append(route)
        }
        if let detail, !merged.contains(detail) {
            merged.append(detail)
        }
        return merged
    }
}

enum MobileInboxSplitNavigationState {
    static func splitCompactPath(_ path: [MobileInboxRoute]) -> MobileInboxRoute? {
        path.last
    }

    static func mergeRegularSelection(_ selected: MobileInboxRoute?) -> [MobileInboxRoute] {
        selected.map { [$0] } ?? []
    }
}
