import SanttyAgentClient
import SwiftUI

/// Lightweight helpers using only iOS system colors and SF Symbols to keep
/// Workspaces, Tabs, Panes, and Add Host visually consistent.
enum MobileSystemPresentation {
    static func hostSymbol(for name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("macbook") || lower.contains("laptop") {
            return "laptopcomputer"
        }
        if lower.contains("linux") || lower.contains("server") || lower.contains("ubuntu")
            || lower.contains("debian") || lower.contains("vps") || lower.contains("box") {
            return "server.rack"
        }
        return "desktopcomputer"
    }

    static func workspaceColor(for workspace: MobileWorkspaceItem, index: Int) -> Color {
        if workspace.isSidebar { return .indigo }
        if workspace.remoteCoreID != nil { return .teal }
        let palette: [Color] = [.blue, .purple, .teal, .orange, .pink, .indigo]
        return palette[abs(index) % palette.count]
    }

    static func paneSymbol(for pane: MobileWorkspacePane) -> String {
        switch pane.kind {
        case .herdrTerminal:
            let lower = pane.displayTitle.lowercased()
            if lower == "git" || lower.contains("git") {
                return "arrow.triangle.branch"
            }
            return "apple.terminal"
        case .localTerminal:
            return "laptopcomputer"
        case .agentSession:
            return "sparkles"
        case .agents:
            return "tray.full"
        case .browser:
            return "globe"
        case .workspaces:
            return "square.grid.2x2"
        }
    }

    static func paneIconColor(for pane: MobileWorkspacePane, isFocused: Bool) -> Color {
        switch pane.kind {
        case .agentSession:
            return .purple
        case .herdrTerminal:
            let lower = pane.displayTitle.lowercased()
            if lower == "git" || lower.contains("git") { return .teal }
            return isFocused ? .accentColor : .secondary
        case .localTerminal:
            return .secondary
        case .agents:
            return .orange
        case .browser:
            return .blue
        case .workspaces:
            return .secondary
        }
    }

    static func tabCountLabel(_ count: Int) -> String {
        count == 1 ? "1 tab" : "\(count) tabs"
    }

    static func paneCountLabel(_ count: Int) -> String {
        count == 1 ? "1 pane" : "\(count) panes"
    }
}
