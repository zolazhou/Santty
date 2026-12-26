import AppKit
import Foundation
import XCTest
@testable import Santty

final class AgentDiffViewerTests: XCTestCase {

    // MARK: - Diff Engine (Myers, Hunks, Word Highlights, Unified Patch, Multi-File)

    func testEngineComputesHunksContextAndWordHighlights() {
        let oldLines = (1...20).map { "let line\($0) = \($0)" }
        var newLines = oldLines
        newLines[1] = "let line2 = 42"
        newLines[17] = "let line18 = 99"

        let diff = AgentFileDiff(
            path: "/repo/Sources/Demo.swift",
            oldText: oldLines.joined(separator: "\n"),
            newText: newLines.joined(separator: "\n"),
            startLine: 1
        )
        let doc = AgentDiffEngine.buildDocument(from: [diff])

        XCTAssertEqual(doc.stats, AgentDiffStats(added: 2, removed: 2))
        XCTAssertTrue(doc.hasLineNumbers)
        XCTAssertFalse(doc.isMultiFile)

        // Two separated hunks should have an unchanged-lines separator between them
        XCTAssertTrue(doc.lines.contains(where: { $0.kind == .hunkSeparator && $0.text.contains("unchanged") }))

        // Word-level highlights should pinpoint the changed numeric tokens
        let removedLine2 = doc.lines.first { $0.kind == .removed && $0.oldLineNumber == 2 }
        let addedLine2 = doc.lines.first { $0.kind == .added && $0.newLineNumber == 2 }
        XCTAssertNotNil(removedLine2)
        XCTAssertNotNil(addedLine2)
        XCTAssertFalse(removedLine2?.wordHighlights.isEmpty ?? true)
        XCTAssertFalse(addedLine2?.wordHighlights.isEmpty ?? true)
    }

    func testEngineParsesUnifiedPatchWithoutDuplicatingSigns() {
        let patch = """
        --- a/src/app.ts
        +++ b/src/app.ts
        @@ -10,3 +10,4 @@ function greet()
         const greeting = "hi"
        -const target = "world"
        +const target = "santty"
        +console.log(greeting, target)
         return target
        """
        let diff = AgentFileDiff(path: "src/app.ts", oldText: nil, newText: "", unifiedPatch: patch)
        let doc = AgentDiffEngine.buildDocument(from: [diff])

        XCTAssertEqual(doc.stats, AgentDiffStats(added: 2, removed: 1))
        XCTAssertTrue(doc.hasLineNumbers)

        let removed = doc.lines.first { $0.kind == .removed }
        XCTAssertEqual(removed?.text, #"const target = "world""#)
        XCTAssertEqual(removed?.oldLineNumber, 11)
        XCTAssertNil(removed?.newLineNumber)

        let added = doc.lines.filter { $0.kind == .added }
        XCTAssertEqual(added.count, 2)
        XCTAssertEqual(added[0].text, #"const target = "santty""#)
        XCTAssertEqual(added[0].newLineNumber, 11)
        XCTAssertEqual(added[1].newLineNumber, 12)
        XCTAssertFalse(added[0].wordHighlights.isEmpty)
    }

    func testEngineHandlesLegacyPersistedCodexPatchStoredInNewText() {
        let patch = """
        @@ -1,2 +1,2 @@
        -oldLine()
        +newLine()
        """
        let legacyDiff = AgentFileDiff(path: "Sources/Legacy.swift", oldText: nil, newText: patch)
        let doc = AgentDiffEngine.buildDocument(from: [legacyDiff])
        XCTAssertEqual(doc.stats, AgentDiffStats(added: 1, removed: 1))
        XCTAssertEqual(doc.lines.first(where: { $0.kind == .removed })?.text, "oldLine()")
        XCTAssertEqual(doc.lines.first(where: { $0.kind == .added })?.text, "newLine()")
    }

    func testEngineRendersMultiFileSequentiallyWithFileHeaders() {
        let diffs = [
            AgentFileDiff(path: "src/a.ts", oldText: "const a = 1", newText: "const a = 2"),
            AgentFileDiff(path: "src/b.ts", oldText: nil, newText: "export const b = true\nexport const c = 3", startLine: 1),
        ]
        let doc = AgentDiffEngine.buildDocument(from: diffs)

        XCTAssertTrue(doc.isMultiFile)
        XCTAssertEqual(doc.files.count, 2)
        XCTAssertEqual(doc.stats, AgentDiffStats(added: 3, removed: 1))

        let headers = doc.lines.filter { $0.kind == .fileHeader }
        XCTAssertEqual(headers.map(\.filePath), ["src/a.ts", "src/b.ts"])
    }

    func testEngineFragmentWithoutStartLineOmitsFabricatedLineNumbers() {
        let diff = AgentFileDiff(
            path: "programs.test.ts",
            oldText: "const x = 1\nconst y = 2",
            newText: "const x = 1\nconst y = 3"
        )
        let doc = AgentDiffEngine.buildDocument(from: [diff])
        XCTAssertFalse(doc.hasLineNumbers)
        XCTAssertEqual(doc.stats, AgentDiffStats(added: 1, removed: 1))
    }

    // MARK: - ACP & Codex Extraction

    func testACPExtractsDiffFromRawInputTargetAndReplacementFallback() {
        let params: AgentJSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-edit-1"),
                "title": .string("Edit programs.test.ts"),
                "kind": .string("edit"),
                "status": .string("completed"),
                "locations": .array([
                    .object(["path": .string("/repo/src/main/effects/programs.test.ts")]),
                ]),
                "rawInput": .object([
                    "Path": .string("/repo/src/main/effects/programs.test.ts"),
                    "Target": .string("const a = 1\nconst b = 2"),
                    "Replacement": .string("const a = 1\nconst b = 3\nconst c = 4"),
                ]),
            ]),
        ])

        let event = ACPProtocol.parseSessionUpdate(params, activeTurnID: "turn-1")
        guard case let .toolCallStarted(_, call) = event else {
            return XCTFail("Expected toolCallStarted")
        }
        XCTAssertEqual(call.diffs.count, 1)
        XCTAssertEqual(call.diffs[0].path, "/repo/src/main/effects/programs.test.ts")
        XCTAssertEqual(call.diffs[0].oldText, "const a = 1\nconst b = 2")
        XCTAssertEqual(call.diffs[0].newText, "const a = 1\nconst b = 3\nconst c = 4")

        let presentation = AgentToolCallPresentation.format(call: call)
        XCTAssertEqual(presentation.diffStats, AgentDiffStats(added: 2, removed: 1))
    }

    func testACPExtractsMultipleEditsArraySequentially() {
        let params: AgentJSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-edit-multi"),
                "title": .string("Edit foo.swift"),
                "kind": .string("edit"),
                "status": .string("completed"),
                "rawInput": .object([
                    "Path": .string("/repo/foo.swift"),
                    "Edits": .array([
                        .object(["Target": .string("let a = 1"), "Replacement": .string("let a = 10")]),
                        .object(["Target": .string("let b = 2"), "Replacement": .string("let b = 20")]),
                    ]),
                ]),
            ]),
        ])

        let event = ACPProtocol.parseSessionUpdate(params, activeTurnID: "turn-1")
        guard case let .toolCallStarted(_, call) = event else {
            return XCTFail("Expected toolCallStarted")
        }
        XCTAssertEqual(call.diffs.count, 2)
        let doc = AgentDiffEngine.buildDocument(from: call.diffs)
        XCTAssertFalse(doc.isMultiFile)
        XCTAssertEqual(doc.stats, AgentDiffStats(added: 2, removed: 2))
        XCTAssertTrue(doc.lines.contains(where: { $0.kind == .hunkSeparator }))
    }

    func testACPExtractsV2ChangesDiffAndPermissionRequestDiffs() {
        let params: AgentJSONValue = .object([
            "toolCall": .object([
                "toolCallId": .string("tc-perm-1"),
                "title": .string("Edit config.ts"),
                "kind": .string("edit"),
                "content": .array([
                    .object([
                        "type": .string("diff"),
                        "changes": .array([
                            .object([
                                "operation": .string("modify"),
                                "path": .string("/repo/config.ts"),
                                "git_patch": .string("@@ -1,1 +1,2 @@\n-export const timeout = 5\n+export const timeout = 10\n+export const retries = 3"),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
            "options": .array([
                .object(["optionId": .string("allow"), "name": .string("Allow"), "kind": .string("allow_once")]),
            ]),
        ])

        let parsed = ACPProtocol.parsePermissionRequestWithPaths(requestID: "req-1", params: params)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.request.diffs.count, 1)
        XCTAssertEqual(parsed?.request.diffs[0].path, "/repo/config.ts")
        XCTAssertNotNil(parsed?.request.diffs[0].unifiedPatch)
        XCTAssertEqual(AgentDiffEngine.stats(for: parsed?.request.diffs ?? []), AgentDiffStats(added: 2, removed: 1))
    }

    func testCodexFileChangeAndApprovalUseUnifiedPatch() {
        let patch = "@@ -1,1 +1,1 @@\n-old\n+new"
        let item: AgentJSONValue = .object([
            "id": .string("item-1"),
            "type": .string("fileChange"),
            "status": .string("completed"),
            "changes": .array([
                .object(["path": .string("Sources/App.swift"), "diff": .string(patch)]),
            ]),
        ])
        let call = CodexAppServerProtocol.parseToolCall(from: item, fallbackStatus: .completed)
        XCTAssertEqual(call?.diffs.count, 1)
        XCTAssertEqual(call?.diffs[0].unifiedPatch, patch)
        XCTAssertEqual(AgentDiffEngine.stats(for: call?.diffs ?? []), AgentDiffStats(added: 1, removed: 1))

        let approval = CodexAppServerProtocol.parseApprovalRequest(
            requestID: "codex-1",
            method: "item/fileChange/requestApproval",
            params: .object([
                "itemId": .string("item-1"),
                "grantRoot": .string("/repo"),
                "changes": .array([
                    .object(["path": .string("Sources/App.swift"), "diff": .string(patch)]),
                ]),
            ])
        )
        XCTAssertEqual(approval.diffs.count, 1)
        XCTAssertEqual(approval.diffs[0].unifiedPatch, patch)
    }

    // MARK: - Thread State Enrichment & UI Integration

    @MainActor
    func testThreadStateEnrichesApprovalWithMatchingToolCallDiffs() {
        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/repo")
        state.beginUserTurn(turnID: "turn-1", text: "Fix bug")
        let diff = AgentFileDiff(path: "Sources/Bug.swift", oldText: "return false", newText: "return true")
        state.apply(.toolCallStarted(
            turnID: "turn-1",
            call: AgentToolCallSnapshot(id: "call-42", title: "Edit Bug.swift", kind: .edit, diffs: [diff])
        ))
        state.apply(.approvalRequested(AgentApprovalRequest(
            id: "appr-1",
            toolCallID: "call-42",
            title: "Apply file changes",
            detail: "/repo",
            kind: .edit,
            options: [AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce)]
        )))

        XCTAssertEqual(state.pendingApprovals.first?.diffs, [diff])
    }

    @MainActor
    func testTimelineCellAndApprovalPanelRenderDiffViewer() {
        let diff = AgentFileDiff(
            path: "/repo/programs.test.ts",
            oldText: "expect(a).toBe(1)",
            newText: "expect(a).toBe(2)\nexpect(b).toBe(3)"
        )
        let call = AgentToolCallSnapshot(
            id: "tc-ui-1",
            title: "Edit programs.test.ts",
            kind: .edit,
            status: .completed,
            locations: ["/repo/programs.test.ts"],
            rawInput: .object([
                "Path": .string("/repo/programs.test.ts"),
                "Target": .string("expect(a).toBe(1)"),
                "Replacement": .string("expect(a).toBe(2)\nexpect(b).toBe(3)"),
            ]),
            diffs: [diff]
        )

        let step = AgentActivityStep.toolCall(call)
        let collapsedH = AgentActivityStepCellView.requiredHeight(step: step, isExpanded: false, width: 640)
        let expandedH = AgentActivityStepCellView.requiredHeight(step: step, isExpanded: true, width: 640)
        XCTAssertGreaterThan(expandedH, collapsedH + 40)

        let cell = AgentActivityStepCellView(frame: NSRect(x: 0, y: 0, width: 640, height: expandedH))
        cell.configure(step: step, isApproved: false, isExpanded: true, typography: .default)
        cell.layoutSubtreeIfNeeded()
        XCTAssertTrue(cell.isDiffViewerVisible)

        let approvalPanel = AgentApprovalPanelView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 320),
            presentationMode: .embedded
        )
        let request = AgentApprovalRequest(
            id: "req-ui-1",
            toolCallID: "tc-ui-1",
            title: "Edit programs.test.ts",
            detail: "/repo/programs.test.ts",
            kind: .edit,
            options: [
                AgentApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce),
                AgentApprovalOption(id: "deny", label: "Decline", kind: .rejectOnce),
            ],
            diffs: [diff]
        )
        approvalPanel.update(pendingApprovals: [request])
        approvalPanel.layoutSubtreeIfNeeded()
        XCTAssertTrue(approvalPanel.isShowingDiffPreview)
        XCTAssertGreaterThan(approvalPanel.preferredHeight(forWidth: 640), 140)
    }

    @MainActor
    func testDiffViewerRenderedBackgroundMatchesDarkPane() throws {
        let paneColor = NSColor(srgbRed: 48.0 / 255.0, green: 44.0 / 255.0, blue: 41.0 / 255.0, alpha: 1.0)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 240))
        host.wantsLayer = true
        host.layer?.backgroundColor = paneColor.cgColor

        let diff = AgentFileDiff(
            path: "Sources/Demo.swift",
            oldText: "let a = 1\nlet b = 2\nlet c = 3",
            newText: "let a = 1\nlet b = 42\nlet c = 3"
        )
        let viewer = AgentDiffViewerView(frame: NSRect(x: 10, y: 10, width: 620, height: 220), presentationStyle: .timelineCard)
        viewer.configure(diffs: [diff], typography: .default)
        host.addSubview(viewer)

        let window = NSWindow(
            contentRect: host.bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return XCTFail("Failed to allocate bitmap")
        }
        host.cacheDisplay(in: host.bounds, to: rep)

        let scaleX = CGFloat(rep.pixelsWide) / host.bounds.width
        let scaleY = CGFloat(rep.pixelsHigh) / host.bounds.height
        func rgbAtPoint(_ ptX: CGFloat, _ ptY: CGFloat) -> (Int, Int, Int) {
            let px = Int((ptX * scaleX).rounded())
            let py = Int((ptY * scaleY).rounded())
            let c = rep.colorAt(x: px, y: py)!.usingColorSpace(.sRGB)!
            return (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
        }

        let paneRGB = rgbAtPoint(4, 4)
        let headerRGB = rgbAtPoint(400, 24)
        let gutterCtxRGB = rgbAtPoint(22, 52)
        let codeCtxRGB = rgbAtPoint(400, 52)
        let schemeID = MarkdownColorScheme.currentID.rawValue
        let diag = "scale=\(scaleX)x\(scaleY) scheme=\(schemeID) pane=\(paneRGB) header=\(headerRGB) gutter=\(gutterCtxRGB) code=\(codeCtxRGB)"
        XCTAssertLessThan(headerRGB.0, 90, diag)
        XCTAssertLessThan(gutterCtxRGB.0, 90, diag)
        XCTAssertLessThan(codeCtxRGB.0, 90, diag)
    }

    @MainActor
    func testScrolledGutterDoesNotBleedIntoHeaderBar() throws {
        let paneColor = NSColor(srgbRed: 48.0 / 255.0, green: 44.0 / 255.0, blue: 41.0 / 255.0, alpha: 1.0)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 200))
        host.wantsLayer = true
        host.layer?.backgroundColor = paneColor.cgColor

        let oldLines = (1...30).map { "oldLine\($0)()" }
        let newLines = (1...30).map { "newLine\($0)()" }
        let diff = AgentFileDiff(
            path: "Sources/Demo.swift",
            oldText: oldLines.joined(separator: "\n"),
            newText: newLines.joined(separator: "\n"),
            startLine: 1
        )
        let viewer = AgentDiffViewerView(frame: NSRect(x: 10, y: 10, width: 620, height: 180), presentationStyle: .timelineCard)
        viewer.configure(diffs: [diff], typography: .default)
        host.addSubview(viewer)

        let window = NSWindow(
            contentRect: host.bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        // Scroll diff content down so removed/added rows pass above the gutter's top edge.
        func findScrollView(in view: NSView) -> AgentPassthroughScrollView? {
            if let sv = view as? AgentPassthroughScrollView, !sv.isHidden { return sv }
            for sub in view.subviews {
                if let hit = findScrollView(in: sub) { return hit }
            }
            return nil
        }
        guard let scrollView = findScrollView(in: viewer) else {
            return XCTFail("Expected visible diff scroll view")
        }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 45))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        host.displayIfNeeded()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return XCTFail("Failed to allocate bitmap")
        }
        host.cacheDisplay(in: host.bounds, to: rep)

        let scaleX = CGFloat(rep.pixelsWide) / host.bounds.width
        let scaleY = CGFloat(rep.pixelsHigh) / host.bounds.height
        func rgbAtPoint(_ ptX: CGFloat, _ ptY: CGFloat) -> (Int, Int, Int) {
            let px = Int((ptX * scaleX).rounded())
            let py = Int((ptY * scaleY).rounded())
            let c = rep.colorAt(x: px, y: py)!.usingColorSpace(.sRGB)!
            return (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
        }

        // Top-left edge of header bar (above gutter's 2pt red/green bar) must match the uniform header background.
        let headerLeftEdge = rgbAtPoint(12, 24)
        let headerMiddle = rgbAtPoint(400, 24)
        XCTAssertLessThanOrEqual(abs(headerLeftEdge.0 - headerMiddle.0), 4, "Header left edge \(headerLeftEdge) should match header \(headerMiddle)")
        XCTAssertLessThanOrEqual(abs(headerLeftEdge.1 - headerMiddle.1), 4, "Header left edge \(headerLeftEdge) should match header \(headerMiddle)")
        XCTAssertLessThanOrEqual(abs(headerLeftEdge.2 - headerMiddle.2), 4, "Header left edge \(headerLeftEdge) should match header \(headerMiddle)")
    }

    // MARK: - Review Panel Folder Tree, Filter, Resizable Sidebar, Fullscreen & Lazygit Keys

    func testReviewFileTreeBuildsLazygitHierarchyWithPathCompressionAndCollapse() {
        let files: [AgentTurnFileChange] = [
            .init(path: "pixcall_server/src/remote_auth/store.rs", kind: .modified, addedLines: 2, removedLines: 1),
            .init(path: "pixcall_server/src/remote_auth/migrations.rs", kind: .modified, addedLines: 10, removedLines: 4),
            .init(path: "pixcall_server/Cargo.toml", kind: .modified, addedLines: 1, removedLines: 0),
            .init(path: "docs/plans/remote-network-access.md", kind: .added, addedLines: 20, removedLines: 0),
            .init(path: "docs/plans/remote-browser-and-acl.md", kind: .modified, addedLines: 5, removedLines: 2),
            .init(path: "pixcall_server/src/routes/mod.rs", kind: .modified, addedLines: 3, removedLines: 1),
        ]

        let rows = AgentReviewFileTree.buildRows(files: files)
        let summaryLines = rows.map { row -> String in
            switch row {
            case let .folder(_, name, depth, collapsed, count):
                return "\(String(repeating: "  ", count: depth))\(collapsed ? ">" : "v") \(name) (\(count))"
            case let .file(_, _, name, depth):
                return "\(String(repeating: "  ", count: depth))\(name)"
            }
        }

        XCTAssertEqual(summaryLines, [
            "v docs/plans (2)",
            "  remote-browser-and-acl.md",
            "  remote-network-access.md",
            "v pixcall_server (4)",
            "  Cargo.toml",
            "  v src (3)",
            "    v remote_auth (2)",
            "      migrations.rs",
            "      store.rs",
            "    v routes (1)",
            "      mod.rs",
        ])

        // Collapsing pixcall_server hides all nested descendants while keeping its file count.
        let collapsedRows = AgentReviewFileTree.buildRows(files: files, collapsedFolderPaths: ["pixcall_server"])
        XCTAssertEqual(collapsedRows.count, 4) // docs/plans + 2 files + collapsed pixcall_server
        if case let .folder(path, name, depth, isCollapsed, fileCount) = collapsedRows.last {
            XCTAssertEqual(path, "pixcall_server")
            XCTAssertEqual(name, "pixcall_server")
            XCTAssertEqual(depth, 0)
            XCTAssertTrue(isCollapsed)
            XCTAssertEqual(fileCount, 4)
        } else {
            XCTFail("Expected collapsed pixcall_server folder row")
        }

        // Active filter auto-expands collapsed folders and compresses single-child folders.
        let filteredRows = AgentReviewFileTree.buildRows(
            files: files,
            filterQuery: "remote_auth store",
            collapsedFolderPaths: ["pixcall_server"]
        )
        XCTAssertEqual(filteredRows.count, 2)
        if case let .folder(_, name, depth, isCollapsed, fileCount) = filteredRows[0] {
            XCTAssertEqual(name, "pixcall_server/src/remote_auth")
            XCTAssertEqual(depth, 0)
            XCTAssertFalse(isCollapsed)
            XCTAssertEqual(fileCount, 1)
        } else {
            XCTFail("Expected compressed folder row for filtered result")
        }
        if case let .file(fileIndex, _, name, depth) = filteredRows[1] {
            XCTAssertEqual(fileIndex, 0)
            XCTAssertEqual(name, "store.rs")
            XCTAssertEqual(depth, 1)
        } else {
            XCTFail("Expected store.rs file row")
        }
    }

    @MainActor
    func testReviewControllerFullscreenResizeFilterAndLazygitKeyboardNavigation() throws {
        let longPatch = ([
            "--- a/src/long.swift",
            "+++ b/src/long.swift",
            "@@ -1,45 +1,45 @@",
        ] + (1...45).map { idx in
            idx % 2 == 0 ? "+let line\(idx) = \(idx * 2)" : " let line\(idx) = \(idx)"
        }).joined(separator: "\n")

        let summary = AgentTurnChangesSummary(files: [
            AgentTurnFileChange(path: "src/long.swift", kind: .modified, addedLines: 22, removedLines: 0, unifiedPatch: longPatch),
            AgentTurnFileChange(path: "src/other.swift", kind: .modified, addedLines: 1, removedLines: 1, unifiedPatch: "@@ -1 +1 @@\n-old\n+new"),
            AgentTurnFileChange(path: "docs/readme.md", kind: .added, addedLines: 1, removedLines: 0, unifiedPatch: "@@ -0,0 +1 @@\n+# Hello"),
        ])

        let parentWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 140, width: 1200, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )

        var openedFile: AgentTurnFileChange?
        let controller = AgentTurnDiffReviewController(
            summary: summary,
            initialFileIndex: 0,
            typography: .default,
            previousFirstResponder: nil,
            onOpenFile: { openedFile = $0 }
        )
        defer { controller.close(restoreFocus: false) }

        controller.show(in: parentWindow)
        controller.contentView.layoutSubtreeIfNeeded()

        // 1. Fullscreen over parent window frame (like image viewer)
        XCTAssertEqual(controller.panelFrameForTesting, parentWindow.frame)

        // 2. Resizable sidebar clamps cleanly within bounds
        controller.contentView.setSidebarWidth(420)
        XCTAssertEqual(controller.contentView.currentSidebarWidth, 420)
        controller.contentView.setSidebarWidth(40)
        XCTAssertEqual(controller.contentView.currentSidebarWidth, 180)
        controller.contentView.setSidebarWidth(2000)
        XCTAssertLessThanOrEqual(controller.contentView.currentSidebarWidth, floor(parentWindow.frame.width * 0.55))

        // 3. Lazygit keyboard navigation: j/k switch files in tree order
        // Tree order: docs/readme.md (2), src/long.swift (0), src/other.swift (1)
        func makeKeyEvent(_ chars: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        // Shift+J scrolls down, Shift+K scrolls back up on src/long.swift
        XCTAssertEqual(controller.selectedFileIndex, 0)
        XCTAssertEqual(controller.contentView.diffVerticalScrollOffset, 0)
        XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("J", keyCode: 38, modifiers: [.shift])))
        let afterScrollDown = controller.contentView.diffVerticalScrollOffset
        XCTAssertGreaterThan(afterScrollDown, 0)
        XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("K", keyCode: 40, modifiers: [.shift])))
        XCTAssertLessThan(controller.contentView.diffVerticalScrollOffset, afterScrollDown)

        // j moves down from src/long.swift (0) -> src/other.swift (1), k moves back to 0, k again -> docs/readme.md (2)
        XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("j", keyCode: 38)))
        XCTAssertEqual(controller.selectedFileIndex, 1)
        XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("k", keyCode: 40)))
        XCTAssertEqual(controller.selectedFileIndex, 0)
        XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("k", keyCode: 40)))
        XCTAssertEqual(controller.selectedFileIndex, 2)

        // 4. Filter narrows list and auto-selects matching file
        controller.setFilterQuery("other")
        XCTAssertEqual(controller.selectedFileIndex, 1)
        XCTAssertEqual(controller.contentView.sidebarRows.count, 2) // src folder + other.swift

        // Empty filter result hides diff viewer cleanly
        controller.setFilterQuery("does-not-exist")
        XCTAssertTrue(controller.contentView.sidebarRows.isEmpty)
        XCTAssertTrue(controller.contentView.isEmptyPlaceholderVisible)
        XCTAssertFalse(controller.openSelectedFile())

        // Clearing filter via Esc in navigation mode restores files without closing
        XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("\u{1b}", keyCode: 53)))
        XCTAssertTrue(controller.isShown)
        XCTAssertEqual(controller.contentView.filterQuery, "")
        XCTAssertEqual(controller.contentView.sidebarRows.count, 5) // docs + readme.md + src + long.swift + other.swift

        // Focusing filter with '/' lets 'j'/'k' pass through to text input, Enter exits filter focus
        XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("/", keyCode: 44)))
        if controller.contentView.isFilterFocused {
            XCTAssertFalse(controller.handleKeyDown(try makeKeyEvent("j", keyCode: 38)))
            XCTAssertFalse(controller.handleKeyDown(try makeKeyEvent("J", keyCode: 38, modifiers: [.shift])))
            XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("\r", keyCode: 36)))
            XCTAssertFalse(controller.contentView.isFilterFocused)
        }

        // 5. Enter opens the currently selected file
        controller.selectFile(at: 1)
        XCTAssertTrue(controller.handleKeyDown(try makeKeyEvent("\r", keyCode: 36)))
        XCTAssertEqual(openedFile?.path, "src/other.swift")
        XCTAssertFalse(controller.isShown)
    }
}
