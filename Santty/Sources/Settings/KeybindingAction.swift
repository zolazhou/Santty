import AppKit
import KeyboardShortcuts

enum KeybindingAction: String, CaseIterable, Identifiable {
    case showAgents
    case toggleSidebar
    case toggleMaximizeWindow
    case splitPaneHorizontally
    case splitPaneVertically
    case equalizePaneSplits
    case movePaneDividerUp
    case movePaneDividerDown
    case movePaneDividerLeft
    case movePaneDividerRight
    case focusPreviousPane
    case focusNextPane
    case navigatePreviousPane
    case navigateNextPane
    case focusLeftPane
    case focusRightPane
    case focusAbovePane
    case focusBelowPane
    case movePaneLeft
    case movePaneRight
    case movePaneUp
    case movePaneDown
    case newAgentSessionPane
    case openComposerPalette
    case newBrowserPane
    case focusBrowserLocation
    case convertPaneToBrowser
    case convertPaneToTerminal
    case toggleFloatingPane
    case detachPane
    case attachDetachedPane
    case scrollUp
    case scrollDown
    case enterScrollMode
    case autoResizePane
    case closePane
    case newWorkspace
    case renameWorkspace
    case closeWorkspace
    case newTab
    case renameTab
    case closeTab
    case focusPreviousTab
    case focusNextTab
    case navigatePreviousTab
    case navigateNextTab

    var id: String { rawValue }

    var commandID: String {
        switch self {
        case .showAgents: "agents.show"
        case .newWorkspace: "workspace.new"
        case .renameWorkspace: "workspace.rename"
        case .closeWorkspace: "workspace.close"

        case .toggleSidebar: "sidebar.toggle"
        case .toggleMaximizeWindow:
            "window.zoom"
        case .splitPaneHorizontally:
            "pane.split.horizontal"
        case .splitPaneVertically:
            "pane.split.vertical"
        case .equalizePaneSplits:
            "pane.resize.equalize"
        case .movePaneDividerUp:
            "pane.resize.up"
        case .movePaneDividerDown:
            "pane.resize.down"
        case .movePaneDividerLeft:
            "pane.resize.left"
        case .movePaneDividerRight:
            "pane.resize.right"
        case .focusPreviousPane:
            "pane.focus.previous"
        case .focusNextPane:
            "pane.focus.next"
        case .navigatePreviousPane:
            "pane.history.previous"
        case .navigateNextPane:
            "pane.history.next"
        case .focusLeftPane:
            "pane.focus.left"
        case .focusRightPane:
            "pane.focus.right"
        case .focusAbovePane:
            "pane.focus.above"
        case .focusBelowPane:
            "pane.focus.below"
        case .movePaneLeft:
            "pane.move.left"
        case .movePaneRight:
            "pane.move.right"
        case .movePaneUp:
            "pane.move.up"
        case .movePaneDown:
            "pane.move.down"
        case .newAgentSessionPane:
            "pane.agentSession.new"
        case .openComposerPalette:
            "pane.agentSession.composerPalette"
        case .newBrowserPane:
            "pane.browser.new"
        case .focusBrowserLocation:
            "pane.browser.location"
        case .convertPaneToBrowser:
            "pane.browser.convert"
        case .convertPaneToTerminal:
            "pane.terminal.convert"
        case .toggleFloatingPane:
            "pane.floating.toggle"
        case .detachPane:
            "pane.detach"
        case .attachDetachedPane:
            "pane.detached.attach"
        case .scrollUp:
            "pane.scroll.up"
        case .scrollDown:
            "pane.scroll.down"
        case .enterScrollMode:
            "pane.scrollMode.enter"
        case .autoResizePane:
            "pane.autoResize"
        case .closePane:
            "pane.close"
        case .newTab:
            "tab.new"
        case .renameTab:
            "tab.rename"
        case .closeTab:
            "tab.close"
        case .focusPreviousTab:
            "tab.focus.previous"
        case .focusNextTab:
            "tab.focus.next"
        case .navigatePreviousTab:
            "tab.history.previous"
        case .navigateNextTab:
            "tab.history.next"
        }
    }

    var title: String {
        switch self {
        case .showAgents: "Show Agents"
        case .newWorkspace: "New Workspace"
        case .renameWorkspace: "Rename Workspace"
        case .closeWorkspace: "Close Workspace"

        case .toggleSidebar: "Toggle Sidebar"
        case .toggleMaximizeWindow:
            "Toggle Maximize Window"
        case .splitPaneHorizontally:
            "Split Horizontally"
        case .splitPaneVertically:
            "Split Vertically"
        case .equalizePaneSplits:
            "Equalize Splits"
        case .movePaneDividerUp:
            "Move Divider Up"
        case .movePaneDividerDown:
            "Move Divider Down"
        case .movePaneDividerLeft:
            "Move Divider Left"
        case .movePaneDividerRight:
            "Move Divider Right"
        case .focusPreviousPane:
            "Focus Previous Pane"
        case .focusNextPane:
            "Focus Next Pane"
        case .navigatePreviousPane:
            "Go to Previous Pane"
        case .navigateNextPane:
            "Go to Next Pane"
        case .focusLeftPane:
            "Focus Left Pane"
        case .focusRightPane:
            "Focus Right Pane"
        case .focusAbovePane:
            "Focus Above Pane"
        case .focusBelowPane:
            "Focus Below Pane"
        case .movePaneLeft:
            "Move Pane Left"
        case .movePaneRight:
            "Move Pane Right"
        case .movePaneUp:
            "Move Pane Up"
        case .movePaneDown:
            "Move Pane Down"
        case .newAgentSessionPane:
            "New Agent Pane"
        case .openComposerPalette:
            "Open Composer Palette"
        case .newBrowserPane:
            "New Browser Pane"
        case .focusBrowserLocation:
            "Focus Location Bar"
        case .convertPaneToBrowser:
            "Switch Pane to Browser"
        case .convertPaneToTerminal:
            "Switch Pane to Terminal"
        case .toggleFloatingPane:
            "Toggle Floating Pane"
        case .detachPane:
            "Detach Pane"
        case .attachDetachedPane:
            "Attach Detached Pane"
        case .scrollUp:
            "Scroll Up"
        case .scrollDown:
            "Scroll Down"
        case .enterScrollMode:
            "Enter Scroll Mode"
        case .autoResizePane:
            "Auto Resize"
        case .closePane:
            "Close Pane"
        case .newTab:
            "New Tab"
        case .renameTab:
            "Rename Tab"
        case .closeTab:
            "Close Tab"
        case .focusPreviousTab:
            "Previous Tab"
        case .focusNextTab:
            "Next Tab"
        case .navigatePreviousTab:
            "Go to Previous Tab"
        case .navigateNextTab:
            "Go to Next Tab"
        }
    }

    var groupTitle: String {
        switch self {
        case .newWorkspace, .renameWorkspace, .closeWorkspace: "Workspaces"
        case .toggleMaximizeWindow, .toggleSidebar, .showAgents:
            "Application"
        case .splitPaneHorizontally, .splitPaneVertically, .equalizePaneSplits,
            .movePaneDividerUp, .movePaneDividerDown, .movePaneDividerLeft,
            .movePaneDividerRight, .focusPreviousPane, .focusNextPane,
            .navigatePreviousPane, .navigateNextPane, .focusLeftPane,
            .focusRightPane, .focusAbovePane, .focusBelowPane, .movePaneLeft,
            .movePaneRight, .movePaneUp, .movePaneDown, .newAgentSessionPane,
            .openComposerPalette, .newBrowserPane, .focusBrowserLocation,
            .convertPaneToBrowser, .convertPaneToTerminal, .toggleFloatingPane, .detachPane,
            .attachDetachedPane, .scrollUp, .scrollDown, .enterScrollMode, .autoResizePane, .closePane:
            "Panes"
        case .newTab, .renameTab, .closeTab, .focusPreviousTab, .focusNextTab,
            .navigatePreviousTab, .navigateNextTab:
            "Tabs"
        }
    }

    var defaultShortcut: KeyboardShortcuts.Shortcut? {
        switch self {
        case .showAgents: .init(.m, modifiers: [.command, .shift])
        case .toggleSidebar: .init(.b, modifiers: [.command])
        case .renameTab: nil
        case .newWorkspace, .renameWorkspace, .closeWorkspace: nil
        case .toggleMaximizeWindow:
            .init(.m, modifiers: [.command, .option])
        case .splitPaneHorizontally:
            .init(.backslash, modifiers: [.command, .shift])
        case .splitPaneVertically:
            .init(.minus, modifiers: [.command, .shift])
        case .equalizePaneSplits:
            .init(.equal, modifiers: [.command, .shift])
        case .movePaneDividerUp:
            .init(.k, modifiers: [.command, .shift])
        case .movePaneDividerDown:
            .init(.j, modifiers: [.command, .shift])
        case .movePaneDividerLeft:
            .init(.h, modifiers: [.command, .shift])
        case .movePaneDividerRight:
            .init(.l, modifiers: [.command, .shift])
        case .focusPreviousPane:
            .init(.leftBracket, modifiers: [.command])
        case .focusNextPane:
            .init(.rightBracket, modifiers: [.command])
        case .navigatePreviousPane:
            .init(.o, modifiers: [.command])
        case .navigateNextPane:
            .init(.i, modifiers: [.command])
        case .focusLeftPane:
            .init(.h, modifiers: [.control])
        case .focusRightPane:
            .init(.l, modifiers: [.control])
        case .focusAbovePane:
            .init(.k, modifiers: [.control])
        case .focusBelowPane:
            .init(.j, modifiers: [.control])
        case .movePaneLeft:
            .init(.h, modifiers: [.option, .command])
        case .movePaneRight:
            .init(.l, modifiers: [.option, .command])
        case .movePaneUp:
            .init(.k, modifiers: [.option, .command])
        case .movePaneDown:
            .init(.j, modifiers: [.option, .command])
        case .newAgentSessionPane, .newBrowserPane, .convertPaneToBrowser, .convertPaneToTerminal:
            nil
        case .openComposerPalette:
            .init(.p, modifiers: [.command, .shift])
        case .focusBrowserLocation:
            .init(.l, modifiers: [.command])
        case .toggleFloatingPane:
            .init(.f, modifiers: [.command, .shift])
        case .detachPane, .attachDetachedPane:
            nil
        case .scrollUp:
            .init(.k, modifiers: [.control, .command])
        case .scrollDown:
            .init(.j, modifiers: [.control, .command])
        case .enterScrollMode:
            .init(.s, modifiers: [.command, .shift])
        case .autoResizePane:
            .init(.r, modifiers: [.command, .shift])
        case .closePane:
            .init(.w, modifiers: [.command])
        case .newTab:
            .init(.t, modifiers: [.command])
        case .closeTab:
            .init(.w, modifiers: [.command, .shift])
        case .focusPreviousTab:
            .init(.leftBracket, modifiers: [.command, .shift])
        case .focusNextTab:
            .init(.rightBracket, modifiers: [.command, .shift])
        case .navigatePreviousTab:
            .init(.o, modifiers: [.command, .shift])
        case .navigateNextTab:
            .init(.i, modifiers: [.command, .shift])
        }
    }

    var isDirectionalFocusPane: Bool {
        switch self {
        case .focusLeftPane, .focusRightPane, .focusAbovePane, .focusBelowPane: true
        default: false
        }
    }

    @MainActor
    var shortcutName: KeyboardShortcuts.Name {
        let name = KeyboardShortcuts.Name("Santty.\(rawValue)", initial: defaultShortcut)
        KeyboardShortcuts.disable(name)
        return name
    }
}

@MainActor
enum KeybindingSettings {
    static let didChangeNotification = Notification.Name("SanttyKeybindingSettingsDidChange")
    static let defaultsMigrationVersionKey = "Santty.keybindingDefaultsMigrationVersion"
    private static let currentDefaultsMigrationVersion = 1

    static func migrateLegacyFocusDefaultsIfNeeded(defaults: UserDefaults = .standard) {
        guard defaults.integer(forKey: defaultsMigrationVersionKey) < currentDefaultsMigrationVersion
        else {
            return
        }

        let legacyDefaults: [(KeybindingAction, KeyboardShortcuts.Shortcut)] = [
            (.focusLeftPane, .init(.h, modifiers: [.command])),
            (.focusRightPane, .init(.l, modifiers: [.command])),
            (.focusAbovePane, .init(.k, modifiers: [.command])),
            (.focusBelowPane, .init(.j, modifiers: [.command])),
            (.focusBrowserLocation, .init(.l, modifiers: [.control])),
        ]

        for (action, legacyShortcut) in legacyDefaults {
            let defaultsKey = "KeyboardShortcuts_Santty.\(action.rawValue)"
            guard defaults.object(forKey: defaultsKey) != nil else { continue }
            if KeyboardShortcuts.getShortcut(for: action.shortcutName) == legacyShortcut {
                KeyboardShortcuts.setShortcut(action.defaultShortcut, for: action.shortcutName)
                KeyboardShortcuts.disable(action.shortcutName)
            }
        }

        defaults.set(currentDefaultsMigrationVersion, forKey: defaultsMigrationVersionKey)
    }

    static func shortcut(for action: KeybindingAction) -> KeyboardShortcuts.Shortcut? {
        KeyboardShortcuts.getShortcut(for: action.shortcutName)
    }

    static func effectiveShortcut(for action: KeybindingAction) -> KeyboardShortcuts.Shortcut? {
        shortcut(for: action)
    }

    static func resetShortcut(for action: KeybindingAction) {
        KeyboardShortcuts.reset(action.shortcutName)
        notifyChange(for: action)
    }

    static func resetAllShortcuts() {
        let names = KeybindingAction.allCases.map { $0.shortcutName }
        KeyboardShortcuts.reset(names)
        KeyboardShortcuts.disable(names)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func notifyChange(for action: KeybindingAction) {
        KeyboardShortcuts.disable(action.shortcutName)
        NotificationCenter.default.post(name: didChangeNotification, object: action)
    }

    static func displayShortcut(for action: KeybindingAction) -> String? {
        effectiveShortcut(for: action)?.description
    }

    static func actions(matching event: NSEvent) -> [KeybindingAction] {
        guard let eventShortcut = KeyboardShortcuts.Shortcut(event: event) else {
            return []
        }

        return KeybindingAction.allCases.filter {
            effectiveShortcut(for: $0) == eventShortcut
        }
    }

    static func action(matching event: NSEvent) -> KeybindingAction? {
        actions(matching: event).first
    }

    static func isNvimNavigatorChord(_ event: NSEvent) -> Bool {
        guard let shortcut = KeyboardShortcuts.Shortcut(event: event),
            shortcut.modifiers == [.control]
        else {
            return false
        }
        return shortcut.key == .h || shortcut.key == .j || shortcut.key == .k || shortcut.key == .l
    }

    static func applyShortcut(for action: KeybindingAction, to menuItem: NSMenuItem) {
        guard let shortcut = effectiveShortcut(for: action),
            let keyEquivalent = shortcut.nsMenuItemKeyEquivalent
        else {
            menuItem.keyEquivalent = ""
            menuItem.keyEquivalentModifierMask = []
            return
        }

        menuItem.keyEquivalent = keyEquivalent
        menuItem.keyEquivalentModifierMask = shortcut.modifiers
    }
}
