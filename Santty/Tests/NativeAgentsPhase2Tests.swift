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
            if case let .codeBlock(_, lang, code, _) = $0 {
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
}
