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

    func testLineReaderHandlesChunkBoundariesAndLimits() async throws {
        let url = tempDir.appendingPathComponent("frames")
        let split = String(repeating: "x", count: 16_383)
        for (input, expected) in [
            ("\(split)\r\n\nnext\nlast\r", [split, "next", "last"]),
            ("ok\n\(split)xx\nignored\n", ["ok"]),
        ] {
            try Data(input.utf8).write(to: url)
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let (lines, continuation) = AsyncStream<Data>.makeStream()
            PlatformPOSIX.readLines(fd: file.fileDescriptor, maxLineBytes: 16_384, into: continuation)
            continuation.finish()
            var received: [Data] = []
            for await line in lines { received.append(line) }
            XCTAssertEqual(received, expected.map { Data($0.utf8) })
        }
    }

    func testReattachLargeSession() async throws {
        let socketPath = tempDir.appendingPathComponent("large.sock").path
        let adapter = MockDaemonAdapter()
        let manager = AgentRuntimeManager(
            threadStore: AgentThreadStore(baseDirectory: tempDir),
            isInProcess: false, socketPath: socketPath, adapterFactory: { _ in adapter }
        )
        let server = SanttyDaemonServer(socketPath: socketPath, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }

        var history = AgentThreadCoreState(providerID: .codex, workingDirectory: tempDir.path)
        history.beginUserTurn(turnID: "previous", text: "test")
        // Live snapshots can exceed 40 MiB. Keep the large item out of the assistant preview.
        _ = history.apply(.notice(String(repeating: "x", count: 56 * 1024 * 1024)))
        _ = history.apply(.textDelta(turnID: "previous", itemID: nil, delta: "done"))
        _ = history.apply(.turnCompleted(turnID: "previous", stopReason: .endTurn, usage: nil))
        let spec = try XCTUnwrap(AgentProviderLaunchSpec.builtIn(for: .codex))
        let id = history.threadID
        _ = try await manager.ensureSession(AgentSessionEnsureRequest(
            threadID: id, launchSpec: spec, workingDirectory: tempDir.path,
            initialThread: history.snapshotForPersistence()
        ))

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        defer { Task { await client.disconnect() } }
        let request = AgentSessionEnsureRequest(threadID: id, launchSpec: spec, workingDirectory: tempDir.path)
        // A large restore and a small send share a single socket after relaunch.
        async let response = client.ensureSession(request)
        try await client.sendTurn(AgentSessionSendTurnRequest(
            threadID: id, turnID: "next", displayText: "next", wireText: "next"
        ))
        let ensured = try await response
        XCTAssertEqual(ensured.snapshot.turns.first?.items, history.turns.first?.items)
        let subscription = try await client.subscribeSession(
            threadID: id, epoch: ensured.epoch, afterSeq: ensured.latestSeq
        )
        XCTAssertNil(subscription.initial.snapshot)
        var restored = ensured.snapshot
        for envelope in subscription.initial.replayedEvents {
            _ = restored.apply(envelope.event)
        }
        XCTAssertEqual(restored.turns.map(\.id), ["previous", "next"])
        do {
            try await client.saveThread(history.snapshotForPersistence())
            XCTFail("Oversized requests must be rejected before writing to the shared socket")
        } catch let error as AgentTransportError {
            XCTAssertEqual(error.kind, .protocolError)
        }
        let sessions = try await client.listRuntimeSessions()
        XCTAssertEqual(sessions.first { $0.threadID == id }?.subscriberCount, 1)
        await subscription.unsubscribe()
        await adapter.finishTurn("next")
    }

    func testReattachRunningTurnWithOversizedHistoricalDiffs() async throws {
        let path = tempDir.appendingPathComponent("diffs.sock").path
        let adapter = MockDaemonAdapter()
        let manager = AgentRuntimeManager(threadStore: AgentThreadStore(baseDirectory: tempDir), adapterFactory: { _ in adapter })
        let server = SanttyDaemonServer(socketPath: path, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }
        let id = UUID()
        let request = AgentSessionEnsureRequest(
            threadID: id, launchSpec: try XCTUnwrap(.builtIn(for: .codex)), workingDirectory: tempDir.path
        )
        _ = try await manager.ensureSession(request)
        let observer = try await manager.subscribeSession(threadID: id, epoch: nil, afterSeq: nil)
        let diff = AgentFileDiff(path: "file", oldText: nil, newText: String(repeating: "x", count: 1024 * 1024))
        let call = AgentToolCallSnapshot(id: "old", title: "Edit", diffs: Array(repeating: diff, count: 129))
        await adapter.emit(.toolCallStarted(turnID: "past", call: call))
        await adapter.finishTurn("past")
        for await event in observer.events {
            if case .turnCompleted = event.event { break }
        }
        await observer.unsubscribe()
        try await manager.sendTurn(AgentSessionSendTurnRequest(
            threadID: id, turnID: "live", displayText: "next", wireText: "next"
        ))

        let client = SanttyDaemonClient(socketPath: path, autoLaunch: false)
        defer { Task { await client.disconnect() } }
        let restored = try await client.ensureSession(request)
        XCTAssertTrue(restored.snapshot.isBusy)
        XCTAssertEqual(restored.snapshot.turns.map(\.id), ["past", "live"])
        XCTAssertEqual(restored.snapshot.turns.first?.items, [.toolCall(PersistedToolCall(from: call).toDomain())])
        let sub = try await client.subscribeSession(threadID: id, epoch: nil, afterSeq: nil)
        XCTAssertTrue(sub.initial.snapshot?.isBusy == true)
        await adapter.finishTurn("live")
        let completion = await sub.events.first {
            if case .turnCompleted("live", .endTurn, _) = $0.event { return true }
            return false
        }
        XCTAssertNotNil(completion)
        await sub.unsubscribe()
        let original = try await manager.ensureSession(request)
        guard case let .toolCall(full) = original.snapshot.turns.first?.items.first else {
            return XCTFail("Missing original tool call")
        }
        XCTAssertEqual(full.diffs.count, call.diffs.count)
    }

    func testSubscribeKeepsOnlyEarlyNotificationsBeyondReplay() async throws {
        let id = UUID()
        let manager = AgentRuntimeManager(threadStore: AgentThreadStore(baseDirectory: tempDir))
        let hello = SanttyDaemonRPCResponse(id: 1, result: try SanttyDaemonWireCodec.encodeValue(await manager.daemonInfo()))
        func event(_ seq: UInt64) -> AgentSessionEventEnvelope {
            AgentSessionEventEnvelope(threadID: id, epoch: 1, seq: seq, event: .turnStarted(turnID: "t\(seq)"))
        }
        let initial = AgentSessionSubscribePayload(
            threadID: id, epoch: 1, latestSeq: 2, snapshot: nil, replayedEvents: [event(2)]
        )
        let reply = SanttyDaemonRPCResponse(id: 2, result: try SanttyDaemonWireCodec.encodeValue(initial))
        func line(_ value: some Encodable) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        let pushes = try [2, 3].map { seq in
            try line(SanttyDaemonRPCNotification(
                method: SanttyDaemonMethod.notifySessionEvent,
                params: SanttyDaemonWireCodec.encodeValue(event(UInt64(seq)))
            ))
        }
        let client = SanttyDaemonClient(transport: .customStdio(
            executablePath: "/bin/sh",
            arguments: ["-c", """
                read -r request && printf '%s\\n' "$1"
                read -r request && printf '%s\\n' "$2" "$3" "$4"
                read -r request && printf '%s\\n' '{"jsonrpc":"2.0","id":3,"result":{}}'
                read -r request
                """, "fixture", try line(hello), pushes[0], pushes[1], try line(reply)]
        ))
        defer { Task { await client.disconnect() } }
        let sub = try await client.subscribeSession(threadID: id, epoch: 1, afterSeq: 1)
        await sub.unsubscribe()
        XCTAssertEqual(sub.initial, initial)
        var received: [AgentSessionEventEnvelope] = []
        for await envelope in sub.events { received.append(envelope) }
        XCTAssertEqual(received, [event(3)])
    }

    func testTypedThreadResponsesPreserveMissingHistoryAndFullSnapshotFallback() async throws {
        let path = tempDir.appendingPathComponent("restore.sock").path
        let store = AgentThreadStore(baseDirectory: tempDir)
        let manager = AgentRuntimeManager(threadStore: store, adapterFactory: { _ in MockDaemonAdapter() })
        let server = SanttyDaemonServer(socketPath: path, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }
        let client = SanttyDaemonClient(socketPath: path, autoLaunch: false)
        defer { Task { await client.disconnect() } }

        var history = AgentThreadCoreState(providerID: .codex, workingDirectory: tempDir.path)
        let id = history.threadID
        let missing = try await client.loadThread(id: id)
        XCTAssertNil(missing)
        history.beginUserTurn(turnID: "one", text: "中文 🐈")
        _ = history.apply(.turnCompleted(turnID: "one", stopReason: .endTurn, usage: nil))
        try await store.saveThread(history.snapshotForPersistence())
        let loaded = try await client.loadThread(id: id)
        XCTAssertEqual(loaded?.turns.first?.userText, "中文 🐈")
        let ensured = try await client.ensureSession(AgentSessionEnsureRequest(
            threadID: id, launchSpec: try XCTUnwrap(.builtIn(for: .codex)), workingDirectory: tempDir.path
        ))
        let sub = try await client.subscribeSession(threadID: id, epoch: ensured.epoch + 1, afterSeq: ensured.latestSeq)
        XCTAssertEqual(sub.initial.snapshot?.turns, ensured.snapshot.turns)
        XCTAssertTrue(sub.initial.replayedEvents.isEmpty)
        await sub.unsubscribe()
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

    func testUploadFetchAttachmentAndListWorkspaceFilesOverDaemonRPC() async throws {
        let socketPath = tempDir.appendingPathComponent("santtyd-remote-rpcs.sock").path
        let storeDir = tempDir.appendingPathComponent("remote-rpcs-store", isDirectory: true)
        let store = AgentThreadStore(baseDirectory: storeDir)
        let manager = AgentRuntimeManager(threadStore: store, isInProcess: false, socketPath: socketPath)
        let server = SanttyDaemonServer(socketPath: socketPath, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        defer { Task { await client.disconnect() } }

        // 1. Upload & fetch managed image attachment + verify path-traversal rejection.
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03])
        let uploadedOpt = try await client.uploadImageAttachment(data: pngBytes, filename: "clip.png")
        let uploaded = try XCTUnwrap(uploadedOpt)
        XCTAssertTrue(uploaded.attachmentID.hasSuffix(".png"))
        XCTAssertTrue(uploaded.path.hasSuffix("/attachments/\(uploaded.attachmentID)"))

        let fetchedByIDOpt = try await client.fetchImageAttachment(pathOrID: uploaded.attachmentID)
        let fetchedByID = try XCTUnwrap(fetchedByIDOpt)
        XCTAssertEqual(fetchedByID.data, pngBytes)
        XCTAssertEqual(fetchedByID.mimeType, "image/png")

        let fetchedByPathOpt = try await client.fetchImageAttachment(pathOrID: uploaded.path)
        let fetchedByPath = try XCTUnwrap(fetchedByPathOpt)
        XCTAssertEqual(fetchedByPath.data, pngBytes)

        let escapedRelative = try await client.fetchImageAttachment(pathOrID: "../threads.sqlite")
        XCTAssertNil(escapedRelative)
        let escapedAbsolute = try await client.fetchImageAttachment(pathOrID: "/etc/hosts")
        XCTAssertNil(escapedAbsolute)

        // 2. List workspace files skipping ignored dirs (.git, node_modules).
        let repoDir = tempDir.appendingPathComponent("repo", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: repoDir.appendingPathComponent("src"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repoDir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repoDir.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try Data("swift".utf8).write(to: repoDir.appendingPathComponent("src/App.swift"))
        try Data("readme".utf8).write(to: repoDir.appendingPathComponent("README.md"))
        try Data("git".utf8).write(to: repoDir.appendingPathComponent(".git/config"))
        try Data("js".utf8).write(to: repoDir.appendingPathComponent("node_modules/pkg/index.js"))

        let allFiles = try await client.listWorkspaceFiles(workingDirectory: repoDir.path, query: "", limit: 50)
        XCTAssertEqual(allFiles, ["README.md", "src/App.swift"])

        let filtered = try await client.listWorkspaceFiles(workingDirectory: repoDir.path, query: "app", limit: 50)
        XCTAssertEqual(filtered, ["src/App.swift"])
    }

    func testStdioConnectBridgeEndToEndWithDaemonServer() async throws {
        // Locate built `santtyd` executable next to test bundle products dir.
        let testBundleDir = Bundle(for: SanttyDaemonRuntimeTests.self).bundleURL.deletingLastPathComponent()
        let candidateBins = [
            testBundleDir.appendingPathComponent("santtyd").path,
            testBundleDir.deletingLastPathComponent().appendingPathComponent("santtyd").path,
        ]
        guard let santtydPath = candidateBins.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("santtyd binary not adjacent to test bundle in this invocation")
        }

        let socketPath = tempDir.appendingPathComponent("bridge.sock").path
        let storeDir = tempDir.appendingPathComponent("bridge-store", isDirectory: true)
        let store = AgentThreadStore(baseDirectory: storeDir)
        let manager = AgentRuntimeManager(threadStore: store, isInProcess: false, socketPath: socketPath)
        let server = SanttyDaemonServer(socketPath: socketPath, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }

        // Connect using `.customStdio` running `santtyd --connect --socket <socketPath>` (same wire path as SSH!).
        let client = SanttyDaemonClient(transport: .customStdio(
            executablePath: santtydPath,
            arguments: ["--connect", "--socket", socketPath, "--data-dir", storeDir.path],
            displayName: "local-bridge-test"
        ))
        defer { Task { await client.disconnect() } }

        let info = try await client.daemonInfo()
        XCTAssertEqual(info.protocolVersion, AgentRuntimeManager.protocolVersion)
        XCTAssertFalse(info.isInProcess)

        let uploadedOpt = try await client.uploadImageAttachment(
            data: Data([0x89, 0x50, 0x4E, 0x47, 0x01]),
            filename: "bridge.png"
        )
        let uploaded = try XCTUnwrap(uploadedOpt)
        let fetchedOpt = try await client.fetchImageAttachment(pathOrID: uploaded.attachmentID)
        let fetched = try XCTUnwrap(fetchedOpt)
        XCTAssertEqual(fetched.data, Data([0x89, 0x50, 0x4E, 0x47, 0x01]))
    }

    func testRestoreAdvancesGeneratedItemCounterPastRestoredIDs() {
        var original = AgentThreadCoreState(providerID: .antigravity, workingDirectory: "/tmp/counter")
        original.beginUserTurn(turnID: "turn-a", text: "First")
        _ = original.apply(.thinkingDelta(turnID: "turn-a", itemID: nil, delta: "Think 1"))
        _ = original.apply(.textDelta(turnID: "turn-a", itemID: nil, delta: "Reply 1"))
        _ = original.apply(.turnCompleted(turnID: "turn-a", stopReason: .endTurn, usage: nil))

        let persisted = original.snapshotForPersistence()

        var restored = AgentThreadCoreState(providerID: .antigravity, workingDirectory: "/tmp/counter")
        restored.restore(from: persisted)
        XCTAssertGreaterThanOrEqual(restored.generatedItemCounter, 2)

        restored.beginUserTurn(turnID: "turn-b", text: "Second")
        _ = restored.apply(.thinkingDelta(turnID: "turn-b", itemID: nil, delta: "Think 2"))
        _ = restored.apply(.textDelta(turnID: "turn-b", itemID: nil, delta: "Reply 2"))

        let allItemIDs = restored.turns.flatMap { $0.items.map(\.id) }
        XCTAssertEqual(Set(allItemIDs).count, allItemIDs.count, "Restored thread must never regenerate colliding item IDs across turns: \(allItemIDs)")
    }

    func testProvidersListDetectsHostBinariesAndManagedAdaptersOverRPC() async throws {
        let fm = FileManager.default
        let fakeBin = tempDir.appendingPathComponent("fake-bin", isDirectory: true)
        let fakeAdapters = tempDir.appendingPathComponent("fake-adapters", isDirectory: true)
        let opencodeDir = fakeAdapters.appendingPathComponent("opencode", isDirectory: true)
        try fm.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try fm.createDirectory(at: opencodeDir, withIntermediateDirectories: true)

        // Create fake executable for built-in `codex` and a managed `opencode` adapter.
        let fakeCodex = fakeBin.appendingPathComponent("codex")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeCodex)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)

        let fakeOpenCodeBin = opencodeDir.appendingPathComponent("opencode-acp")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeOpenCodeBin)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOpenCodeBin.path)

        let manifestJSON = """
        {
          "id": "opencode",
          "name": "OpenCode",
          "executablePath": "\(fakeOpenCodeBin.path)",
          "arguments": ["acp"],
          "environment": {"OPENCODE_MODE": "test"}
        }
        """
        try Data(manifestJSON.utf8).write(to: opencodeDir.appendingPathComponent("manifest.json"))

        // 1. Direct host probe with isolated PATH (no fallback shell probe or system fallback dirs).
        let probed = AgentRuntimeManager.probeAvailableProvidersOnHost(
            environment: ["PATH": fakeBin.path, "HOME": tempDir.path],
            adaptersDirectory: fakeAdapters,
            allowShellProbe: false,
            includeFallbackDirectories: false
        )
        let codexEntry = try XCTUnwrap(probed.first(where: { $0.providerID == .codex }))
        XCTAssertTrue(codexEntry.installed)
        XCTAssertEqual(codexEntry.resolvedExecutablePath, fakeCodex.path)
        XCTAssertFalse(codexEntry.isManagedAdapter)

        let agyEntry = try XCTUnwrap(probed.first(where: { $0.providerID == .antigravity }))
        XCTAssertFalse(agyEntry.installed)
        XCTAssertNil(agyEntry.resolvedExecutablePath)

        XCTAssertEqual(probed.filter { $0.providerID == .opencode }.count, 1)
        XCTAssertEqual(probed.first { $0.providerID == .claudeCode }?.executableName, "claude-agent-acp")
        XCTAssertEqual(probed.first { $0.providerID == .freehand }?.defaultArguments, ["acp"])
        let opencodeEntry = try XCTUnwrap(probed.first(where: { $0.providerID == .opencode }))
        XCTAssertTrue(opencodeEntry.installed)
        XCTAssertTrue(opencodeEntry.isManagedAdapter)
        XCTAssertEqual(opencodeEntry.displayName, "OpenCode")
        XCTAssertEqual(opencodeEntry.defaultArguments, ["acp"])

        // 2. Host-side managed adapter launchSpec resolution fills executableOverridePath + env
        //    while preserving caller-injected Santty identity/control environment variables.
        let paneID = UUID().uuidString
        let threadID = UUID().uuidString
        let unresolvedSpec = AgentProviderLaunchSpec(
            providerID: NativeAgentProviderID(rawValue: "opencode"),
            displayName: "OpenCode",
            protocolKind: .acp,
            executableName: "opencode",
            defaultArguments: [],
            extraEnvironment: [
                "SANTTY_PANE_ID": paneID,
                "SANTTY_THREAD_ID": threadID,
                "SANTTY_CONTROL_SOCKET": "/tmp/santty-test/control.sock",
            ]
        )
        let resolvedSpec = AgentRuntimeManager.resolvingHostManagedAdapter(
            for: unresolvedSpec,
            adaptersDirectory: fakeAdapters
        )
        XCTAssertEqual(resolvedSpec.executableOverridePath, fakeOpenCodeBin.path)
        XCTAssertEqual(resolvedSpec.defaultArguments, ["acp"])
        XCTAssertEqual(resolvedSpec.extraEnvironment["OPENCODE_MODE"], "test")
        XCTAssertEqual(resolvedSpec.extraEnvironment["SANTTY_PANE_ID"], paneID)
        XCTAssertEqual(resolvedSpec.extraEnvironment["SANTTY_THREAD_ID"], threadID)
        XCTAssertEqual(resolvedSpec.extraEnvironment["SANTTY_CONTROL_SOCKET"], "/tmp/santty-test/control.sock")

        // 3. Round-trip `providers.list` over Unix socket RPC server <-> client.
        let socketPath = tempDir.appendingPathComponent("providers.sock").path
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("providers-store", isDirectory: true))
        let manager = AgentRuntimeManager(
            threadStore: store,
            isInProcess: false,
            socketPath: socketPath,
            providerAvailabilityProbe: { probed }
        )
        let server = SanttyDaemonServer(socketPath: socketPath, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }

        let client = SanttyDaemonClient(socketPath: socketPath)
        defer { Task { await client.disconnect() } }

        let remoteProviders = try await client.listAvailableProviders()
        XCTAssertEqual(remoteProviders, probed)
    }

    func testDaemonCLIMaintenanceCommandsStartStatusRestartUpdateStop() async throws {
        let testBundleDir = Bundle(for: SanttyDaemonRuntimeTests.self).bundleURL.deletingLastPathComponent()
        let candidateBins = [
            testBundleDir.appendingPathComponent("santtyd").path,
            testBundleDir.deletingLastPathComponent().appendingPathComponent("santtyd").path,
        ]
        guard let builtSanttyd = candidateBins.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("santtyd binary not adjacent to test bundle in this invocation")
        }

        // Work with a private copy of `santtyd` so `update --from` can atomically replace it safely.
        let binDir = tempDir.appendingPathComponent("managed-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let managedBin = binDir.appendingPathComponent("santtyd").path
        try FileManager.default.copyItem(atPath: builtSanttyd, toPath: managedBin)

        let socketPath = tempDir.appendingPathComponent("maint.sock").path
        let dataDir = tempDir.appendingPathComponent("maint-data", isDirectory: true).path

        // Guarantee cleanup even if an assertion fails partway through.
        defer {
            Task {
                _ = await SanttyDaemonCLI.run(arguments: [
                    managedBin, "stop", "--force", "--socket", socketPath, "--data-dir", dataDir,
                ])
            }
        }

        // 1. Stopped status exits 1.
        let initialStatus = await SanttyDaemonCLI.run(arguments: [
            managedBin, "status", "--socket", socketPath,
        ])
        XCTAssertEqual(initialStatus, 1)

        // 2. Start detached daemon and inspect PID.
        let startCode = await SanttyDaemonCLI.run(arguments: [
            managedBin, "start", "--socket", socketPath, "--data-dir", dataDir,
        ])
        XCTAssertEqual(startCode, 0)

        let runningStatus = await SanttyDaemonCLI.run(arguments: [
            managedBin, "status", "--json", "--socket", socketPath,
        ])
        XCTAssertEqual(runningStatus, 0)

        let probe1 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let info1 = try await probe1.daemonInfo()
        await probe1.disconnect()
        XCTAssertGreaterThan(info1.pid, 0)

        // 3. Restart switches to a fresh PID.
        let restartCode = await SanttyDaemonCLI.run(arguments: [
            managedBin, "restart", "--socket", socketPath, "--data-dir", dataDir,
        ])
        XCTAssertEqual(restartCode, 0)

        let probe2 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let info2 = try await probe2.daemonInfo()
        await probe2.disconnect()
        XCTAssertNotEqual(info2.pid, info1.pid)

        // 4. Reject invalid update binary without disturbing the running daemon.
        let bogusBinary = tempDir.appendingPathComponent("not-santtyd").path
        try Data("#!/bin/sh\necho bogus\n".utf8).write(to: URL(fileURLWithPath: bogusBinary))
        let badUpdateCode = await SanttyDaemonCLI.run(arguments: [
            managedBin, "update", "--from", bogusBinary, "--socket", socketPath, "--data-dir", dataDir,
        ])
        XCTAssertEqual(badUpdateCode, 1)

        let probeAfterBad = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let infoAfterBad = try await probeAfterBad.daemonInfo()
        await probeAfterBad.disconnect()
        XCTAssertEqual(infoAfterBad.pid, info2.pid, "Failed update must not disturb running daemon")

        // 5. Valid `update --from` atomically replaces the binary and restarts the running daemon.
        let replacementSource = tempDir.appendingPathComponent("santtyd-new").path
        try FileManager.default.copyItem(atPath: builtSanttyd, toPath: replacementSource)
        let updateCode = await SanttyDaemonCLI.run(arguments: [
            managedBin, "update", "--from", replacementSource, "--socket", socketPath, "--data-dir", dataDir,
        ])
        XCTAssertEqual(updateCode, 0)

        let probe3 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let info3 = try await probe3.daemonInfo()
        await probe3.disconnect()
        XCTAssertNotEqual(info3.pid, info2.pid, "Successful update should restart running daemon")

        // 6. `stop --drain` drains cleanly and leaves status = 1.
        let stopCode = await SanttyDaemonCLI.run(arguments: [
            managedBin, "stop", "--drain", "--socket", socketPath,
        ])
        XCTAssertEqual(stopCode, 0)

        let finalStatus = await SanttyDaemonCLI.run(arguments: [
            managedBin, "status", "--socket", socketPath,
        ])
        XCTAssertEqual(finalStatus, 1)
    }

    func testDaemonRestartAutoReEnsuresSubscribedSessionAndDeliversNextTurn() async throws {
        let socketPath = tempDir.appendingPathComponent("restart-recover.sock").path
        let storeDir = tempDir.appendingPathComponent("restart-recover-store", isDirectory: true)
        let store1 = AgentThreadStore(baseDirectory: storeDir)
        let adapter1 = MockDaemonAdapter(providerID: .codex)
        let manager1 = AgentRuntimeManager(
            threadStore: store1,
            isInProcess: false,
            socketPath: socketPath,
            adapterFactory: { _ in adapter1 }
        )
        let server1 = SanttyDaemonServer(socketPath: socketPath, manager: manager1)
        try await server1.start()

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        defer { Task { await client.disconnect() } }

        let threadID = UUID()
        let spec = try XCTUnwrap(AgentProviderLaunchSpec.builtIn(for: .codex))
        let ensured1 = try await client.ensureSession(AgentSessionEnsureRequest(
            threadID: threadID,
            launchSpec: spec,
            workingDirectory: tempDir.path,
            permissionMode: .ask
        ))
        let originalSessionID = try XCTUnwrap(ensured1.snapshot.sessionID)
        let sub = try await client.subscribeSession(threadID: threadID, epoch: nil, afterSeq: nil)

        // Complete turn 1 on server #1.
        try await client.sendTurn(AgentSessionSendTurnRequest(
            threadID: threadID,
            turnID: "turn-1",
            displayText: "Phase 1.1",
            wireText: "Phase 1.1"
        ))
        for _ in 0..<40 {
            if await adapter1.promptRequests.count == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        await adapter1.emit(.textDelta(turnID: "turn-1", itemID: "m1", delta: "Done 1.1"))
        await adapter1.finishTurn("turn-1")

        // Simulate `santtyd restart`: stop server #1 and start fresh server #2 (empty in-memory sessions).
        await server1.stop()

        let store2 = AgentThreadStore(baseDirectory: storeDir)
        let adapter2 = MockDaemonAdapter(providerID: .codex)
        let manager2 = AgentRuntimeManager(
            threadStore: store2,
            isInProcess: false,
            socketPath: socketPath,
            adapterFactory: { _ in adapter2 }
        )
        let server2 = SanttyDaemonServer(socketPath: socketPath, manager: manager2)
        try await server2.start()
        defer { Task { await server2.stop() } }

        // Wait for SanttyDaemonClient to automatically reconnect, re-ensure, and emit a resync payload.
        let resynced = await withTaskGroup(of: AgentSessionSubscribePayload?.self) { group in
            group.addTask {
                for await payload in sub.resyncs {
                    return payload
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let resyncPayload = try XCTUnwrap(resynced, "Expected automatic resync after santtyd restart")
        XCTAssertEqual(resyncPayload.threadID, threadID)
        let resumedStart = await adapter2.startRequests.first
        XCTAssertEqual(resumedStart?.resumeSessionID, originalSessionID)

        // Turn 2 succeeds directly on the SAME client with zero manual reconnect!
        try await client.sendTurn(AgentSessionSendTurnRequest(
            threadID: threadID,
            turnID: "turn-2",
            displayText: "可以推进 Phase 1.2 了",
            wireText: "可以推进 Phase 1.2 了"
        ))
        for _ in 0..<40 {
            if await adapter2.promptRequests.count == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let prompts2 = await adapter2.promptRequests
        XCTAssertEqual(prompts2.count, 1)
        XCTAssertEqual(prompts2.first?.text, "可以推进 Phase 1.2 了")
        await adapter2.finishTurn("turn-2")
        await sub.unsubscribe()
    }

    func testPiRPCEditAndWriteToolDiffExtraction() {
        // 1. Pi multi-edit `edits: [{ oldText, newText }]`
        let multiEditArgs: AgentJSONValue = .object([
            "path": .string("README.md"),
            "edits": .array([
                .object([
                    "oldText": .string("## 三条最关键的约定"),
                    "newText": .string("## 四条最关键的约定"),
                ]),
                .object([
                    "oldText": .string("当前阶段"),
                    "newText": .string("当前阶段\n\n下一步"),
                ]),
            ]),
        ])
        let multiDiffs = PiRPCProtocol.extractToolDiffs(
            toolName: "edit",
            args: multiEditArgs,
            locations: ["README.md"]
        )
        XCTAssertEqual(multiDiffs.count, 2)
        XCTAssertEqual(multiDiffs[0].path, "README.md")
        XCTAssertEqual(multiDiffs[0].oldText, "## 三条最关键的约定")
        XCTAssertEqual(multiDiffs[0].newText, "## 四条最关键的约定")
        XCTAssertEqual(multiDiffs[1].oldText, "当前阶段")
        XCTAssertEqual(multiDiffs[1].newText, "当前阶段\n\n下一步")

        // 2. Single edit enriched with `result.details.firstChangedLine`
        let singleEditArgs: AgentJSONValue = .object([
            "path": .string("src/main.swift"),
            "oldText": .string("let x = 1"),
            "newText": .string("let x = 2"),
        ])
        let endResult: AgentJSONValue = .object([
            "details": .object([
                "firstChangedLine": .int(42),
            ]),
        ])
        let singleDiffs = PiRPCProtocol.extractToolDiffs(
            toolName: "edit",
            args: singleEditArgs,
            locations: ["src/main.swift"],
            result: endResult
        )
        XCTAssertEqual(singleDiffs.count, 1)
        XCTAssertEqual(singleDiffs[0].startLine, 42)
        XCTAssertEqual(singleDiffs[0].oldText, "let x = 1")
        XCTAssertEqual(singleDiffs[0].newText, "let x = 2")

        // 3. `write` tool produces a new-file diff (`oldText == nil`)
        let writeArgs: AgentJSONValue = .object([
            "path": .string("notes.md"),
            "content": .string("# Hello\n"),
        ])
        let writeDiffs = PiRPCProtocol.extractToolDiffs(
            toolName: "write",
            args: writeArgs,
            locations: ["notes.md"]
        )
        XCTAssertEqual(writeDiffs.count, 1)
        XCTAssertNil(writeDiffs[0].oldText)
        XCTAssertEqual(writeDiffs[0].newText, "# Hello\n")
        XCTAssertEqual(writeDiffs[0].startLine, 1)

        // 4. `read` tool never produces diffs
        let readDiffs = PiRPCProtocol.extractToolDiffs(
            toolName: "read",
            args: .object(["path": .string("README.md")]),
            locations: ["README.md"]
        )
        XCTAssertTrue(readDiffs.isEmpty)
    }

    func testReadWorkspaceFileAndHostNeovimOpenRPCRoundTrip() async throws {
        let repoDir = tempDir.appendingPathComponent("read-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir.appendingPathComponent("src"), withIntermediateDirectories: true)
        let swiftFile = repoDir.appendingPathComponent("src/Main.swift")
        try Data("line1\nline2\nline3\n".utf8).write(to: swiftFile)
        let binaryFile = repoDir.appendingPathComponent("blob.bin")
        try Data([0x89, 0x50, 0x00, 0x47, 0x0D]).write(to: binaryFile)
        let bigFile = repoDir.appendingPathComponent("big.txt")
        try Data(repeating: 0x41, count: 4096).write(to: bigFile)

        let socketPath = tempDir.appendingPathComponent("readfile.sock").path
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("readfile-store", isDirectory: true))
        let manager = AgentRuntimeManager(threadStore: store, isInProcess: false, socketPath: socketPath)
        let server = SanttyDaemonServer(socketPath: socketPath, manager: manager)
        try await server.start()
        defer { Task { await server.stop() } }

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        defer { Task { await client.disconnect() } }

        let loadedOpt = try await client.readWorkspaceFile(workingDirectory: repoDir.path, path: "src/Main.swift")
        let loaded = try XCTUnwrap(loadedOpt)
        XCTAssertEqual(loaded.resolvedPath, swiftFile.path)
        XCTAssertEqual(loaded.content, "line1\nline2\nline3\n")
        XCTAssertFalse(loaded.truncated)
        XCTAssertFalse(loaded.isBinary)

        let binOpt = try await client.readWorkspaceFile(workingDirectory: repoDir.path, path: "blob.bin")
        let bin = try XCTUnwrap(binOpt)
        XCTAssertTrue(bin.isBinary)
        XCTAssertEqual(bin.content, "")

        let truncOpt = try await client.readWorkspaceFile(workingDirectory: repoDir.path, path: "big.txt", maxBytes: 1024)
        let trunc = try XCTUnwrap(truncOpt)
        XCTAssertTrue(trunc.truncated)
        XCTAssertEqual(trunc.content.count, 1024)
        XCTAssertEqual(trunc.byteCount, 4096)

        let missing = try await client.readWorkspaceFile(workingDirectory: repoDir.path, path: "does-not-exist.swift")
        XCTAssertNil(missing)

        // Verify HostNeovimOpener helpers & non-crashing RPC response when no sockets match.
        XCTAssertEqual(HostNeovimOpener.parsePIDFromSocketPath("/run/user/1000/nvim.4219.0"), 4219)
        XCTAssertNil(HostNeovimOpener.parsePIDFromSocketPath("/tmp/custom.sock"))
        XCTAssertGreaterThan(
            HostNeovimOpener.ancestorMatchDepth(cwd: "/tmp/a/b", targetPath: "/tmp/a/b/src/main.rs"),
            HostNeovimOpener.ancestorMatchDepth(cwd: "/tmp/a", targetPath: "/tmp/a/b/src/main.rs")
        )
        let noNvim = HostNeovimOpener.openFile(
            resolvedPath: swiftFile.path,
            line: 2,
            column: 1,
            socketCandidatesOverride: []
        )
        XCTAssertFalse(noNvim.opened)
        XCTAssertEqual(noNvim.resolvedPath, swiftFile.path)
    }

    func testDefaultRemoteConnectCommandDiscoversMacOSBundleAndUserHomeLocations() throws {
        let cmd = SanttyDaemonClient.defaultRemoteConnectCommand
        XCTAssertTrue(cmd.contains("$HOME/.santty/bin/santtyd"))
        XCTAssertTrue(cmd.contains("/Applications/Santty.app/Contents/Helpers/santtyd"))
        XCTAssertTrue(cmd.contains("$HOME/Applications/Santty.app/Contents/Helpers/santtyd"))
        XCTAssertTrue(cmd.contains("$HOME/.local/bin/santtyd"))
        XCTAssertTrue(cmd.contains("/opt/homebrew/bin/santtyd"))
        XCTAssertTrue(cmd.contains("/usr/local/bin/santtyd"))

        // Verify valid `/bin/sh` syntax and `$HOME/.santty/bin/santtyd` priority over `$HOME/Applications/...`.
        let fakeHome = tempDir.appendingPathComponent("remote-mac-home", isDirectory: true)
        let helperDir = fakeHome.appendingPathComponent("Applications/Santty.app/Contents/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
        let fakeHelper = helperDir.appendingPathComponent("santtyd")
        try Data("#!/bin/sh\necho HOME_APP_HELPER \"$1\"\n".utf8).write(to: fakeHelper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHelper.path)

        // Note: if `/Applications/Santty.app/Contents/Helpers/santtyd` exists on the test host,
        // substitute `/Applications/Santty.app` with a nonexistent path so we deterministically test `$HOME/Applications`.
        let isolatedCmd = cmd.replacingOccurrences(
            of: "\"/Applications/Santty.app",
            with: "\"\(tempDir.appendingPathComponent("nonexistent.app").path)"
        )
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", isolatedCmd]
        proc.environment = ["HOME": fakeHome.path, "PATH": "/usr/bin:/bin"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        try proc.run()
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertEqual(out, "HOME_APP_HELPER --connect")
    }
}
