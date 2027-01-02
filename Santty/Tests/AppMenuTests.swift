import AppKit
import KeyboardShortcuts
import XCTest
@testable import Santty

@MainActor
final class AppMenuTests: XCTestCase {
    func testShowAgentsMenuAndPaletteUseConfigurableShortcut() throws {
        XCTAssertEqual(KeybindingAction.showAgents.defaultShortcut, .init(.m, modifiers: [.command, .shift]))
        try assertConfigurableShortcut(.showAgents, title: "Show Agents",
            selector: #selector(WorkspaceViewController.showAgentManager(_:)))
    }

    func testNewAgentPaneMenuAndPaletteUseConfigurableShortcut() throws {
        XCTAssertNil(KeybindingAction.newAgentSessionPane.defaultShortcut)
        XCTAssertEqual(KeybindingAction.newAgentSessionPane.groupTitle, "Panes")
        try assertConfigurableShortcut(.newAgentSessionPane, title: "New Agent Pane",
            selector: #selector(WorkspaceViewController.newAgentSessionPane(_:)))
    }

    func testOpenComposerPaletteMenuAndPaletteUseConfigurableShortcut() throws {
        XCTAssertEqual(KeybindingAction.openComposerPalette.defaultShortcut, .init(.p, modifiers: [.command, .shift]))
        XCTAssertEqual(KeybindingAction.openComposerPalette.groupTitle, "Panes")
        try assertConfigurableShortcut(.openComposerPalette, title: "Open Composer Palette",
            selector: #selector(WorkspaceViewController.openComposerPalette(_:)))
    }

    func testScrollMenuAndPaletteUseConfigurableShortcuts() throws {
        XCTAssertEqual(KeybindingAction.scrollUp.defaultShortcut, .init(.k, modifiers: [.control, .command]))
        XCTAssertEqual(KeybindingAction.scrollDown.defaultShortcut, .init(.j, modifiers: [.control, .command]))
        try assertConfigurableShortcut(.scrollUp, title: "Scroll Up",
            selector: #selector(WorkspaceViewController.scrollPaneUp(_:)))
        try assertConfigurableShortcut(.scrollDown, title: "Scroll Down",
            selector: #selector(WorkspaceViewController.scrollPaneDown(_:)))
    }

    func testNavigationHistoryMenuAndPaletteUseConfigurableShortcuts() throws {
        XCTAssertEqual(KeybindingAction.navigatePreviousPane.defaultShortcut, .init(.o, modifiers: [.command]))
        XCTAssertEqual(KeybindingAction.navigatePreviousPane.groupTitle, "Panes")
        try assertConfigurableShortcut(.navigatePreviousPane, title: "Go to Previous Pane",
            selector: #selector(WorkspaceViewController.navigatePreviousPane(_:)), menuTitle: "Pane")

        XCTAssertEqual(KeybindingAction.navigateNextPane.defaultShortcut, .init(.i, modifiers: [.command]))
        XCTAssertEqual(KeybindingAction.navigateNextPane.groupTitle, "Panes")
        try assertConfigurableShortcut(.navigateNextPane, title: "Go to Next Pane",
            selector: #selector(WorkspaceViewController.navigateNextPane(_:)), menuTitle: "Pane")

        XCTAssertEqual(KeybindingAction.navigatePreviousTab.defaultShortcut, .init(.o, modifiers: [.command, .shift]))
        XCTAssertEqual(KeybindingAction.navigatePreviousTab.groupTitle, "Tabs")
        try assertConfigurableShortcut(.navigatePreviousTab, title: "Go to Previous Tab",
            selector: #selector(WorkspaceViewController.navigatePreviousTab(_:)), menuTitle: "Tab")

        XCTAssertEqual(KeybindingAction.navigateNextTab.defaultShortcut, .init(.i, modifiers: [.command, .shift]))
        XCTAssertEqual(KeybindingAction.navigateNextTab.groupTitle, "Tabs")
        try assertConfigurableShortcut(.navigateNextTab, title: "Go to Next Tab",
            selector: #selector(WorkspaceViewController.navigateNextTab(_:)), menuTitle: "Tab")
    }

    private func assertConfigurableShortcut(_ action: KeybindingAction, title: String, selector: Selector, menuTitle: String = "Pane") throws {
        let name = action.shortcutName
        let previousShortcut = KeyboardShortcuts.getShortcut(for: name)
        let previousMainMenu = NSApp.mainMenu
        let previousWindowsMenu = NSApp.windowsMenu
        defer {
            KeyboardShortcuts.setShortcut(previousShortcut, for: name)
            NSApp.mainMenu = previousMainMenu
            NSApp.windowsMenu = previousWindowsMenu
        }
        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        for shortcut in [action.defaultShortcut, .init(.g, modifiers: [.control, .shift]), nil] {
            KeyboardShortcuts.setShortcut(shortcut, for: name)
            AppMenu.install(applicationTarget: NSObject(), workspaceTarget: workspace,
                commandPaletteAction: #selector(NSObject.description),
                checkForUpdatesAction: #selector(NSObject.description), settingsAction: #selector(NSObject.description))
            let menu = try XCTUnwrap(NSApp.mainMenu?.items.first { $0.submenu?.title == menuTitle }?.submenu)
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertEqual(item.action, selector)
            XCTAssertTrue(item.target === workspace)
            XCTAssertEqual(item.keyEquivalent, shortcut?.nsMenuItemKeyEquivalent ?? "")
            XCTAssertEqual(item.keyEquivalentModifierMask, shortcut?.modifiers ?? [])
            let command = try XCTUnwrap(workspace.debugCommandSnapshots.first { $0.id == action.commandID })
            XCTAssertEqual(command.title, title)
            XCTAssertEqual(command.shortcut, shortcut?.description)
        }
    }

    func testMaximizeMenuUsesConfigurableLocalShortcut() throws {
        let action = KeybindingAction.toggleMaximizeWindow
        let shortcutName = action.shortcutName
        let previousShortcut = KeyboardShortcuts.getShortcut(for: shortcutName)
        let previousMainMenu = NSApp.mainMenu
        let previousWindowsMenu = NSApp.windowsMenu
        defer {
            KeyboardShortcuts.setShortcut(previousShortcut, for: shortcutName)
            NSApp.mainMenu = previousMainMenu
            NSApp.windowsMenu = previousWindowsMenu
        }
        XCTAssertEqual(action.defaultShortcut, .init(.m, modifiers: [.command, .option]))
        KeyboardShortcuts.setShortcut(.init(.m, modifiers: [.command, .control]), for: shortcutName)
        let target = AppDelegate()
        AppMenu.install(
            applicationTarget: target, workspaceTarget: NSObject(),
            commandPaletteAction: #selector(NSObject.description),
            checkForUpdatesAction: #selector(NSObject.description),
            settingsAction: #selector(NSObject.description)
        )
        let item = try XCTUnwrap(NSApp.windowsMenu?.item(withTitle: action.title))
        XCTAssertTrue(item.target === target)
        XCTAssertEqual(item.action, #selector(AppDelegate.toggleMaximizeWindow(_:)))
        XCTAssertEqual(item.keyEquivalent, "m")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .control])
    }

    func testMainMenuIncludesEditMenuWithStandardEditingShortcuts() throws {
        let previousMainMenu = NSApp.mainMenu
        let previousWindowsMenu = NSApp.windowsMenu
        defer {
            NSApp.mainMenu = previousMainMenu
            NSApp.windowsMenu = previousWindowsMenu
        }

        let target = NSObject()
        let workspace = WorkspaceViewController()
        AppMenu.install(
            applicationTarget: target,
            workspaceTarget: workspace,
            commandPaletteAction: #selector(NSObject.description),
            checkForUpdatesAction: #selector(NSObject.description),
            settingsAction: #selector(NSObject.description)
        )

        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        let paneMenu = try XCTUnwrap(mainMenu.items.first { $0.submenu?.title == "Pane" }?.submenu)
        XCTAssertEqual(paneMenu.item(withTitle: "New Workspaces Pane")?.action,
            #selector(WorkspaceViewController.newWorkspacesPane(_:)))
        XCTAssertEqual(paneMenu.item(withTitle: "New Terminal Pane")?.action,
            #selector(WorkspaceViewController.newTerminalPane(_:)))
        XCTAssertEqual(paneMenu.item(withTitle: "New Local Workspace")?.action,
            #selector(WorkspaceViewController.newWorkspace(_:)))
        XCTAssertEqual(paneMenu.item(withTitle: "New Remote Herdr Workspace…")?.action,
            #selector(WorkspaceViewController.newRemoteHerdrWorkspace(_:)))
        XCTAssertEqual(paneMenu.item(withTitle: "New Herdr Workspace")?.action,
            #selector(WorkspaceViewController.newHerdrWorkspace(_:)))
        XCTAssertNil(KeybindingAction.newWorkspace.defaultShortcut)
        XCTAssertEqual(paneMenu.item(withTitle: "Close Workspace")?.action,
            #selector(WorkspaceViewController.closeWorkspace(_:)))
        XCTAssertNil(KeybindingAction.closeWorkspace.defaultShortcut)
        XCTAssertEqual(KeybindingAction.closeWorkspace.rawValue, "closeWorkspace")
        XCTAssertEqual(paneMenu.item(withTitle: "Rename Workspace")?.action,
            #selector(WorkspaceViewController.renameWorkspace(_:)))
        XCTAssertNil(KeybindingAction.renameWorkspace.defaultShortcut)
        let tabMenu = try XCTUnwrap(mainMenu.items.first { $0.submenu?.title == "Tab" }?.submenu)
        XCTAssertEqual(tabMenu.item(withTitle: "Rename Tab")?.action,
            #selector(WorkspaceViewController.renameTab(_:)))
        XCTAssertNil(KeybindingAction.renameTab.defaultShortcut)
        XCTAssertEqual(paneMenu.item(withTitle: "Rename Pane...")?.action,
            #selector(WorkspaceViewController.renamePane(_:)))
        let editMenu = try XCTUnwrap(
            mainMenu.items.first { $0.submenu?.title == "Edit" }?.submenu
        )

        func assertItem(
            _ title: String,
            keyEquivalent: String,
            action: Selector,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let item = editMenu.item(withTitle: title)
            XCTAssertNotNil(item, "Missing Edit menu item \(title)", file: file, line: line)
            XCTAssertEqual(item?.keyEquivalent, keyEquivalent, file: file, line: line)
            XCTAssertEqual(item?.action, action, file: file, line: line)
            // Nil target keeps the action on the responder chain so the
            // first responder (WKWebView, text field, terminal) receives it.
            XCTAssertNil(item?.target, file: file, line: line)
        }

        assertItem("Undo", keyEquivalent: "z", action: NSSelectorFromString("undo:"))
        assertItem("Redo", keyEquivalent: "Z", action: NSSelectorFromString("redo:"))
        assertItem("Cut", keyEquivalent: "x", action: #selector(NSText.cut(_:)))
        assertItem("Copy", keyEquivalent: "c", action: #selector(NSText.copy(_:)))
        assertItem("Paste", keyEquivalent: "v", action: #selector(NSText.paste(_:)))
        assertItem("Select All", keyEquivalent: "a", action: #selector(NSText.selectAll(_:)))

        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 480, height: 160))
        let window = NSWindow(contentRect: composer.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = composer
        defer { window.contentView = nil }
        XCTAssertTrue(window.makeFirstResponder(composer.textView))
        composer.textView.insertText("草稿", replacementRange: NSRange(location: 0, length: 0))
        for (title, expected) in [("Undo", ""), ("Redo", "草稿")] {
            let item = try XCTUnwrap(editMenu.item(withTitle: title))
            let action = try XCTUnwrap(item.action)
            XCTAssertTrue(window.firstResponder?.tryToPerform(action, with: item) == true)
            XCTAssertEqual(composer.textView.string, expected)
        }
    }
}
