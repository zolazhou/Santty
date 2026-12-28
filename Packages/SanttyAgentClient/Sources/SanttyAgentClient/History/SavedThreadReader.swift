#if os(macOS)
import Foundation

public actor SavedThreadReader {
    public static let shared = SavedThreadReader(databaseURL: SanttyDaemonPaths.defaultThreadStoreDirectory().appendingPathComponent("threads.sqlite"))
    private let databaseURL: URL
    private let decoder = JSONDecoder()

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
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
                    items: items.map { $0.toDomain() },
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
}
#endif
