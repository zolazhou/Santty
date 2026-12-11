import Foundation
import XCTest
@testable import SanttyAgentRuntime

private actor MockDaemonAdapter: AgentProviderAdapter {
    nonisolated let providerID: NativeAgentProviderID
    nonisolated let events: AsyncStream<AgentSessionEvent>
    private let continuation: AsyncStream<AgentSessionEvent>.Continuation

    private(set) var startRequests: [AgentSessionStartRequest] = []
    private(set) var promptRequests: [AgentPromptRequest] = []
    private(set) var approvalDecisions: [(String, AgentApprovalDecision)] = []
    private(set) var questionResolutions: [(String, AgentQuestionResolution)] = []
    private(set) var stopCount = 0
    private var replayEventsOnStart: [AgentSessionEvent]

    private var turnContinuations: [String: CheckedContinuation<Void, Error>] = [:]
    private var approvalContinuations: [String: CheckedContinuation<AgentApprovalDecision, Never>] = [:]
    private var questionContinuations: [String: CheckedContinuation<AgentQuestionResolution, Never>] = [:]

    init(providerID: NativeAgentProviderID = .codex, replayEventsOnStart: [AgentSessionEvent] = []) {
        self.providerID = providerID
        self.replayEventsOnStart = replayEventsOnStart
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = continuation
    }

    func emit(_ event: AgentSessionEvent) {
        continuation.yield(event)
    }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        startRequests.append(request)
        if !request.suppressHistoryReplay {
            for ev in replayEventsOnStart {
                continuation.yield(ev)
            }
        }
        let result = AgentSessionStartResult(
            sessionID: request.resumeSessionID ?? "mock-session-\(UUID().uuidString.prefix(8))",
            serverName: "MockServer",
            serverVersion: "1.0",
            capabilities: NativeAgentCapabilities(
                supportsResume: true,
                supportsModelSelection: true,
                supportsPermissionModes: true,
                supportedPermissionModes: NativeAgentPermissionMode.allCases
            ),
            models: [NativeAgentModelInfo(id: "mock-model", displayName: "Mock Model")],
            selectedModelID: request.modelID ?? "mock-model",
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
        promptRequests.append(request)
        continuation.yield(.turnStarted(turnID: request.turnID))
        // Hold turn open until test explicitly completes or cancels it.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            turnContinuations[request.turnID] = cont
        }
    }

    func finishTurn(_ turnID: String, stopReason: AgentStopReason = .endTurn) {
        continuation.yield(.turnCompleted(turnID: turnID, stopReason: stopReason, usage: nil))
        if let cont = turnContinuations.removeValue(forKey: turnID) {
            cont.resume()
        }
    }

    func requestApproval(_ request: AgentApprovalRequest) async -> AgentApprovalDecision {
        continuation.yield(.approvalRequested(request))
        return await withCheckedContinuation { cont in
            approvalContinuations[request.id] = cont
        }
    }

    func requestQuestion(_ request: AgentQuestionRequest) async -> AgentQuestionResolution {
        continuation.yield(.questionRequested(request))
        return await withCheckedContinuation { cont in
            questionContinuations[request.id] = cont
        }
    }

    func cancelTurn() async throws {
        for (turnID, cont) in turnContinuations {
            continuation.yield(.turnCompleted(turnID: turnID, stopReason: .cancelled, usage: nil))
            cont.resume()
        }
        turnContinuations.removeAll()
    }

    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {
        approvalDecisions.append((requestID, decision))
        continuation.yield(.approvalResolved(requestID: requestID, decision: decision))
        if let cont = approvalContinuations.removeValue(forKey: requestID) {
            cont.resume(returning: decision)
        }
    }

    func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) async throws {
        questionResolutions.append((requestID, resolution))
        continuation.yield(.questionResolved(requestID: requestID, resolution: resolution))
        if let cont = questionContinuations.removeValue(forKey: requestID) {
            cont.resume(returning: resolution)
        }
    }

    func setModel(_ modelID: String, reasoningEffort: String?) async throws {
        continuation.yield(.modelChanged(modelID: modelID, reasoningEffort: reasoningEffort))
    }

    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {}

    func stop() async {
        stopCount += 1
        for (_, cont) in turnContinuations {
            cont.resume(throwing: CancellationError())
        }
        turnContinuations.removeAll()
        continuation.finish()
    }
}

final class SanttyDaemonRuntimeTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        // Keep path short so AF_UNIX sun_path (<104 chars on macOS) always fits.
        tempDir = URL(fileURLWithPath: "/tmp/santtyd-t-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testPureSwiftSHA256MatchesPlatformDigest() {
        let samples = [
            Data(),
            Data("hello world".utf8),
            Data(repeating: 0xAB, count: 1024),
        ]
        for sample in samples {
            XCTAssertEqual(PlatformSHA256.pureSwiftSHA256(sample), PlatformSHA256.digest(sample))
        }
    }

    func testAgentSessionEventCodableRoundTrip() throws {
        let events: [AgentSessionEvent] = [
            .sessionReady(
                sessionID: "s1",
                serverName: "Codex",
                serverVersion: "1.2",
                capabilities: NativeAgentCapabilities(supportsResume: true, supportsModelSelection: true),
                models: [NativeAgentModelInfo(id: "m1", displayName: "M1")],
                selectedModelID: "m1",
                selectedReasoningEffort: "high"
            ),
            .userTurnSubmitted(
                turnID: "t1",
                text: "Fix bug",
                imagePaths: ["/tmp/a.png"],
                providerID: .codex,
                modelID: "m1"
            ),
            .textDelta(turnID: "t1", itemID: "item1", delta: "Working on it"),
            .approvalRequested(AgentApprovalRequest(
                id: "req1",
                toolCallID: "call1",
                title: "Run tests",
                detail: "swift test",
                kind: .execute,
                options: [AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce)]
            )),
            .approvalResolved(requestID: "req1", decision: .selected(optionID: "allow")),
            .questionRequested(AgentQuestionRequest(
                id: "q1",
                title: "Pick target",
                questions: [AgentQuestionItem(id: "item", prompt: "Which one?", inputKind: .text)]
            )),
            .questionResolved(requestID: "q1", resolution: .answered([AgentQuestionAnswer(questionID: "item", customText: "All")])),
            .permissionModeChanged(.autoEdit),
            .turnCompleted(turnID: "t1", stopReason: .endTurn, usage: AgentTokenUsage(inputTokens: 10, outputTokens: 20, cachedTokens: 5, costUSD: 0.01)),
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for event in events {
            let data = try encoder.encode(event)
            let decoded = try decoder.decode(AgentSessionEvent.self, from: data)
            XCTAssertEqual(decoded, event)
        }
    }

    func testSQLiteV4SessionEventsStoreAndPrune() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("store", isDirectory: true))
        let threadID = UUID()

        for i: UInt64 in 1...5 {
            try await store.appendSessionEvent(
                threadID: threadID,
                epoch: 1,
                seq: i,
                event: .textDelta(turnID: "t1", itemID: "m1", delta: "chunk-\(i)")
            )
        }

        let version = await store.schemaVersion()
        XCTAssertEqual(version, AgentThreadStore.currentSchemaVersion)

        let after2 = await store.loadSessionEvents(threadID: threadID, epoch: 1, afterSeq: 2)
        XCTAssertEqual(after2.map(\.seq), [3, 4, 5])

        try await store.pruneSessionEvents(threadID: threadID, epoch: 1, keepLatest: 2)
        let remaining = await store.loadSessionEvents(threadID: threadID, epoch: 1, afterSeq: 0)
        XCTAssertEqual(remaining.map(\.seq), [4, 5])
    }

    func testDaemonSurvivesClientDisconnectAndReplaysMissedEventsAndPendingApproval() async throws {
        let socketPath = tempDir.appendingPathComponent("santtyd.sock").path
        let storeDir = tempDir.appendingPathComponent("threads", isDirectory: true)
        let store = AgentThreadStore(baseDirectory: storeDir)

        let mockAdapter = MockDaemonAdapter(providerID: .codex)
        let manager = AgentRuntimeManager(
            threadStore: store,
            isInProcess: false,
            socketPath: socketPath,
            adapterFactory: { _ in mockAdapter }
        )
        let server = SanttyDaemonServer(socketPath: socketPath, manager: manager)
        try await server.start()
        defer {
            Task { await server.stop() }
        }

        let threadID = UUID()
        let launchSpec = try XCTUnwrap(AgentProviderLaunchSpec.builtIn(for: .codex))

        // Client 1 starts session & sends a turn.
        let client1 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        let info = try await client1.daemonInfo()
        XCTAssertEqual(info.protocolVersion, AgentRuntimeManager.protocolVersion)
        XCTAssertFalse(info.isInProcess)

        let ensured = try await client1.ensureSession(AgentSessionEnsureRequest(
            threadID: threadID,
            launchSpec: launchSpec,
            workingDirectory: tempDir.path,
            permissionMode: .ask
        ))
        XCTAssertEqual(ensured.threadID, threadID)

        let sub1 = try await client1.subscribeSession(threadID: threadID, epoch: nil, afterSeq: nil)
        let turnID = "turn-survive-1"
        try await client1.sendTurn(AgentSessionSendTurnRequest(
            threadID: threadID,
            turnID: turnID,
            displayText: "Run diagnostic",
            wireText: "Run diagnostic"
        ))
        // Idempotent duplicate send must not invoke backend twice.
        try await client1.sendTurn(AgentSessionSendTurnRequest(
            threadID: threadID,
            turnID: turnID,
            displayText: "Run diagnostic",
            wireText: "Run diagnostic"
        ))

        // Wait until first delta arrives at client 1.
        await mockAdapter.emit(.textDelta(turnID: turnID, itemID: "a1", delta: "Part 1 "))
        var lastSeq = sub1.initial.latestSeq
        let epoch = sub1.initial.epoch
        for await env in sub1.events {
            lastSeq = env.seq
            if case let .textDelta(_, _, delta) = env.event, delta == "Part 1 " {
                break
            }
        }

        // Simulate Santty GUI crash / restart: Client 1 disconnects completely!
        await client1.disconnect()

        // While NO UI client is connected, backend continues streaming AND requests approval.
        await mockAdapter.emit(.textDelta(turnID: turnID, itemID: "a1", delta: "Part 2 "))
        let approvalReq = AgentApprovalRequest(
            id: "appr-42",
            toolCallID: "tool-1",
            title: "Run swift test",
            detail: "swift test",
            kind: .execute,
            options: [AgentApprovalOption(id: "allow_once", label: "Allow Once", kind: .allowOnce)]
        )
        let approvalTask = Task { await mockAdapter.requestApproval(approvalReq) }

        // Give daemon a moment to process emitted events.
        try await Task.sleep(for: .milliseconds(100))

        // Client 2 (relaunched Santty) connects and subscribes using last known cursor.
        let client2 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        defer { Task { await client2.disconnect() } }

        let sub2 = try await client2.subscribeSession(threadID: threadID, epoch: epoch, afterSeq: lastSeq)
        XCTAssertNil(sub2.initial.snapshot, "Incremental cursor catch-up should replay missed events without full snapshot")
        let missedEvents = sub2.initial.replayedEvents.map(\.event)
        XCTAssertTrue(missedEvents.contains(.textDelta(turnID: turnID, itemID: "a1", delta: "Part 2 ")))
        XCTAssertTrue(missedEvents.contains(.approvalRequested(approvalReq)))

        // Client 2 approves the pending request; second duplicate approval returns .alreadyResolved.
        let status1 = try await client2.respondToApproval(
            threadID: threadID,
            requestID: "appr-42",
            decision: .selected(optionID: "allow_once")
        )
        XCTAssertEqual(status1, .applied)

        let status2 = try await client2.respondToApproval(
            threadID: threadID,
            requestID: "appr-42",
            decision: .selected(optionID: "allow_once")
        )
        XCTAssertEqual(status2, .alreadyResolved)

        let decisionReceivedByBackend = await approvalTask.value
        XCTAssertEqual(decisionReceivedByBackend, .selected(optionID: "allow_once"))

        // Backend completes the turn.
        await mockAdapter.finishTurn(turnID)

        var sawCompleted = false
        for await env in sub2.events {
            if case let .turnCompleted(tid, reason, _) = env.event, tid == turnID, reason == .endTurn {
                sawCompleted = true
                break
            }
        }
        XCTAssertTrue(sawCompleted)

        // Verify backend received the prompt only once and daemon persisted the thread.
        let sentPrompts = await mockAdapter.promptRequests
        XCTAssertEqual(sentPrompts.count, 1)

        let persisted = try await client2.loadThread(id: threadID)
        XCTAssertEqual(persisted?.turns.count, 1)
        XCTAssertEqual(persisted?.turns.first?.userText, "Run diagnostic")
    }

    func testMultiClientSyncOnSameThread() async throws {
        let socketPath = tempDir.appendingPathComponent("santtyd-multi.sock").path
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("multi-store", isDirectory: true))
        let mockAdapter = MockDaemonAdapter(providerID: .codex)
        let manager = AgentRuntimeManager(
            threadStore: store,
            isInProcess: false,
            socketPath: socketPath,
            adapterFactory: { _ in mockAdapter }
        )
        let server = SanttyDaemonServer(socketPath: socketPath, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }

        let clientA = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        let clientB = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        defer {
            Task {
                await clientA.disconnect()
                await clientB.disconnect()
            }
        }

        let threadID = UUID()
        let spec = try XCTUnwrap(AgentProviderLaunchSpec.builtIn(for: .codex))
        _ = try await clientA.ensureSession(AgentSessionEnsureRequest(
            threadID: threadID,
            launchSpec: spec,
            workingDirectory: tempDir.path
        ))

        let subA = try await clientA.subscribeSession(threadID: threadID, epoch: nil, afterSeq: nil)
        let subB = try await clientB.subscribeSession(threadID: threadID, epoch: nil, afterSeq: nil)
        _ = subA

        // Client A sends a turn -> Client B receives userTurnSubmitted + streamed delta.
        try await clientA.sendTurn(AgentSessionSendTurnRequest(
            threadID: threadID,
            turnID: "sync-turn-1",
            displayText: "Hello from Pane A",
            wireText: "Hello from Pane A"
        ))
        await mockAdapter.emit(.textDelta(turnID: "sync-turn-1", itemID: "m1", delta: "Synced reply"))

        var sawUserTurn = false
        var sawDelta = false
        for await env in subB.events {
            switch env.event {
            case let .userTurnSubmitted(tid, text, _, _, _) where tid == "sync-turn-1" && text == "Hello from Pane A":
                sawUserTurn = true
            case let .textDelta(tid, _, delta) where tid == "sync-turn-1" && delta == "Synced reply":
                sawDelta = true
            default:
                break
            }
            if sawUserTurn && sawDelta { break }
        }
        XCTAssertTrue(sawUserTurn)
        XCTAssertTrue(sawDelta)

        // Global summary list reflects active session with 2 subscribers.
        let summaries = try await clientB.listRuntimeSessions()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.threadID, threadID)
        XCTAssertEqual(summaries.first?.isBusy, true)
    }

    func testReplayDuringSessionLoadNeverLeavesSessionBusyAndAllowsSendingPrompt() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("replay-store", isDirectory: true))
        let mockAdapter = MockDaemonAdapter(
            providerID: .antigravity,
            replayEventsOnStart: [
                .thinkingDelta(turnID: nil, itemID: nil, delta: "Prior thought"),
                .textDelta(turnID: nil, itemID: nil, delta: "Prior assistant reply"),
            ]
        )
        let service = InProcessAgentSessionService(
            threadStore: store,
            adapterFactory: { _ in mockAdapter }
        )

        let threadID = UUID()
        let spec = try XCTUnwrap(AgentProviderLaunchSpec.builtIn(for: .antigravity))
        let ensured = try await service.ensureSession(AgentSessionEnsureRequest(
            threadID: threadID,
            launchSpec: spec,
            workingDirectory: tempDir.path,
            resumeSessionID: "legacy-session-id"
        ))
        // Allow async adapter event loop to drain before subscribing.
        try await Task.sleep(for: .milliseconds(50))
        let sub = try await service.subscribeSession(threadID: threadID, epoch: nil, afterSeq: nil)
        defer { Task { await sub.unsubscribe() } }

        let latestSnapshot = sub.initial.snapshot ?? ensured.snapshot
        XCTAssertFalse(latestSnapshot.isBusy, "Replayed history during session/load must never leave session stuck busy")
        if let lastTurn = latestSnapshot.turns.last {
            XCTAssertFalse(lastTurn.status.isActive)
        }

        // User can immediately send a new prompt on the resumed session.
        try await service.sendTurn(AgentSessionSendTurnRequest(
            threadID: threadID,
            turnID: "new-turn-after-replay",
            displayText: "Follow-up prompt",
            wireText: "Follow-up prompt"
        ))
        var sawTurnStarted = false
        for await env in sub.events {
            if case let .turnStarted(tid) = env.event, tid == "new-turn-after-replay" {
                sawTurnStarted = true
                break
            }
        }
        XCTAssertTrue(sawTurnStarted)
        let sentCount = await mockAdapter.promptRequests.count
        XCTAssertEqual(sentCount, 1)
    }

    func testCancelTurnConvergesStuckActiveTurnWithNoPromptInFlight() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("stuck-cancel", isDirectory: true))
        let mockAdapter = MockDaemonAdapter(providerID: .antigravity)
        let service = InProcessAgentSessionService(
            threadStore: store,
            adapterFactory: { _ in mockAdapter }
        )

        let threadID = UUID()
        let spec = try XCTUnwrap(AgentProviderLaunchSpec.builtIn(for: .antigravity))
        _ = try await service.ensureSession(AgentSessionEnsureRequest(
            threadID: threadID,
            launchSpec: spec,
            workingDirectory: tempDir.path
        ))

        // Simulate a stray unsolicited backend update opening an active turn with no promptTask running.
        await mockAdapter.emit(.textDelta(turnID: nil, itemID: nil, delta: "Unsolicited update"))
        try await Task.sleep(for: .milliseconds(50))

        let beforeCancel = try await service.subscribeSession(threadID: threadID, epoch: nil, afterSeq: nil)
        XCTAssertEqual(beforeCancel.initial.snapshot?.isBusy, true)
        await beforeCancel.unsubscribe()

        // Calling cancelTurn must converge immediately even though no prompt was sent to the backend.
        try await service.cancelTurn(threadID: threadID)
        let afterCancel = try await service.subscribeSession(threadID: threadID, epoch: nil, afterSeq: nil)
        defer { Task { await afterCancel.unsubscribe() } }
        XCTAssertEqual(afterCancel.initial.snapshot?.isBusy, false)
        XCTAssertEqual(afterCancel.initial.snapshot?.turns.last?.status, .completed(.cancelled))
    }

    func testHomePathsDefaultAndEnvironmentOverrides() {
        let defaultHome = SanttyHomePaths.homeDirectory(environment: [:])
        XCTAssertEqual(defaultHome.lastPathComponent, ".santty")
        XCTAssertEqual(
            SanttyHomePaths.workspaceFileURL(environment: [:]).path,
            defaultHome.appendingPathComponent("workspace/workspace.json").path
        )
        XCTAssertEqual(
            SanttyHomePaths.threadsDirectory(environment: [:]).path,
            defaultHome.appendingPathComponent("threads").path
        )
        XCTAssertEqual(
            SanttyHomePaths.adaptersDirectory(environment: [:]).path,
            defaultHome.appendingPathComponent("adapters").path
        )
        XCTAssertEqual(
            SanttyDaemonPaths.defaultSocketPath(environment: [:]),
            defaultHome.appendingPathComponent("run/santtyd.sock").path
        )

        let customEnv = [SanttyHomePaths.homeEnvVar: "/tmp/custom-santty-home"]
        XCTAssertEqual(SanttyHomePaths.homeDirectory(environment: customEnv).path, "/tmp/custom-santty-home")
        XCTAssertEqual(
            SanttyDaemonPaths.defaultSocketPath(environment: customEnv),
            "/tmp/custom-santty-home/run/santtyd.sock"
        )
        XCTAssertEqual(
            SanttyDaemonPaths.defaultThreadStoreDirectory(environment: customEnv).path,
            "/tmp/custom-santty-home/threads"
        )

        let tildeEnv = [SanttyHomePaths.homeEnvVar: "~/.santty-alt"]
        XCTAssertEqual(
            SanttyHomePaths.homeDirectory(environment: tildeEnv).path,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".santty-alt").path
        )

        let explicitOverrideEnv = [
            SanttyHomePaths.homeEnvVar: "/tmp/custom-santty-home",
            SanttyDaemonPaths.socketEnvVar: "/tmp/override.sock",
            SanttyDaemonPaths.dataDirEnvVar: "/tmp/override-threads",
        ]
        XCTAssertEqual(SanttyDaemonPaths.defaultSocketPath(environment: explicitOverrideEnv), "/tmp/override.sock")
        XCTAssertEqual(
            SanttyDaemonPaths.defaultThreadStoreDirectory(environment: explicitOverrideEnv).path,
            "/tmp/override-threads"
        )
    }

    func testNoticeWhenIdleDoesNotMakeSessionBusy() {
        var core = AgentThreadCoreState(providerID: .codex, workingDirectory: "/tmp")
        core.apply(.notice("Background warning"))
        XCTAssertFalse(core.isBusy)
        XCTAssertEqual(core.turns.count, 1)

        core.beginUserTurn(turnID: "t1", text: "Hi")
        core.apply(.turnCompleted(turnID: "t1", stopReason: .endTurn, usage: nil))
        XCTAssertFalse(core.isBusy)

        core.apply(.notice("Post-turn notice"))
        XCTAssertFalse(core.isBusy)
        XCTAssertEqual(core.turns.count, 2)
    }
}
