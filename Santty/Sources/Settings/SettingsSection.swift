import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General"
    case appearance = "Appearance"
    case terminal = "Terminal"
    case inputSources = "Input Sources"
    case keybindings = "Shortcuts"
    case agents = "Agents"
    case machines = "Machines"
    case herdr = "Herdr"
    case mobile = "Mobile"

    var id: Self { self }
    var title: String { rawValue }

    var systemImageName: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "circle.lefthalf.filled"
        case .terminal: "terminal"
        case .inputSources: "globe"
        case .keybindings: "keyboard"
        case .agents: "sparkles"
        case .machines: "desktopcomputer"
        case .herdr: "network"
        case .mobile: "iphone.radiowaves.left.and.right"
        }
    }

    @MainActor
    var settings: [String] {
        switch self {
        case .general:
            var items = ["Preview Markdown files in Santty", "Command Line", "Read terminal panes", "Manage panes and layout", "Send terminal input"]
            if AppUpdater.shared.isAvailable { items.append("Automatically check for updates") }
            return items
        case .appearance:
            var items = ["Accent color", "Active tab", "Active border width", "Pane corner radius",
                         "Edge padding", "Divider thickness", "Hide window frame", "Window corner radius"]
            if #available(macOS 26, *) { items.insert("Interface style", at: 0) }
            return items
        case .terminal: return ["Theme", "Font", "Font size", "Padding", "Padding fill", "Rendering engine"]
        case .inputSources: return ["English input source", "Command Palette", "Switch by foreground program", "Program Rules"]
        case .keybindings: return KeybindingAction.allCases.map(\.title)
        case .agents: return ["Body font", "Code font", "Font size"]
        case .machines: return ["Add Machine"]
        case .herdr: return ["Lines to restore on attach", "Herdr Profiles", "Diagnostics"]
        case .mobile: return ["Allow Santty iOS Access", "Port", "Keep santtyd Running at Login"]
        }
    }
}

enum SettingsDetail: String, CaseIterable {
    case shell = "Shell Setup"
    case builtIn = "Built-in Agents"
    case adapters = "ACP Adapters"
    case commands = "Custom Commands"
    case skill = "Santty Skill"
    case composer = "Composer"
    case git = "Git Writing"
    case daemon = "Background Daemon"
    case connection = "Connection Details"

    var section: SettingsSection {
        switch self {
        case .shell: .general
        case .connection: .herdr
        default: .agents
        }
    }

    var keywords: String {
        switch self {
        case .shell: "CLI PATH zsh install"
        case .builtIn: NativeAgentProviderDescriptor.builtInDefaults.map(\.displayName).joined(separator: " ") + " executable"
        case .adapters: "registry install"
        case .commands: "ACP executable arguments"
        case .skill: "Codex Claude Code install permissions"
        case .composer: "accessory button palette slash command shortcut grammar spelling inline completions writing suggestions Ollama LM Studio"
        case .git: "commit messages model writer CLI templates pull requests"
        case .daemon: "santtyd sessions remote machines"
        case .connection: "hc executable path core session reconnect"
        }
    }
}

struct SettingsDestination: Hashable, Identifiable {
    let section: SettingsSection
    var detail: SettingsDetail?
    var row: String?

    var id: Self { self }
    var title: String { row ?? detail?.rawValue ?? section.title }

    private var keywords: String {
        if let detail { return detail.keywords }
        switch row {
        case "Add Machine": return "Transport LAN Tailscale Relay Pairing JSON"
        case "Command Line": return "CLI install"
        case "Read terminal panes", "Manage panes and layout", "Send terminal input": return "CLI permissions"
        case "Command Palette": return "Switch to English when opened"
        case "Lines to restore on attach": return "Terminal history"
        default: return ""
        }
    }

    @MainActor
    static func results(for query: String) -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return SettingsSection.allCases.flatMap { section -> [Self] in
            let root = Self(section: section)
            guard !term.isEmpty else { return [root] }
            let rows = section.settings.map { Self(section: section, row: $0) }
            let pages = SettingsDetail.allCases.filter { $0.section == section }.map { Self(section: section, detail: $0) }
            return ([root] + rows + pages).filter {
                $0.title.localizedCaseInsensitiveContains(term)
                    || $0.keywords.localizedCaseInsensitiveContains(term)
            }
        }
    }
}
