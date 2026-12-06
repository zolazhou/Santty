import AppKit
import Foundation
import XCTest
@testable import Santty

private actor HistoryMockAdapter: AgentProviderAdapter {
    nonisolated let providerID: NativeAgentProviderID
    nonisolated let events: AsyncStream<AgentSessionEvent>
    private let continuation: AsyncStream<AgentSessionEvent>.Continuation

    private(set) var startedRequests: [AgentSessionStartRequest] = []
    private(set) var sentPrompts: [AgentPromptRequest] = []
    private(set) var stopCount = 0

    private let sessionIDToReturn: String
    private let simulateFallbackToNewSession: Bool
    private let holdTurnUntilReleased: Bool
    private var isReleased = false
    private var pendingTurnContinuation: CheckedContinuation<Void, Never>?

    init(
        providerID: NativeAgentProviderID,
        sessionID: String,
        simulateFallbackToNewSession: Bool = false,
        holdTurnUntilReleased: Bool = false
    ) {
        self.providerID = providerID
        self.sessionIDToReturn = sessionID
        self.simulateFallbackToNewSession = simulateFallbackToNewSession
        self.holdTurnUntilReleased = holdTurnUntilReleased
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = continuation
    }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        startedRequests.append(request)
        let resolvedSessionID = simulateFallbackToNewSession
            ? sessionIDToReturn
            : (request.resumeSessionID ?? sessionIDToReturn)
        let result = AgentSessionStartResult(
            sessionID: resolvedSessionID,
            serverName: "Mock \(providerID.rawValue)",
            serverVersion: "1.0",
            capabilities: NativeAgentCapabilities(supportsResume: true, supportsModelSelection: true, supportsPermissionModes: true),
            models: [NativeAgentModelInfo(id: "m1", displayName: "Model 1")],
            selectedModelID: "m1",
            didFallbackToNewSession: simulateFallbackToNewSession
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
        continuation.yield(.textDelta(turnID: request.turnID, itemID: nil, delta: "Reply from \(providerID.rawValue)"))
        if holdTurnUntilReleased && !isReleased {
            await withCheckedContinuation { cont in
                pendingTurnContinuation = cont
            }
        }
        continuation.yield(.turnCompleted(turnID: request.turnID, stopReason: .endTurn, usage: nil))
    }

    func releaseHeldTurn() {
        isReleased = true
        pendingTurnContinuation?.resume()
        pendingTurnContinuation = nil
    }

    func cancelTurn() async throws {
        releaseHeldTurn()
    }

    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {}
    func setModel(_ modelID: String, reasoningEffort: String?) async throws {}
    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {}

    func stop() async {
        stopCount += 1
        releaseHeldTurn()
        continuation.finish()
    }
}

private final class HistoryInMemoryTransport: AgentLineTransport, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var sentLines: [Data] = []
    private var onSend: (@Sendable (Data) -> Void)?

    init() {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = stream
        self.continuation = continuation
    }

    func setOnSend(_ handler: @escaping @Sendable (Data) -> Void) {
        lock.withLock { onSend = handler }
    }

    func pushIncoming(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        continuation.yield(data)
    }

    func recordedMethods() -> [String] {
        let lines = lock.withLock { sentLines }
        return lines.compactMap {
            (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["method"] as? String
        }
    }

    func sendLine(_ line: Data) async throws {
        let handler = lock.withLock { () -> (@Sendable (Data) -> Void)? in
            sentLines.append(line)
            return onSend
        }
        handler?(line)
    }

    func recentStderr() async -> String { "" }

    func close() async {
        continuation.finish()
    }
}

final class NativeAgentsHistoryTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-history-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - AgentThreadStore

    func testThreadStoreSaveLoadPermissionsScopePinRenameAndDelete() async throws {
        let storeDir = tempDir.appendingPathComponent("AgentThreads", isDirectory: true)
        let store = AgentThreadStore(baseDirectory: storeDir)

        let id1 = UUID()
        let id2 = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_001_000)

        let turn1 = AgentTurn(
            id: "turn-1",
            providerID: .antigravity,
            modelID: "gemini-4-neon",
            userText: "Fix Swift 6 concurrency issue",
            status: .completed(.endTurn),
            items: [
                .toolCall(AgentToolCallSnapshot(
                    id: "call-1",
                    title: "Edit Parser.swift",
                    kind: .edit,
                    status: .completed,
                    locations: ["Sources/Parser.swift"],
                    outputText: "Updated",
                    diffs: [AgentFileDiff(path: "Sources/Parser.swift", oldText: "var x = 1", newText: "let x = 1")]
                )),
                .assistantText(id: "txt-1", text: "Fixed the actor isolation issue.", isStreaming: false),
                .handoff(id: "ho-1", fromProvider: .antigravity, toProvider: .codex),
            ],
            startedAt: t1,
            finishedAt: t1
        )

        let thread1 = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: id1,
                title: "Fix Swift 6 concurrency issue",
                workingDirectory: "/tmp/project-a",
                activeProviderID: .antigravity,
                activeModelID: "gemini-4-neon",
                turnCount: 1,
                lastPreview: "Fixed the actor isolation issue.",
                createdAt: t1,
                updatedAt: t1,
                isPinned: false
            ),
            providerBindings: [
                NativeAgentProviderID.antigravity.rawValue: ProviderSessionBinding(
                    providerID: .antigravity,
                    nativeSessionID: "agy-sess-1",
                    lastSyncedTurnID: "turn-1",
                    updatedAt: t1
                ),
            ],
            turns: [PersistedAgentTurn(from: turn1)]
        )

        let thread2 = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: id2,
                title: "Refactor Rust parser",
                workingDirectory: "/tmp/project-b",
                activeProviderID: .codex,
                turnCount: 2,
                lastPreview: "Refactored lexer",
                createdAt: t2,
                updatedAt: t2,
                isPinned: false
            ),
            providerBindings: [:],
            turns: []
        )

        try await store.saveThread(thread1)
        try await store.saveThread(thread2)

        // Verify WAL mode, schema version, and private POSIX permissions (0o700 dir, 0o600 sqlite db).
        let journal = await store.journalMode()
        XCTAssertEqual(journal, "wal")
        let version = await store.schemaVersion()
        XCTAssertEqual(version, AgentThreadStore.currentSchemaVersion)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: storeDir.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let dbFileAttrs = try FileManager.default.attributesOfItem(atPath: store.databaseURL.path)
        XCTAssertEqual((dbFileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Current Folder scope defaults to matching directory only.
        let folderA = await store.listSummaries(workingDirectory: "/tmp/project-a", includeAllDirectories: false)
        XCTAssertEqual(folderA.map(\.id), [id1])

        // All Folders scope returns newest first.
        let allFolders = await store.listSummaries(workingDirectory: "/tmp/project-a", includeAllDirectories: true)
        XCTAssertEqual(allFolders.map(\.id), [id2, id1])

        // Search query filters across title/preview/provider.
        let queryMatches = await store.listSummaries(workingDirectory: "/tmp/project-a", includeAllDirectories: true, query: "swift")
        XCTAssertEqual(queryMatches.map(\.id), [id1])

        // Pin moves older thread above newer thread.
        try await store.togglePin(id: id1)
        let afterPin = await store.listSummaries(workingDirectory: "/tmp/project-a", includeAllDirectories: true)
        XCTAssertEqual(afterPin.map(\.id), [id1, id2])
        XCTAssertTrue(afterPin[0].isPinned)

        // Rename updates summary and FTS index.
        try await store.renameThread(id: id1, title: "Concurrency Fix")
        let loaded = await store.loadThread(id: id1)
        XCTAssertEqual(loaded?.summary.title, "Concurrency Fix")
        XCTAssertEqual(loaded?.turns.count, 1)
        XCTAssertEqual(loaded?.turns.first?.items.count, 3)
        let renamedSearch = await store.listSummaries(includeAllDirectories: true, query: "Concurrency")
        XCTAssertEqual(renamedSearch.map(\.id), [id1])

        // Delete removes thread and cascades related rows.
        try await store.deleteThread(id: id2)
        let remaining = await store.listSummaries(workingDirectory: "/tmp/project-a", includeAllDirectories: true)
        XCTAssertEqual(remaining.map(\.id), [id1])
        let loadedDeleted = await store.loadThread(id: id2)
        XCTAssertNil(loadedDeleted)
    }

    func testSQLiteFullTextSearchAcrossHistoricalMessageBodyAndCJK() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("FTSStore", isDirectory: true))
        let id = UUID()
        let thread = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: id,
                title: "Generic Chat",
                workingDirectory: "/tmp/repo",
                activeProviderID: .antigravity,
                turnCount: 2,
                lastPreview: "All done!"
            ),
            providerBindings: [:],
            turns: [
                PersistedAgentTurn(from: AgentTurn(
                    id: "t1",
                    providerID: .antigravity,
                    userText: "Investigate crash",
                    status: .completed(.endTurn),
                    items: [
                        .assistantText(
                            id: "a1",
                            text: "Found ZEBRA_UNIQUE_TOKEN in the 内存泄漏排查方案 report.",
                            isStreaming: false
                        ),
                    ]
                )),
                PersistedAgentTurn(from: AgentTurn(
                    id: "t2",
                    providerID: .antigravity,
                    userText: "Thanks",
                    status: .completed(.endTurn),
                    items: [.assistantText(id: "a2", text: "All done!", isStreaming: false)]
                )),
            ]
        )
        try await store.saveThread(thread)

        // FTS5 prefix match inside historical turn 1 body (absent from title & lastPreview).
        let enMatches = await store.listSummaries(workingDirectory: "/tmp/repo", query: "zebra")
        XCTAssertEqual(enMatches.map(\.id), [id])

        // CJK substring match inside historical turn 1 body.
        let cjkMatches = await store.listSummaries(workingDirectory: "/tmp/repo", query: "泄漏排查")
        XCTAssertEqual(cjkMatches.map(\.id), [id])

        // Special punctuation / FTS operators must not throw or crash.
        let weirdMatches = await store.listSummaries(workingDirectory: "/tmp/repo", query: "foo:bar(\"baz\")* OR NOT")
        XCTAssertTrue(weirdMatches.isEmpty)
    }

    func testSQLiteColdReopenIncrementalTurnUpsertAndCascadeDelete() async throws {
        let storeDir = tempDir.appendingPathComponent("ColdReopenStore", isDirectory: true)
        let id = UUID()

        let store1 = AgentThreadStore(baseDirectory: storeDir)
        var thread = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: id,
                title: "Incremental Thread",
                workingDirectory: "/tmp/inc",
                activeProviderID: .antigravity,
                turnCount: 1,
                lastPreview: "Turn 1"
            ),
            providerBindings: [
                "antigravity": ProviderSessionBinding(providerID: .antigravity, nativeSessionID: "s1", lastSyncedTurnID: "t1"),
            ],
            turns: [
                PersistedAgentTurn(from: AgentTurn(
                    id: "t1",
                    providerID: .antigravity,
                    userText: "First",
                    status: .completed(.endTurn),
                    items: [.assistantText(id: "a1", text: "Turn 1", isStreaming: false)]
                )),
            ]
        )
        try await store1.saveThread(thread)

        // Append turn 2 and add Codex binding.
        thread.summary.turnCount = 2
        thread.summary.activeProviderID = .codex
        thread.summary.lastPreview = "Turn 2"
        thread.providerBindings["codex"] = ProviderSessionBinding(providerID: .codex, nativeSessionID: "c1", lastSyncedTurnID: "t2")
        thread.turns.append(
            PersistedAgentTurn(from: AgentTurn(
                id: "t2",
                providerID: .codex,
                userText: "Second",
                status: .completed(.endTurn),
                items: [.assistantText(id: "a2", text: "Turn 2", isStreaming: false)]
            ))
        )
        try await store1.saveThread(thread)

        // Cold reopen from disk with a brand-new AgentThreadStore instance.
        let store2 = AgentThreadStore(baseDirectory: storeDir)
        let reopened = await store2.loadThread(id: id)
        XCTAssertEqual(reopened?.turns.map(\.id), ["t1", "t2"])
        XCTAssertEqual(reopened?.providerBindings.count, 2)
        XCTAssertEqual(reopened?.summary.activeProviderID, .codex)

        try await store2.deleteThread(id: id)
        let deleted = await store2.loadThread(id: id)
        XCTAssertNil(deleted)
    }

    // MARK: - AgentContextHandoffBuilder

    func testContextHandoffBuilderOmitsThinkingAndRespectsBudgetWhilePreservingFirstTurn() {
        let firstTurn = AgentTurn(
            id: "t0",
            providerID: .antigravity,
            userText: "PRIMARY_GOAL: Build a zero-copy parser",
            status: .completed(.endTurn),
            items: [
                .thinking(id: "th0", text: "SECRET_INTERNAL_CHAIN_OF_THOUGHT", isStreaming: false),
                .toolCall(AgentToolCallSnapshot(
                    id: "c0",
                    title: "Edit Lexer.swift",
                    kind: .edit,
                    status: .completed,
                    diffs: [AgentFileDiff(path: "Sources/Lexer.swift", oldText: "a", newText: "b")]
                )),
                .assistantText(id: "a0", text: "Started implementing Lexer.swift.", isStreaming: false),
            ]
        )

        var turns = [firstTurn]
        for idx in 1...12 {
            turns.append(AgentTurn(
                id: "t\(idx)",
                providerID: .antigravity,
                userText: "Middle turn \(idx) " + String(repeating: "x", count: 400),
                status: .completed(.endTurn),
                items: [
                    .assistantText(id: "a\(idx)", text: "Assistant response \(idx) " + String(repeating: "y", count: 400), isStreaming: false),
                ]
            ))
        }
        turns.append(AgentTurn(
            id: "tLast",
            providerID: .antigravity,
            userText: "LATEST_CONTEXT_QUESTION",
            status: .completed(.endTurn),
            items: [
                .assistantText(id: "aLast", text: "LATEST_ASSISTANT_ANSWER", isStreaming: false),
            ]
        ))

        let wire = AgentContextHandoffBuilder.buildWirePrompt(
            priorTurns: turns,
            fromProvider: .antigravity,
            toProvider: .codex,
            newUserMessage: "Continue from here",
            maxCharacters: 3_000
        )

        XCTAssertTrue(wire.contains("<prior_conversation_handoff>"))
        XCTAssertTrue(wire.contains("Antigravity"))
        XCTAssertTrue(wire.contains("Codex"))
        XCTAssertTrue(wire.contains("PRIMARY_GOAL: Build a zero-copy parser"))
        XCTAssertTrue(wire.contains("Sources/Lexer.swift"))
        XCTAssertTrue(wire.contains("LATEST_CONTEXT_QUESTION"))
        XCTAssertTrue(wire.contains("LATEST_ASSISTANT_ANSWER"))
        XCTAssertTrue(wire.contains("omitted for context budget"))
        XCTAssertFalse(wire.contains("SECRET_INTERNAL_CHAIN_OF_THOUGHT"))
        XCTAssertTrue(wire.hasSuffix("Continue from here"))
    }

    // MARK: - End-to-End Cross-Agent Switch & Handoff

    @MainActor
    func testCrossAgentSwitchPreservesTimelineInjectsHandoffOnceAndClearsAfterTurn() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("StoreSwitch", isDirectory: true))
        let agyAdapter = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-1")
        let codexAdapter = HistoryMockAdapter(providerID: .codex, sessionID: "codex-1")
        let agyAdapter2 = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-2")
        var agyFactoryCalls = 0

        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { provider in
                switch provider {
                case .antigravity:
                    agyFactoryCalls += 1
                    return agyFactoryCalls == 1 ? agyAdapter : agyAdapter2
                case .codex:
                    return codexAdapter
                default:
                    return nil
                }
            }
        )

        controller.startIfNeeded()
        controller.sendUserMessage("Initial Antigravity question")

        try await waitUntil {
            controller.state.turns.count == 1 && !controller.state.isBusy
        }

        let firstPrompts = await agyAdapter.sentPrompts
        XCTAssertEqual(firstPrompts.count, 1)
        XCTAssertEqual(firstPrompts[0].text, "Initial Antigravity question")

        // Switch Antigravity -> Codex while idle.
        await controller.switchProviderAsync(to: .codex)
        XCTAssertEqual(controller.providerID, .codex)
        XCTAssertEqual(controller.state.turns.count, 1, "Prior timeline must stay intact")
        XCTAssertEqual(controller.state.pendingHandoffFrom, .antigravity)

        // Verify `.handoff` row is emitted in flattened timeline rows.
        let flattened = AgentTimelineRow.flatten(turns: controller.state.turns, expandedRowIDs: [])
        XCTAssertTrue(flattened.contains {
            if case .handoff(_, .antigravity, .codex) = $0 { return true }
            return false
        })

        // Send first prompt to Codex: wire gets handoff preamble, UI keeps clean user text.
        controller.sendUserMessage("Continue in Codex")
        try await waitUntil {
            controller.state.turns.count == 2 && !controller.state.isBusy
        }
        XCTAssertEqual(controller.state.turns[1].userText, "Continue in Codex")
        XCTAssertNil(controller.state.pendingHandoffFrom, "Handoff flag must clear after successful turn")

        let codexPrompts1 = await codexAdapter.sentPrompts
        XCTAssertEqual(codexPrompts1.count, 1)
        XCTAssertTrue(codexPrompts1[0].text.contains("<prior_conversation_handoff>"))
        XCTAssertTrue(codexPrompts1[0].text.contains("Initial Antigravity question"))
        XCTAssertTrue(codexPrompts1[0].text.hasSuffix("Continue in Codex"))

        // Second prompt to Codex must NOT repeat handoff preamble.
        controller.sendUserMessage("Follow-up in Codex")
        try await waitUntil {
            controller.state.turns.count == 3 && !controller.state.isBusy
        }
        let codexPrompts2 = await codexAdapter.sentPrompts
        XCTAssertEqual(codexPrompts2.count, 2)
        XCTAssertEqual(codexPrompts2[1].text, "Follow-up in Codex")

        // Switching back to Antigravity after Codex added turns cannot reuse stale agy-1.
        await controller.switchProviderAsync(to: .antigravity)
        XCTAssertEqual(controller.providerID, .antigravity)
        XCTAssertEqual(controller.state.pendingHandoffFrom, .codex)
        let agy2Starts = await agyAdapter2.startedRequests
        XCTAssertEqual(agy2Starts.count, 1)
        XCTAssertNil(agy2Starts[0].resumeSessionID, "Stale provider binding must not be resumed directly")

        try await closeController(controller)
    }

    @MainActor
    func testSwitchProviderBlockedWhileBusy() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("StoreBusy", isDirectory: true))
        let busyAdapter = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-busy", holdTurnUntilReleased: true)

        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { _ in busyAdapter }
        )

        controller.startIfNeeded()
        controller.sendUserMessage("Long running request")
        try await waitUntil { controller.state.isBusy }

        await controller.switchProviderAsync(to: .codex)
        XCTAssertEqual(controller.providerID, .antigravity, "Provider must not switch while turn is active")

        await busyAdapter.releaseHeldTurn()
        try await waitUntil { !controller.state.isBusy }
        try await closeController(controller)
    }

    // MARK: - Same-Provider Restore & Fallback Handoff

    @MainActor
    func testRestoringSavedThreadResumesNativelyWithoutHandoffAndSuppressesReplay() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("StoreRestore", isDirectory: true))
        let adapter1 = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-persist-1")

        let controller1 = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { _ in adapter1 }
        )
        controller1.startIfNeeded()
        controller1.sendUserMessage("Remember code 4242")
        try await waitUntil { controller1.state.turns.count == 1 && !controller1.state.isBusy }
        let savedThreadID = controller1.state.threadID
        try await closeController(controller1)

        // Restore in a fresh pane controller using saved `threadID`.
        let adapter2 = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-persist-1")
        let controller2 = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadID: savedThreadID,
            threadStore: store,
            adapterFactory: { _ in adapter2 }
        )
        controller2.startIfNeeded()
        try await waitUntil {
            if case .ready = controller2.state.connectionState { return true }
            return false
        }

        XCTAssertEqual(controller2.state.turns.count, 1)
        XCTAssertEqual(controller2.state.turns[0].userText, "Remember code 4242")
        XCTAssertNil(controller2.state.pendingHandoffFrom)

        let startReqs = await adapter2.startedRequests
        XCTAssertEqual(startReqs.count, 1)
        XCTAssertEqual(startReqs[0].resumeSessionID, "agy-persist-1")
        XCTAssertTrue(startReqs[0].suppressHistoryReplay)

        controller2.sendUserMessage("What was the code?")
        try await waitUntil { controller2.state.turns.count == 2 && !controller2.state.isBusy }
        let prompts = await adapter2.sentPrompts
        XCTAssertEqual(prompts.last?.text, "What was the code?", "Native resume must not inject handoff preamble")

        try await closeController(controller2)
    }

    @MainActor
    func testExpiredNativeSessionFallbackTriggersPortableHandoff() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("StoreFallback", isDirectory: true))
        let adapter1 = HistoryMockAdapter(providerID: .codex, sessionID: "codex-old")

        let controller1 = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { _ in adapter1 }
        )
        controller1.startIfNeeded()
        controller1.sendUserMessage("Remember codex secret")
        try await waitUntil { controller1.state.turns.count == 1 && !controller1.state.isBusy }
        let savedThreadID = controller1.state.threadID
        try await closeController(controller1)

        // Simulate expired session where adapter falls back to a fresh native session.
        let fallbackAdapter = HistoryMockAdapter(
            providerID: .codex,
            sessionID: "codex-fresh",
            simulateFallbackToNewSession: true
        )
        let controller2 = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: tempDir.path,
            threadID: savedThreadID,
            threadStore: store,
            adapterFactory: { _ in fallbackAdapter }
        )
        controller2.startIfNeeded()
        try await waitUntil {
            if case .ready = controller2.state.connectionState { return true }
            return false
        }

        XCTAssertEqual(controller2.state.pendingHandoffFrom, .codex)

        controller2.sendUserMessage("Continue please")
        try await waitUntil { controller2.state.turns.count == 2 && !controller2.state.isBusy }
        let prompts = await fallbackAdapter.sentPrompts
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].text.contains("<prior_conversation_handoff>"))
        XCTAssertTrue(prompts[0].text.contains("Remember codex secret"))

        try await closeController(controller2)
    }

    @MainActor
    func testLoadThreadSwitchesConversationAndUpdatesWorkingDirectory() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("StoreSwitchThread", isDirectory: true))
        let otherDir = tempDir.appendingPathComponent("OtherRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

        let archivedID = UUID()
        let archivedThread = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: archivedID,
                title: "Other repo debugging",
                workingDirectory: otherDir.path,
                activeProviderID: .codex,
                turnCount: 1,
                lastPreview: "Found bug"
            ),
            providerBindings: [
                NativeAgentProviderID.codex.rawValue: ProviderSessionBinding(
                    providerID: .codex,
                    nativeSessionID: "codex-other-1",
                    lastSyncedTurnID: "turn-other-1"
                ),
            ],
            turns: [
                PersistedAgentTurn(from: AgentTurn(
                    id: "turn-other-1",
                    providerID: .codex,
                    userText: "Inspect other repo",
                    status: .completed(.endTurn),
                    items: [.assistantText(id: "a-other", text: "Found bug", isStreaming: false)]
                )),
            ]
        )
        try await store.saveThread(archivedThread)

        let agyAdapter = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-current")
        let codexAdapter = HistoryMockAdapter(providerID: .codex, sessionID: "codex-other-1")

        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { provider in
                provider == .codex ? codexAdapter : agyAdapter
            }
        )
        controller.startIfNeeded()
        controller.sendUserMessage("Current repo chat")
        try await waitUntil { controller.state.turns.count == 1 && !controller.state.isBusy }
        let originalThreadID = controller.state.threadID

        // Load saved thread from another folder & provider.
        await controller.loadThreadAsync(id: archivedID)

        XCTAssertEqual(controller.state.threadID, archivedID)
        XCTAssertEqual(controller.providerID, .codex)
        XCTAssertEqual(controller.workingDirectory, otherDir.path)
        XCTAssertEqual(controller.state.turns.count, 1)
        XCTAssertEqual(controller.state.turns[0].userText, "Inspect other repo")

        // Verify original thread was auto-persisted before switching away.
        let persistedOriginal = await store.loadThread(id: originalThreadID)
        XCTAssertEqual(persistedOriginal?.turns.first?.userText, "Current repo chat")

        try await closeController(controller)
    }

    // MARK: - ACP session/resume & replay suppression

    func testACPAdapterPrefersSessionResumeAndSuppressesLoadReplay() async throws {
        // Case 1: Agent advertises sessionCapabilities.resume -> calls session/resume.
        let transport1 = HistoryInMemoryTransport()
        transport1.setOnSend { line in
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = json["id"],
                  let method = json["method"] as? String else { return }
            switch method {
            case "initialize":
                try? transport1.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "protocolVersion": 1,
                        "agentCapabilities": [
                            "loadSession": true,
                            "sessionCapabilities": ["resume": [:]],
                        ],
                    ],
                ])
            case "session/resume":
                try? transport1.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["sessionId": "resumed-1"],
                ])
            default:
                break
            }
        }
        let adapter1 = ACPAdapter(providerID: .antigravity, transportFactory: { _ in transport1 })
        let res1 = try await adapter1.startSession(.init(
            workingDirectory: tempDir.path,
            resumeSessionID: "resumed-1",
            suppressHistoryReplay: true,
            permissionMode: .ask
        ))
        XCTAssertEqual(res1.sessionID, "resumed-1")
        XCTAssertFalse(res1.didFallbackToNewSession)
        XCTAssertEqual(transport1.recordedMethods(), ["initialize", "session/resume"])
        await adapter1.stop()

        // Case 2: Agent only supports session/load -> suppresses replayed message chunks during load.
        let transport2 = HistoryInMemoryTransport()
        transport2.setOnSend { line in
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = json["id"],
                  let method = json["method"] as? String else { return }
            switch method {
            case "initialize":
                try? transport2.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "protocolVersion": 1,
                        "agentCapabilities": ["loadSession": true],
                    ],
                ])
            case "session/load":
                try? transport2.pushIncoming([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "loaded-1",
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": ["type": "text", "text": "REPLAYED_NOISE"],
                        ],
                    ],
                ])
                try? transport2.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["sessionId": "loaded-1"],
                ])
            default:
                break
            }
        }
        let adapter2 = ACPAdapter(providerID: .antigravity, transportFactory: { _ in transport2 })
        let collector = Task { () -> [AgentSessionEvent] in
            var received: [AgentSessionEvent] = []
            for await ev in adapter2.events {
                received.append(ev)
            }
            return received
        }
        let res2 = try await adapter2.startSession(.init(
            workingDirectory: tempDir.path,
            resumeSessionID: "loaded-1",
            suppressHistoryReplay: true,
            permissionMode: .ask
        ))
        XCTAssertEqual(res2.sessionID, "loaded-1")
        XCTAssertFalse(res2.didFallbackToNewSession)
        await adapter2.stop()
        let receivedEvents = await collector.value

        let leakedReplay = receivedEvents.contains {
            if case let .textDelta(_, _, delta) = $0 { return delta.contains("REPLAYED_NOISE") }
            return false
        }
        XCTAssertFalse(leakedReplay, "Replayed chunks during session/load must be suppressed when local history is already rendered")
    }

    // MARK: - SavedWorkspace v10 Backward Compatibility

    func testSavedWorkspaceV10AgentSessionThreadIDCompatibility() throws {
        let paneID = UUID()
        let tabID = UUID()
        let threadID = UUID()

        let tab = SavedWorkspace.Tab(
            id: tabID,
            layout: .panel(paneID),
            panes: [
                SavedWorkspace.Pane(
                    id: paneID,
                    kind: .agentSession,
                    name: nil,
                    title: "Antigravity",
                    cwd: "/tmp",
                    agentSession: SavedWorkspace.AgentSession(
                        providerID: "antigravity",
                        threadID: nil,
                        sessionID: "s1"
                    )
                ),
            ],
            focusedPaneID: paneID,
            customTitle: nil,
            autoResize: [:],
            detachedPaneIDs: [],
            activeDetachedPaneID: nil,
            floating: nil,
            floatingSizes: [:]
        )

        // Legacy v10 snapshot without `threadID`.
        let legacyWorkspace = SavedWorkspace(selectedTabID: tabID, tabs: [tab])
        let legacyData = try JSONEncoder().encode(legacyWorkspace)
        let decodedLegacy = try JSONDecoder().decode(SavedWorkspace.self, from: legacyData)
        try decodedLegacy.validate()
        XCTAssertNil(decodedLegacy.tabs[0].panes[0].agentSession?.threadID)

        // New v10 snapshot with `threadID`.
        var updated = decodedLegacy
        updated.tabs[0].panes[0].agentSession?.threadID = threadID
        let encoded = try JSONEncoder().encode(updated)
        let roundTripped = try JSONDecoder().decode(SavedWorkspace.self, from: encoded)
        try roundTripped.validate()
        XCTAssertEqual(roundTripped.tabs[0].panes[0].agentSession?.threadID, threadID)
    }

    @MainActor
    func testClosingSearchableFloatingPickersRestoresComposerFirstResponder() async throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("FocusStore", isDirectory: true))
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { _ in nil }
        )
        hostWindow.contentView = controller.hostView
        controller.hostView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.fitToSize()
        hostWindow.makeKeyAndOrderFront(nil)
        hostWindow.makeFirstResponder(controller.focusTargetView)
        XCTAssertTrue(hostWindow.firstResponder === controller.focusTargetView)

        // 1. Model picker open & close restores Composer textView as firstResponder.
        let modelPicker = AgentModelPickerPopoverController(
            models: [NativeAgentModelInfo(id: "m1", displayName: "Model 1")],
            selectedModelID: "m1",
            selectedReasoningEffort: nil,
            previousFirstResponder: controller.focusTargetView,
            onCommit: { _, _ in }
        )
        modelPicker.show(relativeTo: controller.hostView)
        try await Task.sleep(for: .milliseconds(50))
        modelPicker.close()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(modelPicker.isShown)
        XCTAssertTrue(hostWindow.firstResponder === controller.focusTargetView)

        // 2. Unified Command Palette showing Agent Sessions page restores Composer firstResponder on dismiss.
        let paletteController = CommandPaletteWindowController()
        paletteController.onDismiss = {
            hostWindow.makeKeyAndOrderFront(nil)
            if hostWindow.firstResponder === controller.focusTargetView {
                hostWindow.makeFirstResponder(nil)
            }
            hostWindow.makeFirstResponder(controller.focusTargetView)
        }
        let sessionsPage = AgentSessionsPalettePage.makePage(
            workingDirectory: tempDir.path,
            activeThreadID: controller.state.threadID,
            threadStore: store,
            onSelectThread: { _ in }
        )
        paletteController.showPage(sessionsPage, relativeTo: hostWindow)
        try await Task.sleep(for: .milliseconds(50))
        paletteController.dismiss()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(hostWindow.firstResponder === controller.focusTargetView)

        hostWindow.orderOut(nil)
        try await closeController(controller)
    }

    @MainActor
    func testMultiLevelCommandPaletteDrillDownScopePinDeleteAndPop() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("PaletteSessionsStore", isDirectory: true))
        let idA = UUID()
        let idB = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_001_000)

        try await store.saveThread(PersistedAgentThread(
            summary: AgentThreadSummary(
                id: idA,
                title: "Folder A Session",
                workingDirectory: "/tmp/folder-a",
                activeProviderID: .antigravity,
                turnCount: 1,
                lastPreview: "A reply",
                createdAt: t1,
                updatedAt: t1
            ),
            providerBindings: [:],
            turns: []
        ))
        try await store.saveThread(PersistedAgentThread(
            summary: AgentThreadSummary(
                id: idB,
                title: "Folder B Session",
                workingDirectory: "/tmp/folder-b",
                activeProviderID: .codex,
                turnCount: 2,
                lastPreview: "B reply",
                createdAt: t2,
                updatedAt: t2
            ),
            providerBindings: [:],
            turns: []
        ))

        var dismissCount = 0
        var openedSummary: AgentThreadSummary?
        let rootCommand = AppCommand(
            id: "agent.sessions",
            title: "Agent Sessions",
            shortcut: nil,
            isEnabled: true,
            opensSubpage: {
                AgentSessionsPalettePage.makePage(
                    workingDirectory: "/tmp/folder-a",
                    activeThreadID: idA,
                    threadStore: store,
                    onSelectThread: { summary in openedSummary = summary }
                )
            },
            perform: {}
        )

        let view = CommandPaletteView(commands: [rootCommand])
        view.onDismiss = { dismissCount += 1 }
        view.onPerformCommand = { cmd in cmd.perform() }

        // Return on Root command pushes Agent Sessions sub-page instead of dismissing.
        let returnEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 36, characters: "\r"))
        XCTAssertTrue(view.handleKeyDown(returnEvent))
        XCTAssertEqual(dismissCount, 0)
        XCTAssertTrue(view.isShowingSubpage)
        XCTAssertEqual(view.currentPageID, AgentSessionsPalettePage.pageID)
        XCTAssertTrue(view.canPopPage)

        // Default scope shows only Current Folder (/tmp/folder-a).
        try await waitUntil { view.displayedCommandIDs == ["agent.session.\(idA.uuidString)"] }

        // Tab switches to All Folders -> shows newest first (idB, idA).
        let tabEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 48, characters: "\t"))
        XCTAssertTrue(view.handleKeyDown(tabEvent))
        try await waitUntil {
            view.displayedCommandIDs == ["agent.session.\(idB.uuidString)", "agent.session.\(idA.uuidString)"]
        }

        // Down arrow selects idA, then ⌘P pins idA to the top.
        let downEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 125, characters: ""))
        XCTAssertTrue(view.handleKeyDown(downEvent))
        XCTAssertEqual(view.selectedCommandID, "agent.session.\(idA.uuidString)")

        let pinEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 35, characters: "p", modifiers: .command))
        XCTAssertTrue(view.handleKeyDown(pinEvent))
        try await waitUntil {
            view.displayedCommandIDs == ["agent.session.\(idA.uuidString)", "agent.session.\(idB.uuidString)"]
        }

        // ⌘⌫ deletes currently selected idA.
        let deleteEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 51, characters: "\u{7f}", modifiers: .command))
        XCTAssertTrue(view.handleKeyDown(deleteEvent))
        try await waitUntil {
            view.displayedCommandIDs == ["agent.session.\(idB.uuidString)"]
        }

        // Return opens remaining session idB.
        XCTAssertTrue(view.handleKeyDown(returnEvent))
        XCTAssertEqual(openedSummary?.id, idB)

        // First Escape pops back to Root; second Escape dismisses.
        let escEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 53, characters: "\u{1b}"))
        XCTAssertTrue(view.handleKeyDown(escEvent))
        XCTAssertFalse(view.isShowingSubpage)
        XCTAssertEqual(dismissCount, 0)

        XCTAssertTrue(view.handleKeyDown(escEvent))
        XCTAssertEqual(dismissCount, 1)
    }

    @MainActor
    func testStandaloneSessionsPalettePageEscapeDismissesDirectly() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("StandalonePaletteStore", isDirectory: true))
        let page = AgentSessionsPalettePage.makePage(
            workingDirectory: tempDir.path,
            threadStore: store,
            onSelectThread: { _ in }
        )

        var dismissed = false
        let view = CommandPaletteView()
        view.onDismiss = { dismissed = true }
        view.pushPage(page, standalone: true)

        XCTAssertTrue(view.isShowingSubpage)
        XCTAssertFalse(view.canPopPage)

        let escEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 53, characters: "\u{1b}"))
        XCTAssertTrue(view.handleKeyDown(escEvent))
        XCTAssertTrue(dismissed)
    }

    @MainActor
    func testCommandPaletteCustomSizeOriginAboveViewAndRestoreDefaultSize() async throws {
        let controller = CommandPaletteWindowController()
        let panel = try XCTUnwrap(controller.window)
        let parentWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1100, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let anchorView = NSView(frame: NSRect(x: 160, y: 24, width: 720, height: 110))
        parentWindow.contentView?.addSubview(anchorView)
        parentWindow.makeKeyAndOrderFront(nil)

        let page = AgentComposerCommandsPalettePage.makePage(
            providerName: "Antigravity",
            isBusy: false,
            availableCommands: [],
            makeSessionsPage: { AgentSessionsPalettePage.emptyPlaceholder() },
            onOpenAgentPicker: {},
            onOpenModelPicker: {},
            onOpenPermissionPicker: {},
            onNewSession: {},
            onStopTurn: {},
            onInsertSlashCommand: { _ in }
        )

        // 1. Explicit size & coordinates via CommandPalettePresentation.frame(origin:size:).
        let explicitSize = NSSize(width: 700, height: 340)
        controller.showPage(
            page,
            relativeTo: parentWindow,
            presentation: .frame(origin: NSPoint(x: 200, y: 220), size: explicitSize)
        )
        XCTAssertEqual(panel.contentView?.bounds.width ?? 0, 700, accuracy: 0.5)
        XCTAssertEqual(panel.contentView?.bounds.height ?? 0, 340, accuracy: 0.5)

        // 2. Positioned directly above an anchor view (e.g. Composer card).
        controller.showPage(
            page,
            relativeTo: parentWindow,
            presentation: .above(anchorView, width: 720, height: 320, spacing: 8)
        )
        let anchorScreen = parentWindow.convertToScreen(anchorView.convert(anchorView.bounds, to: nil))
        XCTAssertEqual(panel.contentView?.bounds.width ?? 0, 720, accuracy: 0.5)
        XCTAssertEqual(panel.contentView?.bounds.height ?? 0, 320, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(panel.frame.minY, anchorScreen.maxY, "Palette must sit above the Composer anchor view")

        // 3. Reopening default centered Command Palette restores 620x560 size.
        controller.show(
            commands: [AppCommand(id: "one", title: "One", shortcut: nil, isEnabled: true) {}],
            relativeTo: parentWindow
        )
        XCTAssertEqual(panel.contentView?.bounds.width ?? 0, 620, accuracy: 0.5)
        XCTAssertEqual(panel.contentView?.bounds.height ?? 0, 560, accuracy: 0.5)

        controller.dismiss()
        parentWindow.orderOut(nil)
    }

    @MainActor
    func testComposerCommandsInitialPageDrillsDownToSessionsAndInsertsSlashCommand() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("ComposerCommandsStore", isDirectory: true))
        let threadID = UUID()
        try await store.saveThread(PersistedAgentThread(
            summary: AgentThreadSummary(
                id: threadID,
                title: "Previous Chat",
                workingDirectory: tempDir.path,
                activeProviderID: .antigravity,
                turnCount: 1,
                lastPreview: "Hello"
            ),
            providerBindings: [:],
            turns: []
        ))

        var insertedText: String?
        let commandsPage = AgentComposerCommandsPalettePage.makePage(
            providerName: "Antigravity",
            isBusy: false,
            availableCommands: [AgentSlashCommand(name: "compact", description: "Compact history", inputHint: nil)],
            makeSessionsPage: {
                AgentSessionsPalettePage.makePage(
                    workingDirectory: self.tempDir.path,
                    threadStore: store,
                    onSelectThread: { _ in }
                )
            },
            onOpenAgentPicker: {},
            onOpenModelPicker: {},
            onOpenPermissionPicker: {},
            onNewSession: {},
            onStopTurn: {},
            onInsertSlashCommand: { insertedText = $0 }
        )

        var dismissCount = 0
        let view = CommandPaletteView()
        view.onDismiss = { dismissCount += 1 }
        view.onPerformCommand = { cmd in cmd.perform() }
        view.pushPage(commandsPage, standalone: true)

        try await waitUntil {
            view.displayedCommandIDs.contains("composer.sessions")
                && view.displayedCommandIDs.contains("composer.slash.compact")
        }
        XCTAssertEqual(view.currentPageID, AgentComposerCommandsPalettePage.pageID)
        XCTAssertFalse(view.canPopPage)

        // Return on first item (`sessions`) drills down into Agent Sessions in place!
        let returnEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 36, characters: "\r"))
        XCTAssertTrue(view.handleKeyDown(returnEvent))
        XCTAssertEqual(view.currentPageID, AgentSessionsPalettePage.pageID)
        XCTAssertTrue(view.canPopPage)
        XCTAssertEqual(dismissCount, 0)
        try await waitUntil { view.displayedCommandIDs == ["agent.session.\(threadID.uuidString)"] }

        // Escape pops from Agent Sessions back to Composer Commands.
        let escEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 53, characters: "\u{1b}"))
        XCTAssertTrue(view.handleKeyDown(escEvent))
        XCTAssertEqual(view.currentPageID, AgentComposerCommandsPalettePage.pageID)
        XCTAssertFalse(view.canPopPage)
        XCTAssertEqual(dismissCount, 0)

        // Reload with initialQuery "compact" -> exact title match ranks first, Return inserts "/compact ".
        view.pushPage(commandsPage, standalone: true, initialQuery: "compact")
        try await waitUntil { view.selectedCommandID == "composer.slash.compact" }
        XCTAssertTrue(view.handleKeyDown(returnEvent))
        XCTAssertEqual(insertedText, "/compact ")
    }

    @MainActor
    func testFloatingAgentPaneHitTestsComposerControlsWithoutDoubleFlip() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("FloatingHitTestStore", isDirectory: true))
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { _ in nil }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1000, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        window.contentView = parent

        for overlayOnly in [false, true] {
            let rootView = WorkspaceRootView(frame: parent.bounds)
            rootView.isFloatingOverlayOnly = overlayOnly
            parent.addSubview(rootView)
            rootView.layoutSubtreeIfNeeded()

            let targetFrame = rootView.floatingPaneTargetFrame()
            rootView.installFloatingPaneView(controller.hostView, initialFrame: targetFrame, animated: false)
            rootView.layoutSubtreeIfNeeded()

            let hostView = try XCTUnwrap(controller.hostView as? AgentSessionHostView)
            let composer = hostView.composerView
            let targets: [(String, NSView)] = [
                ("modelPill", composer.modelPickerAnchorView),
                ("agentBadge", hostView.headerView.agentPickerAnchorView),
                ("permissionPill", composer.permissionPickerAnchorView),
                ("textView", composer.textView),
            ]

            for (name, target) in targets {
                let centerInTarget = NSPoint(x: target.bounds.midX, y: target.bounds.midY)
                let pointInParent = target.convert(centerInTarget, to: parent)
                let hit = try XCTUnwrap(rootView.hitTest(pointInParent), "Expected hit for \(name) (overlayOnly=\(overlayOnly))")
                XCTAssertTrue(
                    hit === target || hit.isDescendant(of: target),
                    "Expected hit for \(name) (overlayOnly=\(overlayOnly)) to be inside \(type(of: target)), got \(type(of: hit))"
                )
            }

            rootView.removeFloatingPaneView()
            rootView.removeFromSuperview()
        }

        try await closeController(controller)
    }

    func testLocalSkillNameIndexDiscoversFrontmatterSymlinksAndPlugins() throws {
        let fm = FileManager.default
        let fakeHome = tempDir.appendingPathComponent("FakeHome", isDirectory: true)
        let fakeWorkspace = tempDir.appendingPathComponent("FakeWorkspace", isDirectory: true)
        let externalSkillTarget = tempDir.appendingPathComponent("ExternalSkillTarget", isDirectory: true)

        try fm.createDirectory(at: fakeHome.appendingPathComponent(".agents/skills", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeHome.appendingPathComponent(".gemini/config/plugins/demo-plugin/skills/plugin-tool", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeWorkspace.appendingPathComponent(".agents/skills/ws_skill_dir", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: externalSkillTarget, withIntermediateDirectories: true)

        try """
        ---
        name: "workspace-custom-skill"
        description: Workspace skill
        ---
        Body
        """.write(
            to: fakeWorkspace.appendingPathComponent(".agents/skills/ws_skill_dir/SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        try """
        ---
        name: plugin-tool-name
        ---
        Body
        """.write(
            to: fakeHome.appendingPathComponent(".gemini/config/plugins/demo-plugin/skills/plugin-tool/SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        try """
        ---
        name: symlinked-skill
        ---
        Body
        """.write(
            to: externalSkillTarget.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        try fm.createSymbolicLink(
            at: fakeHome.appendingPathComponent(".agents/skills/linked-alias"),
            withDestinationURL: externalSkillTarget
        )

        let discovered = LocalSkillNameIndex.discoverSkillNames(
            workingDirectory: fakeWorkspace.path,
            homeDirectory: fakeHome
        )

        XCTAssertTrue(discovered.contains("workspace-custom-skill"))
        XCTAssertTrue(discovered.contains("ws_skill_dir"))
        XCTAssertTrue(discovered.contains("plugin-tool-name"))
        XCTAssertTrue(discovered.contains("symlinked-skill"))
        XCTAssertTrue(discovered.contains("linked-alias"))
        XCTAssertFalse(discovered.contains("compact"))
    }

    func testACPPiAndCodexSlashCommandSkillClassification() {
        // 1. ACP available_commands_update classification via wire tags & known local skills.
        let acpParams: AgentJSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("available_commands_update"),
                "availableCommands": .array([
                    .object(["name": .string("compact"), "description": .string("Compact conversation")]),
                    .object(["name": .string("caveman"), "description": .string("Terse replies")]),
                    .object([
                        "name": .string("explicit-meta"),
                        "description": .string("Meta tagged skill"),
                        "_meta": .object(["isSkill": .bool(true)]),
                    ]),
                    .object([
                        "name": .string("skill:prefixed"),
                        "description": .string("Prefixed skill"),
                    ]),
                ]),
            ]),
        ])
        let acpEvent = ACPProtocol.parseSessionUpdate(
            acpParams,
            activeTurnID: nil,
            knownSkillNames: ["caveman"]
        )
        guard case let .commandsUpdated(acpCommands) = acpEvent else {
            return XCTFail("Expected commandsUpdated event")
        }
        XCTAssertEqual(acpCommands.map(\.displayName), ["compact", "caveman", "explicit-meta", "prefixed"])
        XCTAssertEqual(acpCommands.map(\.kind), [.command, .skill, .skill, .skill])
        XCTAssertEqual(acpCommands[3].resolvedInsertionText, "/skill:prefixed ")

        // 2. pi RPC get_commands classification.
        let piCommandsData: AgentJSONValue = .object([
            "commands": .array([
                .object(["name": .string("move"), "description": .string("Move session"), "source": .string("extension")]),
                .object(["name": .string("skill:ego-browser"), "description": .string("Browser automation"), "source": .string("skill")]),
            ]),
        ])
        let piCommands = PiRPCProtocol.parseAvailableCommands(piCommandsData)
        XCTAssertEqual(piCommands.count, 2)
        XCTAssertEqual(piCommands[0].displayName, "move")
        XCTAssertEqual(piCommands[0].kind, .command)
        XCTAssertEqual(piCommands[0].resolvedInsertionText, "/move ")
        XCTAssertEqual(piCommands[1].displayName, "ego-browser")
        XCTAssertEqual(piCommands[1].kind, .skill)
        XCTAssertEqual(piCommands[1].resolvedInsertionText, "/skill:ego-browser ")

        // 3. Codex skills/list parsing & leading invocation extraction.
        let codexSkillsRaw: AgentJSONValue = .object([
            "data": .array([
                .object([
                    "cwd": .string("/tmp/demo"),
                    "skills": .array([
                        .object([
                            "name": .string("flowdeck"),
                            "description": .string("Xcode build tool"),
                            "path": .string("/skills/flowdeck/SKILL.md"),
                            "enabled": .bool(true),
                        ]),
                        .object([
                            "name": .string("disabled-skill"),
                            "description": .string("Should be skipped"),
                            "path": .string("/skills/disabled/SKILL.md"),
                            "enabled": .bool(false),
                        ]),
                    ]),
                ]),
            ]),
        ])
        let codexSkills = CodexAppServerProtocol.parseSkills(codexSkillsRaw)
        XCTAssertEqual(codexSkills.count, 1)
        let codexCommands = CodexAppServerProtocol.slashCommands(from: codexSkills)
        XCTAssertEqual(codexCommands.first?.kind, .skill)
        XCTAssertEqual(codexCommands.first?.displayName, "flowdeck")
        XCTAssertEqual(codexCommands.first?.resolvedInsertionText, "/flowdeck ")

        let extracted = CodexAppServerProtocol.extractLeadingSkillInvocation(
            from: "/flowdeck build tests",
            skills: codexSkills
        )
        XCTAssertEqual(extracted?.skill.name, "flowdeck")
        XCTAssertEqual(extracted?.skill.path, "/skills/flowdeck/SKILL.md")
        XCTAssertEqual(extracted?.rewrittenText, "$flowdeck build tests")
    }

    @MainActor
    func testComposerCommandsPaletteRendersSkillBadgeAndInsertsResolvedToken() async throws {
        var insertedText: String?
        let page = AgentComposerCommandsPalettePage.makePage(
            providerName: "pi",
            isBusy: false,
            availableCommands: [
                AgentSlashCommand(name: "move", description: "Move session", inputHint: nil, kind: .command),
                AgentSlashCommand(
                    name: "skill:ego-browser",
                    description: "Browser automation",
                    inputHint: nil,
                    kind: .skill,
                    insertionText: "/skill:ego-browser "
                ),
            ],
            makeSessionsPage: { AgentSessionsPalettePage.emptyPlaceholder() },
            onOpenAgentPicker: {},
            onOpenModelPicker: {},
            onOpenPermissionPicker: {},
            onNewSession: {},
            onStopTurn: {},
            onInsertSlashCommand: { insertedText = $0 }
        )

        let allLoaded = await page.loadItems("", 0)
        let moveItem = try XCTUnwrap(allLoaded.first { $0.id == "composer.slash.move" })
        XCTAssertEqual(moveItem.symbol, "command")
        XCTAssertNil(moveItem.badge)

        let skillItem = try XCTUnwrap(allLoaded.first { $0.id == "composer.skill.ego-browser" })
        XCTAssertEqual(skillItem.title, "ego-browser")
        XCTAssertEqual(skillItem.symbol, "sparkles")
        XCTAssertEqual(skillItem.badge, .skill)

        // Searching "skill" matches skill items via badge text.
        let filteredBySkill = await page.loadItems("skill", 0)
        XCTAssertTrue(filteredBySkill.contains { $0.id == "composer.skill.ego-browser" })
        XCTAssertFalse(filteredBySkill.contains { $0.id == "composer.slash.move" })

        skillItem.perform()
        XCTAssertEqual(insertedText, "/skill:ego-browser ")
    }

    @MainActor
    func testComposerSkillsPaletteListsOnlySkillsAndInsertsResolvedToken() async throws {
        var insertedText: String?
        let page = AgentComposerSkillsPalettePage.makePage(
            providerName: "Antigravity",
            availableCommands: [
                AgentSlashCommand(name: "compact", description: "Compact conversation", inputHint: nil, kind: .command),
                AgentSlashCommand(name: "caveman", description: "Terse replies", inputHint: nil, kind: .skill),
                AgentSlashCommand(
                    name: "skill:ego-browser",
                    description: "Browser automation",
                    inputHint: nil,
                    kind: .skill,
                    insertionText: "/skill:ego-browser "
                ),
            ],
            onInsertSlashCommand: { insertedText = $0 }
        )

        XCTAssertEqual(page.id, AgentComposerSkillsPalettePage.pageID)
        XCTAssertEqual(page.title, "Antigravity Skills")

        let loaded = await page.loadItems("", 0)
        XCTAssertEqual(loaded.map(\.id), ["composer.skill.caveman", "composer.skill.ego-browser"])
        XCTAssertTrue(loaded.allSatisfy { $0.badge == .skill && $0.symbol == "sparkles" })

        let filtered = await page.loadItems("ego", 0)
        XCTAssertEqual(filtered.map(\.title), ["ego-browser"])
        filtered.first?.perform()
        XCTAssertEqual(insertedText, "/skill:ego-browser ")
    }

    @MainActor
    func testAgentPaneFocusFallbackShortcutIAndReadOnlyDisplayViews() async throws {
        let workspace = WorkspaceViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = workspace
        window.makeKeyAndOrderFront(nil)
        workspace.view.layoutSubtreeIfNeeded()

        workspace.nativeAgentAdapterFactoryForTesting = { _ in nil }
        workspace.debugLoadForTesting()
        workspace.newAgentSessionPane(nil)

        let pane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        let composerTextView = try XCTUnwrap(pane.focusTargetView as? AgentComposerTextView)
        XCTAssertTrue(window.firstResponder === composerTextView)

        // Plain `i` while already in Composer must NOT be swallowed by the fallback.
        let iEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 34, characters: "i"))
        XCTAssertFalse(workspace.handleAgentPaneFocusFallbackKeyEvent(iEvent))

        // When focus drops to the window root, plain `i` restores focus to the Composer input.
        window.makeFirstResponder(nil)
        XCTAssertFalse(window.firstResponder === composerTextView)
        XCTAssertTrue(workspace.handleAgentPaneFocusFallbackKeyEvent(iEvent))
        XCTAssertTrue(window.firstResponder === composerTextView)

        // Modified `⌘i` or `⇧I` must NOT trigger the fallback when unfocused.
        window.makeFirstResponder(nil)
        let cmdI = try XCTUnwrap(Self.makeKeyEvent(keyCode: 34, characters: "i", modifiers: .command))
        let shiftI = try XCTUnwrap(Self.makeKeyEvent(keyCode: 34, characters: "I", modifiers: .shift))
        XCTAssertFalse(workspace.handleAgentPaneFocusFallbackKeyEvent(cmdI))
        XCTAssertFalse(workspace.handleAgentPaneFocusFallbackKeyEvent(shiftI))
        XCTAssertFalse(window.firstResponder === composerTextView)

        // When focus is inside a read-only SelectableDisplayTextView with a text selection,
        // plain `i` clears the selection and returns focus to Composer.
        let displayText = SelectableDisplayTextView()
        displayText.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
        displayText.string = "Agent response snippet"
        window.contentView?.addSubview(displayText)
        window.makeFirstResponder(displayText)
        displayText.setSelectedRange(NSRange(location: 0, length: 5))
        XCTAssertTrue(window.firstResponder === displayText)

        XCTAssertTrue(workspace.handleAgentPaneFocusFallbackKeyEvent(iEvent))
        XCTAssertEqual(displayText.selectedRange().length, 0)
        XCTAssertTrue(window.firstResponder === composerTextView)

        // Copying from SelectableDisplayTextView also triggers onReturnFocusToComposer.
        var copyReturnedFocus = false
        displayText.onReturnFocusToComposer = { copyReturnedFocus = true }
        displayText.setSelectedRange(NSRange(location: 0, length: 5))
        displayText.copy(nil)
        XCTAssertTrue(copyReturnedFocus)
        XCTAssertEqual(displayText.selectedRange().length, 0)

        // When focus is inside another editable NSTextView (e.g., rename editor), `i` must NOT steal focus.
        let otherEditable = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        otherEditable.isEditable = true
        window.contentView?.addSubview(otherEditable)
        window.makeFirstResponder(otherEditable)
        XCTAssertFalse(workspace.handleAgentPaneFocusFallbackKeyEvent(iEvent))
        XCTAssertTrue(window.firstResponder === otherEditable)

        // AgentApprovalPanelView does not accept first responder and restores focus when hiding.
        let approvalPanel = AgentApprovalPanelView(frame: NSRect(x: 0, y: 0, width: 400, height: 180))
        XCTAssertFalse(approvalPanel.acceptsFirstResponder)
        window.contentView?.addSubview(approvalPanel)
        var approvalReturnedFocus = false
        approvalPanel.onReturnFocusToComposer = { approvalReturnedFocus = true }
        let sampleApproval = AgentApprovalRequest(
            id: "req-1",
            toolCallID: "tool-1",
            title: "Run command",
            detail: "echo hi",
            kind: .execute,
            options: [AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce)]
        )
        approvalPanel.update(pendingApprovals: [sampleApproval])
        if let detailView = Self.findDescendant(ofType: SelectableDisplayTextView.self, in: approvalPanel) {
            window.makeFirstResponder(detailView)
            approvalPanel.update(pendingApprovals: [])
            XCTAssertTrue(approvalReturnedFocus)
        } else {
            XCTFail("Expected SelectableDisplayTextView inside AgentApprovalPanelView")
        }

        displayText.removeFromSuperview()
        otherEditable.removeFromSuperview()
        approvalPanel.removeFromSuperview()
        window.orderOut(nil)
    }

    @MainActor
    private static func findDescendant<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findDescendant(ofType: type, in: subview) {
                return match
            }
        }
        return nil
    }

    private static func makeKeyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = []
    ) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )
    }

    @MainActor
    func testEmbeddedCommandPaletteRendersIndependentlyInsideArbitraryView() async throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 700, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let arbitraryContainer = NSView(frame: NSRect(x: 40, y: 40, width: 520, height: 300))
        hostWindow.contentView?.addSubview(arbitraryContainer)

        var performedID: String?
        var dismissedCount = 0
        let embeddedPalette = CommandPaletteView(presentationMode: .embedded)
        embeddedPalette.frame = arbitraryContainer.bounds
        embeddedPalette.onDismiss = { dismissedCount += 1 }
        embeddedPalette.onPerformCommand = { performedID = $0.id }
        arbitraryContainer.addSubview(embeddedPalette)
        hostWindow.makeKeyAndOrderFront(nil)
        arbitraryContainer.layoutSubtreeIfNeeded()

        // Embedded mode adapts to arbitrary host frame without imposing fixed window constraints.
        XCTAssertEqual(embeddedPalette.presentationMode, .embedded)
        XCTAssertEqual(embeddedPalette.frame.width, 520, accuracy: 0.5)
        XCTAssertEqual(embeddedPalette.frame.height, 300, accuracy: 0.5)

        let page = CommandPalettePage(
            id: "embedded.demo",
            title: "Demo",
            loadItems: { query, _ in
                let items = [
                    AppCommand(id: "demo.first", title: "First Item", shortcut: nil, isEnabled: true) {},
                    AppCommand(id: "demo.second", title: "Second Item", shortcut: nil, isEnabled: true) {},
                ]
                return CommandPaletteFilter.results(items, query: query, kind: nil)
            }
        )
        embeddedPalette.activateEmbeddedSession()
        embeddedPalette.pushPage(page, standalone: true)
        try await waitUntil { embeddedPalette.displayedCommandIDs == ["demo.first", "demo.second"] }

        let downEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 125, characters: ""))
        let returnEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 36, characters: "\r"))
        let escEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 53, characters: "\u{1b}"))
        XCTAssertTrue(embeddedPalette.handleKeyDown(downEvent))
        XCTAssertEqual(embeddedPalette.selectedCommandID, "demo.second")
        XCTAssertTrue(embeddedPalette.handleKeyDown(returnEvent))
        XCTAssertEqual(performedID, "demo.second")

        XCTAssertTrue(embeddedPalette.handleKeyDown(escEvent))
        XCTAssertEqual(dismissedCount, 1)

        embeddedPalette.deactivateEmbeddedSession()
        hostWindow.orderOut(nil)
    }

    @MainActor
    func testComposerEmbedsCommandPaletteInOuterLayerAndRestoresFocusOnDismiss() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("EmbeddedComposerPaletteStore", isDirectory: true))
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { _ in nil }
        )
        controller.state.apply(.commandsUpdated([
            AgentSlashCommand(name: "compact", description: "Compact conversation", inputHint: nil),
            AgentSlashCommand(name: "skill:review", description: "Review diff", inputHint: nil, kind: .skill),
        ]))

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 920, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let hostView = try XCTUnwrap(controller.hostView as? AgentSessionHostView)
        hostView.frame = NSRect(x: 0, y: 0, width: 920, height: 680)
        hostWindow.contentView = hostView
        hostWindow.makeKeyAndOrderFront(nil)
        hostView.layoutSubtreeIfNeeded()

        let composer = hostView.composerView
        let restingHeight = composer.frame.height
        let restingBottomInset = hostView.timelineView.bottomDockInset
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertTrue(composer.embeddedCommandPaletteView.isHidden)
        XCTAssertTrue(composer.embeddedCommandPaletteView.isDescendant(of: composer.outerCardAnchorView))

        // Typing `/` opens the embedded Command Palette directly inside the Composer's darker outer layer.
        composer.textView.string = "/"
        composer.textView.setSelectedRange(NSRange(location: 1, length: 0))
        composer.textView.didChangeText()
        hostView.layoutSubtreeIfNeeded()

        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertFalse(composer.embeddedCommandPaletteView.isHidden)
        XCTAssertEqual(composer.textView.string, "")
        XCTAssertGreaterThan(composer.frame.height, restingHeight + 120)
        XCTAssertEqual(composer.embeddedCommandPaletteView.superview, composer.outerCardAnchorView)
        XCTAssertLessThanOrEqual(composer.embeddedCommandPaletteView.frame.maxY, composer.completionAnchorView.frame.minY)
        XCTAssertEqual(
            hostView.timelineView.bottomDockInset,
            restingBottomInset,
            "Expanding the embedded command palette must not jolt the timeline scroll inset"
        )
        XCTAssertEqual(composer.embeddedCommandPaletteView.currentPageID, AgentComposerCommandsPalettePage.pageID)
        try await waitUntil {
            composer.embeddedCommandPaletteView.displayedCommandIDs.contains("composer.sessions")
                && composer.embeddedCommandPaletteView.displayedCommandIDs.contains("composer.slash.compact")
        }

        // Pressing Escape collapses the outer layer and restores focus to Composer textView.
        let escEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 53, characters: "\u{1b}"))
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(escEvent))
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertTrue(composer.embeddedCommandPaletteView.isHidden)
        XCTAssertEqual(composer.frame.height, restingHeight, accuracy: 0.5)
        XCTAssertTrue(hostWindow.firstResponder === composer.textView)

        // Typing `$` opens the embedded Skills page inside the outer layer.
        composer.textView.string = "$"
        composer.textView.setSelectedRange(NSRange(location: 1, length: 0))
        composer.textView.didChangeText()
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.embeddedCommandPaletteView.currentPageID, AgentComposerSkillsPalettePage.pageID)
        try await waitUntil {
            composer.embeddedCommandPaletteView.displayedCommandIDs == ["composer.skill.review"]
        }

        // Executing the skill item collapses the embedded palette and inserts into the Composer.
        let returnEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 36, characters: "\r"))
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(returnEvent))
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertTrue(composer.textView.string.contains("review"))

        hostWindow.orderOut(nil)
        try await closeController(controller)
    }

    @MainActor
    func testPinnedHeaderDisplaysDirectoryThenConversationTitleAndTopInset() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("PinnedHeaderStore", isDirectory: true))
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { _ in nil }
        )
        let hostView = try XCTUnwrap(controller.hostView as? AgentSessionHostView)
        hostView.frame = NSRect(x: 0, y: 0, width: 860, height: 600)
        hostView.layoutSubtreeIfNeeded()

        let expectedContent = hostView.bounds.insetBy(dx: 2, dy: 2)
        // Pinned top header spans the full pane content width and reserves timeline top inset.
        XCTAssertEqual(hostView.headerView.frame.minX, expectedContent.minX, accuracy: 0.5)
        XCTAssertEqual(hostView.headerView.frame.minY, expectedContent.minY, accuracy: 0.5)
        XCTAssertEqual(hostView.headerView.frame.width, expectedContent.width, accuracy: 0.5)
        XCTAssertEqual(hostView.timelineView.topDockInset, ceil(hostView.headerView.frame.height), accuracy: 0.5)

        // PaneNameBadgeView stays stacked on top of headerView.
        let headerIndex = try XCTUnwrap(hostView.subviews.firstIndex(of: hostView.headerView))
        let badgeIndex = try XCTUnwrap(hostView.subviews.firstIndex(of: hostView.nameBadge))
        XCTAssertGreaterThan(badgeIndex, headerIndex)

        // Before a conversation title is available, header shows abbreviated directory + folder icon.
        let expectedAbbrev = (tempDir.path as NSString).abbreviatingWithTildeInPath
        XCTAssertFalse(hostView.headerView.isShowingConversationTitle)
        XCTAssertTrue(hostView.headerView.isFolderIconVisible)
        XCTAssertEqual(hostView.headerView.displayedLeadingText, expectedAbbrev)

        // Once a user turn starts and derives a title, header replaces directory with title.
        controller.state.beginUserTurn(turnID: "t-1", text: "Refactor embedded command palette")
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(hostView.headerView.isShowingConversationTitle)
        XCTAssertFalse(hostView.headerView.isFolderIconVisible)
        XCTAssertEqual(hostView.headerView.displayedLeadingText, "Refactor embedded command palette")

        // Resetting to a new thread switches header back to directory.
        controller.state.resetForNewThread()
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(hostView.headerView.isShowingConversationTitle)
        XCTAssertTrue(hostView.headerView.isFolderIconVisible)
        XCTAssertEqual(hostView.headerView.displayedLeadingText, expectedAbbrev)

        try await closeController(controller)
    }

    // MARK: - Helpers

    @MainActor
    private func closeController(_ controller: AgentSessionPaneController) async throws {
        let target = PaneCloseTarget(
            id: controller.id,
            owner: controller,
            validate: { try controller.closeHandle.validate($0) },
            begin: { try controller.closeHandle.begin($0) },
            finish: { try await controller.closeHandle.finish($0) },
            isCurrent: { true }
        )
        try await PaneCloseTransaction.perform([target], intent: .terminate) {}
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
