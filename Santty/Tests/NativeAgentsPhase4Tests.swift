import AppKit
import Foundation
import XCTest
@testable import Santty

final class NativeAgentsPhase4Tests: XCTestCase {

    // MARK: - ACP Registry & Managed Adapter Installer

    func testACPRegistryDecodingChannelPreferenceAndSecurityValidation() throws {
        let json = """
        {
          "version": "1",
          "agents": [
            {
              "id": "codex-acp",
              "name": "Codex ACP",
              "version": "0.9.0",
              "description": "ACP adapter for Codex",
              "distribution": {
                "binary": {
                  "darwin-aarch64": {
                    "archive": "https://example.com/codex-acp-arm64.tar.gz",
                    "cmd": "./codex-acp",
                    "args": ["--stdio"]
                  }
                },
                "npx": {
                  "package": "@agentclientprotocol/codex-acp@0.9.0"
                }
              }
            },
            {
              "id": "claude-acp",
              "name": "Claude Code ACP",
              "version": "0.5.0",
              "distribution": {
                "npx": {
                  "package": "@agentclientprotocol/claude-agent-acp@0.5.0"
                }
              }
            }
          ]
        }
        """

        let catalog = try JSONDecoder().decode(ACPRegistryCatalog.self, from: Data(json.utf8))
        XCTAssertEqual(catalog.agents.count, 2)

        let codex = catalog.agents[0]
        XCTAssertEqual(codex.brandIcon, .codex)
        if case let .binary(platform, target) = codex.distribution.preferredChannel(platformKey: "darwin-aarch64") {
            XCTAssertEqual(platform, "darwin-aarch64")
            XCTAssertEqual(target.cmd, "./codex-acp")
            XCTAssertEqual(target.args, ["--stdio"])
        } else {
            XCTFail("Expected binary channel to take precedence over npx on darwin-aarch64")
        }
        if case let .npx(pkg) = codex.distribution.preferredChannel(platformKey: "darwin-x86_64") {
            XCTAssertEqual(pkg.package, "@agentclientprotocol/codex-acp@0.9.0")
        } else {
            XCTFail("Expected fallback to npx when binary lacks platform")
        }

        let claude = catalog.agents[1]
        XCTAssertEqual(claude.brandIcon, .claudeCode)

        XCTAssertTrue(ManagedAdapterInstaller.isValidAdapterID("claude-acp"))
        XCTAssertTrue(ManagedAdapterInstaller.isValidAdapterID("opencode_1.0"))
        XCTAssertFalse(ManagedAdapterInstaller.isValidAdapterID("../evil"))
        XCTAssertFalse(ManagedAdapterInstaller.isValidAdapterID("a/b"))
        XCTAssertFalse(ManagedAdapterInstaller.isValidAdapterID(""))

        XCTAssertEqual(ManagedAdapterInstaller.inferredBinName(fromPackage: "@agentclientprotocol/claude-agent-acp@0.5.0"), "claude-agent-acp")
        XCTAssertEqual(ManagedAdapterInstaller.inferredBinName(fromPackage: "pi-acp@^1.2.0"), "pi-acp")
    }

    func testManagedAdapterInstallerLocalTarGzInstallListAndUninstall() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-adapter-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let sourceDir = root.appendingPathComponent("src", isDirectory: true)
        let installDir = root.appendingPathComponent("managed", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let stubScript = sourceDir.appendingPathComponent("demo-acp")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: stubScript)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubScript.path)

        let archiveURL = root.appendingPathComponent("demo-acp.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archiveURL.path, "-C", sourceDir.path, "demo-acp"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)

        let installer = ManagedAdapterInstaller(baseDirectory: installDir)
        let target = ACPBinaryTarget(archive: "https://example.com/demo-acp.tar.gz", cmd: "./demo-acp", args: ["--stdio"], env: ["FOO": "1"])
        let entry = ACPRegistryEntry(
            id: "demo-acp",
            name: "Demo ACP",
            version: "1.0.0",
            description: "Test adapter",
            repository: nil,
            distribution: ACPDistribution(binary: ["darwin-aarch64": target], npx: nil, uvx: nil)
        )

        let installed = try await installer.installBinaryFromLocalArchive(
            entry: entry,
            target: target,
            archiveFile: archiveURL,
            originalFilename: "demo-acp.tar.gz"
        )
        XCTAssertEqual(installed.id, "demo-acp")
        XCTAssertEqual(installed.installKind, .binary)
        XCTAssertEqual(installed.arguments, ["--stdio"])
        XCTAssertTrue(fm.isExecutableFile(atPath: installed.executablePath))

        let listed = await installer.listInstalled()
        XCTAssertEqual(listed.map(\.id), ["demo-acp"])

        try await installer.uninstall(id: "demo-acp")
        let afterUninstall = await installer.listInstalled()
        XCTAssertTrue(afterUninstall.isEmpty)
    }

    @MainActor
    func testNativeAgentSettingsStoreCustomAgentAndOverrides() {
        let suiteName = "Santty.NativeAgentSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-store-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: tempDir))

        store.setExecutableOverride("/custom/bin/codex", for: .codex)
        XCTAssertEqual(store.executableOverride(for: .codex), "/custom/bin/codex")

        let custom = CustomACPAgentConfig(id: "opencode-custom", name: "OpenCode", executablePath: "opencode", arguments: ["acp"])
        store.addCustomAgent(custom)

        let descriptors = store.allAvailableDescriptors()
        XCTAssertTrue(descriptors.contains { $0.id == NativeAgentProviderID(rawValue: "opencode-custom") && $0.displayName == "OpenCode" })
        XCTAssertNotNil(store.makeAdapter(for: NativeAgentProviderID(rawValue: "opencode-custom")))

        store.removeCustomAgent(id: "opencode-custom")
        XCTAssertFalse(store.allAvailableDescriptors().contains { $0.id == NativeAgentProviderID(rawValue: "opencode-custom") })
    }

    // MARK: - Composer `@` / `/` Trigger Parser & WorkspaceFileIndex

    func testComposerTriggerDetectionHandlesMentionsCommandsAndNonTriggers() {
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "@App", cursorUTF16Location: 4),
            .fileMention(tokenRange: NSRange(location: 0, length: 4), query: "App")
        )
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "check @Sources/Main", cursorUTF16Location: 19),
            .fileMention(tokenRange: NSRange(location: 6, length: 13), query: "Sources/Main")
        )
        // Emails must NOT trigger `@` mention
        XCTAssertNil(AgentComposerTrigger.detect(in: "user@example.com", cursorUTF16Location: 16))
        // Completed mention followed by space dismisses trigger
        XCTAssertNil(AgentComposerTrigger.detect(in: "@App.swift ", cursorUTF16Location: 11))

        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "/mod", cursorUTF16Location: 4),
            .slashCommand(tokenRange: NSRange(location: 0, length: 4), query: "mod")
        )
        XCTAssertNil(AgentComposerTrigger.detect(in: "open /tmp/file", cursorUTF16Location: 14))
        XCTAssertNil(AgentComposerTrigger.detect(in: "/model arg", cursorUTF16Location: 10))

        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "$", cursorUTF16Location: 1),
            .skillCommand(tokenRange: NSRange(location: 0, length: 1), query: "")
        )
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "$cav", cursorUTF16Location: 4),
            .skillCommand(tokenRange: NSRange(location: 0, length: 4), query: "cav")
        )
        XCTAssertNil(AgentComposerTrigger.detect(in: "echo $HOME", cursorUTF16Location: 10))
        XCTAssertNil(AgentComposerTrigger.detect(in: "$caveman arg", cursorUTF16Location: 12))
    }

    func testWorkspaceFileIndexSkipsIgnoredDirectoriesAndRanksMatches() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-files-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try Data().write(to: root.appendingPathComponent("README.md"))
        try Data().write(to: root.appendingPathComponent("Sources/AgentComposerView.swift"))
        try Data().write(to: root.appendingPathComponent("node_modules/pkg/index.js"))
        try Data().write(to: root.appendingPathComponent(".git/objects/abc"))

        let index = WorkspaceFileIndex()
        let all = await index.search(in: root.path, query: "")
        XCTAssertEqual(all, ["README.md", "Sources/AgentComposerView.swift"])

        let filtered = await index.search(in: root.path, query: "composer")
        XCTAssertEqual(filtered, ["Sources/AgentComposerView.swift"])
    }

    // MARK: - Default Agent Selection, Command Palette Icon & Composer File Drop

    @MainActor
    func testLastUsedProviderDefaultsToFirstAndPersistsSelection() {
        let suiteName = "Santty.LastUsedProviderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-last-used-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: tempDir))

        // No last-used record -> uses the first available descriptor.
        XCTAssertNil(store.lastUsedProviderID)
        XCTAssertEqual(store.resolvedDefaultProviderID(), store.allAvailableDescriptors().first?.id)

        // Recording a provider persists and is returned as default.
        store.recordLastUsedProvider(.codex)
        XCTAssertEqual(store.lastUsedProviderID, .codex)
        XCTAssertEqual(store.resolvedDefaultProviderID(), .codex)

        let reloaded = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: tempDir))
        XCTAssertEqual(reloaded.lastUsedProviderID, .codex)
        XCTAssertEqual(reloaded.resolvedDefaultProviderID(), .codex)

        // If a recorded custom provider is removed, falls back to first available descriptor.
        let custom = CustomACPAgentConfig(id: "temp-custom-agent", name: "Temp", executablePath: "/bin/echo", arguments: [])
        store.addCustomAgent(custom)
        store.recordLastUsedProvider(NativeAgentProviderID(rawValue: "temp-custom-agent"))
        XCTAssertEqual(store.resolvedDefaultProviderID(), NativeAgentProviderID(rawValue: "temp-custom-agent"))

        store.removeCustomAgent(id: "temp-custom-agent")
        XCTAssertEqual(store.resolvedDefaultProviderID(), store.allAvailableDescriptors().first?.id)
    }

    @MainActor
    func testNewAgentChatCommandUsesGenericIconAndCreatesPaneDirectlyWithLastUsedProvider() {
        let suiteName = "Santty.WorkspaceNewAgentPaneTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-vc-agent-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: tempDir))

        let controller = WorkspaceViewController()
        controller.nativeAgentSettingsStore = store
        controller.nativeAgentAdapterFactoryForTesting = { _ in nil }
        controller.debugLoadForTesting()

        // Command Palette entry uses a generic SF symbol instead of Antigravity brand icon.
        let command = controller.commandPaletteCommands.first { $0.id == "pane.agentSession.new" }
        XCTAssertNotNil(command)
        XCTAssertNil(command?.brandIcon)
        XCTAssertEqual(command?.symbol, "bubble.left.and.text.bubble.right")

        // Without last-used record, creates pane directly using the first available agent.
        controller.newAgentSessionPane(nil)
        let firstCreated = controller.debugFocusedAgentSessionPaneController
        XCTAssertNotNil(firstCreated)
        XCTAssertEqual(firstCreated?.providerID, store.allAvailableDescriptors().first?.id)

        // With a recorded last-used provider, creates pane directly using that provider.
        store.recordLastUsedProvider(.codex)
        controller.newAgentSessionPane(nil)
        let secondCreated = controller.debugFocusedAgentSessionPaneController
        XCTAssertNotNil(secondCreated)
        XCTAssertEqual(secondCreated?.providerID, .codex)
    }

    @MainActor
    func testComposerRemovesAddButtonHighlightsOnFileDragAndDisplaysDroppedFilesAtTop() throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 640, height: 180))
        composer.layoutSubtreeIfNeeded()

        // Verify the bottom-left '+' New Session button was removed.
        func collectButtons(in view: NSView) -> [NSButton] {
            var result: [NSButton] = []
            if let button = view as? NSButton { result.append(button) }
            for sub in view.subviews { result.append(contentsOf: collectButtons(in: sub)) }
            return result
        }
        let buttons = collectButtons(in: composer)
        XCTAssertFalse(buttons.contains { $0.toolTip?.contains("New Session") == true })

        let baseHeight = composer.preferredHeight(forWidth: 640)
        XCTAssertFalse(composer.isDropHighlighted)
        XCTAssertTrue(composer.attachments.isEmpty)

        // Create temporary test files (one PNG image, one Swift file).
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-drop-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let imageURL = root.appendingPathComponent("preview.png")
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
        try XCTUnwrap(Data(base64Encoded: pngBase64)).write(to: imageURL)

        let codeURL = root.appendingPathComponent("Example.swift")
        try Data("let x = 1\n".utf8).write(to: codeURL)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("santty-drop-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.writeObjects([imageURL as NSURL, codeURL as NSURL])

        final class MockDraggingInfo: NSObject, NSDraggingInfo {
            let pasteboard: NSPasteboard
            init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard }
            var draggingDestinationWindow: NSWindow? { nil }
            var draggingSourceOperationMask: NSDragOperation { .copy }
            var draggingLocation: NSPoint { .zero }
            var draggedImageLocation: NSPoint { .zero }
            var draggedImage: NSImage? { nil }
            var draggingPasteboard: NSPasteboard { pasteboard }
            var draggingSource: Any? { nil }
            var draggingSequenceNumber: Int { 0 }
            func slideDraggedImage(to screenPoint: NSPoint) {}
            var draggingFormation: NSDraggingFormation { get { .default } set {} }
            var animatesToDestination: Bool { get { false } set {} }
            var numberOfValidItemsForDrop: Int { get { 2 } set {} }
            func enumerateDraggingItems(
                options enumOpts: NSDraggingItemEnumerationOptions,
                for view: NSView?,
                classes classArray: [AnyClass],
                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
            ) {}
            var springLoadingHighlight: NSSpringLoadingHighlight { .none }
            func resetSpringLoading() {}
        }

        let dragInfo = MockDraggingInfo(pasteboard: pasteboard)

        // Drag entering textView highlights composer; exiting clears highlight.
        XCTAssertEqual(composer.textView.draggingEntered(dragInfo), .copy)
        XCTAssertTrue(composer.isDropHighlighted)
        composer.textView.draggingExited(dragInfo)
        XCTAssertFalse(composer.isDropHighlighted)

        // Drag entering inner card (input + model/permission footer) highlights only inner card;
        // dropping clears highlight and attaches files.
        XCTAssertEqual(composer.completionAnchorView.draggingEntered(dragInfo), .copy)
        XCTAssertTrue(composer.isDropHighlighted)
        XCTAssertEqual(composer.outerCardAnchorView.layer?.borderWidth, 1)
        XCTAssertEqual(composer.completionAnchorView.layer?.borderWidth, 1.5)
        XCTAssertTrue(composer.completionAnchorView.performDragOperation(dragInfo))
        XCTAssertFalse(composer.isDropHighlighted)
        XCTAssertEqual(composer.completionAnchorView.layer?.borderWidth, 1)
        XCTAssertEqual(composer.attachments.count, 2)
        XCTAssertTrue(composer.attachments[0].isImage)
        XCTAssertFalse(composer.attachments[1].isImage)

        // Dropping duplicates does not duplicate entries.
        XCTAssertTrue(composer.addAttachments(urls: [imageURL]))
        XCTAssertEqual(composer.attachments.count, 2)

        // Top attachment strip increases preferred height.
        let withAttachmentsHeight = composer.preferredHeight(forWidth: 640)
        XCTAssertGreaterThan(withAttachmentsHeight, baseHeight)

        // Prompt composition formats relative paths and preserves accompanying text.
        let composed = AgentSessionPaneController.composeUserPromptText(
            trimmedText: "Please inspect these",
            attachments: composer.attachments,
            workingDirectory: root.path
        )
        XCTAssertEqual(composed, "@preview.png @Example.swift\nPlease inspect these")

        // Removing an attachment updates state; submitting clears remaining attachments.
        composer.removeAttachment(id: composer.attachments[1].id)
        XCTAssertEqual(composer.attachments.count, 1)

        var sentPayload: (String, [AgentPromptAttachment])?
        composer.onSend = { text, attachments in
            sentPayload = (text, attachments)
        }
        composer.textView.onSubmit?()
        XCTAssertEqual(sentPayload?.0, "")
        XCTAssertEqual(sentPayload?.1.map(\.url), [imageURL.standardizedFileURL])
        XCTAssertTrue(composer.attachments.isEmpty)
        XCTAssertEqual(composer.preferredHeight(forWidth: 640), baseHeight)
    }

    @MainActor
    func testSessionHostPaneAcceptsFileDropAnywhereAndHighlightsComposer() throws {
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 720, height: 520))
        host.layoutSubtreeIfNeeded()

        XCTAssertTrue(host.registeredDraggedTypes.contains(.fileURL))
        XCTAssertFalse(host.composerView.isDropHighlighted)

        // Decorative NSImageViews inside the pane should not register dragged types and steal file drops.
        func collectImageViews(in view: NSView) -> [NSImageView] {
            var result: [NSImageView] = []
            if let imageView = view as? NSImageView { result.append(imageView) }
            for sub in view.subviews { result.append(contentsOf: collectImageViews(in: sub)) }
            return result
        }
        let imageViews = collectImageViews(in: host)
        XCTAssertFalse(imageViews.isEmpty)
        for imageView in imageViews {
            XCTAssertTrue(
                imageView.registeredDraggedTypes.isEmpty,
                "Decorative NSImageView should unregister dragged types so pane-wide file drop is uninterrupted"
            )
        }

        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-pane-drop-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("Notes.md")
        try Data("# Notes\n".utf8).write(to: fileURL)

        let filePasteboard = NSPasteboard(name: NSPasteboard.Name("santty-pane-drop-file-\(UUID().uuidString)"))
        filePasteboard.clearContents()
        filePasteboard.writeObjects([fileURL as NSURL])

        let textPasteboard = NSPasteboard(name: NSPasteboard.Name("santty-pane-drop-text-\(UUID().uuidString)"))
        textPasteboard.clearContents()
        textPasteboard.setString("plain text", forType: .string)

        final class MockPaneDraggingInfo: NSObject, NSDraggingInfo {
            let pasteboard: NSPasteboard
            init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard }
            var draggingDestinationWindow: NSWindow? { nil }
            var draggingSourceOperationMask: NSDragOperation { .copy }
            var draggingLocation: NSPoint { .zero }
            var draggedImageLocation: NSPoint { .zero }
            var draggedImage: NSImage? { nil }
            var draggingPasteboard: NSPasteboard { pasteboard }
            var draggingSource: Any? { nil }
            var draggingSequenceNumber: Int { 0 }
            func slideDraggedImage(to screenPoint: NSPoint) {}
            var draggingFormation: NSDraggingFormation { get { .default } set {} }
            var animatesToDestination: Bool { get { false } set {} }
            var numberOfValidItemsForDrop: Int { get { 1 } set {} }
            func enumerateDraggingItems(
                options enumOpts: NSDraggingItemEnumerationOptions,
                for view: NSView?,
                classes classArray: [AnyClass],
                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
            ) {}
            var springLoadingHighlight: NSSpringLoadingHighlight { .none }
            func resetSpringLoading() {}
        }

        let textDrag = MockPaneDraggingInfo(pasteboard: textPasteboard)
        XCTAssertEqual(host.draggingEntered(textDrag), [])
        XCTAssertFalse(host.composerView.isDropHighlighted)

        let fileDrag = MockPaneDraggingInfo(pasteboard: filePasteboard)
        XCTAssertEqual(host.draggingEntered(fileDrag), .copy)
        XCTAssertTrue(host.composerView.isDropHighlighted)
        XCTAssertEqual(host.composerView.outerCardAnchorView.layer?.borderWidth, 1)
        XCTAssertEqual(host.composerView.completionAnchorView.layer?.borderWidth, 1.5)

        host.draggingExited(fileDrag)
        XCTAssertFalse(host.composerView.isDropHighlighted)
        XCTAssertEqual(host.composerView.completionAnchorView.layer?.borderWidth, 1)

        var focusRequested = false
        host.composerView.onFocusRequest = { focusRequested = true }

        XCTAssertEqual(host.draggingUpdated(fileDrag), .copy)
        XCTAssertTrue(host.composerView.isDropHighlighted)
        XCTAssertTrue(host.prepareForDragOperation(fileDrag))
        XCTAssertTrue(host.performDragOperation(fileDrag))
        XCTAssertFalse(host.composerView.isDropHighlighted)
        XCTAssertTrue(focusRequested)
        XCTAssertEqual(host.composerView.attachments.map(\.url), [fileURL.standardizedFileURL])
    }
}
