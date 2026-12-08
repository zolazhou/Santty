import AppKit
import Foundation
import XCTest
@testable import Santty

private actor MockAgentAdapter: AgentProviderAdapter {
    nonisolated let providerID: NativeAgentProviderID
    nonisolated let events: AsyncStream<AgentSessionEvent>
    private let continuation: AsyncStream<AgentSessionEvent>.Continuation

    private(set) var startedRequests: [AgentSessionStartRequest] = []
    private(set) var sentPrompts: [AgentPromptRequest] = []
    private(set) var stopCount = 0

    private let startDelay: Duration?

    init(providerID: NativeAgentProviderID = .antigravity, startDelay: Duration? = nil) {
        self.providerID = providerID
        self.startDelay = startDelay
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = continuation
    }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        try Task.checkCancellation()
        if let startDelay {
            try await Task.sleep(for: startDelay)
        }
        try Task.checkCancellation()
        startedRequests.append(request)
        let result = AgentSessionStartResult(
            sessionID: request.resumeSessionID ?? "mock-sess-1",
            serverName: "Mock ACP",
            serverVersion: "1.0.0",
            capabilities: NativeAgentCapabilities(supportsResume: true, supportsModelSelection: true, supportsPermissionModes: true),
            models: [NativeAgentModelInfo(id: "model-a", displayName: "Model A")],
            selectedModelID: "model-a"
        )
        continuation.yield(.sessionReady(
            sessionID: result.sessionID,
            serverName: result.serverName,
            serverVersion: result.serverVersion,
            capabilities: result.capabilities,
            models: result.models,
            selectedModelID: result.selectedModelID
        ))
        return result
    }

    func sendPrompt(_ request: AgentPromptRequest) async throws {
        sentPrompts.append(request)
        continuation.yield(.turnStarted(turnID: request.turnID))
        continuation.yield(.textDelta(turnID: request.turnID, itemID: nil, delta: "Hello from mock:\n\n```swift\nlet x = 1\n```"))
        continuation.yield(.turnCompleted(turnID: request.turnID, stopReason: .endTurn, usage: nil))
    }

    func cancelTurn() async throws {}
    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {}
    func setModel(_ modelID: String, reasoningEffort: String?) async throws {}
    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {}

    func stop() async {
        stopCount += 1
        continuation.finish()
    }
}

final class NativeAgentsPhase2Tests: XCTestCase {

    // MARK: - StreamingBlockSplitter & Markdown Rendering

    func testStreamingBlockSplitterSeparatesFinalizedProseAndUnclosedCodeFence() {
        let partial = """
        First paragraph.

        ```swift
        func greet() {
            print("hi")
        """
        let streamingBlocks = StreamingBlockSplitter.split(partial, isStreaming: true)
        XCTAssertEqual(streamingBlocks.count, 2)
        XCTAssertEqual(streamingBlocks[0], .prose(index: 0, source: "First paragraph.", isFinal: true))
        XCTAssertEqual(
            streamingBlocks[1],
            .codeBlock(index: 1, language: "swift", code: "func greet() {\n    print(\"hi\")", isFinal: false)
        )

        let completed = partial + "\n}\n```\n\nClosing note."
        let finalBlocks = StreamingBlockSplitter.split(completed, isStreaming: false)
        XCTAssertEqual(finalBlocks.count, 3)
        XCTAssertTrue(finalBlocks.allSatisfy(\.isFinal))
        XCTAssertEqual(finalBlocks[2], .prose(index: 2, source: "Closing note.", isFinal: true))
    }

    @MainActor
    func testMarkdownRendererCachesFinalizedBlocksAndRendersGFM() {
        let renderer = MarkdownAttributedRenderer.shared
        renderer.invalidateCache()

        let md = """
        ## Summary
        - [x] **Done** with `swift-markdown`
        - See [Santty](https://example.com)

        | ColA | ColB |
        | ---- | ---- |
        | 1    | 2    |
        """
        let first = renderer.renderProse(md, cacheable: true)
        let second = renderer.renderProse(md, cacheable: true)
        XCTAssertTrue(first === second, "Finalized Markdown prose block should hit renderer cache")
        XCTAssertTrue(first.string.contains("Summary"))
        XCTAssertTrue(first.string.contains("☑"))
        XCTAssertTrue(first.string.contains("ColA"))

        let diff = LightweightCodeHighlighter.highlight("@@ -1,1 +1,1 @@\n-old\n+new", language: "diff")
        XCTAssertEqual(diff.string, "@@ -1,1 +1,1 @@\n-old\n+new")
    }

    func testStreamingBlockSplitterSeparatesGFMTablesAndDoesNotConfuseSetextHeadings() {
        let md = """
        Intro line:
        | 字段 | 类型 | 说明 |
        | :--- | :---: | ---: |
        | `id` | **String** | 主键 |
        | `count` | Int | 100 |

        Trailing paragraph.
        """
        let finalBlocks = StreamingBlockSplitter.split(md, isStreaming: false)
        XCTAssertEqual(finalBlocks.count, 3)
        XCTAssertEqual(finalBlocks[0], .prose(index: 0, source: "Intro line:", isFinal: true))
        if case let .table(index, source, isFinal) = finalBlocks[1] {
            XCTAssertEqual(index, 1)
            XCTAssertTrue(isFinal)
            XCTAssertTrue(source.contains("| 字段 | 类型 | 说明 |"))
            XCTAssertTrue(source.contains("| `count` | Int | 100 |"))
        } else {
            XCTFail("Expected table block at index 1, got \(finalBlocks[1])")
        }
        XCTAssertEqual(finalBlocks[2], .prose(index: 2, source: "Trailing paragraph.", isFinal: true))

        let streamingTable = """
        | Name | Value |
        | ---- | ----- |
        | Foo  | 1     |
        """
        let streamingBlocks = StreamingBlockSplitter.split(streamingTable, isStreaming: true)
        XCTAssertEqual(streamingBlocks.count, 1)
        if case let .table(_, _, isFinal) = streamingBlocks[0] {
            XCTAssertFalse(isFinal, "Trailing table while streaming must remain non-final")
        } else {
            XCTFail("Expected streaming table block")
        }

        // Setext heading underline (--- without pipes) must remain prose, never a table.
        let setext = """
        Heading Title
        ---
        Body text.
        """
        let setextBlocks = StreamingBlockSplitter.split(setext, isStreaming: false)
        XCTAssertTrue(setextBlocks.allSatisfy {
            if case .table = $0 { return false }
            return true
        })
    }

    @MainActor
    func testMarkdownTableRendererUsesNSTextTableWithFormattingAlignmentsAndHorizontalScroll() {
        let renderer = MarkdownAttributedRenderer.shared
        renderer.invalidateCache()

        let md = """
        | 项目 | 状态 | 耗时 |
        | :--- | :---: | ---: |
        | **核心解析** | `swift-markdown` | 12ms |
        | [文档](https://example.com) | 完成 | 4ms |
        """

        let rendered = renderer.renderTable(md, baseFontSize: 13, availableWidth: 620, cacheable: true)
        XCTAssertTrue(rendered.isTable)
        XCTAssertEqual(rendered.rowCount, 3)
        XCTAssertEqual(rendered.columnCount, 3)
        XCTAssertGreaterThan(rendered.contentHeight, 60)
        XCTAssertEqual(rendered.contentWidth, 620, accuracy: 2)

        // Inline code must be rendered without raw backticks and keep styled code foreground/background.
        XCTAssertFalse(rendered.attributedString.string.contains("`swift-markdown`"))
        XCTAssertTrue(rendered.attributedString.string.contains("swift-markdown"))

        // Verify NSTextTableBlock metadata, alignments, and inline link attributes exist.
        var foundBlocks: [NSTextTableBlock] = []
        var alignmentsByCol: [Int: NSTextAlignment] = [:]
        var foundLink: URL?
        let full = NSRange(location: 0, length: rendered.attributedString.length)
        rendered.attributedString.enumerateAttribute(.paragraphStyle, in: full, options: []) { value, _, _ in
            guard let style = value as? NSParagraphStyle,
                  let block = style.textBlocks.first as? NSTextTableBlock else { return }
            if !foundBlocks.contains(where: { $0 === block }) {
                foundBlocks.append(block)
            }
            alignmentsByCol[block.startingColumn] = style.alignment
        }
        rendered.attributedString.enumerateAttribute(.link, in: full, options: []) { value, _, _ in
            if let url = value as? URL { foundLink = url }
        }
        XCTAssertEqual(foundBlocks.count, 9, "3 rows x 3 columns should emit 9 NSTextTableBlocks")
        XCTAssertEqual(alignmentsByCol[0], .left)
        XCTAssertEqual(alignmentsByCol[1], .center)
        XCTAssertEqual(alignmentsByCol[2], .right)
        XCTAssertEqual(foundLink, URL(string: "https://example.com"))

        // Wide multi-column table on a narrow pane should expand beyond availableWidth for horizontal scroll.
        let wideMD = """
        | Col 1 | Col 2 | Col 3 | Col 4 | Col 5 | Col 6 |
        | ----- | ----- | ----- | ----- | ----- | ----- |
        | Alpha value | Beta value | Gamma value | Delta value | Epsilon value | Zeta value |
        """
        let wideRendered = renderer.renderTable(wideMD, baseFontSize: 13, availableWidth: 320, cacheable: true)
        XCTAssertTrue(wideRendered.isTable)
        XCTAssertGreaterThan(wideRendered.contentWidth, 320)

        // Table cell height scales with typography zoom and lays out cleanly.
        let defaultHeight = AgentMarkdownTableCellView.requiredHeight(source: md, isFinal: true, width: 640, typography: .default)
        let zoomedHeight = AgentMarkdownTableCellView.requiredHeight(
            source: md,
            isFinal: true,
            width: 640,
            typography: AgentPaneTypography(baseFontSize: 18)
        )
        XCTAssertGreaterThan(zoomedHeight, defaultHeight)

        let cell = AgentMarkdownTableCellView(frame: NSRect(x: 0, y: 0, width: 640, height: defaultHeight))
        cell.configure(source: md, isFinal: true, typography: .default)
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell.bounds.height, defaultHeight)
    }

    @MainActor
    func testMarkdownColorSchemeControlsLinksIndependentlyOfAccentColorAndSwitchesCleanly() {
        let originalSchemeID = MarkdownColorScheme.currentID
        let originalAccent = AppAppearanceSettings.accentColor
        defer {
            MarkdownColorScheme.currentID = originalSchemeID
            AppAppearanceSettings.accentColor = originalAccent
            MarkdownAttributedRenderer.shared.invalidateCache()
        }

        AppAppearanceSettings.accentColor = .systemPink
        MarkdownColorScheme.currentID = .santtyDark
        MarkdownAttributedRenderer.shared.invalidateCache()

        let linkMD = "Visit [Santty](https://example.com) and `code`"
        let santtyRendered = MarkdownAttributedRenderer.shared.renderProse(linkMD, cacheable: true)
        let ns = santtyRendered.string as NSString
        let linkRange = ns.range(of: "Santty")
        let santtyLinkColor = santtyRendered.attribute(.foregroundColor, at: linkRange.location, effectiveRange: nil) as? NSColor
        XCTAssertEqual(santtyLinkColor, MarkdownColorScheme.santtyDark.link)
        XCTAssertNotEqual(santtyLinkColor, AppAppearanceSettings.accentColor)

        let codeRange = ns.range(of: "code")
        XCTAssertNotEqual(codeRange.location, NSNotFound)
        XCTAssertEqual(
            santtyRendered.attribute(.foregroundColor, at: codeRange.location, effectiveRange: nil) as? NSColor,
            MarkdownColorScheme.santtyDark.inlineCodeText
        )
        XCTAssertNil(
            santtyRendered.attribute(.backgroundColor, at: codeRange.location, effectiveRange: nil),
            "Inline code should render without a background color box"
        )

        let textView = SelectableDisplayTextView()
        let tvLinkColor = textView.linkTextAttributes?[.foregroundColor] as? NSColor
        XCTAssertEqual(tvLinkColor, MarkdownColorScheme.santtyDark.link)

        var notified = false
        let token = NotificationCenter.default.addObserver(
            forName: MarkdownColorScheme.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            notified = true
        }
        defer { NotificationCenter.default.removeObserver(token) }

        MarkdownColorScheme.currentID = .gruvboxDark
        XCTAssertTrue(notified)

        let gruvboxRendered = MarkdownAttributedRenderer.shared.renderProse(linkMD, cacheable: true)
        let gruvboxLinkColor = gruvboxRendered.attribute(.foregroundColor, at: linkRange.location, effectiveRange: nil) as? NSColor
        XCTAssertEqual(gruvboxLinkColor, MarkdownColorScheme.gruvboxDark.link)
        XCTAssertNotEqual(gruvboxLinkColor, santtyLinkColor)

        let swiftCode = LightweightCodeHighlighter.highlight("let x = 1", language: "swift", scheme: .gruvboxDark)
        let kwColor = swiftCode.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(kwColor, MarkdownColorScheme.gruvboxDark.codeKeyword)
    }

    // MARK: - SavedWorkspace Validation & Herdr Projection

    func testSavedWorkspaceAllowsAgentSessionInLocalHerdrAndRejectsRemoteHerdr() throws {
        let tabID = UUID()
        let paneID = UUID()
        let agentPane = SavedWorkspace.Pane(
            id: paneID,
            kind: .agentSession,
            name: "Antigravity",
            title: "Antigravity · Santty",
            cwd: "/tmp/santty",
            agentSession: .init(providerID: "antigravity", sessionID: "sess-1", modelID: "gemini-pro", permissionMode: "ask")
        )
        let tab = SavedWorkspace.Tab(
            id: tabID,
            layout: .panel(paneID),
            panes: [agentPane],
            focusedPaneID: paneID,
            customTitle: nil,
            autoResize: [:],
            detachedPaneIDs: [],
            activeDetachedPaneID: nil,
            floating: nil,
            floatingSizes: [:]
        )

        // Local Herdr workspace (workspaceKind == .herdr, herdrRemote == nil) -> MUST succeed
        var localHerdr = SavedWorkspace(selectedTabID: tabID, tabs: [tab])
        localHerdr.workspaceKind = .herdr
        localHerdr.herdrRemote = nil
        XCTAssertNoThrow(try localHerdr.validate())

        // Herdr shared workspace export must skip/reject workspaces containing non-terminal panes
        let exportable = SavedWorkspace.LocalWorkspace(
            id: UUID(),
            name: "Local Herdr",
            kind: .herdr,
            herdrRemote: nil,
            selectedTabID: tabID,
            tabs: [tab]
        )
        XCTAssertThrowsError(try HerdrWorkspaceProjection.export(exportable, coreID: "core-1"))

        // Remote Herdr workspace (herdrRemote != nil) -> MUST be rejected
        var remoteHerdr = SavedWorkspace(selectedTabID: tabID, tabs: [tab])
        remoteHerdr.workspaceKind = .herdr
        remoteHerdr.herdrRemote = HerdrRemote(id: "remote-1", name: "Box")
        XCTAssertThrowsError(try remoteHerdr.validate())

        // Non-agentSession pane carrying agentSession metadata -> MUST be rejected
        let badPane = SavedWorkspace.Pane(
            id: paneID,
            kind: .browser,
            title: "Browser",
            agentSession: .init(providerID: "antigravity")
        )
        let badTab = SavedWorkspace.Tab(
            id: tabID,
            layout: .panel(paneID),
            panes: [badPane],
            focusedPaneID: paneID,
            customTitle: nil,
            autoResize: [:],
            detachedPaneIDs: [],
            activeDetachedPaneID: nil,
            floating: nil,
            floatingSizes: [:]
        )
        let invalid = SavedWorkspace(selectedTabID: tabID, tabs: [badTab])
        XCTAssertThrowsError(try invalid.validate())
    }

    // MARK: - AgentSessionPaneController & PaneCloseTransaction

    @MainActor
    func testAgentSessionPaneLifecyclePersistenceAndCloseTransaction() async throws {
        let mock = MockAgentAdapter(providerID: .antigravity)
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: "/tmp/project",
            permissionMode: .autoEdit,
            adapterFactory: { _ in mock }
        )
        controller.hostView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        controller.fitToSize()
        controller.startIfNeeded()

        for _ in 0..<40 {
            if case .ready = controller.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(controller.state.connectionState, .ready(sessionID: "mock-sess-1"))
        XCTAssertEqual(controller.restorationSnapshot.providerID, "antigravity")
        XCTAssertEqual(controller.restorationSnapshot.sessionID, "mock-sess-1")
        XCTAssertEqual(controller.restorationSnapshot.permissionMode, "autoEdit")

        controller.sendUserMessage("Write hello")
        for _ in 0..<40 {
            if case .completed = controller.state.turns.first?.status { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(controller.state.turns.count, 1)
        XCTAssertEqual(controller.state.turns.first?.status, .completed(.endTurn))

        let flattened = AgentTimelineRow.flatten(turns: controller.state.turns, expandedRowIDs: [])
        XCTAssertTrue(flattened.contains {
            if case let .codeBlock(_, lang, code, _, _) = $0 {
                return lang == "swift" && code.contains("let x = 1")
            }
            return false
        })

        // Close transaction must await adapter shutdown cleanly before commit
        XCTAssertTrue(controller.closeHandle.needsAwait(for: .terminate))
        var committed = false
        let target = PaneCloseTarget(
            id: controller.id,
            owner: controller,
            validate: { try controller.closeHandle.validate($0) },
            begin: { try controller.closeHandle.begin($0) },
            finish: { try await controller.closeHandle.finish($0) },
            isCurrent: { true }
        )
        try await PaneCloseTransaction.perform([target], intent: .terminate) {
            committed = true
        }
        XCTAssertTrue(committed)
        let stopCount = await mock.stopCount
        XCTAssertEqual(stopCount, 1)
    }

    @MainActor
    func testSendUserMessageWhileConnectingAwaitsInFlightConnectWithoutSelfCancellation() async throws {
        let mock = MockAgentAdapter(providerID: .antigravity, startDelay: .milliseconds(80))
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: "/tmp/project",
            adapterFactory: { _ in mock }
        )

        // Start connecting (takes ~80ms) and immediately send a prompt before it finishes.
        controller.startIfNeeded()
        controller.sendUserMessage("hello while connecting")

        for _ in 0..<80 {
            if case .completed = controller.state.turns.first?.status { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(controller.state.connectionState, .ready(sessionID: "mock-sess-1"))
        XCTAssertEqual(controller.state.turns.count, 1)
        XCTAssertEqual(controller.state.turns.first?.status, .completed(.endTurn))
        let sentCount = await mock.sentPrompts.count
        XCTAssertEqual(sentCount, 1)
        let startCount = await mock.startedRequests.count
        XCTAssertEqual(startCount, 1, "In-flight connect must be awaited, not cancelled and restarted")

        try await controller.closeHandle.finish(.terminate)
    }

    @MainActor
    func testModelGroupingAndSearchableModelReasoningPickerKeyboardFlow() {
        let grouped = NativeAgentModelInfo.groupedFromVariantEntries([
            (id: "gemini-4-neon-high", name: "Gemini 4 Neon (High)", detail: nil),
            (id: "gemini-4-neon-xhigh", name: "Gemini 4 Neon (XHigh)", detail: nil),
            (id: "gemini-4-neon-medium", name: "Gemini 4 Neon (Medium)", detail: nil),
            (id: "gemini-4-neon-low", name: "Gemini 4 Neon (Low)", detail: nil),
            (id: "gemini-4-carbon-medium", name: "Gemini 4 Carbon (Medium)", detail: nil),
        ], selectedRawID: "gemini-4-neon-high")

        XCTAssertEqual(grouped.models.count, 2)
        XCTAssertEqual(grouped.selectedModelID, "gemini-4-neon")
        XCTAssertEqual(grouped.selectedReasoningID, "high")
        XCTAssertEqual(grouped.models[0].displayName, "Gemini 4 Neon")
        XCTAssertEqual(grouped.models[0].reasoningOptions.map(\.id), ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(grouped.models[0].wireModelID(forReasoning: "xhigh"), "gemini-4-neon-xhigh")

        var committed: (String, String?)?
        let picker = AgentModelPickerView(
            models: grouped.models,
            selectedModelID: grouped.selectedModelID,
            selectedReasoningEffort: grouped.selectedReasoningID
        )
        picker.onCommit = { modelID, reasoning in committed = (modelID, reasoning) }

        // Cycle reasoning forward on highlighted Neon ("high" -> "xhigh") via keyboard helper
        picker.cycleReasoning(by: 1)
        picker.commitSelection()
        XCTAssertEqual(committed?.0, "gemini-4-neon")
        XCTAssertEqual(committed?.1, "xhigh")

        // Search filter to "carbon" and commit via keyboard
        picker.applySearchFilter("carbon")
        picker.commitSelection()
        XCTAssertEqual(committed?.0, "gemini-4-carbon")
        XCTAssertEqual(committed?.1, "medium")
    }

    @MainActor
    func testDockedApprovalPanelKeyboardSelectionSubmitAndSkip() {
        let panel = AgentApprovalPanelView(frame: NSRect(x: 0, y: 0, width: 960, height: 240))
        let request = AgentApprovalRequest(
            id: "req-1",
            toolCallID: "tc-1",
            title: "query Hacker News API",
            detail: "curl -s \"https://hn.algolia.com/api/v1/search_by_date?query=clojure\"",
            kind: .execute,
            options: [
                .init(id: "allow-once", label: "Yes, allow this time", kind: .allowOnce),
                .init(id: "allow-always", label: "Yes, and always allow", kind: .allowAlways),
                .init(id: "deny", label: "No", kind: .rejectOnce),
            ]
        )

        var decisions: [(String, AgentApprovalDecision)] = []
        panel.onDecision = { id, decision in decisions.append((id, decision)) }

        panel.update(pendingApprovals: [request])
        XCTAssertTrue(panel.hasPendingApproval)
        XCTAssertEqual(panel.selectedIndex, 0)
        XCTAssertGreaterThan(panel.preferredHeight(forWidth: 960), 140)

        panel.moveSelection(by: 1)
        XCTAssertEqual(panel.selectedIndex, 1)
        XCTAssertTrue(panel.selectOption(number: 1))
        XCTAssertEqual(panel.selectedIndex, 0)

        panel.submitSelected()
        XCTAssertEqual(decisions.last?.0, "req-1")
        XCTAssertEqual(decisions.last?.1, .selected(optionID: "allow-once"))

        panel.skip()
        XCTAssertEqual(decisions.last?.1, .selected(optionID: "deny"))

        panel.update(pendingApprovals: [])
        XCTAssertFalse(panel.hasPendingApproval)
        XCTAssertEqual(panel.preferredHeight(forWidth: 960), 0)
    }

    @MainActor
    func testDockedApprovalPanelSubtitleInlineActionsAndShellHighlighting() throws {
        let command = "PATH=\"/Users/zola/.local/share/mise/installs/node/24.21.0/bin:$PATH\" pnpm typecheck && PATH=\"/Users/zola/.local/share/mise/installs/node/24.21.0/bin:$PATH\" pnpm test"
        let requestWithSubtitle = AgentApprovalRequest(
            id: "req-align",
            toolCallID: "tc-align",
            title: "run TypeScript typecheck and unit tests",
            subtitle: "the auto-run safety check did not reach a decision",
            detail: command,
            kind: .execute,
            options: [
                .init(id: "allow-once", label: "Yes, allow this time", kind: .allowOnce),
                .init(id: "allow-session", label: "Yes, and always allow 'pnpm typecheck' in this conversation", kind: .allowAlways),
                .init(id: "allow-always", label: "Yes, and always allow 'pnpm typecheck'", kind: .allowAlways),
                .init(id: "deny", label: "No (tell the agent what to do instead)", kind: .rejectOnce),
            ]
        )
        let requestWithoutSubtitle = AgentApprovalRequest(
            id: "req-no-sub",
            toolCallID: "tc-align",
            title: "run TypeScript typecheck and unit tests",
            detail: command,
            kind: .execute,
            options: requestWithSubtitle.options
        )

        let panel = AgentApprovalPanelView(frame: NSRect(x: 0, y: 0, width: 820, height: 320))
        panel.update(pendingApprovals: [requestWithoutSubtitle])
        let heightWithoutSubtitle = panel.preferredHeight(forWidth: 820)

        panel.update(pendingApprovals: [requestWithSubtitle])
        let heightWithSubtitle = panel.preferredHeight(forWidth: 820)
        XCTAssertGreaterThan(heightWithSubtitle, heightWithoutSubtitle)

        // Both wide and narrow panes give every option row full width and place Skip + Submit
        // in a dedicated footer row below the last option row.
        panel.frame = NSRect(x: 0, y: 0, width: 820, height: heightWithSubtitle)
        panel.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.optionRowFrames.count, 4)
        let firstWideRow = try XCTUnwrap(panel.optionRowFrames.first)
        let lastWideRow = try XCTUnwrap(panel.optionRowFrames.last)
        XCTAssertEqual(lastWideRow.width, firstWideRow.width, accuracy: 0.5)
        XCTAssertGreaterThan(panel.skipButtonFrame.minY, lastWideRow.maxY)
        XCTAssertGreaterThan(panel.submitButtonFrame.minY, lastWideRow.maxY)

        let narrowHeight = panel.preferredHeight(forWidth: 320)
        panel.frame = NSRect(x: 0, y: 0, width: 320, height: narrowHeight)
        panel.layoutSubtreeIfNeeded()
        let firstNarrowRow = try XCTUnwrap(panel.optionRowFrames.first)
        let lastNarrowRow = try XCTUnwrap(panel.optionRowFrames.last)
        XCTAssertEqual(lastNarrowRow.width, firstNarrowRow.width, accuracy: 0.5)
        XCTAssertGreaterThan(panel.skipButtonFrame.minY, lastNarrowRow.maxY)
        XCTAssertGreaterThan(panel.submitButtonFrame.minY, lastNarrowRow.maxY)

        // Shell command syntax highlighting distinguishes command/quoted literals from env names & args.
        let attributed = AgentApprovalPanelView.attributedDetail(command, kind: .execute)
        let ns = command as NSString
        let pathRange = ns.range(of: "PATH=")
        let quotedRange = ns.range(of: "\"/Users/zola/.local/share/mise/installs/node/24.21.0/bin:$PATH\"")
        let pnpmRange = ns.range(of: "pnpm")
        let argRange = ns.range(of: "typecheck")
        let pathColor = attributed.attribute(.foregroundColor, at: pathRange.location, effectiveRange: nil) as? NSColor
        let quotedColor = attributed.attribute(.foregroundColor, at: quotedRange.location, effectiveRange: nil) as? NSColor
        let pnpmColor = attributed.attribute(.foregroundColor, at: pnpmRange.location, effectiveRange: nil) as? NSColor
        let argColor = attributed.attribute(.foregroundColor, at: argRange.location, effectiveRange: nil) as? NSColor
        XCTAssertNotNil(pathColor)
        XCTAssertEqual(quotedColor, pnpmColor)
        XCTAssertEqual(pathColor, argColor)
        XCTAssertNotEqual(pathColor, pnpmColor)
    }

    @MainActor
    func testApprovalOptionRowTextClickAndNumberKeyShortcuts() throws {
        let request = AgentApprovalRequest(
            id: "req-click",
            toolCallID: "tc-click",
            title: "Allow pnpm test",
            detail: "pnpm test",
            kind: .execute,
            options: [
                .init(id: "allow", label: "Allow", kind: .allowOnce),
                .init(id: "deny", label: "Deny", kind: .rejectOnce),
            ]
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let panel = AgentApprovalPanelView(frame: NSRect(x: 0, y: 0, width: 820, height: 280))
        window.contentView = panel

        var decisions: [(String, AgentApprovalDecision)] = []
        panel.onDecision = { id, decision in decisions.append((id, decision)) }
        panel.update(pendingApprovals: [request])
        let desiredH = panel.preferredHeight(forWidth: 820)
        panel.frame = NSRect(x: 0, y: 0, width: 820, height: desiredH)
        panel.layoutSubtreeIfNeeded()

        // No NSTextField inside the approval card should be selectable (prevents field-editor hijacking clicks/font shrink).
        func allTextFields(in view: NSView) -> [NSTextField] {
            var result: [NSTextField] = []
            if let field = view as? NSTextField { result.append(field) }
            for child in view.subviews { result.append(contentsOf: allTextFields(in: child)) }
            return result
        }
        let textFields = allTextFields(in: panel)
        XCTAssertFalse(textFields.isEmpty)
        for field in textFields {
            XCTAssertFalse(field.isSelectable, "Approval label '\(field.stringValue)' must not be selectable")
        }

        // Clicking on the "Deny" text area (to the right of the keycap) hits the option row and selects option 2.
        let cardView = try XCTUnwrap(panel.subviews.first)
        let denyRowFrameInCard = try XCTUnwrap(panel.optionRowFrames.last)
        let denyTextPointInCard = NSPoint(x: denyRowFrameInCard.minX + 60, y: denyRowFrameInCard.midY)
        let denyTextPointInSuperview = cardView.convert(denyTextPointInCard, to: panel.superview)
        let denyTextPointInWindow = cardView.convert(denyTextPointInCard, to: nil)
        let hitDeny = try XCTUnwrap(panel.hitTest(denyTextPointInSuperview))
        XCTAssertFalse(hitDeny is NSTextField, "Clicking option label must hit option row, not NSTextField")
        XCTAssertFalse(hitDeny is NSTextView, "Clicking option label must hit option row, not NSTextView")
        guard !(hitDeny is NSTextView) else {
            window.orderOut(nil)
            return
        }

        let clickEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: denyTextPointInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        hitDeny.mouseDown(with: clickEvent)
        XCTAssertEqual(panel.selectedIndex, 1)
        XCTAssertTrue(decisions.isEmpty)

        // Clicking the already-selected "Deny" text area submits Deny.
        hitDeny.mouseDown(with: clickEvent)
        XCTAssertEqual(decisions.last?.0, "req-click")
        XCTAssertEqual(decisions.last?.1, .selected(optionID: "deny"))

        // Clicking the already-selected "Allow" text area immediately submits Allow.
        decisions.removeAll()
        panel.selectOption(number: 1)
        let allowRowFrameInCard = try XCTUnwrap(panel.optionRowFrames.first)
        let allowTextPointInCard = NSPoint(x: allowRowFrameInCard.minX + 60, y: allowRowFrameInCard.midY)
        let hitAllow = try XCTUnwrap(panel.hitTest(cardView.convert(allowTextPointInCard, to: panel.superview)))
        XCTAssertFalse(hitAllow is NSTextField, "Clicking Allow label must hit option row, not NSTextField")
        XCTAssertFalse(hitAllow is NSTextView, "Clicking Allow label must hit option row, not NSTextView")
        if !(hitAllow is NSTextView) {
            let allowClickEvent = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: cardView.convert(allowTextPointInCard, to: nil),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            ))
            hitAllow.mouseDown(with: allowClickEvent)
            XCTAssertEqual(decisions.last?.0, "req-click")
            XCTAssertEqual(decisions.last?.1, .selected(optionID: "allow"))
        }

        // Pressing number keys works even with CapsLock / NumericPad flags, and pressing the already-selected number submits.
        decisions.removeAll()
        panel.selectOption(number: 1)
        XCTAssertEqual(panel.selectedIndex, 0)

        let key2CapsLock = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.capsLock],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "2",
            charactersIgnoringModifiers: "2",
            isARepeat: false,
            keyCode: 19
        ))
        XCTAssertTrue(panel.handleKeyEvent(key2CapsLock))
        XCTAssertEqual(panel.selectedIndex, 1)
        XCTAssertTrue(decisions.isEmpty)

        let numpad2 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.numericPad],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "2",
            charactersIgnoringModifiers: "2",
            isARepeat: false,
            keyCode: 84
        ))
        XCTAssertTrue(panel.handleKeyEvent(numpad2))
        XCTAssertEqual(decisions.last?.1, .selected(optionID: "deny"))

        // Pressing 1 when 1 is already selected immediately submits Allow.
        decisions.removeAll()
        panel.selectOption(number: 1)
        let key1 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "1",
            charactersIgnoringModifiers: "1",
            isARepeat: false,
            keyCode: 18
        ))
        XCTAssertTrue(panel.handleKeyEvent(key1))
        XCTAssertEqual(decisions.last?.1, .selected(optionID: "allow"))

        window.orderOut(nil)
    }

    func testApprovalParsingSeparatesSubtitleFromCommandDetail() {
        let acpParams: AgentJSONValue = .object([
            "reason": .string("the auto-run safety check did not reach a decision"),
            "toolCall": .object([
                "toolCallId": .string("tc-9"),
                "title": .string("run TypeScript typecheck and unit tests"),
                "kind": .string("execute"),
                "rawInput": .object([
                    "CommandLine": .string("pnpm typecheck && pnpm test"),
                ]),
            ]),
            "options": .array([
                .object(["optionId": .string("allow"), "name": .string("Yes, allow this time"), "kind": .string("allow_once")]),
                .object(["optionId": .string("deny"), "name": .string("No (tell the agent what to do instead)"), "kind": .string("reject_once")]),
            ]),
        ])
        let acpRequest = ACPProtocol.parsePermissionRequest(requestID: "acp-9", params: acpParams)
        XCTAssertEqual(acpRequest?.title, "run TypeScript typecheck and unit tests")
        XCTAssertEqual(acpRequest?.subtitle, "the auto-run safety check did not reach a decision")
        XCTAssertEqual(acpRequest?.detail, "pnpm typecheck && pnpm test")

        let codexParams: AgentJSONValue = .object([
            "itemId": .string("cmd-1"),
            "command": .string("swift test"),
            "reason": .string("Command requires approval outside sandbox"),
        ])
        let codexRequest = CodexAppServerProtocol.parseApprovalRequest(
            requestID: "codex-1",
            method: "item/commandExecution/requestApproval",
            params: codexParams
        )
        XCTAssertEqual(codexRequest.subtitle, "Command requires approval outside sandbox")
        XCTAssertEqual(codexRequest.detail, "swift test")
    }

    @MainActor
    func testMarkdownFileLinksRenderAsIconChipsWithoutUnderlineAndTrackHover() throws {
        // Common file type icon resolution & rendering
        XCTAssertEqual(AgentFileIconKind.resolve(for: "App.vue"), .vue)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "Page.svelte"), .svelte)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "theme.scss"), .scss)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "config.yaml"), .yaml)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "Info.plist"), .xml)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "logo.svg"), .svg)
        XCTAssertEqual(AgentFileIconKind.resolve(for: ".gitignore"), .git)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "Gemfile"), .ruby)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "Main.java"), .java)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "App.kt"), .kotlin)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "index.php"), .php)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "Program.cs"), .csharp)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "schema.graphql"), .graphql)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "service.proto"), .proto)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "banner.png"), .image)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "spec.pdf"), .pdf)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "release.zip"), .archive)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "yarn.lock"), .lock)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "notes.txt"), .text)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "Sources/UI/"), .folder)

        for kind in AgentFileIconKind.allCases {
            let icon = AgentFileIconRenderer.image(for: kind, pointSize: 14)
            XCTAssertGreaterThan(icon.size.width, 0, "Expected non-empty icon for \(kind)")
            XCTAssertGreaterThan(icon.size.height, 0, "Expected non-empty icon for \(kind)")
        }

        // File link target parsing vs non-file URLs
        let parsedFileURL = try XCTUnwrap(MarkdownFileLink.parse(destination: "file:///Users/zola/dev/workspace.tsx#L10-L20"))
        XCTAssertEqual(parsedFileURL.filePath, "/Users/zola/dev/workspace.tsx")
        XCTAssertTrue(parsedFileURL.isAbsolutePath)
        XCTAssertEqual(parsedFileURL.fragment, "L10-L20")
        XCTAssertEqual(parsedFileURL.iconKind, .react)

        let parsedLineSuffix = try XCTUnwrap(MarkdownFileLink.parse(destination: "/Users/zola/dev/App.swift:42:8"))
        XCTAssertEqual(parsedLineSuffix.filePath, "/Users/zola/dev/App.swift")
        XCTAssertEqual(parsedLineSuffix.iconKind, .swift)

        let parsedRelative = try XCTUnwrap(MarkdownFileLink.parse(destination: "src/components/workspace.tsx"))
        XCTAssertFalse(parsedRelative.isAbsolutePath)
        XCTAssertEqual(
            parsedRelative.resolvedFileURL(relativeTo: "/Users/zola/project")?.path,
            "/Users/zola/project/src/components/workspace.tsx"
        )

        XCTAssertNil(MarkdownFileLink.parse(destination: "https://example.com/workspace.tsx"))
        XCTAssertNil(MarkdownFileLink.parse(destination: "mailto:hi@example.com"))
        XCTAssertNil(MarkdownFileLink.parse(destination: "#section-title"))
        XCTAssertNil(MarkdownFileLink.parse(destination: "conversation://1234"))

        // Prose rendering: file links use icon + chip attribute without underline; web links keep underline.
        let md = "已在 [`workspace.tsx`](file:///Users/zola/dev/workspace.tsx) 中更新，详见 [Docs](https://example.com)。"
        let rendered = MarkdownAttributedRenderer.shared.renderProse(md, baseFontSize: 13, cacheable: false)
        let ns = rendered.string as NSString

        let fileNameRange = ns.range(of: "workspace.tsx")
        XCTAssertNotEqual(fileNameRange.location, NSNotFound)
        var chipRange = NSRange(location: 0, length: 0)
        let chipAttr = rendered.attribute(
            .santtyFileLink,
            at: fileNameRange.location,
            longestEffectiveRange: &chipRange,
            in: NSRange(location: 0, length: rendered.length)
        ) as? MarkdownFileLink
        XCTAssertEqual(chipAttr?.iconKind, .react)
        XCTAssertNil(rendered.attribute(.underlineStyle, at: fileNameRange.location, effectiveRange: nil))
        XCTAssertNil(rendered.attribute(.link, at: fileNameRange.location, effectiveRange: nil))
        XCTAssertEqual(chipRange.length, fileNameRange.length + 2) // [attachment] + \u{00A0} + filename
        let leadingAttachment = rendered.attribute(.attachment, at: chipRange.location, effectiveRange: nil) as? NSTextAttachment
        XCTAssertNotNil(leadingAttachment?.image)

        let webRange = ns.range(of: "Docs")
        XCTAssertNotEqual(webRange.location, NSNotFound)
        XCTAssertNil(rendered.attribute(.santtyFileLink, at: webRange.location, effectiveRange: nil))
        XCTAssertNotNil(rendered.attribute(.link, at: webRange.location, effectiveRange: nil))
        XCTAssertEqual(
            rendered.attribute(.underlineStyle, at: webRange.location, effectiveRange: nil) as? Int,
            NSUnderlineStyle.single.rawValue
        )

        // Hover tracking on SelectableDisplayTextView highlights the chip and clears outside it.
        let textView = SelectableDisplayTextView()
        textView.frame = NSRect(x: 0, y: 0, width: 520, height: 60)
        textView.textContainer?.containerSize = NSSize(width: 520, height: CGFloat.greatestFiniteMagnitude)
        textView.setAttributedContent(rendered)
        let chipRects = textView.chipHighlightRects(for: chipRange)
        XCTAssertFalse(chipRects.isEmpty)
        let chipRect = chipRects[0]
        let chipMid = NSPoint(x: chipRect.midX, y: chipRect.midY)

        // Verify vertical optical centering around the text baseline (not shifted down by attachment bounds)
        // and clean right clearance before adjacent punctuation.
        if let layoutManager = textView.layoutManager,
           let textContainer = textView.textContainer,
           let chipFont = rendered.attribute(.font, at: fileNameRange.location, effectiveRange: nil) as? NSFont {
            layoutManager.ensureLayout(for: textContainer)
            let labelGlyphRange = layoutManager.glyphRange(forCharacterRange: fileNameRange, actualCharacterRange: nil)
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: labelGlyphRange.location, effectiveRange: nil)
            let textLoc = layoutManager.location(forGlyphAt: labelGlyphRange.location)
            let baselineY = textView.textContainerOrigin.y + lineRect.minY + textLoc.y
            let expectedMidY = baselineY - (MarkdownFileLinkChipMetrics.topAboveBaseline(for: chipFont) - MarkdownFileLinkChipMetrics.bottomBelowBaseline(for: chipFont)) * 0.5
            XCTAssertEqual(chipRect.midY, expectedMidY, accuracy: 0.75)

            let nextCharIndex = NSMaxRange(chipRange)
            if nextCharIndex < rendered.length {
                let nextGlyphIdx = layoutManager.glyphIndexForCharacter(at: nextCharIndex)
                let nextGlyphX = textView.textContainerOrigin.x + layoutManager.location(forGlyphAt: nextGlyphIdx).x
                XCTAssertLessThanOrEqual(chipRect.maxX, nextGlyphX, "Chip pill must not overlap following text or punctuation")
            }
        }

        textView.updateFileLinkHover(at: chipMid)
        XCTAssertEqual(textView.hoveredFileLinkRange, chipRange)
        XCTAssertEqual(textView.hoveredFileLink, chipAttr)

        textView.updateFileLinkHover(at: NSPoint(x: 500, y: chipMid.y))
        XCTAssertNil(textView.hoveredFileLinkRange)
        XCTAssertNil(textView.hoveredFileLink)
    }

    @MainActor
    func testMarkdownNestedListsPreserveProgressiveIndentationAndParagraphSpacing() throws {
        let md = """
        Intro paragraph.

        1. First top-level item
           - Second-level bullet
             - Third-level bullet
        2. Second top-level item
        """
        let rendered = MarkdownAttributedRenderer.shared.renderProse(md, baseFontSize: 13, cacheable: false)
        let ns = rendered.string as NSString

        let introStyle = try XCTUnwrap(
            rendered.attribute(.paragraphStyle, at: ns.range(of: "Intro paragraph.").location, effectiveRange: nil) as? NSParagraphStyle
        )
        let level1Style = try XCTUnwrap(
            rendered.attribute(.paragraphStyle, at: ns.range(of: "First top-level item").location, effectiveRange: nil) as? NSParagraphStyle
        )
        let level2Style = try XCTUnwrap(
            rendered.attribute(.paragraphStyle, at: ns.range(of: "Second-level bullet").location, effectiveRange: nil) as? NSParagraphStyle
        )
        let level3Style = try XCTUnwrap(
            rendered.attribute(.paragraphStyle, at: ns.range(of: "Third-level bullet").location, effectiveRange: nil) as? NSParagraphStyle
        )
        let secondTopLevelStyle = try XCTUnwrap(
            rendered.attribute(.paragraphStyle, at: ns.range(of: "Second top-level item").location, effectiveRange: nil) as? NSParagraphStyle
        )

        // Paragraph spacing and line spacing provide clear breathing room.
        XCTAssertGreaterThanOrEqual(introStyle.paragraphSpacing, 10)
        XCTAssertGreaterThanOrEqual(introStyle.lineSpacing, 5)
        XCTAssertGreaterThan(secondTopLevelStyle.paragraphSpacingBefore, 0)

        // Nested list levels must strictly increase indentation and keep hanging indents with tab stops.
        XCTAssertLessThan(level1Style.firstLineHeadIndent, level2Style.firstLineHeadIndent)
        XCTAssertLessThan(level2Style.firstLineHeadIndent, level3Style.firstLineHeadIndent)
        XCTAssertGreaterThan(level1Style.headIndent, level1Style.firstLineHeadIndent)
        XCTAssertGreaterThan(level2Style.headIndent, level2Style.firstLineHeadIndent)
        XCTAssertGreaterThan(level3Style.headIndent, level3Style.firstLineHeadIndent)
        XCTAssertEqual(level2Style.tabStops.first?.location, level2Style.headIndent)
    }

    @MainActor
    func testStreamingBlockSplitterKeepsLooseNestedListAttached() throws {
        let md = """
        1. Parent item

           - Indented child

        2. Next top-level item
        """
        let blocks = StreamingBlockSplitter.split(md, isStreaming: false)
        XCTAssertEqual(blocks.count, 2, "Loose nested child should stay attached to parent item while next top-level item splits")
        guard case let .prose(_, firstSource, true) = blocks[0] else {
            return XCTFail("Expected first block to be finalized prose")
        }
        let rendered = MarkdownAttributedRenderer.shared.renderProse(firstSource, baseFontSize: 13, cacheable: false)
        let ns = rendered.string as NSString
        let parentStyle = try XCTUnwrap(
            rendered.attribute(.paragraphStyle, at: ns.range(of: "Parent item").location, effectiveRange: nil) as? NSParagraphStyle
        )
        let childStyle = try XCTUnwrap(
            rendered.attribute(.paragraphStyle, at: ns.range(of: "Indented child").location, effectiveRange: nil) as? NSParagraphStyle
        )
        XCTAssertGreaterThan(childStyle.firstLineHeadIndent, parentStyle.firstLineHeadIndent)
    }
}
