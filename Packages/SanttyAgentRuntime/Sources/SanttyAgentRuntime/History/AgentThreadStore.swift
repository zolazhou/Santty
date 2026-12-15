import Foundation

/// SQLite-backed (`WAL` + foreign keys + `FTS5` full-text search) local store for Santty-owned
/// Agent Threads. Uses macOS system `libsqlite3` with zero external dependencies, `0o700` directory
/// permissions, and `0o600` database file permissions.
///
/// Tables:
/// - `threads`: Indexed thread metadata & summary fields for fast directory/global listing.
/// - `provider_bindings`: Per-provider native session ID & `last_synced_turn_id` mappings.
/// - `turns`: Normalized per-turn rows with JSON payloads and extracted searchable text.
/// - `threads_fts`: FTS5 virtual table indexing title, full conversation body, provider, and directory.
public actor AgentThreadStore {
    public static let shared: AgentThreadStore = {
        let env = ProcessInfo.processInfo.environment
        let isRunningTests: Bool = {
            if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil {
                return true
            }
            #if canImport(ObjectiveC)
            if NSClassFromString("XCTestCase") != nil {
                return true
            }
            #endif
            return false
        }()
        if isRunningTests {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("santty-xctest-threads-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            return AgentThreadStore(baseDirectory: dir)
        }
        return AgentThreadStore()
    }()
    public static let currentSchemaVersion: Int = 5
    public static let maxTurnItemsBytes = 512 * 1024
    public static let maxFTSBodyChars = 256_000
    private static let indexMergeInterval: TimeInterval = 6 * 60 * 60
    private static let logger = AgentRuntimeLogger(subsystem: "dev.santty", category: "AgentThreadStore")

    public nonisolated let baseDirectory: URL
    public nonisolated let databaseURL: URL
    public nonisolated let imageAttachmentStore: AgentImageAttachmentStore

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var database: SQLiteDatabase?
    private var maintenanceTask: Task<Void, Never>?
    private var maintenanceCheckpointPending = false

    public init(baseDirectory: URL = AgentThreadStore.defaultBaseDirectory) {
        self.baseDirectory = baseDirectory
        self.databaseURL = baseDirectory.appendingPathComponent("threads.sqlite")
        self.imageAttachmentStore = AgentImageAttachmentStore(
            directory: baseDirectory.appendingPathComponent("attachments", isDirectory: true)
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
        let baseDir = databaseURL.deletingLastPathComponent()
        self.baseDirectory = baseDir
        self.imageAttachmentStore = AgentImageAttachmentStore(
            directory: baseDir.appendingPathComponent("attachments", isDirectory: true)
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    deinit {
        maintenanceTask?.cancel()
    }

    public static var defaultBaseDirectory: URL {
        SanttyHomePaths.threadsDirectory()
    }

    // MARK: - Diagnostics

    public func journalMode() -> String? {
        guard let db = try? openDatabaseIfNeeded() else { return nil }
        return try? db.queryScalarString("PRAGMA journal_mode;")?.lowercased()
    }

    public func schemaVersion() -> Int {
        guard let db = try? openDatabaseIfNeeded(),
              let version = try? db.queryScalarInt("PRAGMA user_version;")
        else { return 0 }
        return Int(version)
    }

    // MARK: - Queries

    public func listSummaries(
        workingDirectory: String? = nil,
        includeAllDirectories: Bool = false,
        query: String = ""
    ) -> [AgentThreadSummary] {
        guard let db = try? openDatabaseIfNeeded() else { return [] }

        let normalizedCWD = workingDirectory.map { Self.normalizedDirectory($0) }
        let terms = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        var clauses: [String] = ["t.is_archived = 0"]
        var bindings: [SQLiteValue] = []

        if !includeAllDirectories, let normalizedCWD {
            clauses.append("t.normalized_cwd = ?")
            bindings.append(.text(normalizedCWD))
        }

        for term in terms {
            var termBranches: [String] = []
            if let ftsQuery = Self.makeFTSPrefixQuery(for: term) {
                termBranches.append("t.id IN (SELECT thread_id FROM threads_fts WHERE threads_fts MATCH ?)")
                bindings.append(.text(ftsQuery))
            }
            termBranches.append("instr(lower(t.title), ?) > 0")
            bindings.append(.text(term))
            termBranches.append("instr(lower(t.last_preview), ?) > 0")
            bindings.append(.text(term))
            termBranches.append("instr(lower(t.working_directory), ?) > 0")
            bindings.append(.text(term))
            termBranches.append("instr(lower(t.active_provider_id), ?) > 0")
            bindings.append(.text(term))
            termBranches.append("EXISTS (SELECT 1 FROM turns u WHERE u.thread_id = t.id AND instr(lower(u.searchable_text), ?) > 0)")
            bindings.append(.text(term))
            clauses.append("(" + termBranches.joined(separator: " OR ") + ")")
        }

        let sql = """
        SELECT
            t.id,
            t.title,
            t.working_directory,
            t.active_provider_id,
            t.active_model_id,
            t.active_reasoning_effort,
            t.turn_count,
            t.last_preview,
            t.created_at,
            t.updated_at,
            t.is_pinned,
            t.is_archived
        FROM threads t
        WHERE \(clauses.joined(separator: " AND "))
        ORDER BY t.is_pinned DESC, t.updated_at DESC, t.id ASC;
        """

        return (try? db.query(sql, bindings: bindings, mapRow: Self.mapSummaryRow)) ?? []
    }

    public func loadThread(id: UUID) -> PersistedAgentThread? {
        guard let db = try? openDatabaseIfNeeded() else { return nil }
        return loadThread(id: id, from: db)
    }

    /// An explicit GUI socket can read saved history even when the daemon is stopped.
    /// Never initialize the schema or schedule maintenance from this compatibility path.
    public func loadSavedThreadReadOnly(id: UUID) -> PersistedAgentThread? {
        do {
            let db = try SQLiteDatabase(fileURL: databaseURL, readOnly: true)
            // Keep the summary, bindings and turns in one snapshot while a live daemon saves.
            try db.execute("BEGIN DEFERRED")
            defer { try? db.execute("ROLLBACK") }
            let version = try db.queryScalarInt("PRAGMA user_version;") ?? 0
            return loadThread(id: id, from: db, hasForkColumns: version >= 5)
        } catch {
            return nil
        }
    }

    private func loadThread(id: UUID, from db: SQLiteDatabase, hasForkColumns: Bool = true) -> PersistedAgentThread? {
        let idStr = id.uuidString
        let decoder = self.decoder

        let summarySQL = """
        SELECT
            id, title, working_directory, active_provider_id,
            active_model_id, active_reasoning_effort, turn_count,
            last_preview, created_at, updated_at, is_pinned, is_archived,
            \(hasForkColumns ? "fork_origin_json" : "NULL")
        FROM threads
        WHERE id = ?
        LIMIT 1;
        """
        guard let (summary, originJSON) = try? db.query(summarySQL, bindings: [.text(idStr)], mapRow: { row in
            (try Self.mapSummaryRow(row), row.optionalString(12))
        }).first else { return nil }
        let origin = originJSON.flatMap { try? decoder.decode(AgentThreadForkOrigin.self, from: Data($0.utf8)) }

        let bindingsSQL = """
        SELECT provider_id, native_session_id, last_synced_turn_id, updated_at
        FROM provider_bindings
        WHERE thread_id = ?;
        """
        let bindingRows = (try? db.query(bindingsSQL, bindings: [.text(idStr)]) { row -> ProviderSessionBinding in
            ProviderSessionBinding(
                providerID: NativeAgentProviderID(rawValue: row.string(0)),
                nativeSessionID: row.string(1),
                lastSyncedTurnID: row.optionalString(2),
                updatedAt: Date(timeIntervalSince1970: row.double(3))
            )
        }) ?? []
        var bindingsMap: [String: ProviderSessionBinding] = [:]
        for b in bindingRows {
            bindingsMap[b.providerID.rawValue] = b
        }

        let turnsSQL = """
        SELECT turn_id, provider_id, model_id, user_text, user_images_json, status_json, items_json, usage_json, started_at, finished_at,
               \(hasForkColumns ? "changes_summary_json" : "NULL")
        FROM turns
        WHERE thread_id = ?
        ORDER BY turn_index ASC;
        """
        let turns = (try? db.query(turnsSQL, bindings: [.text(idStr)]) { row -> PersistedAgentTurn in
            let turnID = row.string(0)
            let providerID = row.optionalString(1).map { NativeAgentProviderID(rawValue: $0) }
            let modelID = row.optionalString(2)
            let userText = row.string(3)
            let userImagesData = row.optionalString(4).map { Data($0.utf8) }
            let statusData = Data(row.string(5).utf8)
            let itemsData = Data(row.string(6).utf8)
            let usageData = row.optionalString(7).map { Data($0.utf8) }
            let startedAt = Date(timeIntervalSince1970: row.double(8))
            let finishedAt = row.optionalDouble(9).map { Date(timeIntervalSince1970: $0) }

            let userImages = userImagesData.flatMap { try? decoder.decode([String].self, from: $0) } ?? []
            let status = (try? decoder.decode(PersistedTurnStatus.self, from: statusData)) ?? .completed(.endTurn)
            let items = (try? decoder.decode([PersistedTimelineItem].self, from: itemsData)) ?? []
            let usage = usageData.flatMap { try? decoder.decode(PersistedTokenUsage.self, from: $0) }

            return PersistedAgentTurn(
                from: AgentTurn(
                    id: turnID,
                    providerID: providerID ?? summary.activeProviderID,
                    modelID: modelID,
                    userText: userText,
                    userImages: userImages,
                    status: status.toDomain(),
                    items: items.map { $0.toDomain(defaultProviderID: summary.activeProviderID) },
                    usage: usage?.toDomain(),
                    changesSummary: row.optionalString(10).flatMap {
                        try? decoder.decode(AgentTurnChangesSummary.self, from: Data($0.utf8))
                    },
                    startedAt: startedAt,
                    finishedAt: finishedAt
                )
            )
        }) ?? []

        return PersistedAgentThread(
            summary: summary,
            providerBindings: bindingsMap,
            turns: turns,
            forkOrigin: origin
        )
    }

    // MARK: - Mutations

    func forkThread(id: UUID, live: AgentThreadCoreState?, throughTurnID: String) throws -> AgentThreadSummary {
        let source: AgentThreadCoreState
        if let live, !live.turns.isEmpty {
            source = live
        } else if let saved = loadThread(id: id) {
            var state = AgentThreadCoreState(
                providerID: saved.summary.activeProviderID, workingDirectory: saved.summary.workingDirectory
            )
            state.restore(from: saved)
            source = state
        } else {
            throw ThreadReadError.notFound
        }
        let child = try source.fork(throughTurnID: throughTurnID)
        try saveThread(child)
        return child.summary
    }

    public func saveThread(_ thread: PersistedAgentThread) throws {
        let db = try openDatabaseIfNeeded()
        try db.withTransaction {
            try upsertThreadInOpenTransaction(thread, in: db)
        }
        db.enforcePrivatePermissions()
    }

    public func renameThread(id: UUID, title: String) throws {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let bounded = String(cleaned.prefix(160))
        let db = try openDatabaseIfNeeded()
        let idStr = id.uuidString

        try db.withTransaction {
            try db.run(
                "UPDATE threads SET title = ? WHERE id = ?;",
                bindings: [.text(bounded), .text(idStr)]
            )
            try rebuildFTSRowInOpenTransaction(threadID: idStr, in: db)
        }
        db.enforcePrivatePermissions()
    }

    public func togglePin(id: UUID) throws {
        let db = try openDatabaseIfNeeded()
        try db.withTransaction {
            try db.run(
                "UPDATE threads SET is_pinned = CASE WHEN is_pinned = 0 THEN 1 ELSE 0 END WHERE id = ?;",
                bindings: [.text(id.uuidString)]
            )
        }
        db.enforcePrivatePermissions()
    }

    public func deleteThread(id: UUID) throws {
        let db = try openDatabaseIfNeeded()
        let idStr = id.uuidString
        let candidateImages = managedImagePaths(in: db, threadID: idStr)
        try db.withTransaction {
            try db.run("DELETE FROM session_events WHERE thread_id = ?;", bindings: [.text(idStr)])
            try db.run("DELETE FROM threads_fts WHERE thread_id = ?;", bindings: [.text(idStr)])
            try db.run("DELETE FROM threads WHERE id = ?;", bindings: [.text(idStr)])
        }
        db.enforcePrivatePermissions()
        if !candidateImages.isEmpty {
            let stillReferenced = managedImagePaths(in: db, threadID: nil)
            for orphanPath in candidateImages.subtracting(stillReferenced) {
                imageAttachmentStore.removeManagedImage(atPath: orphanPath)
            }
        }
    }

    private func managedImagePaths(in db: SQLiteDatabase, threadID: String?) -> Set<String> {
        let sql: String
        let bindings: [SQLiteValue]
        if let threadID {
            sql = "SELECT user_images_json FROM turns WHERE thread_id = ? AND user_images_json IS NOT NULL;"
            bindings = [.text(threadID)]
        } else {
            sql = "SELECT user_images_json FROM turns WHERE user_images_json IS NOT NULL;"
            bindings = []
        }
        let decoder = self.decoder
        let rows = (try? db.query(sql, bindings: bindings) { row -> [String] in
            guard let raw = row.optionalString(0) else { return [] }
            return (try? decoder.decode([String].self, from: Data(raw.utf8))) ?? []
        }) ?? []
        var managed = Set<String>()
        for list in rows {
            for path in list where imageAttachmentStore.isManagedPath(path) {
                managed.insert(URL(fileURLWithPath: path).standardizedFileURL.path)
            }
        }
        return managed
    }

    // MARK: - Session Event Log (Schema v4)

    public struct StoredSessionEvent: Sendable, Equatable {
        public let epoch: UInt64
        public let seq: UInt64
        public let event: AgentSessionEvent
        public let createdAt: Date

        public init(epoch: UInt64, seq: UInt64, event: AgentSessionEvent, createdAt: Date) {
            self.epoch = epoch
            self.seq = seq
            self.event = event
            self.createdAt = createdAt
        }
    }

    public func appendSessionEvent(
        threadID: UUID,
        epoch: UInt64,
        seq: UInt64,
        event: AgentSessionEvent,
        at now: Date = .now
    ) throws {
        if case .subscriptionUsageUpdated = event { return }
        let db = try openDatabaseIfNeeded()
        let eventJSON = try encodeJSONString(event)
        try db.run(
            """
            INSERT OR REPLACE INTO session_events (thread_id, epoch, seq, event_json, created_at)
            VALUES (?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(threadID.uuidString),
                .integer(Int64(bitPattern: epoch)),
                .integer(Int64(bitPattern: seq)),
                .text(eventJSON),
                .real(now.timeIntervalSince1970),
            ]
        )
    }

    public func loadSessionEvents(
        threadID: UUID,
        epoch: UInt64,
        afterSeq: UInt64,
        limit: Int = 4096
    ) -> [StoredSessionEvent] {
        guard let db = try? openDatabaseIfNeeded() else { return [] }
        let decoder = self.decoder
        let sql = """
        SELECT epoch, seq, event_json, created_at
        FROM session_events
        WHERE thread_id = ? AND epoch = ? AND seq > ?
        ORDER BY seq ASC
        LIMIT ?;
        """
        let rows = (try? db.query(
            sql,
            bindings: [
                .text(threadID.uuidString),
                .integer(Int64(bitPattern: epoch)),
                .integer(Int64(bitPattern: afterSeq)),
                .integer(Int64(max(1, limit))),
            ]
        ) { row -> StoredSessionEvent? in
            let rawEpoch = UInt64(bitPattern: row.int64(0))
            let rawSeq = UInt64(bitPattern: row.int64(1))
            let json = row.string(2)
            let createdAt = Date(timeIntervalSince1970: row.double(3))
            guard let decoded = try? decoder.decode(AgentSessionEvent.self, from: Data(json.utf8)) else {
                return nil
            }
            return StoredSessionEvent(epoch: rawEpoch, seq: rawSeq, event: decoded, createdAt: createdAt)
        }) ?? []
        return rows.compactMap { $0 }
    }

    public func pruneSessionEvents(
        threadID: UUID,
        epoch: UInt64,
        keepLatest: Int = 2048
    ) throws {
        let db = try openDatabaseIfNeeded()
        let idStr = threadID.uuidString
        try db.withTransaction {
            // Drop older epochs and retain only the most recent `keepLatest` rows for current epoch.
            try db.run(
                "DELETE FROM session_events WHERE thread_id = ? AND epoch != ?;",
                bindings: [.text(idStr), .integer(Int64(bitPattern: epoch))]
            )
            try db.run(
                """
                DELETE FROM session_events
                WHERE thread_id = ? AND epoch = ? AND seq NOT IN (
                    SELECT seq FROM session_events
                    WHERE thread_id = ? AND epoch = ?
                    ORDER BY seq DESC
                    LIMIT ?
                );
                """,
                bindings: [
                    .text(idStr),
                    .integer(Int64(bitPattern: epoch)),
                    .text(idStr),
                    .integer(Int64(bitPattern: epoch)),
                    .integer(Int64(max(0, keepLatest))),
                ]
            )
        }
    }

    public func deleteSessionEvents(threadID: UUID) throws {
        let db = try openDatabaseIfNeeded()
        try db.run(
            "DELETE FROM session_events WHERE thread_id = ?;",
            bindings: [.text(threadID.uuidString)]
        )
    }

    // MARK: - Storage Maintenance

    public func maintainStorage(at now: Date = .now) throws {
        let db = try openDatabaseIfNeeded()
        guard try db.queryScalarInt("PRAGMA user_version;") == Int64(Self.currentSchemaVersion) else { return }

        try db.withoutBusyWait {
            let lastMerge = try db.query("SELECT last_index_merge_at FROM thread_store_maintenance WHERE id = 1;") {
                $0.double(0)
            }.first
            let timestamp = now.timeIntervalSince1970
            if lastMerge.map({ timestamp - $0 >= Self.indexMergeInterval || timestamp < $0 }) ?? true {
                // FTS5 merges discarded postings from replaced and deleted search rows.
                try db.withTransaction {
                    try db.execute("INSERT INTO threads_fts (threads_fts, rank) VALUES ('merge', 64);")
                    try db.run(
                        "INSERT OR REPLACE INTO thread_store_maintenance (id, last_index_merge_at) VALUES (1, ?);",
                        bindings: [.real(timestamp)]
                    )
                }
                if try db.queryScalarInt("PRAGMA auto_vacuum;") == 0 {
                    try enableIncrementalVacuum(on: db)
                }
            }

            if try db.queryScalarInt("PRAGMA auto_vacuum;") == 2,
               try db.queryScalarInt("PRAGMA freelist_count;") ?? 0 > 0 {
                try db.execute("PRAGMA incremental_vacuum(128);")
                maintenanceCheckpointPending = true
            }
            if maintenanceCheckpointPending {
                let busy = try db.queryScalarInt("PRAGMA wal_checkpoint(TRUNCATE);")
                maintenanceCheckpointPending = busy != 0
            }
        }
    }

    private func enableIncrementalVacuum(on db: SQLiteDatabase) throws {
        let pageCount = try db.queryScalarInt("PRAGMA page_count;") ?? 0
        let freePages = try db.queryScalarInt("PRAGMA freelist_count;") ?? 0
        let pageSize = try db.queryScalarInt("PRAGMA page_size;") ?? 4096
        let freeDisk = try FileManager.default.attributesOfFileSystem(forPath: baseDirectory.path)[.systemFreeSize] as? NSNumber
        guard let freeDisk, freeDisk.int64Value >= 2 * (pageCount - freePages) * pageSize else { return }

        // SQLite needs a one-time rewrite to add pointer-map pages to an existing database.
        try db.execute("PRAGMA auto_vacuum = INCREMENTAL;")
        try db.execute("VACUUM;")
        maintenanceCheckpointPending = true
    }

    // MARK: - Transaction Helpers

    private func upsertThreadInOpenTransaction(_ thread: PersistedAgentThread, in db: SQLiteDatabase) throws {
        let summary = thread.summary
        let threadID = summary.id.uuidString
        let normalizedCWD = Self.normalizedDirectory(summary.workingDirectory)

        try db.run(
            """
            INSERT INTO threads (
                id, title, working_directory, normalized_cwd,
                active_provider_id, active_model_id, active_reasoning_effort,
                turn_count, last_preview, created_at, updated_at, is_pinned, is_archived, fork_origin_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                working_directory = excluded.working_directory,
                normalized_cwd = excluded.normalized_cwd,
                active_provider_id = excluded.active_provider_id,
                active_model_id = excluded.active_model_id,
                active_reasoning_effort = excluded.active_reasoning_effort,
                turn_count = excluded.turn_count,
                last_preview = excluded.last_preview,
                updated_at = excluded.updated_at,
                is_pinned = excluded.is_pinned,
                is_archived = excluded.is_archived;
            """,
            bindings: [
                .text(threadID),
                .text(summary.title),
                .text(summary.workingDirectory),
                .text(normalizedCWD),
                .text(summary.activeProviderID.rawValue),
                summary.activeModelID.map(SQLiteValue.text) ?? .null,
                summary.activeReasoningEffort.map(SQLiteValue.text) ?? .null,
                .integer(Int64(summary.turnCount)),
                .text(summary.lastPreview),
                .real(summary.createdAt.timeIntervalSince1970),
                .real(summary.updatedAt.timeIntervalSince1970),
                .integer(summary.isPinned ? 1 : 0),
                .integer(summary.isArchived ? 1 : 0),
                try thread.forkOrigin.map { .text(try encodeJSONString($0)) } ?? .null,
            ]
        )

        // Sync provider bindings.
        try db.run("DELETE FROM provider_bindings WHERE thread_id = ?;", bindings: [.text(threadID)])
        for (_, binding) in thread.providerBindings {
            try db.run(
                """
                INSERT INTO provider_bindings (
                    thread_id, provider_id, native_session_id, last_synced_turn_id, updated_at
                ) VALUES (?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(threadID),
                    .text(binding.providerID.rawValue),
                    .text(binding.nativeSessionID),
                    binding.lastSyncedTurnID.map(SQLiteValue.text) ?? .null,
                    .real(binding.updatedAt.timeIntervalSince1970),
                ]
            )
        }

        // Upsert turns incrementally by (thread_id, turn_id) and prune removed tail rows.
        var bodyParts: [String] = []
        bodyParts.reserveCapacity(thread.turns.count)
        var providerSet = Set<String>([summary.activeProviderID.rawValue])

        for (index, turn) in thread.turns.enumerated() {
            if let pid = turn.providerID?.rawValue {
                providerSet.insert(pid)
            }
            let userImagesJSON: String?
            if let images = turn.userImages, !images.isEmpty {
                userImagesJSON = try encodeJSONString(images)
            } else {
                userImagesJSON = nil
            }
            let statusJSON = try encodeJSONString(turn.status)
            let itemsJSON = try encodeBoundedItemsJSON(turn.items)
            let usageJSON = try turn.usage.map { try encodeJSONString($0) }
            let searchable = Self.extractSearchableText(from: turn)
            if !searchable.isEmpty {
                bodyParts.append(searchable)
            }

            try db.run(
                """
                INSERT INTO turns (
                    thread_id, turn_index, turn_id, provider_id, model_id,
                    user_text, user_images_json, status_json, items_json, usage_json,
                    searchable_text, started_at, finished_at, changes_summary_json
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(thread_id, turn_id) DO UPDATE SET
                    turn_index = excluded.turn_index,
                    provider_id = excluded.provider_id,
                    model_id = excluded.model_id,
                    user_text = excluded.user_text,
                    user_images_json = excluded.user_images_json,
                    status_json = excluded.status_json,
                    items_json = excluded.items_json,
                    usage_json = excluded.usage_json,
                    searchable_text = excluded.searchable_text,
                    started_at = excluded.started_at,
                    finished_at = excluded.finished_at,
                    changes_summary_json = excluded.changes_summary_json;
                """,
                bindings: [
                    .text(threadID),
                    .integer(Int64(index)),
                    .text(turn.id),
                    turn.providerID.map { .text($0.rawValue) } ?? .null,
                    turn.modelID.map(SQLiteValue.text) ?? .null,
                    .text(turn.userText),
                    userImagesJSON.map(SQLiteValue.text) ?? .null,
                    .text(statusJSON),
                    .text(itemsJSON),
                    usageJSON.map(SQLiteValue.text) ?? .null,
                    .text(searchable),
                    .real(turn.startedAt.timeIntervalSince1970),
                    turn.finishedAt.map { .real($0.timeIntervalSince1970) } ?? .null,
                    try turn.changesSummary.map { .text(try encodeJSONString($0)) } ?? .null,
                ]
            )
        }
        try db.run(
            "DELETE FROM turns WHERE thread_id = ? AND turn_index >= ?;",
            bindings: [.text(threadID), .integer(Int64(thread.turns.count))]
        )

        // Update FTS5 index row.
        let combinedBody = String(bodyParts.joined(separator: "\n").prefix(Self.maxFTSBodyChars))
        let providersText = providerSet.sorted().joined(separator: " ")
        try db.run("DELETE FROM threads_fts WHERE thread_id = ?;", bindings: [.text(threadID)])
        try db.run(
            """
            INSERT INTO threads_fts (thread_id, title, body, provider_id, working_directory)
            VALUES (?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(threadID),
                .text(summary.title),
                .text(combinedBody),
                .text(providersText),
                .text(summary.workingDirectory),
            ]
        )
    }

    private func rebuildFTSRowInOpenTransaction(threadID: String, in db: SQLiteDatabase) throws {
        let meta = try db.query(
            "SELECT title, active_provider_id, working_directory FROM threads WHERE id = ? LIMIT 1;",
            bindings: [.text(threadID)]
        ) { row -> (String, String, String) in
            (row.string(0), row.string(1), row.string(2))
        }.first
        guard let (title, activeProvider, workingDirectory) = meta else { return }

        let turnTexts = try db.query(
            "SELECT searchable_text, provider_id FROM turns WHERE thread_id = ? ORDER BY turn_index ASC;",
            bindings: [.text(threadID)]
        ) { row -> (String, String?) in
            (row.string(0), row.optionalString(1))
        }
        var providers = Set<String>([activeProvider])
        var bodyParts: [String] = []
        for (text, pid) in turnTexts {
            if let pid { providers.insert(pid) }
            if !text.isEmpty { bodyParts.append(text) }
        }
        let body = String(bodyParts.joined(separator: "\n").prefix(Self.maxFTSBodyChars))

        try db.run("DELETE FROM threads_fts WHERE thread_id = ?;", bindings: [.text(threadID)])
        try db.run(
            """
            INSERT INTO threads_fts (thread_id, title, body, provider_id, working_directory)
            VALUES (?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(threadID),
                .text(title),
                .text(body),
                .text(providers.sorted().joined(separator: " ")),
                .text(workingDirectory),
            ]
        )
    }

    // MARK: - Database Bootstrap

    private func openDatabaseIfNeeded() throws -> SQLiteDatabase {
        if let database { return database }
        let db = try SQLiteDatabase(fileURL: databaseURL)
        try applySchemaIfNeeded(on: db)
        database = db
        maintenanceTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch { return }
                guard let self, !Task.isCancelled else { return }
                do {
                    try await self.maintainStorage()
                } catch {
                    Self.logger.error("Thread database maintenance failed: \(error.localizedDescription)")
                }
            }
        }
        return db
    }

    private func applySchemaIfNeeded(on db: SQLiteDatabase) throws {
        let existingVersion = Int(try db.queryScalarInt("PRAGMA user_version;") ?? 0)
        guard existingVersion < Self.currentSchemaVersion else { return }

        try db.withTransaction {
            try db.execute(
                """
                CREATE TABLE IF NOT EXISTS threads (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL,
                    working_directory TEXT NOT NULL,
                    normalized_cwd TEXT NOT NULL,
                    active_provider_id TEXT NOT NULL,
                    active_model_id TEXT,
                    active_reasoning_effort TEXT,
                    turn_count INTEGER NOT NULL DEFAULT 0,
                    last_preview TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    is_pinned INTEGER NOT NULL DEFAULT 0,
                    is_archived INTEGER NOT NULL DEFAULT 0
                );

                CREATE INDEX IF NOT EXISTS idx_threads_cwd_order
                    ON threads (is_archived, normalized_cwd, is_pinned DESC, updated_at DESC);

                CREATE INDEX IF NOT EXISTS idx_threads_global_order
                    ON threads (is_archived, is_pinned DESC, updated_at DESC);

                CREATE TABLE IF NOT EXISTS provider_bindings (
                    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
                    provider_id TEXT NOT NULL,
                    native_session_id TEXT NOT NULL,
                    last_synced_turn_id TEXT,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (thread_id, provider_id)
                );

                CREATE TABLE IF NOT EXISTS turns (
                    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
                    turn_index INTEGER NOT NULL,
                    turn_id TEXT NOT NULL,
                    provider_id TEXT,
                    model_id TEXT,
                    user_text TEXT NOT NULL,
                    user_images_json TEXT,
                    status_json TEXT NOT NULL,
                    items_json TEXT NOT NULL,
                    usage_json TEXT,
                    searchable_text TEXT NOT NULL DEFAULT '',
                    started_at REAL NOT NULL,
                    finished_at REAL,
                    PRIMARY KEY (thread_id, turn_id)
                );

                CREATE INDEX IF NOT EXISTS idx_turns_order
                    ON turns (thread_id, turn_index ASC);

                CREATE VIRTUAL TABLE IF NOT EXISTS threads_fts USING fts5(
                    thread_id UNINDEXED,
                    title,
                    body,
                    provider_id,
                    working_directory,
                    tokenize = 'unicode61'
                );

                CREATE TABLE IF NOT EXISTS thread_store_maintenance (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    last_index_merge_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS session_events (
                    thread_id TEXT NOT NULL,
                    epoch INTEGER NOT NULL,
                    seq INTEGER NOT NULL,
                    event_json TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    PRIMARY KEY (thread_id, epoch, seq)
                );

                CREATE INDEX IF NOT EXISTS idx_session_events_lookup
                    ON session_events (thread_id, epoch, seq ASC);

                INSERT INTO threads_fts (threads_fts, rank) VALUES ('usermerge', 2);
                """
            )
            let turnColumns = Set(try db.query("PRAGMA table_info(turns);") { $0.string(1) })
            if !turnColumns.contains("user_images_json") {
                try db.execute("ALTER TABLE turns ADD COLUMN user_images_json TEXT;")
            }
            if !turnColumns.contains("changes_summary_json") {
                try db.execute("ALTER TABLE turns ADD COLUMN changes_summary_json TEXT;")
            }
            let threadColumns = try db.query("PRAGMA table_info(threads);") { $0.string(1) }
            if !threadColumns.contains("fork_origin_json") {
                try db.execute("ALTER TABLE threads ADD COLUMN fork_origin_json TEXT;")
            }
            try db.execute("PRAGMA user_version = \(Self.currentSchemaVersion);")
        }
        db.enforcePrivatePermissions()
    }

    // MARK: - Encoding & Mapping Helpers

    private func encodeJSONString<T: Encodable>(_ value: T) throws -> String {
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private func encodeBoundedItemsJSON(_ items: [PersistedTimelineItem]) throws -> String {
        var data = try encoder.encode(items)
        if data.count > Self.maxTurnItemsBytes {
            let compact = items.map { item -> PersistedTimelineItem in
                if case let .toolCall(call) = item {
                    let trimmed = PersistedToolCall(
                        from: AgentToolCallSnapshot(
                            id: call.id,
                            title: call.title,
                            kind: call.kind,
                            status: call.status,
                            locations: call.locations,
                            outputText: call.outputText.map { String($0.prefix(1024)) }
                        ),
                        maxOutputChars: 1024
                    )
                    return .toolCall(trimmed)
                }
                return item
            }
            data = try encoder.encode(compact)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func mapSummaryRow(_ row: SQLiteRow) throws -> AgentThreadSummary {
        guard let id = UUID(uuidString: row.string(0)) else {
            throw SQLiteError(code: 1, message: "Corrupted thread UUID in database")
        }
        return AgentThreadSummary(
            id: id,
            title: row.string(1),
            workingDirectory: row.string(2),
            activeProviderID: NativeAgentProviderID(rawValue: row.string(3)),
            activeModelID: row.optionalString(4),
            activeReasoningEffort: row.optionalString(5),
            turnCount: row.int(6),
            lastPreview: row.string(7),
            createdAt: Date(timeIntervalSince1970: row.double(8)),
            updatedAt: Date(timeIntervalSince1970: row.double(9)),
            isPinned: row.bool(10),
            isArchived: row.bool(11)
        )
    }

    private static func extractSearchableText(from turn: PersistedAgentTurn) -> String {
        var parts: [String] = []
        let user = turn.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !user.isEmpty { parts.append(user) }
        for item in turn.items {
            switch item {
            case let .assistantText(_, text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            case let .toolCall(call):
                if !call.title.isEmpty { parts.append(call.title) }
                if !call.locations.isEmpty { parts.append(call.locations.joined(separator: " ")) }
            case let .resolvedQuestion(request, resolution):
                for q in request.questions {
                    let prompt = q.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !prompt.isEmpty { parts.append(prompt) }
                }
                if case let .answered(answers) = resolution {
                    let secretIDs = Set(request.questions.filter(\.isSecret).map(\.id))
                    for answer in answers where !secretIDs.contains(answer.questionID) {
                        let text = answer.formattedDisplayText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { parts.append(text) }
                    }
                }
            case .thinking, .resolvedApproval, .plan, .handoff, .notice, .error:
                break
            }
        }
        return parts.joined(separator: "\n")
    }

    /// Safely quotes a single search term into an FTS5 prefix expression (`"term"*`)
    /// so punctuation or FTS operators in user input never cause syntax errors.
    private static func makeFTSPrefixQuery(for term: String) -> String? {
        let cleaned = term.filter { !$0.isNewline && $0 != "\0" }
        guard !cleaned.isEmpty, cleaned.contains(where: { $0.isLetter || $0.isNumber }) else {
            return nil
        }
        let escaped = cleaned.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\"*"
    }

    private static func normalizedDirectory(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

private extension PersistedTimelineItem {
    func toDomain(defaultProviderID: NativeAgentProviderID) -> AgentTimelineItem {
        _ = defaultProviderID
        return toDomain()
    }
}
