import AppKit
import Foundation
import KeyboardShortcuts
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

    func testThreadStoreMaintenanceMigratesExistingHistoryAndSearch() async throws {
        let directory = tempDir.appendingPathComponent("LegacyMaintenance", isDirectory: true)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threadID = UUID()
        let thread = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: threadID,
                title: "Maintenance fixture",
                workingDirectory: "/tmp/project-a",
                activeProviderID: .codex,
                activeModelID: nil,
                turnCount: 1,
                lastPreview: "Maintenance fixture",
                createdAt: now,
                updatedAt: now,
                isPinned: false
            ),
            providerBindings: [:],
            turns: [PersistedAgentTurn(from: AgentTurn(
                id: "test-turn",
                userText: "uniquehistorytoken",
                status: .completed(.endTurn),
                items: [],
                startedAt: now,
                finishedAt: now
            ))]
        )
        let originalStore = AgentThreadStore(baseDirectory: directory)
        try await originalStore.saveThread(thread)
        try await originalStore.renameThread(id: threadID, title: "Replacement title")
        let db = try SQLiteDatabase(fileURL: originalStore.databaseURL)
        try db.execute("ALTER TABLE threads DROP COLUMN fork_origin_json; ALTER TABLE turns DROP COLUMN changes_summary_json;")
        try db.execute("DROP TABLE thread_store_maintenance; PRAGMA user_version = 1;")
        try db.execute("PRAGMA auto_vacuum = NONE; VACUUM;")
        XCTAssertEqual(try db.queryScalarInt("PRAGMA auto_vacuum;"), 0)
        let countIndexSegments = "SELECT count(DISTINCT segid) FROM threads_fts_idx;"
        XCTAssertGreaterThan(try XCTUnwrap(db.queryScalarInt(countIndexSegments)), 1)

        let reopenedStore = AgentThreadStore(baseDirectory: directory)
        try await reopenedStore.maintainStorage(at: now)

        let migrated = try SQLiteDatabase(fileURL: reopenedStore.databaseURL)
        XCTAssertEqual(try migrated.queryScalarInt("PRAGMA auto_vacuum;"), 2)
        XCTAssertEqual(try migrated.queryScalarInt(countIndexSegments), 1)
        let restored = await reopenedStore.loadThread(id: threadID)
        XCTAssertEqual(restored?.summary.title, "Replacement title")
        XCTAssertEqual(restored?.turns.first?.userText, "uniquehistorytoken")
        let matches = await reopenedStore.listSummaries(includeAllDirectories: true, query: "uniquehistorytoken")
        XCTAssertEqual(matches.map(\.id), [threadID])
    }

    func testThreadStoreMaintenanceReclaimsPagesAndKeepsMergeScheduleAcrossReopen() async throws {
        let directory = tempDir.appendingPathComponent("IncrementalMaintenance", isDirectory: true)
        let store = AgentThreadStore(baseDirectory: directory)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try await store.maintainStorage(at: now)

        let db = try SQLiteDatabase(fileURL: store.databaseURL)
        XCTAssertEqual(try db.queryScalarInt("PRAGMA auto_vacuum;"), 2)
        try db.execute("CREATE TABLE reclaim_fixture (payload BLOB);")
        try db.execute("INSERT INTO reclaim_fixture VALUES (zeroblob(2097152));")
        try db.execute("DROP TABLE reclaim_fixture; PRAGMA wal_checkpoint(TRUNCATE);")
        let pagesBefore = try XCTUnwrap(db.queryScalarInt("PRAGMA freelist_count;"))
        let databasePath = store.databaseURL.path
        let bytesBefore = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: databasePath)[.size] as? NSNumber)
        XCTAssertGreaterThan(pagesBefore, 128)

        let reopenedStore = AgentThreadStore(baseDirectory: directory)
        try await reopenedStore.maintainStorage(at: now.addingTimeInterval(60))

        let pagesAfter = try XCTUnwrap(db.queryScalarInt("PRAGMA freelist_count;"))
        XCTAssertEqual(pagesBefore - pagesAfter, 128)
        let bytesAfter = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: databasePath)[.size] as? NSNumber)
        XCTAssertLessThan(bytesAfter.int64Value, bytesBefore.int64Value)
        let readLastMerge = "SELECT last_index_merge_at FROM thread_store_maintenance WHERE id = 1;"
        XCTAssertEqual(try db.queryScalarInt(readLastMerge), Int64(now.timeIntervalSince1970))

        let due = now.addingTimeInterval(6 * 60 * 60)
        try await reopenedStore.maintainStorage(at: due)
        XCTAssertEqual(try db.queryScalarInt(readLastMerge), Int64(due.timeIntervalSince1970))
    }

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

        let sampleThreadID = UUID()
        let wire = AgentContextHandoffBuilder.buildWirePrompt(
            priorTurns: turns,
            fromProvider: .antigravity,
            toProvider: .codex,
            newUserMessage: "Continue from here",
            threadID: sampleThreadID,
            maxTokens: 700
        )

        XCTAssertTrue(wire.contains("<prior_conversation_handoff>"))
        XCTAssertTrue(wire.contains("Antigravity"))
        XCTAssertTrue(wire.contains("Codex"))
        XCTAssertTrue(wire.contains("PRIMARY_GOAL: Build a zero-copy parser"))
        XCTAssertTrue(wire.contains("Sources/Lexer.swift"))
        XCTAssertTrue(wire.contains("LATEST_CONTEXT_QUESTION"))
        XCTAssertTrue(wire.contains("LATEST_ASSISTANT_ANSWER"))
        XCTAssertTrue(wire.contains("omitted for context budget"))
        XCTAssertTrue(wire.contains("santty thread read \(sampleThreadID.uuidString) --start-turn 2 --end-turn"))
        XCTAssertFalse(wire.contains("SECRET_INTERNAL_CHAIN_OF_THOUGHT"))
        XCTAssertTrue(wire.hasSuffix("Continue from here"))
    }

    func testContextHandoffBuilderTokenEstimationHandlesCJKAndConfigurableCap() {
        let ascii = String(repeating: "a", count: 350)
        let cjk = String(repeating: "中", count: 350)
        XCTAssertEqual(AgentContextHandoffBuilder.estimateTokens(""), 0)
        XCTAssertEqual(AgentContextHandoffBuilder.estimateTokens(ascii), 100)
        XCTAssertEqual(AgentContextHandoffBuilder.estimateTokens(cjk), 350)
        XCTAssertGreaterThan(
            AgentContextHandoffBuilder.estimateTokens(cjk),
            AgentContextHandoffBuilder.estimateTokens(ascii) * 3
        )

        XCTAssertEqual(
            AgentContextHandoffBuilder.configuredMaxTokens(environment: [:]),
            AgentContextHandoffBuilder.defaultMaxTokens
        )
        XCTAssertEqual(
            AgentContextHandoffBuilder.configuredMaxTokens(environment: [AgentContextHandoffBuilder.tokenCapEnvironmentKey: "200"]),
            AgentContextHandoffBuilder.minimumConfigurableTokens
        )
        XCTAssertEqual(
            AgentContextHandoffBuilder.configuredMaxTokens(environment: [AgentContextHandoffBuilder.tokenCapEnvironmentKey: "999999"]),
            AgentContextHandoffBuilder.maximumConfigurableTokens
        )
        XCTAssertEqual(
            AgentContextHandoffBuilder.configuredMaxTokens(environment: [AgentContextHandoffBuilder.tokenCapEnvironmentKey: "24000"]),
            24_000
        )

        // Verify CJK history respects token budget while never truncating the new user prompt.
        let turns = (1...8).map { idx in
            AgentTurn(
                id: "cjk-\(idx)",
                providerID: .antigravity,
                userText: "第\(idx)轮请求：" + String(repeating: "测试上下文预算", count: 25),
                status: .completed(.endTurn),
                items: [
                    .assistantText(id: "a-\(idx)", text: "第\(idx)轮回复：" + String(repeating: "详细说明内容", count: 25), isStreaming: false),
                ]
            )
        }
        let longNewPrompt = "新问题必须完整保留：" + String(repeating: "关键指令", count: 120)
        let wire = AgentContextHandoffBuilder.buildWirePrompt(
            priorTurns: turns,
            fromProvider: .antigravity,
            toProvider: .codex,
            newUserMessage: longNewPrompt,
            maxTokens: 600
        )
        XCTAssertTrue(wire.contains("第1轮请求："))
        XCTAssertTrue(wire.contains("omitted for context budget"))
        XCTAssertTrue(wire.hasSuffix(longNewPrompt), "New user prompt must never be truncated")
    }

    func testContextHandoffBuilderPreservesToolOnlyImageOnlyAndInterruptedTurns() {
        let turns = [
            AgentTurn(
                id: "img-tool-turn",
                providerID: .codex,
                userText: "",
                userImages: ["/tmp/screenshots/crash.png"],
                status: .completed(.cancelled),
                items: [
                    .toolCall(AgentToolCallSnapshot(
                        id: "tc-1",
                        title: "Patch Parser.swift",
                        kind: .edit,
                        status: .completed,
                        diffs: [AgentFileDiff(path: "Sources/Parser.swift", oldText: "old", newText: "new")]
                    )),
                ]
            ),
            AgentTurn(
                id: "failed-turn",
                providerID: .codex,
                userText: "Run swift test",
                status: .failed("Transport reset"),
                items: []
            ),
        ]

        let wire = AgentContextHandoffBuilder.buildWirePrompt(
            priorTurns: turns,
            fromProvider: .codex,
            toProvider: .antigravity,
            newUserMessage: "Pick up from the interrupted edit",
            threadID: UUID()
        )

        XCTAssertTrue(wire.contains("### Turn 1 (Codex) [interrupted]"))
        XCTAssertTrue(wire.contains("crash.png"))
        XCTAssertTrue(wire.contains("Sources/Parser.swift"))
        XCTAssertTrue(wire.contains("### Turn 2 (Codex) [failed: Transport reset]"))
        XCTAssertTrue(wire.contains("Run swift test"))
        XCTAssertTrue(wire.contains("santty thread read "))
        XCTAssertTrue(wire.hasSuffix("Pick up from the interrupted edit"))
    }

    func testLocalCLIContextEnvironmentHelper() {
        let disabled = LoginShellEnvironment.applyingLocalCLIContext(
            to: ["PATH": "/usr/bin"],
            cliEnabled: false,
            socketPath: "/tmp/santty-test/1.sock"
        )
        XCTAssertNil(disabled["SANTTY_CONTROL_SOCKET"])

        let enabled = LoginShellEnvironment.applyingLocalCLIContext(
            to: ["PATH": "/usr/bin"],
            cliEnabled: true,
            socketPath: "/tmp/santty-test/1.sock"
        )
        XCTAssertEqual(enabled["SANTTY_CONTROL_SOCKET"], "/tmp/santty-test/1.sock")

        let preserved = LoginShellEnvironment.applyingLocalCLIContext(
            to: ["SANTTY_CONTROL_SOCKET": "/tmp/custom.sock"],
            cliEnabled: true,
            socketPath: "/tmp/santty-test/1.sock"
        )
        XCTAssertEqual(preserved["SANTTY_CONTROL_SOCKET"], "/tmp/custom.sock")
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

        // Switching back to Antigravity after Codex added turns resumes `agy-1` with a delta handoff.
        let initialTurnID = controller.state.turns[0].id
        await controller.switchProviderAsync(to: .antigravity)
        XCTAssertEqual(controller.providerID, .antigravity)
        XCTAssertEqual(
            controller.state.pendingHandoff,
            .delta(fromProvider: .codex, sinceTurnID: initialTurnID)
        )
        XCTAssertEqual(controller.state.pendingHandoffFrom, .codex)
        let agy2Starts = await agyAdapter2.startedRequests
        XCTAssertEqual(agy2Starts.count, 1)
        XCTAssertEqual(agy2Starts[0].resumeSessionID, "agy-1", "Returning to a prior provider should resume its native session for delta handoff")
        XCTAssertTrue(agy2Starts[0].suppressHistoryReplay)

        // First prompt back to Antigravity sends ONLY Codex's incremental turns (delta), not turn 1.
        controller.sendUserMessage("Back in Antigravity")
        try await waitUntil {
            controller.state.turns.count == 4 && !controller.state.isBusy
        }
        XCTAssertNil(controller.state.pendingHandoff, "Delta handoff flag must clear after successful turn")
        let agy2Prompts1 = await agyAdapter2.sentPrompts
        XCTAssertEqual(agy2Prompts1.count, 1)
        XCTAssertTrue(agy2Prompts1[0].text.contains("<prior_conversation_handoff>"))
        XCTAssertTrue(agy2Prompts1[0].text.contains("resuming your existing"))
        XCTAssertTrue(agy2Prompts1[0].text.contains("Continue in Codex"))
        XCTAssertTrue(agy2Prompts1[0].text.contains("Follow-up in Codex"))
        XCTAssertFalse(agy2Prompts1[0].text.contains("Initial Antigravity question"), "Delta handoff must omit turns already seen by agy-1")
        XCTAssertTrue(agy2Prompts1[0].text.hasSuffix("Back in Antigravity"))

        // Second prompt to Antigravity must NOT repeat the delta handoff preamble.
        controller.sendUserMessage("Second turn back in Antigravity")
        try await waitUntil {
            controller.state.turns.count == 5 && !controller.state.isBusy
        }
        let agy2Prompts2 = await agyAdapter2.sentPrompts
        XCTAssertEqual(agy2Prompts2.count, 2)
        XCTAssertEqual(agy2Prompts2[1].text, "Second turn back in Antigravity")

        try await closeController(controller)
    }

    @MainActor
    func testDeltaHandoffUpgradesToFullWhenNativeResumeFails() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("StoreDeltaFallback", isDirectory: true))
        let agyAdapter1 = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-1")
        let codexAdapter = HistoryMockAdapter(providerID: .codex, sessionID: "codex-1")
        let agyAdapter2 = HistoryMockAdapter(
            providerID: .antigravity,
            sessionID: "agy-fresh",
            simulateFallbackToNewSession: true
        )
        var agyFactoryCalls = 0

        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { provider in
                switch provider {
                case .antigravity:
                    agyFactoryCalls += 1
                    return agyFactoryCalls == 1 ? agyAdapter1 : agyAdapter2
                case .codex:
                    return codexAdapter
                default:
                    return nil
                }
            }
        )

        controller.startIfNeeded()
        controller.sendUserMessage("Original Antigravity goal")
        try await waitUntil { controller.state.turns.count == 1 && !controller.state.isBusy }

        await controller.switchProviderAsync(to: .codex)
        controller.sendUserMessage("Codex review pass")
        try await waitUntil { controller.state.turns.count == 2 && !controller.state.isBusy }

        // Return to Antigravity whose old session expired: delta must upgrade to full handoff.
        await controller.switchProviderAsync(to: .antigravity)
        let agy2Starts = await agyAdapter2.startedRequests
        XCTAssertEqual(agy2Starts.count, 1)
        XCTAssertEqual(agy2Starts[0].resumeSessionID, "agy-1")
        XCTAssertEqual(controller.state.pendingHandoff, .full(fromProvider: .codex))

        controller.sendUserMessage("Continue after expiry")
        try await waitUntil { controller.state.turns.count == 3 && !controller.state.isBusy }
        let prompts = await agyAdapter2.sentPrompts
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].text.contains("Original Antigravity goal"))
        XCTAssertTrue(prompts[0].text.contains("Codex review pass"))
        XCTAssertTrue(prompts[0].text.hasSuffix("Continue after expiry"))

        try await closeController(controller)
    }

    @MainActor
    func testSwitchingBackWithoutNewTurnsResumesWithoutHandoff() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("StoreNoopBounce", isDirectory: true))
        let agyAdapter1 = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-1")
        let codexAdapter = HistoryMockAdapter(providerID: .codex, sessionID: "codex-1")
        let agyAdapter2 = HistoryMockAdapter(providerID: .antigravity, sessionID: "agy-1")
        var agyFactoryCalls = 0

        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { provider in
                switch provider {
                case .antigravity:
                    agyFactoryCalls += 1
                    return agyFactoryCalls == 1 ? agyAdapter1 : agyAdapter2
                case .codex:
                    return codexAdapter
                default:
                    return nil
                }
            }
        )

        controller.startIfNeeded()
        controller.sendUserMessage("Turn one in Antigravity")
        try await waitUntil { controller.state.turns.count == 1 && !controller.state.isBusy }

        // Switch to Codex without sending any prompt, then switch straight back to Antigravity.
        await controller.switchProviderAsync(to: .codex)
        await controller.switchProviderAsync(to: .antigravity)

        XCTAssertNil(controller.state.pendingHandoff, "No new turns occurred, so native resume needs no handoff")
        let starts = await agyAdapter2.startedRequests
        XCTAssertEqual(starts.first?.resumeSessionID, "agy-1")

        controller.sendUserMessage("Still in Antigravity")
        try await waitUntil { controller.state.turns.count == 2 && !controller.state.isBusy }
        let prompts = await agyAdapter2.sentPrompts
        XCTAssertEqual(prompts.last?.text, "Still in Antigravity")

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
    func testForkRestoresOnlyPrefixWithIndependentHandoffAndAttachments() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir)
        let image = try XCTUnwrap(store.imageAttachmentStore.archiveImageData(Data([1, 2]), filename: "photo.png"))
        var parent = AgentThreadCoreState(providerID: .codex, workingDirectory: tempDir.path)
        parent.title = "Original"
        parent.isPinned = true
        parent.updateModelSelection(modelID: "m1", reasoningEffort: "high")
        parent.providerBindings[.codex] = ProviderSessionBinding(
            providerID: .codex, nativeSessionID: "parent-session", lastSyncedTurnID: "three"
        )
        parent.turns = [
            AgentTurn(id: "one", userText: "first prompt", userImages: [image.path], status: .completed(.endTurn)),
            AgentTurn(id: "two", userText: "choose", status: .completed(.endTurn), items: [
                .assistantText(id: "reply", text: "Option A or B", isStreaming: false),
                .handoff(id: "switch", fromProvider: .antigravity, toProvider: .codex),
            ], changesSummary: AgentTurnChangesSummary(files: [
                AgentTurnFileChange(path: "A.swift", kind: .modified, addedLines: 1, removedLines: 0)
            ], repoRootPath: tempDir.path)),
            AgentTurn(id: "three", userText: "futureonly", status: .completed(.endTurn)),
        ]
        try await store.saveThread(parent.snapshotForPersistence())
        let service = InProcessAgentSessionService(threadStore: store)
        let fork = try await service.forkThread(threadID: parent.threadID, throughTurnID: "two")
        XCTAssertNotEqual(fork.id, parent.threadID)
        XCTAssertEqual(fork.turnCount, 2)
        XCTAssertEqual(fork.lastPreview, "Option A or B")
        XCTAssertEqual(fork.activeReasoningEffort, "high")
        XCTAssertFalse(fork.isPinned)
        let matches = await store.listSummaries(query: "futureonly")
        XCTAssertEqual(matches.map(\.id), [parent.threadID])
        try await store.deleteThread(id: parent.threadID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
        let loaded = await store.loadSavedThreadReadOnly(id: fork.id)
        let saved = try XCTUnwrap(loaded)
        XCTAssertTrue(saved.providerBindings.isEmpty)
        XCTAssertEqual(saved.forkOrigin?.turnID, "two")
        XCTAssertEqual(saved.turns.last?.items.count, 1)
        XCTAssertEqual(saved.turns.last?.changesSummary, parent.turns[1].changesSummary)
        let nested = try await service.forkThread(threadID: fork.id, throughTurnID: "one")
        let nestedThread = await store.loadThread(id: nested.id)
        XCTAssertEqual(nestedThread?.forkOrigin?.threadID, fork.id)
        try await store.deleteThread(id: nested.id)

        let adapter = HistoryMockAdapter(providerID: .codex, sessionID: "child-session")
        let pane = AgentSessionPaneController(
            providerID: .codex, workingDirectory: tempDir.path, threadID: fork.id,
            threadStore: store, adapterFactory: { _ in adapter }
        )
        pane.startIfNeeded()
        try await waitUntil { pane.state.sessionID == "child-session" }
        let starts = await adapter.startedRequests
        XCTAssertNil(starts.first?.resumeSessionID)
        XCTAssertEqual(pane.state.turns.map(\.id), ["one", "two"])
        pane.sendUserMessage("Explore B")
        try await waitUntil { pane.state.turns.count == 3 && !pane.state.isBusy }
        pane.sendUserMessage("Continue")
        try await waitUntil { pane.state.turns.count == 4 && !pane.state.isBusy }
        let prompts = await adapter.sentPrompts
        XCTAssertEqual(prompts.count, 2)
        let first = try XCTUnwrap(prompts.first?.text)
        XCTAssertTrue(first.contains("first prompt"))
        XCTAssertTrue(first.contains("Option A or B"))
        XCTAssertFalse(first.contains("futureonly"))
        XCTAssertEqual(prompts.last?.text, "Continue")
        try await closeController(pane)
        let reopened = await store.loadThread(id: fork.id)
        XCTAssertEqual(reopened?.forkOrigin, saved.forkOrigin)
        try await store.deleteThread(id: fork.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
    }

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
            providers: [.antigravity],
            activeProviderID: .antigravity,
            activeModelID: "m1",
            activeReasoningEffort: nil,
            modelsByProvider: [.antigravity: [NativeAgentModelInfo(id: "m1", displayName: "Model 1")]],
            previousFirstResponder: controller.focusTargetView,
            onCommit: { _, _, _ in }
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
    func testComposerUsageOpensQuotaPanelOnlyWithUsageData() async throws {
        let previousAccessory = ComposerSettings.shared.accessory
        ComposerSettings.shared.accessory.slashPaletteTrigger = .anywhere
        defer { ComposerSettings.shared.accessory = previousAccessory }
        let controller = AgentSessionPaneController(
            providerID: .codex, workingDirectory: tempDir.path, adapterFactory: { _ in nil }
        )
        let host = try XCTUnwrap(controller.hostView as? AgentSessionHostView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        let composer = host.composerView
        let initial = await controller.makeCommandsPalettePage().loadItems("", 0)
        XCTAssertFalse(initial.contains { $0.id == "composer.usage" })

        controller.state.apply(.commandsUpdated([AgentSlashCommand(name: "/usage", description: nil, inputHint: nil)]))
        let usage = try XCTUnwrap(AgentSubscriptionUsage.codex(.object([
            "rateLimits": .object(["primary": .object(["usedPercent": .int(35)])]),
        ])))
        controller.state.apply(.subscriptionUsageUpdated(usage))
        composer.update(state: controller.state)
        host.layoutSubtreeIfNeeded()
        window.makeFirstResponder(composer.textView)
        composer.textView.insertText("draft /usage", replacementRange: NSRange(location: 0, length: 0))
        let palette = composer.embeddedCommandPaletteView
        try await waitUntil { palette.displayedCommandIDs == ["composer.usage"] }
        XCTAssertTrue(palette.handleKeyDown(try XCTUnwrap(Self.makeKeyEvent(keyCode: 36, characters: "\r"))))
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, "draft ")
        XCTAssertTrue(NSApp.windows.contains { window in
            guard window.isVisible, let content = window.contentView else { return false }
            return Self.findDescendant(ofType: AgentSubscriptionUsageView.self, in: content) != nil
        })
        try await closeController(controller)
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
                ("headerView", hostView.headerView),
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

            // Blank margins outside Timeline text and Composer card must still hit inside the floating
            // Agent pane (never passing through to underlying panes) and never drag the window.
            let marginPoints: [(String, NSPoint)] = [
                ("leftOfComposer", NSPoint(x: 8, y: composer.frame.midY)),
                ("rightOfComposer", NSPoint(x: hostView.bounds.width - 8, y: composer.frame.midY)),
                ("leftOfTimeline", NSPoint(x: 8, y: hostView.bounds.midY)),
                ("rightOfTimeline", NSPoint(x: hostView.bounds.width - 8, y: hostView.bounds.midY)),
                ("bottomGapBelowComposer", NSPoint(x: hostView.bounds.midX, y: hostView.bounds.height - 4)),
            ]
            for (name, ptInHost) in marginPoints {
                let ptInParent = hostView.convert(ptInHost, to: parent)
                let hit = try XCTUnwrap(rootView.hitTest(ptInParent), "Expected hit for \(name) (overlayOnly=\(overlayOnly))")
                XCTAssertTrue(
                    hit === hostView || hit.isDescendant(of: hostView),
                    "Expected \(name) (overlayOnly=\(overlayOnly)) to stay inside floating AgentSessionHostView, got \(type(of: hit))"
                )
                XCTAssertFalse(
                    hit.mouseDownCanMoveWindow,
                    "Expected \(name) hit view \(type(of: hit)) not to allow window background dragging"
                )
            }

            rootView.removeFloatingPaneView()
            rootView.removeFromSuperview()
        }

        try await closeController(controller)
    }

    @MainActor
    func testWindowLeftMouseDownMonitorRespectsFloatingPaneZOrderOverSidebarAndTiledAgentPane() throws {
        let workspace = WorkspaceViewController()
        workspace.nativeAgentAdapterFactoryForTesting = { _ in nil }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 760))
        workspace.view.frame = root.bounds
        workspace.view.autoresizingMask = [.width, .height]
        root.addSubview(workspace.view)
        window.contentView = root
        workspace.view.layoutSubtreeIfNeeded()

        // Show sidebar + create two Agent panes in the main tab and float the second one on top.
        workspace.toggleSidebar(nil)
        workspace.newAgentSessionPane(nil)
        let tiledAgentID = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.newAgentSessionPane(nil)
        let floatingAgentID = try XCTUnwrap(workspace.debugFocusedPaneID)
        XCTAssertNotEqual(tiledAgentID, floatingAgentID)

        workspace.debugToggleFloatingPane()
        workspace.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.debugActiveFloatingPaneState?.paneID, floatingAgentID)

        let floatingAgent = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        let floatingHost = try XCTUnwrap(floatingAgent.hostView as? AgentSessionHostView)

        // Clicking the left/right blank margins of the floating Agent pane (even where it overlaps
        // the sidebar or the underlying tiled Agent pane) must NOT dismiss the floating pane.
        let clickPointsInHost: [NSPoint] = [
            NSPoint(x: 10, y: floatingHost.bounds.midY),
            NSPoint(x: 10, y: floatingHost.composerView.frame.midY),
            NSPoint(x: floatingHost.bounds.width - 10, y: floatingHost.composerView.frame.midY),
        ]
        for ptInHost in clickPointsInHost {
            let ptInWindow = floatingHost.convert(ptInHost, to: nil)
            workspace.debugHandleWindowLeftMouseDown(at: ptInWindow)
            XCTAssertEqual(workspace.debugActiveFloatingPaneState?.paneID, floatingAgentID)
            XCTAssertEqual(workspace.debugFocusedPaneID, floatingAgentID)
        }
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
    func testComposerFilesPaletteListsWorkspaceFilesAndFoldersAndInsertsMention() async throws {
        let workspaceRoot = tempDir.appendingPathComponent("FilesPaletteWorkspace", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workspaceRoot.appendingPathComponent("Sources/UI", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data().write(to: workspaceRoot.appendingPathComponent("AGENTS.md"))
        try Data().write(to: workspaceRoot.appendingPathComponent("Sources/UI/AgentComposerView.swift"))

        let index = WorkspaceFileIndex()
        defer { Task { await index.invalidate() } }

        var insertedText: String?
        let page = AgentComposerFilesPalettePage.makePage(
            workingDirectory: workspaceRoot.path,
            fileIndex: index,
            onInsertFileMention: { insertedText = $0 }
        )

        XCTAssertEqual(page.id, AgentComposerFilesPalettePage.pageID)
        XCTAssertEqual(page.title, "FilesPaletteWorkspace Files")
        XCTAssertEqual(page.searchPlaceholder, "Search files…")

        let initial = await page.loadItems("", 0)
        XCTAssertEqual(initial.map(\.id), [
            "composer.file.AGENTS.md",
            "composer.file.Sources/UI/AgentComposerView.swift",
        ])
        let rootItem = try XCTUnwrap(initial.first)
        XCTAssertEqual(rootItem.title, "AGENTS.md")
        XCTAssertEqual(rootItem.subtitle, "./")
        XCTAssertEqual(rootItem.symbol, "doc.text")
        XCTAssertEqual(rootItem.badge, .file)

        let nestedItem = try XCTUnwrap(initial.last)
        XCTAssertEqual(nestedItem.title, "AgentComposerView.swift")
        XCTAssertEqual(nestedItem.subtitle, "Sources/UI")
        XCTAssertEqual(nestedItem.badge, .file)

        let filteredFile = await page.loadItems("composer", 0)
        XCTAssertEqual(filteredFile.first?.id, "composer.file.Sources/UI/AgentComposerView.swift")
        filteredFile.first?.perform()
        XCTAssertEqual(insertedText, "@Sources/UI/AgentComposerView.swift ")

        let filteredDir = await page.loadItems("UI/", 0)
        let folderItem = try XCTUnwrap(filteredDir.first)
        XCTAssertEqual(folderItem.id, "composer.folder.Sources/UI")
        XCTAssertEqual(folderItem.title, "UI/")
        XCTAssertEqual(folderItem.subtitle, "Sources")
        XCTAssertEqual(folderItem.symbol, "folder")
        XCTAssertEqual(folderItem.badge, .folder)
        folderItem.perform()
        XCTAssertEqual(insertedText, "@Sources/UI/ ")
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

        // Pending approval number shortcuts work via WorkspaceViewController whether focus is on
        // the empty Composer or a non-editable view, and never hijack typing when Composer has text.
        let pendingReq = AgentApprovalRequest(
            id: "req-ws-keys",
            toolCallID: "tool-ws-keys",
            title: "Allow git status",
            detail: "git status",
            kind: .execute,
            options: [
                AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce),
                AgentApprovalOption(id: "deny", label: "Deny", kind: .rejectOnce),
            ]
        )
        pane.state.apply(.approvalRequested(pendingReq))
        let key2 = try XCTUnwrap(Self.makeKeyEvent(keyCode: 19, characters: "2", modifiers: []))
        let key1 = try XCTUnwrap(Self.makeKeyEvent(keyCode: 18, characters: "1", modifiers: []))

        // Focus dropped to nil (non-composer): pressing 2 selects option 2.
        window.makeFirstResponder(nil)
        XCTAssertTrue(workspace.handleAgentPaneApprovalKeyEvent(key2))
        let embeddedApproval = try XCTUnwrap(Self.findDescendant(ofType: AgentApprovalPanelView.self, in: pane.hostView))
        XCTAssertEqual(embeddedApproval.selectedIndex, 1)

        // Focus in empty Composer: pressing 1 selects option 1.
        window.makeFirstResponder(composerTextView)
        composerTextView.string = ""
        XCTAssertTrue(workspace.handleAgentPaneApprovalKeyEvent(key1))
        XCTAssertEqual(embeddedApproval.selectedIndex, 0)

        // Focus in non-empty Composer: pressing 2 must NOT be intercepted.
        composerTextView.string = "drafting message"
        XCTAssertFalse(workspace.handleAgentPaneApprovalKeyEvent(key2))
        XCTAssertEqual(embeddedApproval.selectedIndex, 0)
        composerTextView.string = ""

        window.orderOut(nil)
    }

    @MainActor
    func testDoubleClickSelectionInTimelineDisplayAndDiffTextViewsRetainsFirstResponderForCopy() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 520, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }

        let composer = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 60))
        composer.isEditable = true
        composer.isSelectable = true
        composer.string = "composer draft"

        let displayText = SelectableDisplayTextView()
        displayText.frame = NSRect(x: 0, y: 80, width: 520, height: 80)
        displayText.setAttributedContent(NSAttributedString(
            string: "hello world double click\nsecond line",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        ))
        var focusStealsToComposer = false
        displayText.onFocusClick = {
            if focusStealsToComposer {
                window.makeFirstResponder(composer)
            }
        }
        displayText.onReturnFocusToComposer = {
            window.makeFirstResponder(composer)
        }

        let diffViewer = AgentDiffViewerView(presentationStyle: .timelineCard)
        diffViewer.frame = NSRect(x: 0, y: 170, width: 520, height: 140)
        let diffDoc = AgentDiffEngine.buildDocument(from: [
            AgentFileDiff(path: "Demo.swift", oldText: "let alpha = 1\n", newText: "let bravo = 2\n")
        ])
        diffViewer.configure(document: diffDoc, typography: .default)
        diffViewer.onReturnFocusToComposer = {
            window.makeFirstResponder(composer)
        }

        window.contentView?.addSubview(composer)
        window.contentView?.addSubview(displayText)
        window.contentView?.addSubview(diffViewer)
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(composer)

        var eventNumber = 1
        func sendMouseClick(
            at windowPoint: NSPoint,
            clickCount: Int,
            timestamp: TimeInterval,
            dragTo: NSPoint? = nil
        ) throws {
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: windowPoint,
                modifierFlags: [],
                timestamp: timestamp,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: eventNumber,
                clickCount: clickCount,
                pressure: 1
            ))
            eventNumber += 1
            if let dragTo {
                let drag = try XCTUnwrap(NSEvent.mouseEvent(
                    with: .leftMouseDragged,
                    location: dragTo,
                    modifierFlags: [],
                    timestamp: timestamp + 0.01,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: eventNumber,
                    clickCount: clickCount,
                    pressure: 1
                ))
                eventNumber += 1
                NSApp.postEvent(drag, atStart: false)
            }
            let up = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: dragTo ?? windowPoint,
                modifierFlags: [],
                timestamp: timestamp + 0.02,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: eventNumber,
                clickCount: clickCount,
                pressure: 0
            ))
            eventNumber += 1
            NSApp.postEvent(up, atStart: false)
            window.sendEvent(down)
        }

        func centerPointInWindow(forCharRange range: NSRange, in textView: NSTextView) -> NSPoint {
            let lm = textView.layoutManager!
            let tc = textView.textContainer!
            lm.ensureLayout(for: tc)
            let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            let origin = textView.textContainerOrigin
            let local = NSPoint(x: origin.x + rect.midX, y: origin.y + rect.midY)
            return textView.convert(local, to: nil)
        }

        let helloPoint = centerPointInWindow(forCharRange: NSRange(location: 0, length: 5), in: displayText)
        let worldPoint = centerPointInWindow(forCharRange: NSRange(location: 6, length: 5), in: displayText)
        let t0 = ProcessInfo.processInfo.systemUptime

        // 1. Single click without selection returns focus to composer.
        try sendMouseClick(at: helloPoint, clickCount: 1, timestamp: t0)
        XCTAssertEqual(displayText.selectedRange().length, 0)
        XCTAssertTrue(window.firstResponder === composer)

        // 2. Double click selects "hello", reclaims firstResponder, and allows responder-chain Cmd+C copy.
        try sendMouseClick(at: helloPoint, clickCount: 1, timestamp: t0 + 1.0)
        try sendMouseClick(at: helloPoint, clickCount: 2, timestamp: t0 + 1.05)
        XCTAssertGreaterThan(displayText.selectedRange().length, 0)
        XCTAssertEqual((displayText.string as NSString).substring(with: displayText.selectedRange()), "hello")
        XCTAssertTrue(
            window.firstResponder === displayText,
            "Double-click selection must keep SelectableDisplayTextView as first responder so Cmd+C copies it"
        )

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let responderTextView = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(responderTextView.validateUserInterfaceItem(copyItem))
        responderTextView.copy(copyItem)
        XCTAssertEqual(pasteboard.string(forType: .string), "hello")
        XCTAssertEqual(displayText.selectedRange().length, 0)
        XCTAssertTrue(window.firstResponder === composer)

        // 3. Triple click selects the full line and retains firstResponder.
        try sendMouseClick(at: helloPoint, clickCount: 1, timestamp: t0 + 2.0)
        try sendMouseClick(at: helloPoint, clickCount: 2, timestamp: t0 + 2.05)
        try sendMouseClick(at: helloPoint, clickCount: 3, timestamp: t0 + 2.10)
        XCTAssertTrue((displayText.string as NSString).substring(with: displayText.selectedRange()).hasPrefix("hello world double click"))
        XCTAssertTrue(window.firstResponder === displayText)

        // 4. Drag-selecting when onFocusClick routes focus to composer (unfocused pane) retains firstResponder.
        window.makeFirstResponder(composer)
        focusStealsToComposer = true
        try sendMouseClick(at: helloPoint, clickCount: 1, timestamp: t0 + 3.0, dragTo: worldPoint)
        XCTAssertGreaterThan(displayText.selectedRange().length, 0)
        XCTAssertTrue(window.firstResponder === displayText)

        // 5. Double-clicking inside AgentDiffViewerView's code text view also retains firstResponder for Copy.
        window.makeFirstResponder(composer)
        let diffCodeView = try XCTUnwrap(Self.findDescendant(ofType: NSTextView.self, in: diffViewer))
        let bravoRange = (diffCodeView.string as NSString).range(of: "bravo")
        XCTAssertNotEqual(bravoRange.location, NSNotFound)
        let bravoPoint = centerPointInWindow(forCharRange: bravoRange, in: diffCodeView)
        try sendMouseClick(at: bravoPoint, clickCount: 1, timestamp: t0 + 4.0)
        try sendMouseClick(at: bravoPoint, clickCount: 2, timestamp: t0 + 4.05)
        XCTAssertEqual((diffCodeView.string as NSString).substring(with: diffCodeView.selectedRange()), "bravo")
        XCTAssertTrue(window.firstResponder === diffCodeView)
        pasteboard.clearContents()
        XCTAssertTrue(diffCodeView.validateUserInterfaceItem(copyItem))
        diffCodeView.copy(copyItem)
        XCTAssertEqual(pasteboard.string(forType: .string), "bravo")
        XCTAssertTrue(window.firstResponder === composer)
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

    @MainActor
    func testComposerBrowsesUserTextUntilEdited() throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 480, height: 160))
        let state = AgentThreadState(providerID: .codex, workingDirectory: tempDir.path)
        state.beginUserTurn(text: "第一条")
        state.beginUserTurn(text: "", imagePaths: ["image.png"])
        let latest = "第二条\n😀"
        state.beginUserTurn(text: latest)
        composer.update(state: state)
        let editor = composer.textView
        let up = try XCTUnwrap(Self.makeKeyEvent(keyCode: 126, characters: "\u{F700}", modifiers: [.numericPad, .function]))
        let down = try XCTUnwrap(Self.makeKeyEvent(keyCode: 125, characters: "\u{F701}"))
        let previous = try XCTUnwrap(Self.makeKeyEvent(keyCode: 35, characters: "p", modifiers: .control))
        let next = try XCTUnwrap(Self.makeKeyEvent(keyCode: 45, characters: "n", modifiers: .control))

        editor.keyDown(with: up)
        XCTAssertEqual(editor.string, latest)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: latest.utf16.count, length: 0))
        editor.keyDown(with: previous)
        XCTAssertEqual(editor.string, "第一条")
        editor.keyDown(with: up)
        XCTAssertEqual(editor.string, "第一条")
        editor.keyDown(with: next)
        XCTAssertEqual(editor.string, latest)
        editor.keyDown(with: down)
        XCTAssertEqual(editor.string, "")

        editor.keyDown(with: previous)
        editor.insertText("!", replacementRange: editor.selectedRange())
        editor.keyDown(with: up)
        XCTAssertEqual(editor.string, latest + "!")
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
    func testCommandPaletteViewportTopAndBottomFadeMasksTrackScrollPosition() async throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 640, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 20, y: 20, width: 560, height: 320))
        hostWindow.contentView?.addSubview(container)

        let palette = CommandPaletteView(presentationMode: .embedded)
        palette.frame = container.bounds
        container.addSubview(palette)
        hostWindow.makeKeyAndOrderFront(nil)
        container.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        func findScrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for subview in view.subviews {
                if let found = findScrollView(in: subview) { return found }
            }
            return nil
        }

        let scrollView = try XCTUnwrap(findScrollView(in: palette))
        let clipView = scrollView.contentView
        XCTAssertTrue(clipView.isFlipped)

        // 1. Empty palette -> no mask
        XCTAssertEqual(palette.topFadeOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(palette.bottomFadeOpacity, 0, accuracy: 0.001)
        XCTAssertFalse(palette.isViewportFadeMaskActive)

        // 2. Short list fitting in viewport -> no mask
        let shortCommands = (0..<2).map { idx in
            AppCommand(id: "short.\(idx)", title: "Short \(idx)", shortcut: nil, isEnabled: true) {}
        }
        palette.updateCommands(shortCommands, resetSearch: true)
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(palette.topFadeOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(palette.bottomFadeOpacity, 0, accuracy: 0.001)
        XCTAssertFalse(palette.isViewportFadeMaskActive)

        // 3. Long list resting at top -> bottom fade active, top crisp
        let longCommands = (0..<24).map { idx in
            AppCommand(id: "cmd.\(idx)", title: "Command \(idx)", shortcut: nil, isEnabled: true) {}
        }
        palette.updateCommands(longCommands, resetSearch: true)
        container.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        XCTAssertEqual(palette.topFadeOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(palette.bottomFadeOpacity, 1.0, accuracy: 0.001)
        XCTAssertTrue(palette.isViewportFadeMaskActive)
        let topRestAlphas = palette.viewportFadeMaskColors.map(\.alpha)
        XCTAssertEqual(topRestAlphas.count, 8)
        XCTAssertEqual(topRestAlphas[0], 1.0, accuracy: 0.001)
        XCTAssertEqual(topRestAlphas[3], 1.0, accuracy: 0.001)
        XCTAssertEqual(topRestAlphas[4], 1.0, accuracy: 0.001)
        XCTAssertEqual(topRestAlphas[5], CommandPaletteView.viewportFadeMidAlpha, accuracy: 0.01)
        XCTAssertEqual(topRestAlphas[6], CommandPaletteView.viewportFadeOuterAlpha, accuracy: 0.01)
        XCTAssertEqual(topRestAlphas[7], CommandPaletteView.viewportFadeEdgeAlpha, accuracy: 0.01)

        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        let firstRowMinY = tableView.rect(ofRow: 0).minY

        // 4. Scrolling slightly past row 0 ramps top fade smoothly via smoothstep
        clipView.scroll(to: NSPoint(x: 0, y: firstRowMinY + 10))
        scrollView.reflectScrolledClipView(clipView)
        XCTAssertEqual(clipView.bounds.origin.y, firstRowMinY + 10, accuracy: 0.5)
        let partialTopOpacity = palette.topFadeOpacity
        XCTAssertGreaterThan(partialTopOpacity, 0.05)
        XCTAssertLessThan(partialTopOpacity, 0.95)
        XCTAssertEqual(palette.bottomFadeOpacity, 1.0, accuracy: 0.001)

        clipView.scroll(to: NSPoint(x: 0, y: firstRowMinY + 18))
        scrollView.reflectScrolledClipView(clipView)
        XCTAssertGreaterThan(palette.topFadeOpacity, partialTopOpacity)
        XCTAssertLessThan(palette.topFadeOpacity, 1.0)

        // 5. Mid-scroll -> both top and bottom fades fully active with strictly monotonic stops
        clipView.scroll(to: NSPoint(x: 0, y: firstRowMinY + 160))
        scrollView.reflectScrolledClipView(clipView)
        XCTAssertEqual(palette.topFadeOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(palette.bottomFadeOpacity, 1.0, accuracy: 0.001)
        XCTAssertTrue(palette.isViewportFadeMaskActive)
        let midAlphas = palette.viewportFadeMaskColors.map(\.alpha)
        XCTAssertEqual(midAlphas[0], CommandPaletteView.viewportFadeEdgeAlpha, accuracy: 0.01)
        XCTAssertEqual(midAlphas[1], CommandPaletteView.viewportFadeOuterAlpha, accuracy: 0.01)
        XCTAssertEqual(midAlphas[2], CommandPaletteView.viewportFadeMidAlpha, accuracy: 0.01)
        XCTAssertEqual(midAlphas[3], 1.0, accuracy: 0.001)
        XCTAssertEqual(midAlphas[4], 1.0, accuracy: 0.001)
        XCTAssertEqual(midAlphas[5], CommandPaletteView.viewportFadeMidAlpha, accuracy: 0.01)
        XCTAssertEqual(midAlphas[6], CommandPaletteView.viewportFadeOuterAlpha, accuracy: 0.01)
        XCTAssertEqual(midAlphas[7], CommandPaletteView.viewportFadeEdgeAlpha, accuracy: 0.01)
        let locations = palette.viewportFadeMaskLocations
        XCTAssertEqual(locations.count, 8)
        for index in 1..<locations.count {
            XCTAssertGreaterThanOrEqual(locations[index], locations[index - 1])
        }
        XCTAssertEqual(clipView.layer?.mask?.frame ?? .zero, clipView.bounds)

        // 6. Scrolled all the way to bottom -> top fade active, bottom crisp
        let maxScrollY = max(0, tableView.rect(ofRow: tableView.numberOfRows - 1).maxY - clipView.bounds.height)
        clipView.scroll(to: NSPoint(x: 0, y: maxScrollY))
        scrollView.reflectScrolledClipView(clipView)
        XCTAssertEqual(palette.topFadeOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(palette.bottomFadeOpacity, 0, accuracy: 0.001)
        let bottomRestAlphas = palette.viewportFadeMaskColors.map(\.alpha)
        XCTAssertEqual(bottomRestAlphas[0], CommandPaletteView.viewportFadeEdgeAlpha, accuracy: 0.01)
        XCTAssertEqual(bottomRestAlphas[7], 1.0, accuracy: 0.001)

        // 7. Arrow navigation down past the bottom keeps the selected row clear of the bottom fade band
        clipView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(clipView)
        let downEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 125, characters: ""))
        for _ in 0..<8 {
            XCTAssertTrue(palette.handleKeyDown(downEvent))
        }
        let selectedRow = tableView.selectedRow
        XCTAssertGreaterThanOrEqual(selectedRow, 8)
        let selectedRect = tableView.rect(ofRow: selectedRow)
        XCTAssertLessThanOrEqual(
            selectedRect.maxY,
            clipView.bounds.maxY - CommandPaletteView.viewportFadeHeight + 1.0,
            "Selected middle row should sit clear above the bottom fade zone"
        )

        // 8. Clearing commands removes the fade mask cleanly
        palette.updateCommands([], resetSearch: true)
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(palette.topFadeOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(palette.bottomFadeOpacity, 0, accuracy: 0.001)
        XCTAssertFalse(palette.isViewportFadeMaskActive)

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
        XCTAssertTrue(composer.embeddedCommandPaletteView.isDescendant(of: composer.overlayCardAnchorView))

        // Typing `/` opens the Command Palette in its separate floating card above the Composer.
        composer.textView.string = "/"
        composer.textView.setSelectedRange(NSRange(location: 1, length: 0))
        composer.textView.didChangeText()
        hostView.layoutSubtreeIfNeeded()

        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertFalse(composer.embeddedCommandPaletteView.isHidden)
        XCTAssertEqual(composer.textView.string, "/")
        XCTAssertGreaterThan(composer.frame.height, restingHeight + 120)
        XCTAssertEqual(composer.embeddedCommandPaletteView.superview, composer.overlayCardAnchorView)
        XCTAssertLessThanOrEqual(
            composer.convert(composer.embeddedCommandPaletteView.bounds, from: composer.embeddedCommandPaletteView).maxY,
            composer.convert(composer.composerCardAnchorView.bounds, from: composer.composerCardAnchorView).minY
        )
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
        XCTAssertGreaterThan(composer.embeddedCommandPaletteView.bottomFadeOpacity, 0)
        XCTAssertTrue(composer.embeddedCommandPaletteView.isViewportFadeMaskActive)

        // Pressing Escape collapses the outer layer and restores focus to Composer textView.
        let escEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 53, characters: "\u{1b}"))
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(escEvent))
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertTrue(composer.embeddedCommandPaletteView.isHidden)
        XCTAssertEqual(composer.frame.height, restingHeight, accuracy: 0.5)
        XCTAssertTrue(hostWindow.firstResponder === composer.textView)
        XCTAssertEqual(composer.textView.string, "/")
        composer.textView.insertText("tmp", replacementRange: composer.textView.selectedRange())
        XCTAssertEqual(composer.textView.string, "/tmp")
        XCTAssertFalse(composer.isCommandPaletteVisible)

        controller.openComposerCommandsPalette()
        XCTAssertTrue(
            composer.embeddedCommandPaletteView.displayedCommandIDs.isEmpty,
            "Reopening must not expose the previous rows before the fade is laid out"
        )
        try await waitUntil {
            composer.embeddedCommandPaletteView.displayedCommandIDs.contains("composer.slash.compact")
        }
        XCTAssertGreaterThan(composer.embeddedCommandPaletteView.bottomFadeOpacity, 0)
        XCTAssertTrue(composer.embeddedCommandPaletteView.isViewportFadeMaskActive)
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(escEvent))

        let previousAccessory = ComposerSettings.shared.accessory
        ComposerSettings.shared.accessory.slashPaletteTrigger = .anywhere
        defer { ComposerSettings.shared.accessory = previousAccessory }

        // Backspace edits the search first, then deletes just the slash in the original draft.
        let prefix = "中文😀"
        let backspace = try XCTUnwrap(Self.makeKeyEvent(keyCode: 51, characters: "\u{7f}"))
        composer.textView.string = prefix + "后文"
        composer.textView.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
        composer.textView.insertText("/", replacementRange: composer.textView.selectedRange())
        let search = try XCTUnwrap(hostWindow.firstResponder as? NSTextView)
        XCTAssertFalse(search === composer.textView)
        search.insertText("a", replacementRange: search.selectedRange())
        XCTAssertFalse(composer.embeddedCommandPaletteView.handleKeyDown(backspace))
        search.deleteBackward(nil)
        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, prefix + "/后文")
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(backspace))
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertTrue(hostWindow.firstResponder === composer.textView)
        XCTAssertEqual(composer.textView.string, prefix + "后文")
        XCTAssertEqual(composer.textView.selectedRange(), NSRange(location: prefix.utf16.count, length: 0))

        // Typing `$` opens the embedded Skills page inside the outer layer.
        composer.textView.string = prefix + "后文"
        composer.textView.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
        composer.textView.insertText("$", replacementRange: composer.textView.selectedRange())
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.embeddedCommandPaletteView.currentPageID, AgentComposerSkillsPalettePage.pageID)
        XCTAssertEqual(composer.textView.string, prefix + "$后文")
        try await waitUntil {
            composer.embeddedCommandPaletteView.displayedCommandIDs == ["composer.skill.review"]
        }

        // Executing the skill item collapses the embedded palette and inserts into the Composer.
        let returnEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 36, characters: "\r"))
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(returnEvent))
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, prefix + "/skill:review 后文")

        composer.textView.string = prefix + "/comp后文"
        composer.textView.setSelectedRange(NSRange(location: prefix.utf16.count + 5, length: 0))
        composer.textView.didChangeText()
        try await waitUntil { composer.embeddedCommandPaletteView.selectedCommandID == "composer.slash.compact" }
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(returnEvent))
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, prefix + "/compact 后文")

        // Pending approval renders inside the same darker outer layer above the inner input card,
        // yields temporarily when the embedded palette opens, and reappears when the palette closes.
        composer.textView.string = ""
        let approval = AgentApprovalRequest(
            id: "req-embedded",
            toolCallID: "tc-embedded",
            title: "Allow git status",
            detail: "git status",
            kind: .execute,
            options: [
                AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce),
                AgentApprovalOption(id: "deny", label: "Deny", kind: .rejectOnce),
            ]
        )
        hostView.approvalPanelView.update(pendingApprovals: [approval])
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(composer.isShowingEmbeddedApproval)
        XCTAssertTrue(hostView.approvalPanelView.superview === composer.overlayCardAnchorView)
        XCTAssertFalse(hostView.approvalPanelView.isHidden)
        XCTAssertLessThanOrEqual(
            composer.convert(hostView.approvalPanelView.bounds, from: hostView.approvalPanelView).maxY,
            composer.convert(composer.composerCardAnchorView.bounds, from: composer.composerCardAnchorView).minY
        )

        controller.openComposerCommandsPalette()
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertTrue(hostView.approvalPanelView.isHidden)

        controller.dismissEmbeddedCommandPalette(restoreFocus: true)
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertFalse(hostView.approvalPanelView.isHidden)

        hostView.approvalPanelView.update(pendingApprovals: [])
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isShowingEmbeddedApproval)
        XCTAssertEqual(composer.frame.height, restingHeight, accuracy: 0.5)

        // File mention picker (`@`) also renders inside the darker outer layer above the inner input card
        // without jolting the timeline scroll inset.
        hostView.completionPanelView.update(items: [
            AgentCompletionItem(id: "file:README.md", title: "README.md", subtitle: nil, symbolName: "doc.text", action: .insertText("@README.md ")),
            AgentCompletionItem(id: "file:AGENTS.md", title: "AGENTS.md", subtitle: nil, symbolName: "doc.text", action: .insertText("@AGENTS.md ")),
        ])
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(composer.isShowingEmbeddedCompletion)
        XCTAssertTrue(hostView.completionPanelView.superview === composer.overlayCardAnchorView)
        XCTAssertFalse(hostView.completionPanelView.isHidden)
        XCTAssertGreaterThan(hostView.completionPanelView.frame.height, 0)
        XCTAssertLessThanOrEqual(
            composer.convert(hostView.completionPanelView.bounds, from: hostView.completionPanelView).maxY,
            composer.convert(composer.composerCardAnchorView.bounds, from: composer.composerCardAnchorView).minY
        )
        XCTAssertEqual(hostView.timelineView.bottomDockInset, restingBottomInset)

        hostView.completionPanelView.close()
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isShowingEmbeddedCompletion)
        XCTAssertEqual(composer.frame.height, restingHeight, accuracy: 0.5)

        hostWindow.orderOut(nil)
        try await closeController(controller)
    }

    @MainActor
    func testComposerSlashPaletteTriggerModesButtonAndShortcut() async throws {
        let previousAccessory = ComposerSettings.shared.accessory
        let shortcutName = KeybindingAction.openComposerPalette.shortcutName
        let previousShortcut = KeyboardShortcuts.getShortcut(for: shortcutName)
        defer {
            ComposerSettings.shared.accessory = previousAccessory
            KeyboardShortcuts.setShortcut(previousShortcut, for: shortcutName)
            KeybindingSettings.notifyChange(for: .openComposerPalette)
        }
        KeyboardShortcuts.setShortcut(KeybindingAction.openComposerPalette.defaultShortcut, for: shortcutName)
        KeybindingSettings.notifyChange(for: .openComposerPalette)

        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("SlashTriggerStore", isDirectory: true))
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: store,
            adapterFactory: { _ in nil }
        )
        controller.state.apply(.commandsUpdated([
            AgentSlashCommand(name: "compact", description: "Compact conversation", inputHint: nil),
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
        let cmdShiftP = try XCTUnwrap(Self.makeKeyEvent(keyCode: 35, characters: "P", modifiers: [.command, .shift]))
        let returnEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 36, characters: "\r"))

        // Mode 1: atStart — `/` triggers only at index 0, button visibility is independent, shortcut works.
        ComposerSettings.shared.accessory = ComposerAccessoryPreferences(
            slashPaletteTrigger: .atStart,
            showsPaletteButton: false
        )
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteButtonVisible)

        ComposerSettings.shared.accessory.showsPaletteButton = true
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(composer.isCommandPaletteButtonVisible)
        XCTAssertLessThan(composer.commandPaletteButtonFrame.maxX, composer.modelPillFrame.minX)

        ComposerSettings.shared.accessory.showsPaletteButton = false
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteButtonVisible)

        composer.textView.string = "hello "
        composer.textView.setSelectedRange(NSRange(location: 6, length: 0))
        composer.textView.insertText("/", replacementRange: composer.textView.selectedRange())
        XCTAssertFalse(composer.isCommandPaletteVisible)

        composer.textView.string = ""
        composer.textView.setSelectedRange(NSRange(location: 0, length: 0))
        composer.textView.insertText("/", replacementRange: composer.textView.selectedRange())
        XCTAssertTrue(composer.isCommandPaletteVisible)
        controller.dismissEmbeddedCommandPalette(restoreFocus: true)
        XCTAssertFalse(composer.isCommandPaletteVisible)

        XCTAssertTrue(hostWindow.makeFirstResponder(composer.textView))
        XCTAssertTrue(composer.textView.performKeyEquivalent(with: cmdShiftP))
        XCTAssertTrue(composer.isCommandPaletteVisible)
        controller.toggleComposerCommandsPalette()
        XCTAssertFalse(composer.isCommandPaletteVisible)

        // Mode 2: anywhere — `/` triggers anywhere, button can be enabled independently, shortcut works.
        ComposerSettings.shared.accessory = ComposerAccessoryPreferences(
            slashPaletteTrigger: .anywhere,
            showsPaletteButton: false
        )
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteButtonVisible)

        composer.textView.string = "hello "
        composer.textView.setSelectedRange(NSRange(location: 6, length: 0))
        composer.textView.insertText("/", replacementRange: composer.textView.selectedRange())
        XCTAssertTrue(composer.isCommandPaletteVisible)
        controller.dismissEmbeddedCommandPalette(restoreFocus: true)

        XCTAssertTrue(hostWindow.makeFirstResponder(composer.textView))
        XCTAssertTrue(composer.textView.performKeyEquivalent(with: cmdShiftP))
        XCTAssertTrue(composer.isCommandPaletteVisible)
        controller.toggleComposerCommandsPalette()
        XCTAssertFalse(composer.isCommandPaletteVisible)

        // Mode 3: manual — `/` never triggers; button stays hidden when disabled and shows when enabled.
        ComposerSettings.shared.accessory = ComposerAccessoryPreferences(
            slashPaletteTrigger: .manual,
            showsPaletteButton: false
        )
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteButtonVisible)

        ComposerSettings.shared.accessory.showsPaletteButton = true
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(composer.isCommandPaletteButtonVisible)
        XCTAssertLessThan(composer.commandPaletteButtonFrame.maxX, composer.modelPillFrame.minX)
        XCTAssertEqual(composer.commandPaletteButtonToolTip, "Open Composer Palette (⇧⌘P)")

        composer.textView.string = ""
        composer.textView.setSelectedRange(NSRange(location: 0, length: 0))
        composer.textView.insertText("/", replacementRange: composer.textView.selectedRange())
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, "/")

        composer.textView.string = "prefix "
        composer.textView.setSelectedRange(NSRange(location: 7, length: 0))
        composer.triggerCommandPaletteButtonPress()
        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.embeddedCommandPaletteView.currentPageID, AgentComposerCommandsPalettePage.pageID)
        composer.triggerCommandPaletteButtonPress()
        XCTAssertFalse(composer.isCommandPaletteVisible)

        XCTAssertTrue(hostWindow.makeFirstResponder(composer.textView))
        XCTAssertTrue(composer.textView.performKeyEquivalent(with: cmdShiftP))
        XCTAssertTrue(composer.isCommandPaletteVisible)
        try await waitUntil {
            composer.embeddedCommandPaletteView.displayedCommandIDs.contains("composer.slash.compact")
        }
        // Selecting a slash command inserts at the caret without deleting existing draft text.
        composer.embeddedCommandPaletteView.pushPage(controller.makeCommandsPalettePage(), standalone: true, initialQuery: "compact")
        try await waitUntil {
            composer.embeddedCommandPaletteView.selectedCommandID == "composer.slash.compact"
        }
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(returnEvent))
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, "prefix /compact ")

        hostWindow.orderOut(nil)
        try await closeController(controller)
    }

    @MainActor
    func testTypingAtOpensEmbeddedFilesCommandPaletteAndInsertsAtCaret() async throws {
        let workspaceRoot = tempDir.appendingPathComponent("EmbeddedFilesWorkspace", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workspaceRoot.appendingPathComponent("Sources", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data().write(to: workspaceRoot.appendingPathComponent("README.md"))
        try Data().write(to: workspaceRoot.appendingPathComponent("Sources/App.swift"))

        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("EmbeddedFilesStore", isDirectory: true))
        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: workspaceRoot.path,
            threadStore: store,
            adapterFactory: { _ in nil }
        )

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
        let restingBottomInset = hostView.timelineView.bottomDockInset

        // Typing `@` mid-sentence opens the embedded Files Command Palette without losing surrounding text.
        composer.textView.string = "Please review @"
        composer.textView.setSelectedRange(NSRange(location: 15, length: 0))
        composer.textView.didChangeText()
        hostView.layoutSubtreeIfNeeded()

        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertFalse(composer.isShowingEmbeddedCompletion)
        XCTAssertEqual(composer.embeddedCommandPaletteView.currentPageID, AgentComposerFilesPalettePage.pageID)
        XCTAssertEqual(composer.textView.string, "Please review @")
        XCTAssertEqual(hostView.timelineView.bottomDockInset, restingBottomInset)
        try await waitUntil {
            composer.embeddedCommandPaletteView.displayedCommandIDs == [
                "composer.file.README.md",
                "composer.file.Sources/App.swift",
            ]
        }

        // Pressing Return inserts the selected `@file ` at the original mid-sentence caret position and restores focus.
        let returnEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 36, characters: "\r"))
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(returnEvent))
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, "Please review @README.md ")
        XCTAssertEqual(composer.textView.selectedRange(), NSRange(location: 25, length: 0))
        XCTAssertTrue(hostWindow.firstResponder === composer.textView)
        let undo = try XCTUnwrap(composer.textView.undoManager)
        undo.undo()
        XCTAssertEqual(composer.textView.string, "Please review @")
        XCTAssertFalse(composer.isCommandPaletteVisible)
        undo.redo()
        XCTAssertEqual(composer.textView.string, "Please review @README.md ")
        XCTAssertFalse(composer.isCommandPaletteVisible)

        // Triggering `@App` in the middle of existing text pre-filters the palette and preserves text before and after.
        composer.textView.string = "Compare @App and docs"
        composer.textView.setSelectedRange(NSRange(location: 12, length: 0))
        composer.textView.didChangeText()
        hostView.layoutSubtreeIfNeeded()

        XCTAssertTrue(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.embeddedCommandPaletteView.currentPageID, AgentComposerFilesPalettePage.pageID)
        XCTAssertEqual(composer.textView.string, "Compare @App and docs")
        try await waitUntil {
            composer.embeddedCommandPaletteView.displayedCommandIDs == ["composer.file.Sources/App.swift"]
        }

        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(returnEvent))
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, "Compare @Sources/App.swift  and docs")
        XCTAssertEqual(composer.textView.selectedRange(), NSRange(location: 27, length: 0))

        // Pressing Escape closes the embedded Files palette and returns focus to Composer textView.
        composer.textView.string = "user"
        composer.textView.insertText("@", replacementRange: NSRange(location: 4, length: 0))
        hostView.layoutSubtreeIfNeeded()
        XCTAssertTrue(composer.isCommandPaletteVisible)

        let escEvent = try XCTUnwrap(Self.makeKeyEvent(keyCode: 53, characters: "\u{1b}"))
        XCTAssertTrue(composer.embeddedCommandPaletteView.handleKeyDown(escEvent))
        hostView.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isCommandPaletteVisible)
        XCTAssertEqual(composer.textView.string, "user@")
        XCTAssertTrue(hostWindow.firstResponder === composer.textView)
        composer.textView.insertText("example.com", replacementRange: composer.textView.selectedRange())
        XCTAssertEqual(composer.textView.string, "user@example.com")
        XCTAssertFalse(composer.isCommandPaletteVisible)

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
