import AppKit
import Foundation
import XCTest
@testable import Santty

final class WorkspaceFileLinkTests: XCTestCase {
    func testParseLocationFormats() {
        XCTAssertEqual(WorkspaceFileLink.parseLocation(fromDestination: "/tmp/App.swift:42").line, 42)
        XCTAssertNil(WorkspaceFileLink.parseLocation(fromDestination: "/tmp/App.swift:42").column)

        let lineCol = WorkspaceFileLink.parseLocation(fromDestination: "/tmp/App.swift:42:8")
        XCTAssertEqual(lineCol.line, 42)
        XCTAssertEqual(lineCol.column, 8)

        let range = WorkspaceFileLink.parseLocation(fromDestination: "/tmp/App.swift:42-50")
        XCTAssertEqual(range.line, 42)
        XCTAssertNil(range.column)

        let paren = WorkspaceFileLink.parseLocation(fromDestination: "src/index.ts(18,5)")
        XCTAssertEqual(paren.line, 18)
        XCTAssertEqual(paren.column, 5)

        let parenLineOnly = WorkspaceFileLink.parseLocation(fromDestination: "src/index.ts(18)")
        XCTAssertEqual(parenLineOnly.line, 18)
        XCTAssertNil(parenLineOnly.column)

        let hashRange = WorkspaceFileLink.parseLocation(fromDestination: "file:///tmp/App.swift#L10-L20", fragment: "L10-L20")
        XCTAssertEqual(hashRange.line, 10)
        XCTAssertNil(hashRange.column)

        let hashCol = WorkspaceFileLink.parseLocation(fromDestination: "src/App.swift#L10C4")
        XCTAssertEqual(hashCol.line, 10)
        XCTAssertEqual(hashCol.column, 4)

        let hashColon = WorkspaceFileLink.parseLocation(fromDestination: "src/App.swift#L10:4")
        XCTAssertEqual(hashColon.line, 10)
        XCTAssertEqual(hashColon.column, 4)
    }

    func testMarkdownFileLinkResolvedFileLinkPreservesLineAndColumn() throws {
        let link1 = try XCTUnwrap(MarkdownFileLink.parse(destination: "/Users/zola/dev/App.swift:42:8"))
        let resolved1 = try XCTUnwrap(link1.resolvedFileLink(relativeTo: "/Users/zola/dev"))
        XCTAssertEqual(resolved1.fileURL.path, "/Users/zola/dev/App.swift")
        XCTAssertEqual(resolved1.line, 42)
        XCTAssertEqual(resolved1.column, 8)

        let link2 = try XCTUnwrap(MarkdownFileLink.parse(destination: "file:///Users/zola/dev/workspace.tsx#L10-L20"))
        let resolved2 = try XCTUnwrap(link2.resolvedFileLink(relativeTo: nil))
        XCTAssertEqual(resolved2.fileURL.path, "/Users/zola/dev/workspace.tsx")
        XCTAssertEqual(resolved2.line, 10)
        XCTAssertNil(resolved2.column)

        let link3 = try XCTUnwrap(MarkdownFileLink.parse(destination: "src/App.swift:12"))
        let resolved3 = try XCTUnwrap(link3.resolvedFileLink(relativeTo: "/tmp/project"))
        XCTAssertEqual(resolved3.fileURL.path, "/tmp/project/src/App.swift")
        XCTAssertEqual(resolved3.line, 12)
        XCTAssertNil(resolved3.column)
    }

    @MainActor
    func testRemoteSandboxLinkPreviewsThroughAgentService() async throws {
        let path = "/mnt/data/Hermes-Mac-handoff.md"
        let rendered = MarkdownAttributedRenderer.shared.renderProse(
            "[handoff](sandbox:\(path))", baseFontSize: 13, cacheable: false
        )
        let index = (rendered.string as NSString).range(of: "handoff").location
        let link = try XCTUnwrap(rendered.attribute(.santtyFileLink, at: index, effectiveRange: nil) as? MarkdownFileLink)
        XCTAssertNil(rendered.attribute(.link, at: index, effectiveRange: nil))
        XCTAssertNil(link.resolvedFileURL(relativeTo: "/tmp"))
        let content = "Linux handoff \(UUID())"
        let markdown = "# \(content)"
        let service = MockAgentService(workspaceFileReader: { root, requested, limit in
            XCTAssertEqual(root, "/mnt/data")
            XCTAssertEqual(requested, path)
            XCTAssertEqual(limit, 256 * 1024)
            return .init(resolvedPath: path, content: markdown, truncated: false, byteCount: markdown.utf8.count)
        })
        let pane = AgentSessionPaneController(
            providerID: .codex, workingDirectory: "/home/linux/project",
            remote: HerdrRemote(id: "test-core", name: "Linux"), sessionService: service
        )
        pane.onOpenFileLink = { _, _ in XCTFail("Unexpected local open") }
        pane.onResolveRemoteNeovimHints = { _, _ in XCTFail("Sandbox previews are read-only"); return [] }
        let host = try XCTUnwrap(pane.hostView as? AgentSessionHostView)
        host.applyTypography(AgentPaneTypography(baseFontSize: 21, resetBaseFontSize: 14))
        host.timelineView.onOpenFileLink?(link)
        func waitForPreview(containing text: String) async throws -> NSWindow {
            let deadline = Date().addingTimeInterval(3)
            func preview() -> NSWindow? {
                NSApp.windows.first { ($0.firstResponder as? NSTextView)?.string.contains(text) == true }
            }
            while preview() == nil, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            return try XCTUnwrap(preview())
        }
        if MarkdownPreviewPanel.isEnabled {
            let panel = try await waitForPreview(containing: content)
            let text = try XCTUnwrap(panel.firstResponder as? NSTextView)
            XCTAssertEqual(text.string, content)
            let headingSize = try XCTUnwrap(text.font).pointSize
            host.applyTypography(host.typography.zoomed(by: nil))
            XCTAssertEqual(headingSize, try XCTUnwrap(text.font).pointSize * 1.5, accuracy: 0.01)
            let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Open Normally" })
            button.performClick(nil)
            XCTAssertFalse(panel.isVisible)
        }
        _ = try await waitForPreview(containing: markdown)
        try await pane.closeHandle.finish(.detach)
    }

    @MainActor
    func testSandboxLinkDecodingAndInvalidDestinations() throws {
        let link = try XCTUnwrap(MarkdownFileLink.parseInlineCode("sandbox:/mnt/data/sub/a%20b.md#L12"))
        XCTAssertEqual(link.filePath, "/mnt/data/sub/a b.md")
        XCTAssertEqual(link.fragment, "L12")
        XCTAssertEqual(link.iconKind, .markdown)
        for destination in ["sandbox://host/mnt/data/file", "sandbox:/etc/passwd", "sandbox:/mnt/data2/file",
                            "sandbox:/mnt/data/%2e%2e/file", "sandbox:/mnt/data/a%00b", "sandbox:/mnt/data/"] {
            XCTAssertNil(MarkdownFileLink.parse(destination: destination), destination)
            let rendered = MarkdownAttributedRenderer.shared.renderProse(
                "[invalid](\(destination))", baseFontSize: 13, cacheable: false
            )
            XCTAssertNil(rendered.attribute(.link, at: 0, effectiveRange: nil), destination)
        }
    }

    func testResolveLocalPathsFileURLsGitDiffAndSecurityChecks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-filelink-\(UUID().uuidString)", isDirectory: true)
        let gitDir = root.appendingPathComponent(".git", isDirectory: true)
        let subDir = root.appendingPathComponent("Sources/App", isDirectory: true)
        let file = subDir.appendingPathComponent("Main.swift")
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root) }

        // Absolute path with line & col
        let abs = try XCTUnwrap(WorkspaceFileLink.resolveLocal(rawText: "\(file.path):10:3", baseWorkingDirectory: nil))
        XCTAssertEqual(abs.fileURL.path, file.standardizedFileURL.path)
        XCTAssertEqual(abs.line, 10)
        XCTAssertEqual(abs.column, 3)

        // Relative path to CWD
        let rel = try XCTUnwrap(WorkspaceFileLink.resolveLocal(rawText: "Sources/App/Main.swift:7", baseWorkingDirectory: root.path))
        XCTAssertEqual(rel.fileURL.path, file.standardizedFileURL.path)
        XCTAssertEqual(rel.line, 7)

        // Git diff a/ and b/ prefixes
        let diffA = try XCTUnwrap(WorkspaceFileLink.resolveLocal(rawText: "a/Sources/App/Main.swift", baseWorkingDirectory: root.path))
        XCTAssertEqual(diffA.fileURL.path, file.standardizedFileURL.path)

        // Git repo root fallback when CWD is a subdirectory
        let fromSubdir = try XCTUnwrap(WorkspaceFileLink.resolveLocal(rawText: "b/Sources/App/Main.swift:2", baseWorkingDirectory: subDir.path))
        XCTAssertEqual(fromSubdir.fileURL.path, file.standardizedFileURL.path)
        XCTAssertEqual(fromSubdir.line, 2)

        // Directory resolution
        let dirLink = try XCTUnwrap(WorkspaceFileLink.resolveLocal(rawText: "Sources/App/", baseWorkingDirectory: root.path))
        XCTAssertEqual(dirLink.fileURL.path, subDir.standardizedFileURL.path)

        // file:// local URLs (empty host and localhost)
        let fileURL1 = try XCTUnwrap(WorkspaceFileLink.resolveLocal(rawText: "file://\(file.path)#L5", baseWorkingDirectory: nil))
        XCTAssertEqual(fileURL1.fileURL.path, file.standardizedFileURL.path)
        XCTAssertEqual(fileURL1.line, 5)

        let fileURL2 = try XCTUnwrap(WorkspaceFileLink.resolveLocal(rawText: "file://localhost\(file.path):9", baseWorkingDirectory: nil))
        XCTAssertEqual(fileURL2.fileURL.path, file.standardizedFileURL.path)
        XCTAssertEqual(fileURL2.line, 9)

        // Security rejections: remote host, credentials, non-existent file, unsafe bidi/control chars, web URLs
        XCTAssertNil(WorkspaceFileLink.resolveLocal(rawText: "file://remote.example\(file.path)", baseWorkingDirectory: nil))
        XCTAssertNil(WorkspaceFileLink.resolveLocal(rawText: "file://user@localhost\(file.path)", baseWorkingDirectory: nil))
        XCTAssertNil(WorkspaceFileLink.resolveLocal(rawText: "Sources/App/DoesNotExist.swift:10", baseWorkingDirectory: root.path))
        XCTAssertNil(WorkspaceFileLink.resolveLocal(rawText: "\(file.path)\u{202E}", baseWorkingDirectory: nil))
        XCTAssertNil(WorkspaceFileLink.resolveLocal(rawText: "https://example.com/Main.swift", baseWorkingDirectory: root.path))
        XCTAssertNil(WorkspaceFileLink.resolveLocal(rawText: "javascript:alert(1)", baseWorkingDirectory: root.path))
    }

    func testMsgPackCodecRoundTrip() throws {
        let values: [MsgPackValue] = [
            .nil,
            .bool(true),
            .bool(false),
            .uint(0),
            .uint(127),
            .uint(200),
            .uint(40_000),
            .uint(100_000),
            .int(-1),
            .int(-32),
            .int(-100),
            .int(-20_000),
            .int(-100_000),
            .double(3.14159),
            .string("nvim_exec_lua"),
            .string(String(repeating: "a", count: 300)),
            .binary(Data([0xDE, 0xAD, 0xBE, 0xEF])),
            .ext(1, Data([0x01, 0x02])),
            .array([
                .uint(0),
                .uint(1),
                .string("nvim_get_mode"),
                .array([]),
            ]),
            .map([
                (.string("mode"), .string("n")),
                (.string("blocking"), .bool(false)),
            ]),
        ]

        for value in values {
            let encoded = MsgPackCodec.encode(value)
            var offset = 0
            let decoded = try MsgPackCodec.decodeOne(from: encoded, offset: &offset)
            XCTAssertEqual(decoded, value)
            XCTAssertEqual(offset, encoded.count)
        }
    }

    @MainActor
    func testOpenerRanksDeepestMatchingCWDAndRespectsPathBoundaries() async {
        let paneOther = UUID()
        let panePrefixTrap = UUID()
        let paneRepoRoot = UUID()
        let paneNestedPackage = UUID()

        let hints = [
            NeovimPaneProcessHint(paneID: paneOther, shellPID: 1, foregroundPGID: 1, foregroundPID: 1, workingDirectory: "/tmp/other", isTiled: true, focusRecency: 0, traversalIndex: 0),
            NeovimPaneProcessHint(paneID: panePrefixTrap, shellPID: 2, foregroundPGID: 2, foregroundPID: 2, workingDirectory: "/tmp/repo2", isTiled: true, focusRecency: 1, traversalIndex: 1),
            NeovimPaneProcessHint(paneID: paneRepoRoot, shellPID: 3, foregroundPGID: 3, foregroundPID: 3, workingDirectory: "/tmp/repo", isTiled: true, focusRecency: 2, traversalIndex: 2),
            NeovimPaneProcessHint(paneID: paneNestedPackage, shellPID: 4, foregroundPGID: 4, foregroundPID: 4, workingDirectory: "/tmp/repo/packages/web", isTiled: true, focusRecency: 3, traversalIndex: 3),
        ]

        let socketMap: [PaneID: String] = [
            paneOther: "/tmp/other.sock",
            panePrefixTrap: "/tmp/repo2.sock",
            paneRepoRoot: "/tmp/repo.sock",
            paneNestedPackage: "/tmp/web.sock",
        ]
        let cwdMap: [String: String] = [
            "/tmp/other.sock": "/tmp/other",
            "/tmp/repo2.sock": "/tmp/repo2",
            "/tmp/repo.sock": "/tmp/repo",
            "/tmp/web.sock": "/tmp/repo/packages/web",
        ]

        let opener = WorkspaceFileLinkOpener(
            discoverSockets: { socketMap[$0.paneID].map { [$0] } ?? [] },
            probeInstance: { sock in
                NeovimInstanceInfo(socketPath: sock, workingDirectory: cwdMap[sock] ?? "", mode: "n", isBlocking: false)
            },
            openInNeovim: { _, _, _, _ in },
            fallbackOpenURL: { _ in true }
        )

        // File inside nested package -> picks nested package Neovim
        let nestedLink = WorkspaceFileLink(fileURL: URL(fileURLWithPath: "/tmp/repo/packages/web/index.ts"), line: 12, column: 3)
        let nestedOutcome = await opener.open(nestedLink, candidates: hints)
        XCTAssertEqual(nestedOutcome, .openedInNeovim(paneID: paneNestedPackage, socketPath: "/tmp/web.sock"))

        // File in /tmp/repo2 -> must NOT match /tmp/repo; picks /tmp/repo2
        let repo2Link = WorkspaceFileLink(fileURL: URL(fileURLWithPath: "/tmp/repo2/main.swift"), line: nil, column: nil)
        let repo2Outcome = await opener.open(repo2Link, candidates: hints)
        XCTAssertEqual(repo2Outcome, .openedInNeovim(paneID: panePrefixTrap, socketPath: "/tmp/repo2.sock"))

        let dirLink = WorkspaceFileLink(fileURL: FileManager.default.temporaryDirectory, line: nil, column: nil)
        let dirOutcome = await opener.open(dirLink, candidates: hints)
        XCTAssertEqual(dirOutcome, .fellBackToSystem(dirLink.fileURL))
    }

    @MainActor
    func testOpenerSkipsBlockedNeovimFailsOverAndFallsBackToSystem() async {
        let blockedPane = UUID()
        let failingPane = UUID()
        let healthyPane = UUID()

        let hints = [
            NeovimPaneProcessHint(paneID: blockedPane, shellPID: 1, foregroundPGID: 1, foregroundPID: 1, workingDirectory: "/tmp/repo", isTiled: true, focusRecency: 0, traversalIndex: 0),
            NeovimPaneProcessHint(paneID: failingPane, shellPID: 2, foregroundPGID: 2, foregroundPID: 2, workingDirectory: "/tmp/repo", isTiled: true, focusRecency: 1, traversalIndex: 1),
            NeovimPaneProcessHint(paneID: healthyPane, shellPID: 3, foregroundPGID: 3, foregroundPID: 3, workingDirectory: "/tmp/repo", isTiled: true, focusRecency: 2, traversalIndex: 2),
        ]

        let opener = WorkspaceFileLinkOpener(
            discoverSockets: { hint in
                switch hint.paneID {
                case blockedPane: return ["/tmp/blocked.sock"]
                case failingPane: return ["/tmp/failing.sock"]
                case healthyPane: return ["/tmp/healthy.sock"]
                default: return []
                }
            },
            probeInstance: { sock in
                NeovimInstanceInfo(
                    socketPath: sock,
                    workingDirectory: "/tmp/repo",
                    mode: sock == "/tmp/blocked.sock" ? "c" : "n",
                    isBlocking: sock == "/tmp/blocked.sock"
                )
            },
            openInNeovim: { sock, _, _, _ in
                if sock == "/tmp/failing.sock" { throw NeovimRPCError.timeout }
            },
            fallbackOpenURL: { _ in true }
        )

        let link = WorkspaceFileLink(fileURL: URL(fileURLWithPath: "/tmp/repo/App.swift"), line: 5, column: nil)
        let outcome = await opener.open(link, candidates: hints)
        XCTAssertEqual(outcome, .openedInNeovim(paneID: healthyPane, socketPath: "/tmp/healthy.sock"))

        // When no Neovim exists, fall back to system opener
        let fallbackOpener = WorkspaceFileLinkOpener(
            discoverSockets: { _ in [] },
            fallbackOpenURL: { _ in true }
        )
        let fallbackOutcome = await fallbackOpener.open(link, candidates: hints)
        XCTAssertEqual(fallbackOutcome, .fellBackToSystem(link.fileURL))
    }

    @MainActor
    func testOnlyTextFilesCollectNeovimHints() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let opener = WorkspaceFileLinkOpener(fallbackOpenURL: { _ in true })
        var searches = 0
        func candidates() -> [NeovimPaneProcessHint] { searches += 1; return [] }
        for name in ["sample.png", "sample.pdf", "sample.zip", "binary", "binary.txt"] {
            let url = root.appendingPathComponent(name)
            try (name.hasPrefix("binary") ? Data([1, 0, 3]) : Data("sample".utf8)).write(to: url)
            let outcome = await opener.open(.init(fileURL: url, line: nil, column: nil), candidates: candidates())
            XCTAssertEqual(outcome, .fellBackToSystem(url))
        }
        XCTAssertEqual(searches, 0)
        let names = ["README", ".env", "main.ts", "data.json", "文档.md", "app.swift"]
        for name in names {
            let url = root.appendingPathComponent(name)
            try Data(String(repeating: "文", count: 3000).utf8).write(to: url)
            _ = await opener.open(.init(fileURL: url, line: nil, column: nil), candidates: candidates())
        }
        XCTAssertEqual(searches, names.count)
    }

    @MainActor
    func testPreviewShortcutsAndOwnerCloseAreScopedToTheirWindows() throws {
        let owner = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        let markdown = MarkdownPreviewPanel(title: "Test.md", source: "# Preview", in: owner,
                                            onOpenFileLink: { _ in XCTFail() }, openNormally: { XCTFail() })
        let images = AgentImagePreviewController.shared
        images.presentMermaid(source: "graph LR\n A --> B", in: owner)
        defer { images.dismiss(notify: false); markdown.close() }
        let image = try XCTUnwrap(images.panel)
        image.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: image.windowNumber, context: nil, characters: "w",
            charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13
        )))
        XCTAssertFalse(images.isPresented)
        XCTAssertTrue(markdown.isVisible)
        owner.close()
        XCTAssertFalse(markdown.isVisible)
    }

    @MainActor
    func testMarkdownPreviewTableResizesAndRedrawsInScrollStrips() throws {
        let source = """
        ## Motion Inventory

        | State Change | Tool | Tokens | Reduced Motion |
        |---|---|---|---|
        """ + "\n" + String(repeating: """
        | Button hover wash & press scale | CSS transition (`duration-150`, interruptible `active:scale-[0.97]` / icon `active:scale-[0.95]`) | `motion.fast` (120ms) | Color opacity only |
        | Sidebar `FolderTree` drag preview | Native `dragPreview`, before/inside/after primary drop indicator | `motion.fast` (120ms) | Instant swap |

        """, count: 8)
        let panel = MarkdownPreviewPanel(title: "Test.md", source: source, in: nil,
                                         onOpenFileLink: { _ in }, openNormally: {})
        defer { panel.close() }
        let text = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let scroll = try XCTUnwrap(text.enclosingScrollView)
        let layout = try XCTUnwrap(text.layoutManager)
        let container = try XCTUnwrap(text.textContainer)
        layout.ensureLayout(for: container)
        panel.displayIfNeeded()
        for width: CGFloat in [720, 1280, 420] {
            scroll.setFrameSize(NSSize(width: width, height: 500))
            scroll.layoutSubtreeIfNeeded()
            layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: text.string.utf16.count))
            XCTAssertEqual(layout.usedRect(for: container).width, container.size.width, accuracy: 2)
        }

        text.scroll(NSPoint(x: 0, y: 150))
        let rect = text.visibleRect
        XCTAssertGreaterThan(rect.minY, 0)
        func snapshot(stripHeight: CGFloat) throws -> Data {
            let bitmap = try XCTUnwrap(text.bitmapImageRepForCachingDisplay(in: rect))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap)).cgContext
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            context.translateBy(x: -rect.minX, y: rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.clear(rect)
            for y in stride(from: rect.minY, to: rect.maxY, by: stripHeight) {
                let dirty = NSRect(x: rect.minX, y: y, width: rect.width, height: stripHeight)
                context.saveGState()
                context.clip(to: dirty)
                text.draw(dirty)
                context.restoreGState()
            }
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        XCTAssertEqual(try snapshot(stripHeight: rect.height), try snapshot(stripHeight: 7))
    }

    @MainActor
    func testMarkdownPreviewFollowsSourceAgentZoomWhenFocusChanges() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        try "Preview".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = WorkspaceViewController()
        controller.nativeAgentSessionServiceForTesting = MockAgentService()
        controller.debugLoadForTesting()
        let terminal = try XCTUnwrap(controller.debugFocusedPaneID)
        controller.newAgentSessionPane(nil)
        let pane = try XCTUnwrap(controller.debugFocusedAgentSessionPaneController)
        let host = try XCTUnwrap(pane.hostView as? AgentSessionHostView)
        host.applyTypography(AgentPaneTypography(baseFontSize: 21, resetBaseFontSize: 14))
        controller.debugFocusPane(withID: terminal)

        let link = WorkspaceFileLink(fileURL: url, line: nil, column: nil)
        let result = await controller.openFileLinkAsync(link, fromPaneID: pane.id, previewMarkdown: true)
        XCTAssertEqual(result, .previewedMarkdown)
        let panel = try XCTUnwrap(NSApp.windows.first { $0 is MarkdownPreviewPanel && $0.title == url.lastPathComponent })
        defer { panel.close() }
        let text = try XCTUnwrap(panel.firstResponder as? NSTextView)
        XCTAssertEqual(text.font?.pointSize, 24)
        host.applyTypography(host.typography.zoomed(by: nil))
        XCTAssertEqual(text.font?.pointSize, 16)
    }

    @MainActor
    func testMarkdownPreviewAndOriginalOpenAction() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).MARKDOWN")
        let sourceText = "# Heading\n\n" + String(repeating: "**Hello**\n\n", count: 80)
        try sourceText.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = WorkspaceViewController()
        controller.debugLoadForTesting()
        let source = try XCTUnwrap(controller.debugFocusedPaneID)
        let link = WorkspaceFileLink(fileURL: url, line: 3, column: 4)
        var opened: [URL] = []
        controller.fileLinkOpener = WorkspaceFileLinkOpener(fallbackOpenURL: { opened.append($0); return true })
        let result = await controller.openFileLinkAsync(link, fromPaneID: source, previewMarkdown: true)
        XCTAssertEqual(result, .previewedMarkdown)
        XCTAssertTrue(opened.isEmpty)
        let panel = try XCTUnwrap(NSApp.windows.first { $0 is MarkdownPreviewPanel && $0.title == url.lastPathComponent })
        defer { panel.close() }
        let text = try XCTUnwrap(panel.firstResponder as? NSTextView)
        XCTAssertTrue(text.string.hasPrefix("Heading\nHello"))
        text.layoutManager?.ensureLayout(for: try XCTUnwrap(text.textContainer))
        XCTAssertGreaterThan(text.frame.height, panel.contentLayoutRect.height)
        XCTAssertFalse(text.isEditable)
        XCTAssertEqual(controller.debugFocusedPaneID, source)

        XCTAssertEqual(panel.titleVisibility, .hidden)
        let button = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Open Normally" })
        let scroll = try XCTUnwrap(text.enclosingScrollView)
        XCTAssertLessThanOrEqual(button.frame.maxY, scroll.frame.minY)
        button.performClick(nil)
        let deadline = Date().addingTimeInterval(3)
        while opened.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(opened, [url])
        let disabled = await controller.openFileLinkAsync(link, fromPaneID: source, previewMarkdown: false)
        XCTAssertEqual(disabled, .fellBackToSystem(url))
        XCTAssertEqual(opened, [url, url])
    }

    func testMarkdownPreviewRejectsBinaryAndOversizedFiles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        let link = WorkspaceFileLink(fileURL: url, line: nil, column: nil)
        for data in [Data([65, 0, 66]), Data([0xff]), Data(repeating: 65, count: 256 * 1024 + 1)] {
            try data.write(to: url)
            XCTAssertNil(link.readMarkdownPreview())
        }
    }

    @MainActor
    func testHTMLLinkOpensBrowserAlongsideSourceWithRelativeResources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("预览 page.HTM")
        try Data("body { color: rgb(1, 2, 3) }".utf8).write(to: root.appendingPathComponent("test.css"))
        try Data("""
            <link rel="stylesheet" href="test.css">
            <body onload="document.title = getComputedStyle(document.body).color">Preview</body>
            """.utf8).write(to: url)
        let controller = WorkspaceViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = controller
        controller.debugLoadForTesting()
        defer { window.contentViewController = nil }
        controller.fileLinkOpener = WorkspaceFileLinkOpener(fallbackOpenURL: { _ in XCTFail(); return false })
        let source = try XCTUnwrap(controller.debugFocusedPaneID)
        let result = await controller.openFileLinkAsync(.init(fileURL: url, line: nil, column: nil), fromPaneID: source)
        let id = try XCTUnwrap(controller.debugFocusedPaneID)
        XCTAssertEqual(result, .openedInBrowser(paneID: id))
        XCTAssertTrue(controller.debugSelectedTabPaneIsTiled(source))
        let browser = try XCTUnwrap(controller.debugPaneController(for: id) as? BrowserPaneController)
        XCTAssertEqual(browser.displayTitle, url.lastPathComponent)
        let webView = browser.browserHostView.webView
        let deadline = Date().addingTimeInterval(10)
        while webView.title != "rgb(1, 2, 3)", Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(webView.title, "rgb(1, 2, 3)")
    }

    @MainActor
    func testRemoteHTMLOpensFromServiceWithoutLocalFileAccessOrNeovim() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("<title>Remote preview</title>".utf8).write(to: root.appendingPathComponent("page.html"))
        let server = try await TestDaemon(home: root, socket: "/tmp/santty-html-\(UUID().uuidString).sock")
        defer { server.stop() }
        let client = SanttyDaemonClient(socketPath: server.socketPath, autoLaunch: false)
        defer { Task { await client.disconnect() } }
        let pane = AgentSessionPaneController(
            providerID: .codex, workingDirectory: root.path,
            remote: HerdrRemote(id: "test-core", name: "Test"),
            sessionService: client
        )
        let browser = BrowserPaneController()
        pane.onResolveRemoteNeovimHints = { _, _ in XCTFail("HTML must skip Neovim"); return [] }
        pane.onOpenRemoteHTML = { _, file in
            browser.loadRemoteHTML(file)
            return true
        }
        let host = try XCTUnwrap(pane.hostView as? AgentSessionHostView)
        let link = try XCTUnwrap(MarkdownFileLink.parse(destination: "./page.html"))
        host.timelineView.onOpenFileLink?(link)
        let webView = browser.browserHostView.webView
        let deadline = Date().addingTimeInterval(10)
        while webView.title != "Remote preview", Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(webView.title, "Remote preview")
        XCTAssertFalse(webView.url?.isFileURL == true)
    }

    func testRealNeovimRPCProbeDiscoveryOpenFileAndDirectory() throws {
        let resolved = try? LoginShellEnvironment.resolveExecutable(named: "nvim", allowShellProbe: false)
        guard let nvimURL = resolved?.url else {
            throw XCTSkip("nvim executable not installed")
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-nvim-rpc-\(UUID().uuidString)", isDirectory: true)
        let subDir = workDir.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let targetFile = workDir.appendingPathComponent("sample.swift")
        let lines = (1...30).map { "line \($0) hello world" }.joined(separator: "\n") + "\n"
        try lines.write(to: targetFile, atomically: true, encoding: .utf8)

        let socketURL = URL(fileURLWithPath: "/tmp/santty-nv-\(UUID().uuidString.prefix(8)).sock")
        try? FileManager.default.removeItem(at: socketURL)

        let process = Process()
        process.executableURL = nvimURL
        process.arguments = ["--headless", "--clean", "--listen", socketURL.path]
        process.currentDirectoryURL = workDir
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: socketURL)
            try? FileManager.default.removeItem(at: workDir)
        }

        // Wait up to 3s for Neovim to bind the socket.
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: socketURL.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard FileManager.default.fileExists(atPath: socketURL.path) else {
            XCTFail("nvim did not create RPC socket at \(socketURL.path)")
            return
        }

        // 1. Verify Darwin libproc socket discovery finds the socket for this exact PID.
        let hint = NeovimPaneProcessHint(
            paneID: UUID(),
            shellPID: process.processIdentifier,
            foregroundPGID: process.processIdentifier,
            foregroundPID: process.processIdentifier,
            workingDirectory: workDir.path,
            isTiled: true,
            focusRecency: 0,
            traversalIndex: 0
        )
        let discovered = NeovimProcessLocator.discoverSockets(for: hint)
        XCTAssertTrue(
            discovered.contains(where: {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().path == socketURL.resolvingSymlinksInPath().path
            }),
            "Expected \(socketURL.path) in \(discovered)"
        )

        // 2. Verify RPC probe returns non-blocking status and matching CWD.
        let info = try NeovimRPCClient.probe(socketPath: socketURL.path)
        XCTAssertFalse(info.isBlocking)
        XCTAssertEqual(
            URL(fileURLWithPath: info.workingDirectory).resolvingSymlinksInPath().path,
            workDir.resolvingSymlinksInPath().path
        )

        // 3. Create a floating window on top so we also verify we jump back to the normal editor window.
        _ = try NeovimRPCClient.evalLua(
            socketPath: socketURL.path,
            code: """
            local b = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_open_win(b, true, { relative = 'editor', width = 20, height = 5, row = 1, col = 1 })
            return true
            """
        )

        // 4. Open target file at line 15, column 4 (1-based -> cursor col 3 in 0-based Neovim coordinates).
        try NeovimRPCClient.openFile(socketPath: socketURL.path, path: targetFile.path, line: 15, column: 4)

        let verification = try NeovimRPCClient.evalLua(
            socketPath: socketURL.path,
            code: """
            local win = vim.api.nvim_get_current_win()
            local cfg = vim.api.nvim_win_get_config(win)
            local pos = vim.api.nvim_win_get_cursor(win)
            return { vim.api.nvim_buf_get_name(0), pos[1], pos[2], cfg.relative or '', vim.fn.getpid() }
            """
        )
        let tuple = try XCTUnwrap(verification.arrayValue)
        XCTAssertEqual(tuple.count, 5)
        XCTAssertEqual(
            URL(fileURLWithPath: tuple[0].stringValue ?? "").resolvingSymlinksInPath().path,
            targetFile.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(tuple[1].intValue, 15)
        XCTAssertEqual(tuple[2].intValue, 3)
        XCTAssertEqual(tuple[3].stringValue, "", "Should open in a non-floating editor window")
        XCTAssertEqual(tuple[4].intValue, Int64(process.processIdentifier), "Must reuse the existing Neovim instance")

        // 5. Verify opening a directory also works without error.
        try NeovimRPCClient.openFile(socketPath: socketURL.path, path: subDir.path, line: nil, column: nil)
    }

    @MainActor
    func testWorkspaceViewControllerScopesMainTabAndSidebarAndFocusesNeovimPane() async throws {
        let controller = WorkspaceViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.debugLoadForTesting()
        defer { window.contentViewController = nil }

        // Main tab has Pane 1 (Neovim) and Pane 2 (Source).
        let nvimPaneID = try XCTUnwrap(controller.debugFocusedPaneID)
        controller.splitPaneHorizontally(nil)
        let sourcePaneID = try XCTUnwrap(controller.debugFocusedPaneID)
        XCTAssertNotEqual(nvimPaneID, sourcePaneID)

        // Create a second tab with a third pane so we can prove cross-tab panes are NOT searched.
        controller.newTab(nil)
        let otherTabPaneID = try XCTUnwrap(controller.debugFocusedPaneID)
        XCTAssertNotEqual(otherTabPaneID, nvimPaneID)
        controller.focusPreviousTab(nil)
        XCTAssertEqual(controller.debugFocusedPaneID, sourcePaneID)

        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _probedPanes: [PaneID] = []
            private var _opened: [(String, String, Int?, Int?)] = []
            func recordProbe(_ id: PaneID) { lock.withLock { _probedPanes.append(id) } }
            func recordOpen(_ s: String, _ p: String, _ l: Int?, _ c: Int?) { lock.withLock { _opened.append((s, p, l, c)) } }
            var probedPanes: [PaneID] { lock.withLock { _probedPanes } }
            var opened: [(String, String, Int?, Int?)] { lock.withLock { _opened } }
            func reset() { lock.withLock { _probedPanes = []; _opened = [] } }
        }
        let recorder = Recorder()

        controller.neovimProcessHintOverrideForTesting = { pane, isTiled, recency, index in
            NeovimPaneProcessHint(
                paneID: pane.id,
                shellPID: 100,
                foregroundPGID: 100,
                foregroundPID: 100,
                workingDirectory: "/tmp/repo",
                isTiled: isTiled,
                focusRecency: recency,
                traversalIndex: index
            )
        }
        controller.fileLinkOpener = WorkspaceFileLinkOpener(
            discoverSockets: { hint in
                recorder.recordProbe(hint.paneID)
                return hint.paneID == nvimPaneID ? ["/tmp/main-nvim.sock"] : []
            },
            probeInstance: { sock in
                NeovimInstanceInfo(socketPath: sock, workingDirectory: "/tmp/repo", mode: "n", isBlocking: false)
            },
            openInNeovim: { sock, path, line, col in
                recorder.recordOpen(sock, path, line, col)
            },
            fallbackOpenURL: { _ in true }
        )

        let link = WorkspaceFileLink(fileURL: URL(fileURLWithPath: "/tmp/repo/App.swift"), line: 42, column: 8)
        let outcome = await controller.openFileLinkAsync(link, fromPaneID: sourcePaneID)

        XCTAssertEqual(outcome, .openedInNeovim(paneID: nvimPaneID, socketPath: "/tmp/main-nvim.sock"))
        XCTAssertEqual(recorder.probedPanes, [nvimPaneID], "Must only search other panes in the current tab")
        XCTAssertEqual(recorder.opened.count, 1)
        XCTAssertEqual(recorder.opened.first?.1, "/tmp/repo/App.swift")
        XCTAssertEqual(recorder.opened.first?.2, 42)
        XCTAssertEqual(recorder.opened.first?.3, 8)
        XCTAssertEqual(controller.debugFocusedPaneID, nvimPaneID, "Must switch focus to the Neovim pane")

        // Now open the sidebar, focus a sidebar pane, and verify sidebar clicks search ONLY the main tab.
        recorder.reset()
        controller.toggleSidebar(nil)
        let sidebarPaneID = try XCTUnwrap(controller.debugSidebarPaneIDs.first)
        controller.debugFocusSidebarPane(sidebarPaneID)
        XCTAssertTrue(controller.debugSidebarFocused)

        let sidebarOutcome = await controller.openFileLinkAsync(link, fromPaneID: sidebarPaneID)
        XCTAssertEqual(sidebarOutcome, .openedInNeovim(paneID: nvimPaneID, socketPath: "/tmp/main-nvim.sock"))
        XCTAssertFalse(recorder.probedPanes.contains(sidebarPaneID))
        XCTAssertFalse(recorder.probedPanes.contains(otherTabPaneID))
        XCTAssertTrue(recorder.probedPanes.contains(nvimPaneID))
        XCTAssertFalse(controller.debugSidebarFocused, "Focus should move from sidebar to the main tab's Neovim pane")
        XCTAssertEqual(controller.debugFocusedPaneID, nvimPaneID)
    }
}
