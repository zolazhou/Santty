import Foundation

/// Persistent, server-owned authority for discovered models per provider and user-starred
/// favorite models on a `santtyd` host. Persists atomically to `<dataDir>/model-catalog.json`
/// with private (`0600`) file permissions and fans out updates to all connected clients.
public actor AgentModelCatalogStore {
    private struct DiskPayload: Codable {
        var version: Int = 1
        var modelsByProvider: [String: [NativeAgentModelInfo]] = [:]
        var favorites: [AgentModelFavorite] = []
    }

    public nonisolated let fileURL: URL

    private var payload: DiskPayload
    private var revision: UInt64 = 1
    private var subscribers: [UUID: AsyncStream<AgentModelCatalogSnapshot>.Continuation] = [:]
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    public init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("model-catalog.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        self.payload = Self.loadFromDisk(url: fileURL) ?? DiskPayload()
    }

    public func currentSnapshot() -> AgentModelCatalogSnapshot {
        AgentModelCatalogSnapshot(
            revision: revision,
            modelsByProvider: payload.modelsByProvider,
            favorites: payload.favorites
        )
    }

    public func subscribe() -> (snapshot: AgentModelCatalogSnapshot, stream: AsyncStream<AgentModelCatalogSnapshot>) {
        let snap = currentSnapshot()
        let subID = UUID()
        let (stream, cont) = AsyncStream<AgentModelCatalogSnapshot>.makeStream(
            bufferingPolicy: .bufferingNewest(16)
        )
        subscribers[subID] = cont
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(subID) }
        }
        return (snap, stream)
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    @discardableResult
    public func updateModels(
        _ models: [NativeAgentModelInfo],
        for providerID: NativeAgentProviderID
    ) -> AgentModelCatalogSnapshot {
        let key = providerID.rawValue
        guard !key.isEmpty, !models.isEmpty else {
            return currentSnapshot()
        }
        guard payload.modelsByProvider[key] != models else {
            return currentSnapshot()
        }
        payload.modelsByProvider[key] = models
        revision &+= 1
        persistToDisk()
        let snap = currentSnapshot()
        broadcast(snap)
        return snap
    }

    @discardableResult
    public func setFavorite(
        providerID: NativeAgentProviderID,
        modelID: String,
        isFavorite: Bool
    ) -> AgentModelCatalogSnapshot {
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !providerID.rawValue.isEmpty, !trimmedModel.isEmpty else {
            return currentSnapshot()
        }
        let target = AgentModelFavorite(providerID: providerID, modelID: trimmedModel)
        var changed = false
        if isFavorite {
            if !payload.favorites.contains(target) {
                payload.favorites.append(target)
                changed = true
            }
        } else {
            let before = payload.favorites.count
            payload.favorites.removeAll { $0 == target }
            changed = payload.favorites.count != before
        }
        guard changed else { return currentSnapshot() }
        revision &+= 1
        persistToDisk()
        let snap = currentSnapshot()
        broadcast(snap)
        return snap
    }

    private func broadcast(_ snapshot: AgentModelCatalogSnapshot) {
        for cont in subscribers.values {
            cont.yield(snapshot)
        }
    }

    private func persistToDisk() {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try encoder.encode(payload)
            try data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            // Best-effort persistence; in-memory catalog remains authoritative for live session.
        }
    }

    private static func loadFromDisk(url: URL) -> DiskPayload? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(DiskPayload.self, from: data)
        else {
            return nil
        }
        return decoded
    }
}
