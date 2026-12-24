import AppKit
import Darwin
import KeyboardShortcuts
import XCTest
@testable import Santty

@MainActor
final class NvimNavigatorTests: XCTestCase {
    func testCommandParserHandlesValidAndMalformedLines() {
        let paneID = UUID()
        let id = paneID.uuidString

        XCTAssertEqual(
            NvimNavigatorCommand.parse(Data(#"{"cmd":"focus","dir":"left","pane":"\#(id)"}"#.utf8)),
            .focus(pane: paneID, direction: .left)
        )
        XCTAssertEqual(
            NvimNavigatorCommand.parse(Data(#"{"cmd":"focus","dir":"down","pane":"\#(id)"}"#.utf8)),
            .focus(pane: paneID, direction: .below)
        )
        XCTAssertEqual(
            NvimNavigatorCommand.parse(Data(#"{"cmd":"focus","dir":"up","pane":"\#(id)"}"#.utf8)),
            .focus(pane: paneID, direction: .above)
        )
        XCTAssertEqual(
            NvimNavigatorCommand.parse(Data(#"{"cmd":"focus","dir":"right","pane":"\#(id)"}"#.utf8)),
            .focus(pane: paneID, direction: .right)
        )
        XCTAssertEqual(
            NvimNavigatorCommand.parse(Data(#"{"cmd":"setvim","pane":"\#(id)","vim":true,"hold":true}"#.utf8)),
            .setVim(pane: paneID, isVim: true, hold: true)
        )
        XCTAssertEqual(
            NvimNavigatorCommand.parse(Data(#"{"cmd":"setvim","pane":"\#(id)","vim":true}"#.utf8)),
            .setVim(pane: paneID, isVim: true, hold: false)
        )
        XCTAssertEqual(
            NvimNavigatorCommand.parse(Data(#"{"cmd":"setvim","pane":"\#(id)"}"#.utf8)),
            .setVim(pane: paneID, isVim: false, hold: false)
        )
        XCTAssertEqual(
            NvimNavigatorCommand.parse(Data(#"{"cmd":"setvim","pane":"\#(id)","vim":false,"hold":true}"#.utf8)),
            .setVim(pane: paneID, isVim: false, hold: false)
        )

        // Malformed / unknown commands / bad directions / invalid pane IDs are dropped.
        XCTAssertNil(NvimNavigatorCommand.parse(Data()))
        XCTAssertNil(NvimNavigatorCommand.parse(Data("not json".utf8)))
        XCTAssertNil(NvimNavigatorCommand.parse(Data(#"{"cmd":"unknown","pane":"\#(id)"}"#.utf8)))
        XCTAssertNil(NvimNavigatorCommand.parse(Data(#"{"cmd":"focus","dir":"north","pane":"\#(id)"}"#.utf8)))
        XCTAssertNil(NvimNavigatorCommand.parse(Data(#"{"cmd":"focus","dir":"left","pane":""}"#.utf8)))
        XCTAssertNil(NvimNavigatorCommand.parse(Data(#"{"cmd":"focus","dir":"left","pane":"not-a-uuid"}"#.utf8)))
        XCTAssertNil(NvimNavigatorCommand.parse(Data(#"{"cmd":"focus","dir":"left","pane":7}"#.utf8)))
    }

    func testHeldPresenceClearsAutomaticallyOnEOFAndSupportsNestedHolders() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-nav-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockPath = dir.appendingPathComponent("nav.sock").path
        let server = NvimNavigatorServer(socketPath: sockPath, idleTimeout: 0.25)
        var focusEvents: [(UUID, PaneFocusDirection)] = []
        server.onFocus = { pane, dir in
            focusEvents.append((pane, dir))
        }
        server.start()
        defer { server.stop() }

        let paneID = UUID()
        let id = paneID.uuidString
        let fd1 = try CLITransport.connect(to: sockPath)
        defer { close(fd1) }

        // Hold claim on connection 1 + malformed line should not drop the hold.
        try sendRaw(#"{"cmd":"setvim","pane":"\#(id)","vim":true,"hold":true}"# + "\n", to: fd1)
        try sendRaw("garbage line\n", to: fd1)
        try await waitUntil { server.isVimActive(for: paneID) }

        // Held connection survives past the anonymous idle timeout.
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(server.isVimActive(for: paneID))

        // Focus command on the same held connection dispatches onFocus.
        try sendRaw(#"{"cmd":"focus","dir":"left","pane":"\#(id)"}"# + "\n", to: fd1)
        try await waitUntil { focusEvents.count == 1 }
        XCTAssertEqual(focusEvents.first?.0, paneID)
        XCTAssertEqual(focusEvents.first?.1, .left)

        // Nested second holder on the same pane.
        let fd2 = try CLITransport.connect(to: sockPath)
        try sendRaw(#"{"cmd":"setvim","pane":"\#(id)","vim":true,"hold":true}"# + "\n", to: fd2)
        try sendRaw(#"{"cmd":"setvim","pane":"\#(id)","vim":false}"# + "\n", to: fd2)
        close(fd2)
        try await Task.sleep(for: .milliseconds(50))
        // Connection 1 still holds the pane.
        XCTAssertTrue(server.isVimActive(for: paneID))

        // Oversized line closes connection 1 and clears the held flag.
        let oversized = String(repeating: "a", count: NvimNavigatorServer.maximumLineBytes + 16) + "\n"
        try sendRaw(oversized, to: fd1)
        try await waitUntil { !server.isVimActive(for: paneID) }
    }

    func testLegacyLatchedPresenceSurvivesEOFAndClearsOnExplicitFalse() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-nav-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockPath = dir.appendingPathComponent("nav.sock").path
        let server = NvimNavigatorServer(socketPath: sockPath)
        server.start()
        defer { server.stop() }

        let paneID = UUID()
        let id = paneID.uuidString
        let fd1 = try CLITransport.connect(to: sockPath)
        try sendRaw(#"{"cmd":"setvim","pane":"\#(id)","vim":true}"# + "\n", to: fd1)
        close(fd1)

        try await waitUntil { server.isVimActive(for: paneID) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(server.isVimActive(for: paneID))

        let fd2 = try CLITransport.connect(to: sockPath)
        try sendRaw(#"{"cmd":"setvim","pane":"\#(id)","vim":false}"# + "\n", to: fd2)
        close(fd2)
        try await waitUntil { !server.isVimActive(for: paneID) }
    }

    func testProductionLocalLaunchInjectsAndStripsNavigatorEnvironment() throws {
        let paneID = UUID()
        let context = NativeLocalPTYUserContext(
            loginShell: "/bin/zsh",
            homeDirectory: "/Users/test",
            environment: ["SANTTY_NAV_SOCK": "/stale/sock", "PATH": "/usr/bin"],
            locale: Locale(identifier: "en_US"),
            preferredLanguages: ["en-US"]
        )

        let withNav = try NativeLocalPTYLaunch.productionLocal(
            paneID: paneID,
            controlSocket: "/tmp/santty-test/control.sock",
            navigatorSocket: "/tmp/santty-test/nav.sock",
            context: context,
            appVersion: "1.0"
        )
        XCTAssertEqual(withNav.environment["SANTTY_NAV_SOCK"], "/tmp/santty-test/nav.sock")
        XCTAssertEqual(withNav.environment["SANTTY_PANE_ID"], paneID.uuidString)

        let withoutNav = try NativeLocalPTYLaunch.productionLocal(
            paneID: paneID,
            controlSocket: "/tmp/santty-test/control.sock",
            context: context,
            appVersion: "1.0"
        )
        XCTAssertNil(withoutNav.environment["SANTTY_NAV_SOCK"])
        XCTAssertEqual(withoutNav.environment["SANTTY_PANE_ID"], paneID.uuidString)
    }

    func testDefaultFocusShortcutsAreCtrlHJKLAndMigrationPreservesCustomBindings() throws {
        XCTAssertEqual(KeybindingAction.focusLeftPane.defaultShortcut, .init(.h, modifiers: [.control]))
        XCTAssertEqual(KeybindingAction.focusBelowPane.defaultShortcut, .init(.j, modifiers: [.control]))
        XCTAssertEqual(KeybindingAction.focusAbovePane.defaultShortcut, .init(.k, modifiers: [.control]))
        XCTAssertEqual(KeybindingAction.focusRightPane.defaultShortcut, .init(.l, modifiers: [.control]))
        XCTAssertEqual(KeybindingAction.focusBrowserLocation.defaultShortcut, .init(.l, modifiers: [.command]))

        let defaults = UserDefaults.standard
        let trackedActions: [KeybindingAction] = [
            .focusLeftPane, .focusRightPane, .focusAbovePane, .focusBelowPane, .focusBrowserLocation,
        ]
        let savedShortcuts = Dictionary(uniqueKeysWithValues: trackedActions.map {
            ("KeyboardShortcuts_Santty.\($0.rawValue)", defaults.object(forKey: "KeyboardShortcuts_Santty.\($0.rawValue)"))
        })
        let savedMigration = defaults.object(forKey: KeybindingSettings.defaultsMigrationVersionKey)
        defer {
            for (key, value) in savedShortcuts {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            if let savedMigration { defaults.set(savedMigration, forKey: KeybindingSettings.defaultsMigrationVersionKey) }
            else { defaults.removeObject(forKey: KeybindingSettings.defaultsMigrationVersionKey) }
        }

        defaults.removeObject(forKey: KeybindingSettings.defaultsMigrationVersionKey)
        // Simulate legacy defaults on 4 actions + a custom user override on focusRightPane.
        KeyboardShortcuts.setShortcut(.init(.h, modifiers: [.command]), for: KeybindingAction.focusLeftPane.shortcutName)
        KeyboardShortcuts.setShortcut(.init(.j, modifiers: [.command]), for: KeybindingAction.focusBelowPane.shortcutName)
        KeyboardShortcuts.setShortcut(.init(.k, modifiers: [.command]), for: KeybindingAction.focusAbovePane.shortcutName)
        KeyboardShortcuts.setShortcut(.init(.rightArrow, modifiers: [.command, .option]), for: KeybindingAction.focusRightPane.shortcutName)
        KeyboardShortcuts.setShortcut(.init(.l, modifiers: [.control]), for: KeybindingAction.focusBrowserLocation.shortcutName)

        KeybindingSettings.migrateLegacyFocusDefaultsIfNeeded(defaults: defaults)

        XCTAssertEqual(KeybindingSettings.effectiveShortcut(for: .focusLeftPane), .init(.h, modifiers: [.control]))
        XCTAssertEqual(KeybindingSettings.effectiveShortcut(for: .focusBelowPane), .init(.j, modifiers: [.control]))
        XCTAssertEqual(KeybindingSettings.effectiveShortcut(for: .focusAbovePane), .init(.k, modifiers: [.control]))
        XCTAssertEqual(
            KeybindingSettings.effectiveShortcut(for: .focusRightPane),
            .init(.rightArrow, modifiers: [.command, .option])
        )
        XCTAssertEqual(KeybindingSettings.effectiveShortcut(for: .focusBrowserLocation), .init(.l, modifiers: [.command]))
    }

    func testWorkspacePassesCtrlHJKLToVimPaneAndHandlesEdgeFocusHandoff() throws {
        let controller = WorkspaceViewController()
        controller.debugLoadForTesting()
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.view.layoutSubtreeIfNeeded()

        let leftPaneID = try XCTUnwrap(controller.debugFocusedPaneID)
        // Single pane: Ctrl+L should pass through to terminal (not consume/beep).
        XCTAssertFalse(controller.performKeybindingAction(.focusRightPane))

        controller.debugSplitFocusedPane(along: .horizontal)
        controller.view.layoutSubtreeIfNeeded()
        let rightPaneID = try XCTUnwrap(controller.debugFocusedPaneID)
        XCTAssertNotEqual(leftPaneID, rightPaneID)

        let ctrlH = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{08}",
            charactersIgnoringModifiers: "h",
            isARepeat: false,
            keyCode: UInt16(KeyboardShortcuts.Key.h.rawValue)
        ))
        let cmdOptLeft = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .option],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: UInt16(KeyboardShortcuts.Key.leftArrow.rawValue)
        ))

        defer {
            NvimNavigatorServer.shared.debugSetVim(for: rightPaneID, isVim: false)
            NvimNavigatorServer.shared.debugSetVim(for: leftPaneID, isVim: false)
        }

        // Without vim active, Santty owns Ctrl+H.
        XCTAssertFalse(controller.shouldPassKeybindingToTerminal(.focusLeftPane, event: ctrlH))

        // With vim active on the right pane, Ctrl+H passes through to Neovim,
        // while non-Ctrl-hjkl chords (like Cmd+Opt+Left) do not.
        NvimNavigatorServer.shared.debugSetVim(for: rightPaneID, isVim: true)
        XCTAssertTrue(controller.shouldPassKeybindingToTerminal(.focusLeftPane, event: ctrlH))
        XCTAssertFalse(controller.shouldPassKeybindingToTerminal(.focusLeftPane, event: cmdOptLeft))

        // Unknown pane ID is a no-op.
        controller.handleNvimNavigatorFocus(paneID: UUID(), direction: .left)
        XCTAssertEqual(controller.debugFocusedPaneID, rightPaneID)

        // Edge hand-off from Neovim in rightPaneID moves focus left into leftPaneID.
        controller.handleNvimNavigatorFocus(paneID: rightPaneID, direction: .left)
        XCTAssertEqual(controller.debugFocusedPaneID, leftPaneID)

        // Left pane does not have vim active, so Ctrl+L returns focus right into rightPaneID.
        XCTAssertFalse(controller.shouldPassKeybindingToTerminal(.focusRightPane, event: ctrlH))
        XCTAssertTrue(controller.performKeybindingAction(.focusRightPane))
        XCTAssertEqual(controller.debugFocusedPaneID, rightPaneID)
    }

    private func sendRaw(_ string: String, to fd: CInt) throws {
        let data = Data(string.utf8)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(
                    fd,
                    bytes.baseAddress!.advanced(by: offset),
                    bytes.count - offset
                )
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw CLITransport.systemError("Write raw") }
                offset += written
            }
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}
