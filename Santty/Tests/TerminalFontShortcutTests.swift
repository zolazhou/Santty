import AppKit
import XCTest
@testable import Santty

@MainActor
final class TerminalFontShortcutTests: XCTestCase {
    private func fixture() throws -> (NativeTerminalScrollView, NSWindow) {
        let view = NativeTerminalScrollView(driver: try GhosttyVTDriver(), frame: .init(x: 0, y: 0, width: 640, height: 250))
        view.feed("font-shortcut sentinel 中文🙂")
        let window = NSWindow(contentRect: view.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = view
        XCTAssertTrue(window.makeFirstResponder(view.renderer))
        XCTAssertTrue(view.hostActions.canPerform(.zoom), "Positive control: focused published page permits direct zoom")
        return (view, window)
    }

    private func key(_ text: String, ignoring: String? = nil, flags: NSEvent.ModifierFlags = .command,
                     code: UInt16, window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 1, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: ignoring ?? text, isARepeat: false, keyCode: code))
    }

    private func mainMenu() throws -> NSMenu {
        let target = NSObject()
        AppMenu.install(applicationTarget: target, workspaceTarget: target,
            commandPaletteAction: Selector(("testPalette:")), checkForUpdatesAction: Selector(("testUpdates:")),
            settingsAction: Selector(("testSettings:")))
        return try XCTUnwrap(NSApp.mainMenu)
    }

    func testMainMenuDeclaresResponderChainFontShortcuts() throws {
        let oldMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = oldMenu }
        let menu = try mainMenu()
        let view = try XCTUnwrap(menu.items.first { $0.submenu?.title == "View" }?.submenu,
            "Production must install its font actions, not only the lab menu")
        for (selector, equivalent) in [
            (#selector(NativeTerminalInputView.increaseFontSize(_:)), "="),
            (#selector(NativeTerminalInputView.decreaseFontSize(_:)), "-"),
            (#selector(NativeTerminalInputView.resetFontSize(_:)), "0")
        ] {
            let item = try XCTUnwrap(view.items.first { $0.action == selector })
            XCTAssertEqual(item.keyEquivalent, equivalent)
            XCTAssertEqual(item.keyEquivalentModifierMask, .command)
            XCTAssertNil(item.target, "The focused responder, not a cached pane, owns zoom")
        }
    }

    func testCmdEqualsMinusPlusAndZeroReachActualRendererWithoutTerminalInput() throws {
        let (view, window) = try fixture()
        defer { window.contentView = nil }
        let output = NativeTerminalOutput(driver: view.driver) { _ in }
        output.bindChecked { _ in XCTFail("Font shortcuts must not write terminal input"); return false }
        output.setInputEnabled(true); view.renderer.output = output; view.renderer.inputEnabled = true
        let before = view.renderer.font.pointSize, text = try view.driver.readScreenText()
        let epoch = view.driver.metadata.resetEpoch, lease = output.userInputLease
        view.hostActions.zoomResetSize = before
        for (characters, ignoring, flags, code, expected) in [
            ("=", "=", NSEvent.ModifierFlags.command, UInt16(24), before + 1),
            ("-", "-", .command, UInt16(27), before),
            ("+", "=", [.command, .shift], UInt16(24), before + 1),
            ("0", "0", .command, UInt16(29), before),
            ("+", "+", .command, UInt16(24), before + 1),
            ("-", "-", [.command, .capsLock], UInt16(27), before)
        ] {
            let event = try key(characters, ignoring: ignoring, flags: flags, code: code, window: window)
            XCTAssertTrue(view.renderer.performKeyEquivalent(with: event), "Not handled: \(characters) \(flags)")
            XCTAssertEqual(view.renderer.font.pointSize, expected)
        }
        XCTAssertEqual(try view.driver.readScreenText(), text)
        XCTAssertEqual(view.driver.metadata.resetEpoch, epoch)
        XCTAssertEqual(output.userInputLease, lease)
        XCTAssertTrue(window.firstResponder === view.renderer)
    }

    func testFontShortcutsRefuseOtherModifiersForeignWindowAndUnfocusedView() throws {
        let (view, window) = try fixture()
        defer { window.contentView = nil }
        let before = view.renderer.font.pointSize
        for flags: NSEvent.ModifierFlags in [[], .control, [.command, .option], [.command, .control], [.command, .shift]] {
            XCTAssertFalse(view.renderer.performKeyEquivalent(with: try key("-", flags: flags, code: 27, window: window)))
            XCTAssertEqual(view.renderer.font.pointSize, before)
        }
        for text in ["=", "+"] {
            for flags: NSEvent.ModifierFlags in [[], .control, .option, [.command, .option], [.command, .control]] {
                XCTAssertFalse(view.renderer.performKeyEquivalent(with: try key(text, flags: flags, code: 24, window: window)))
                XCTAssertEqual(view.renderer.font.pointSize, before, "Ordinary text/control input must not zoom")
            }
        }
        let other = NSWindow(contentRect: view.frame, styleMask: [], backing: .buffered, defer: false)
        XCTAssertFalse(view.renderer.performKeyEquivalent(with: try key("=", code: 24, window: other)))
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(view.renderer.performKeyEquivalent(with: try key("=", code: 24, window: window)))
        XCTAssertEqual(view.renderer.font.pointSize, before)
    }

    func testFontShortcutRemainsAvailableInScrollModeAndRefusesHiddenRenderer() throws {
        let (view, window) = try fixture()
        defer { window.contentView = nil }
        XCTAssertTrue(view.scrollModeController.enter())
        let before = view.renderer.font.pointSize
        XCTAssertTrue(view.renderer.performKeyEquivalent(with: try key("=", code: 24, window: window)))
        XCTAssertEqual(view.renderer.font.pointSize, before + 1)
        XCTAssertTrue(view.scrollModeController.isActive)
        view.scrollModeController.exit()
        view.renderer.isHidden = true
        XCTAssertFalse(view.renderer.performKeyEquivalent(with: try key("=", code: 24, window: window)))
        XCTAssertEqual(view.renderer.font.pointSize, before + 1)
    }

    func testInstalledMenuDispatchesZoomActionsToItsResolvedResponder() throws {
        let oldMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = oldMenu }
        let (view, window) = try fixture()
        defer { window.contentView = nil }
        let menu = try mainMenu()
        let viewMenu = try XCTUnwrap(menu.items.first { $0.submenu?.title == "View" }?.submenu)
        // Use our own resolved first responder without making an offscreen test
        // window key/activating it over a user's window. Matching/validation and
        // selector dispatch below are the actual production menu implementation.
        for item in viewMenu.items where item.action != nil { item.target = window.firstResponder }
        let before = view.renderer.font.pointSize
        XCTAssertTrue(AppMenuKeyEquivalents.perform(try key("=", code: 24, window: window), in: menu))
        XCTAssertEqual(view.renderer.font.pointSize, before + 1)
        XCTAssertTrue(AppMenuKeyEquivalents.perform(try key("-", code: 27, window: window), in: menu))
        XCTAssertEqual(view.renderer.font.pointSize, before)
    }
}

@MainActor
final class AgentPaneFontShortcutTests: XCTestCase {
    private func fixture() -> (AgentSessionPaneController, AgentSessionHostView, NSWindow) {
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: "/tmp/project",
            adapterFactory: { _ in nil }
        )
        let hostView = controller.hostView as! AgentSessionHostView
        hostView.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
        let window = NSWindow(contentRect: hostView.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = hostView
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(controller.focusTargetView))
        XCTAssertTrue(hostView.canPerformZoom)
        return (controller, hostView, window)
    }

    private func key(
        _ text: String,
        ignoring: String? = nil,
        flags: NSEvent.ModifierFlags = .command,
        code: UInt16,
        window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: 1,
            windowNumber: window.windowNumber,
            context: nil,
            characters: text,
            charactersIgnoringModifiers: ignoring ?? text,
            isARepeat: false,
            keyCode: code
        ))
    }

    private func mainMenu() throws -> NSMenu {
        let target = NSObject()
        AppMenu.install(
            applicationTarget: target,
            workspaceTarget: target,
            commandPaletteAction: Selector(("testPalette:")),
            checkForUpdatesAction: Selector(("testUpdates:")),
            settingsAction: Selector(("testSettings:"))
        )
        return try XCTUnwrap(NSApp.mainMenu)
    }

    private func resolveResponder(from start: NSResponder?, action: Selector) -> NSResponder? {
        var current = start
        while let responder = current {
            if responder.responds(to: action) {
                return responder
            }
            current = responder.nextResponder
        }
        return nil
    }

    func testCmdEqualsMinusPlusAndZeroZoomFocusedAgentPaneWithoutMutatingComposerText() throws {
        let (controller, hostView, window) = fixture()
        defer { window.contentView = nil }

        let before = controller.fontSize
        XCTAssertEqual(before, AgentPaneTypography.defaultBaseFontSize)
        hostView.composerView.textView.string = "draft message"

        for (characters, ignoring, flags, code, expected) in [
            ("=", "=", NSEvent.ModifierFlags.command, UInt16(24), before + 1),
            ("-", "-", .command, UInt16(27), before),
            ("+", "=", [.command, .shift], UInt16(24), before + 1),
            ("0", "0", .command, UInt16(29), before),
            ("+", "+", [.command, .numericPad], UInt16(69), before + 1),
            ("-", "-", [.command, .capsLock], UInt16(27), before),
        ] {
            let event = try key(characters, ignoring: ignoring, flags: flags, code: code, window: window)
            XCTAssertTrue(hostView.performKeyEquivalent(with: event), "Not handled: \(characters) \(flags)")
            XCTAssertEqual(controller.fontSize, expected)
            XCTAssertEqual(hostView.timelineView.typography.baseFontSize, expected)
            XCTAssertEqual(hostView.approvalPanelView.typography.baseFontSize, expected)
            XCTAssertEqual(hostView.composerView.typography.baseFontSize, expected)
            XCTAssertEqual(
                hostView.composerView.textView.font?.pointSize,
                AgentPaneTypography(baseFontSize: expected).composerInputFontSize
            )
        }

        XCTAssertEqual(hostView.composerView.textView.string, "draft message")
        XCTAssertTrue(window.firstResponder === controller.focusTargetView)
    }

    func testDirectFocusTargetPerformKeyEquivalentZoomsAgentPane() throws {
        let (controller, hostView, window) = fixture()
        defer { window.contentView = nil }

        let before = controller.fontSize
        XCTAssertTrue(controller.focusTargetView.performKeyEquivalent(with: try key("=", code: 24, window: window)))
        XCTAssertEqual(controller.fontSize, before + 1)
        XCTAssertTrue(controller.focusTargetView.performKeyEquivalent(with: try key("-", code: 27, window: window)))
        XCTAssertEqual(controller.fontSize, before)
        XCTAssertEqual(hostView.composerView.textView.string, "")
    }

    func testFontZoomClampsWithinTerminalBoundsAndResetsToDefault() {
        let (controller, _, window) = fixture()
        defer { window.contentView = nil }

        for _ in 0..<40 {
            XCTAssertTrue(controller.zoom(by: 1))
        }
        XCTAssertEqual(controller.fontSize, AgentPaneTypography.fontSizeRange.upperBound)

        for _ in 0..<50 {
            XCTAssertTrue(controller.zoom(by: -1))
        }
        XCTAssertEqual(controller.fontSize, AgentPaneTypography.fontSizeRange.lowerBound)

        XCTAssertTrue(controller.zoom(by: nil))
        XCTAssertEqual(controller.fontSize, AgentPaneTypography.defaultBaseFontSize)
    }

    func testFontShortcutsRefuseOtherModifiersForeignWindowHiddenAndUnfocusedPane() throws {
        let (controller, hostView, window) = fixture()
        defer { window.contentView = nil }

        let before = controller.fontSize
        for flags: NSEvent.ModifierFlags in [[], .control, [.command, .option], [.command, .control], [.command, .shift]] {
            XCTAssertFalse(hostView.performKeyEquivalent(with: try key("-", flags: flags, code: 27, window: window)))
            XCTAssertFalse(hostView.performKeyEquivalent(with: try key("0", flags: flags, code: 29, window: window)))
            XCTAssertEqual(controller.fontSize, before)
        }
        for text in ["=", "+"] {
            for flags: NSEvent.ModifierFlags in [[], .control, .option, [.command, .option], [.command, .control]] {
                XCTAssertFalse(hostView.performKeyEquivalent(with: try key(text, flags: flags, code: 24, window: window)))
                XCTAssertEqual(controller.fontSize, before)
            }
        }

        let otherWindow = NSWindow(contentRect: hostView.frame, styleMask: [], backing: .buffered, defer: false)
        XCTAssertFalse(hostView.performKeyEquivalent(with: try key("=", code: 24, window: otherWindow)))
        XCTAssertEqual(controller.fontSize, before)

        hostView.isHidden = true
        XCTAssertFalse(hostView.canPerformZoom)
        XCTAssertFalse(hostView.performKeyEquivalent(with: try key("=", code: 24, window: window)))
        hostView.isHidden = false

        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(hostView.canPerformZoom)
        XCTAssertFalse(hostView.performKeyEquivalent(with: try key("=", code: 24, window: window)))
        XCTAssertEqual(controller.fontSize, before)
    }

    func testInstalledViewMenuActionsResolveViaResponderChainToFocusedAgentPane() throws {
        let oldMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = oldMenu }

        let (controller, hostView, window) = fixture()
        defer { window.contentView = nil }

        let menu = try mainMenu()
        let viewMenu = try XCTUnwrap(menu.items.first { $0.submenu?.title == "View" }?.submenu)
        for item in viewMenu.items where item.action != nil {
            let action = try XCTUnwrap(item.action)
            let resolved = resolveResponder(from: window.firstResponder, action: action)
            XCTAssertTrue(resolved === hostView, "Expected responder chain from composer text view to hit AgentSessionHostView for \(action)")
            XCTAssertTrue(hostView.validateMenuItem(item))
            item.target = resolved
        }

        let before = controller.fontSize
        XCTAssertTrue(AppMenuKeyEquivalents.perform(try key("=", code: 24, window: window), in: menu))
        XCTAssertEqual(controller.fontSize, before + 1)
        XCTAssertTrue(AppMenuKeyEquivalents.perform(try key("-", code: 27, window: window), in: menu))
        XCTAssertEqual(controller.fontSize, before)
        XCTAssertTrue(AppMenuKeyEquivalents.perform(try key("=", code: 24, window: window), in: menu))
        XCTAssertEqual(controller.fontSize, before + 1)
        XCTAssertTrue(AppMenuKeyEquivalents.perform(try key("0", code: 29, window: window), in: menu))
        XCTAssertEqual(controller.fontSize, before)
    }

    func testZoomAppliesOnlyToFocusedAgentPaneAndScalesTimelineHeights() throws {
        let left = AgentSessionPaneController(providerID: .antigravity, workingDirectory: "/tmp/a", adapterFactory: { _ in nil })
        let right = AgentSessionPaneController(providerID: .codex, workingDirectory: "/tmp/b", adapterFactory: { _ in nil })
        let leftHost = left.hostView as! AgentSessionHostView
        let rightHost = right.hostView as! AgentSessionHostView
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 600))
        leftHost.frame = NSRect(x: 0, y: 0, width: 600, height: 600)
        rightHost.frame = NSRect(x: 600, y: 0, width: 600, height: 600)
        container.addSubview(leftHost)
        container.addSubview(rightHost)

        let window = NSWindow(contentRect: container.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = container
        defer { window.contentView = nil }

        XCTAssertTrue(window.makeFirstResponder(left.focusTargetView))
        XCTAssertTrue(container.performKeyEquivalent(with: try key("=", code: 24, window: window)))
        XCTAssertEqual(left.fontSize, AgentPaneTypography.defaultBaseFontSize + 1)
        XCTAssertEqual(right.fontSize, AgentPaneTypography.defaultBaseFontSize)

        let defaultTypo = AgentPaneTypography.default
        let largerTypo = AgentPaneTypography(baseFontSize: 22)
        let smallerTypo = AgentPaneTypography(baseFontSize: 9)

        let codeSample = "let a = 1\nlet b = 2\nlet c = a + b"
        XCTAssertGreaterThan(
            AgentCodeBlockCellView.requiredHeight(code: codeSample, typography: largerTypo),
            AgentCodeBlockCellView.requiredHeight(code: codeSample, typography: defaultTypo)
        )
        XCTAssertLessThan(
            AgentCodeBlockCellView.requiredHeight(code: codeSample, typography: smallerTypo),
            AgentCodeBlockCellView.requiredHeight(code: codeSample, typography: defaultTypo)
        )

        let markdownSample = "# Heading\n\nParagraph with `inline` code and enough text to measure."
        XCTAssertGreaterThan(
            AgentMarkdownCellView.requiredHeight(source: markdownSample, isFinal: true, width: 600, typography: largerTypo),
            AgentMarkdownCellView.requiredHeight(source: markdownSample, isFinal: true, width: 600, typography: defaultTypo)
        )
        XCTAssertGreaterThan(
            AgentUserMessageCellView.requiredHeight(text: "Hello agent", width: 600, typography: largerTypo),
            AgentUserMessageCellView.requiredHeight(text: "Hello agent", width: 600, typography: defaultTypo)
        )
    }
}

@MainActor
final class BrowserPaneZoomShortcutTests: XCTestCase {
    private func fixture(zoomScale: CGFloat? = nil) -> (BrowserPaneController, BrowserPaneHostView, NSWindow) {
        let controller = BrowserPaneController(zoomScale: zoomScale)
        let hostView = controller.browserHostView
        hostView.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
        let window = NSWindow(contentRect: hostView.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = hostView
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(hostView.webView))
        XCTAssertTrue(hostView.canPerformZoom)
        return (controller, hostView, window)
    }

    private func key(
        _ text: String,
        ignoring: String? = nil,
        flags: NSEvent.ModifierFlags = .command,
        code: UInt16,
        window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: 1,
            windowNumber: window.windowNumber,
            context: nil,
            characters: text,
            charactersIgnoringModifiers: ignoring ?? text,
            isARepeat: false,
            keyCode: code
        ))
    }

    func testCmdEqualsMinusPlusAndZeroZoomBrowserPaneAndNotifyPersistence() throws {
        let (controller, hostView, window) = fixture()
        defer { window.contentView = nil }

        var persistNotifications = 0
        controller.onStatePersistChange = { _ in persistNotifications += 1 }

        XCTAssertEqual(controller.zoomScale, 1.0, accuracy: 0.0001)
        XCTAssertNil(controller.persistedZoomScale)

        XCTAssertTrue(hostView.performKeyEquivalent(with: try key("=", code: 24, window: window)))
        XCTAssertEqual(controller.zoomScale, 1.1, accuracy: 0.0001)
        XCTAssertEqual(hostView.webView.pageZoom, 1.1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(controller.persistedZoomScale), 1.1, accuracy: 0.0001)

        XCTAssertTrue(hostView.performKeyEquivalent(with: try key("+", ignoring: "=", flags: [.command, .shift], code: 24, window: window)))
        XCTAssertEqual(controller.zoomScale, 1.2, accuracy: 0.0001)

        XCTAssertTrue(hostView.performKeyEquivalent(with: try key("-", code: 27, window: window)))
        XCTAssertEqual(controller.zoomScale, 1.1, accuracy: 0.0001)

        XCTAssertTrue(hostView.performKeyEquivalent(with: try key("0", code: 29, window: window)))
        XCTAssertEqual(controller.zoomScale, 1.0, accuracy: 0.0001)
        XCTAssertEqual(hostView.webView.pageZoom, 1.0, accuracy: 0.0001)
        XCTAssertNil(controller.persistedZoomScale)
        XCTAssertEqual(persistNotifications, 4)

        // Resetting again when already at 1.0 must not fire redundant persistence notifications.
        XCTAssertTrue(hostView.performKeyEquivalent(with: try key("0", code: 29, window: window)))
        XCTAssertEqual(persistNotifications, 4)
    }

    func testBrowserZoomClampsWithinBoundsAndRestoresInitialScale() {
        let (controller, hostView, window) = fixture(zoomScale: 1.5)
        defer { window.contentView = nil }

        XCTAssertEqual(controller.zoomScale, 1.5, accuracy: 0.0001)
        XCTAssertEqual(hostView.webView.pageZoom, 1.5, accuracy: 0.0001)

        for _ in 0..<40 {
            XCTAssertTrue(controller.zoom(by: BrowserPaneController.zoomStep))
        }
        XCTAssertEqual(controller.zoomScale, BrowserPaneController.zoomScaleRange.upperBound, accuracy: 0.0001)

        for _ in 0..<50 {
            XCTAssertTrue(controller.zoom(by: -BrowserPaneController.zoomStep))
        }
        XCTAssertEqual(controller.zoomScale, BrowserPaneController.zoomScaleRange.lowerBound, accuracy: 0.0001)

        XCTAssertTrue(controller.zoom(by: nil))
        XCTAssertEqual(controller.zoomScale, 1.0, accuracy: 0.0001)
    }
}
