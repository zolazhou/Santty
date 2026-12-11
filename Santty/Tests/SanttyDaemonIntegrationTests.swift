import AppKit
import Foundation
import XCTest
@testable import Santty

private actor ControlledIntegrationAdapter: AgentProviderAdapter {
    nonisolated let providerID: NativeAgentProviderID
    nonisolated let events: AsyncStream<AgentSessionEvent>
    private let continuation: AsyncStream<AgentSessionEvent>.Continuation

    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cancelCount = 0
    private(set) var promptCount = 0
    private var turnWaiters: [String: CheckedContinuation<Void, Error>] = [:]
    private var approvalWaiters: [String: CheckedContinuation<AgentApprovalDecision, Never>] = [:]

    init(providerID: NativeAgentProviderID = .codex) {
        self.providerID = providerID
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = continuation
    }

    func emit(_ event: AgentSessionEvent) {
        continuation.yield(event)
    }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        startCount += 1
        let result = AgentSessionStartResult(
            sessionID: request.resumeSessionID ?? "int-session-\(startCount)",
            serverName: "IntegrationMock",
            serverVersion: "1.0",
            capabilities: NativeAgentCapabilities(
                supportsResume: true,
                supportsModelSelection: true,
                supportsPermissionModes: true,
                supportedPermissionModes: NativeAgentPermissionMode.allCases
            ),
            models: [NativeAgentModelInfo(id: "m1", displayName: "Model 1")],
            selectedModelID: request.modelID ?? "m1",
            selectedReasoningEffort: request.reasoningEffort
        )
        continuation.yield(.sessionReady(
            sessionID: result.sessionID,
            serverName: result.serverName,
            serverVersion: result.serverVersion,
            capabilities: result.capabilities,
            models: result.models,
            selectedModelID: result.selectedModelID,
            selectedReasoningEffort: result.selectedReasoningEffort
        ))
        return result
    }

    func sendPrompt(_ request: AgentPromptRequest) async throws {
        promptCount += 1
        continuation.yield(.turnStarted(turnID: request.turnID))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            turnWaiters[request.turnID] = cont
        }
    }

    func requestApproval(_ request: AgentApprovalRequest) async -> AgentApprovalDecision {
        continuation.yield(.approvalRequested(request))
        return await withCheckedContinuation { cont in
            approvalWaiters[request.id] = cont
        }
    }

    func finishTurn(_ turnID: String) {
        continuation.yield(.turnCompleted(turnID: turnID, stopReason: .endTurn, usage: nil))
        if let waiter = turnWaiters.removeValue(forKey: turnID) {
            waiter.resume()
        }
    }

    func cancelTurn() async throws {
        cancelCount += 1
        for (tid, waiter) in turnWaiters {
            continuation.yield(.turnCompleted(turnID: tid, stopReason: .cancelled, usage: nil))
            waiter.resume()
        }
        turnWaiters.removeAll()
    }

    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {
        continuation.yield(.approvalResolved(requestID: requestID, decision: decision))
        if let waiter = approvalWaiters.removeValue(forKey: requestID) {
            waiter.resume(returning: decision)
        }
    }

    func setModel(_ modelID: String, reasoningEffort: String?) async throws {
        continuation.yield(.modelChanged(modelID: modelID, reasoningEffort: reasoningEffort))
    }

    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {}

    func stop() async {
        stopCount += 1
        for (_, waiter) in turnWaiters {
            waiter.resume(throwing: CancellationError())
        }
        turnWaiters.removeAll()
        continuation.finish()
    }
}

@MainActor
final class SanttyDaemonIntegrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = URL(fileURLWithPath: "/tmp/santty-int-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testMultiPaneSyncAndSharedCloseDoesNotStopLiveSession() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("sync-store", isDirectory: true))
        let adapter = ControlledIntegrationAdapter(providerID: .codex)
        let service = InProcessAgentSessionService(
            threadStore: store,
            adapterFactory: { _ in adapter }
        )

        let sharedThreadID = UUID()
        let paneA = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: tempDir.path,
            threadID: sharedThreadID,
            threadStore: store,
            sessionService: service
        )
        let paneB = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: tempDir.path,
            threadID: sharedThreadID,
            threadStore: store,
            sessionService: service
        )
        var paneBOpen = true
        paneA.isSessionSharedWithOtherPane = { paneBOpen }
        paneB.isSessionSharedWithOtherPane = { false }

        paneA.startIfNeeded()
        paneB.startIfNeeded()

        for _ in 0..<40 {
            if case .ready = paneA.state.connectionState, case .ready = paneB.state.connectionState {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(paneA.state.connectionState, paneB.state.connectionState)

        // Pane A sends a message -> Pane B receives it and stays synced.
        paneA.sendUserMessage("Sync test prompt")
        for _ in 0..<40 {
            if paneB.state.turns.first?.userText == "Sync test prompt" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(paneB.state.turns.count, 1)
        XCTAssertEqual(paneB.state.turns.first?.userText, "Sync test prompt")

        let turnID = try XCTUnwrap(paneA.state.turns.first?.id)
        await adapter.emit(.textDelta(turnID: turnID, itemID: "m1", delta: "Streamed to both"))
        for _ in 0..<40 {
            if case let .assistantText(_, text, _) = paneB.state.turns.first?.items.first, text == "Streamed to both" {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        // Complete the turn, then close idle Pane A while Pane B is still open:
        // backend adapter must NOT be stopped because Pane B still shares the session.
        await adapter.finishTurn(turnID)
        for _ in 0..<40 {
            if case .completed = paneB.state.turns.first?.status { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        try await paneA.closeHandle.finish(.terminate)
        let stopsAfterPaneA = await adapter.stopCount
        XCTAssertEqual(stopsAfterPaneA, 0, "Closing one pane must not stop a session still open in another pane")

        // Closing the final pane B with .detach still keeps the backend alive.
        paneBOpen = false
        try await paneB.closeHandle.finish(.detach)
        let stopsAfterDetach = await adapter.stopCount
        XCTAssertEqual(stopsAfterDetach, 0, "Detach close (window close / background) must keep backend running")
    }

    func testRunningPaneCloseDetachSurfacesInAgentsPanelAndReopensLiveSession() async throws {
        let socketPath = tempDir.appendingPathComponent("ws-daemon.sock").path
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("ws-store", isDirectory: true))
        let adapter = ControlledIntegrationAdapter(providerID: .codex)
        let manager = AgentRuntimeManager(
            threadStore: store,
            isInProcess: false,
            socketPath: socketPath,
            adapterFactory: { _ in adapter }
        )
        let server = SanttyDaemonServer(socketPath: socketPath, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        defer { Task { await client.disconnect() } }

        let workspace = WorkspaceViewController()
        workspace.herdrCoreClient = HerdrCoreClient()
        workspace.nativeAgentSessionServiceForTesting = client
        workspace.debugLoadForTesting()
        workspace.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        workspace.startDaemonAgentMonitoring()

        // Create a NativeAgent pane and start a long-running turn.
        workspace.newAgentSessionPane(nil)
        let agentPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        agentPane.startIfNeeded()
        let threadID = agentPane.state.threadID

        for _ in 0..<40 {
            if case .ready = agentPane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        agentPane.sendUserMessage("Background build task")
        for _ in 0..<40 {
            let prompts = await adapter.promptCount
            if agentPane.hasActiveTurn && prompts == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(agentPane.hasActiveTurn)

        // User chooses "Keep Running in Background" (.detach) on close prompt.
        var promptInvoked = false
        workspace.runningAgentClosePromptHandler = { _ in
            promptInvoked = true
            return .detach
        }
        workspace.closePane(nil)
        XCTAssertTrue(promptInvoked)

        // Wait for pane close commit + daemon summary to surface in Agents panel as `.daemonThread(threadID)`.
        for _ in 0..<60 {
            let hasDaemonRow = workspace.debugAgentSnapshots.contains { $0.target == .daemonThread(threadID) }
            if hasDaemonRow { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            workspace.debugAgentSnapshots.contains { $0.target == .daemonThread(threadID) && $0.displayState == .running },
            "Detached running santtyd session should appear in Agents panel"
        )
        let stopsAfterDetach = await adapter.stopCount
        XCTAssertEqual(stopsAfterDetach, 0)

        // While detached, backend emits an approval request -> Agents panel shows waitingForUser.
        let req = AgentApprovalRequest(
            id: "bg-appr-1",
            toolCallID: "tc-1",
            title: "Apply patch",
            detail: "git apply",
            kind: .edit,
            options: [AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce)]
        )
        let approvalTask = Task { await adapter.requestApproval(req) }

        for _ in 0..<60 {
            let waiting = workspace.debugAgentSnapshots.contains {
                $0.target == .daemonThread(threadID) && $0.displayState == .waitingForUser
            }
            if waiting { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            workspace.debugAgentSnapshots.contains {
                $0.target == .daemonThread(threadID) && $0.displayState == .waitingForUser
            }
        )

        // Clicking the Agents panel entry reopens a live pane attached to that thread with the pending approval!
        workspace.navigateToAgent(.daemonThread(threadID))
        let reopenedPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        reopenedPane.startIfNeeded()
        XCTAssertEqual(reopenedPane.state.threadID, threadID)

        for _ in 0..<60 {
            if reopenedPane.state.pendingApprovals.contains(where: { $0.id == "bg-appr-1" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            reopenedPane.state.pendingApprovals.contains(where: { $0.id == "bg-appr-1" }),
            "Expected bg-appr-1 in reopenedPane. connectionState=\(reopenedPane.state.connectionState), turns=\(reopenedPane.state.turns.count), approvals=\(reopenedPane.state.pendingApprovals.map(\.id)), threadID=\(reopenedPane.state.threadID)"
        )

        // Approving from the reopened pane delivers the decision to the original running backend!
        reopenedPane.respondToApproval(requestID: "bg-appr-1", decision: .selected(optionID: "allow"))
        let decision = await approvalTask.value
        XCTAssertEqual(decision, .selected(optionID: "allow"))
    }

    func testRunningPaneCloseStopTurnAndCloseTerminatesBackend() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("stop-store", isDirectory: true))
        let adapter = ControlledIntegrationAdapter(providerID: .codex)
        let service = InProcessAgentSessionService(
            threadStore: store,
            adapterFactory: { _ in adapter }
        )

        let workspace = WorkspaceViewController()
        workspace.herdrCoreClient = HerdrCoreClient()
        workspace.nativeAgentSessionServiceForTesting = service
        workspace.debugLoadForTesting()
        workspace.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)

        workspace.newAgentSessionPane(nil)
        let agentPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        agentPane.startIfNeeded()
        for _ in 0..<40 {
            if case .ready = agentPane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        agentPane.sendUserMessage("Cancelable work")
        for _ in 0..<40 {
            if agentPane.hasActiveTurn { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        // User chooses "Stop Turn & Close" (.terminate).
        workspace.runningAgentClosePromptHandler = { _ in .terminate }
        workspace.closePane(nil)

        for _ in 0..<60 {
            let cancels = await adapter.cancelCount
            let stops = await adapter.stopCount
            if cancels > 0 && stops > 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let cancelCount = await adapter.cancelCount
        let stopCount = await adapter.stopCount
        XCTAssertGreaterThan(cancelCount, 0)
        XCTAssertGreaterThan(stopCount, 0)
    }
}
