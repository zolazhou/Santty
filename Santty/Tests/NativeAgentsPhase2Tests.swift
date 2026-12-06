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
    func testDockedApprovalPanelSubtitleInlineActionsAndShellHighlighting() {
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

        // Wide pane places Skip + Submit inline on the last option row.
        panel.frame = NSRect(x: 0, y: 0, width: 820, height: heightWithSubtitle)
        panel.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.usesInlineActionsLayout)

        // Narrow pane wraps Skip + Submit cleanly into a standalone footer row.
        let narrowHeight = panel.preferredHeight(forWidth: 320)
        panel.frame = NSRect(x: 0, y: 0, width: 320, height: narrowHeight)
        panel.layoutSubtreeIfNeeded()
        XCTAssertFalse(panel.usesInlineActionsLayout)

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
}
