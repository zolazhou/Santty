import Foundation

/// Central actor owning all live `AgentRuntimeSession`s, the sole `AgentThreadStore`
/// SQLite instance, idle session reaping, draining support, and global session list broadcasts.
public actor AgentRuntimeManager {
    public static let protocolVersion = SanttyDaemonVersion.protocolVersion
    public static let binaryVersion = SanttyDaemonVersion.binaryVersion

    public let daemonID: String
    private var persistentHostID: String?
    public let threadStore: AgentThreadStore
    public let modelCatalogStore: AgentModelCatalogStore
    public let gitWorkflowManager: GitWorkflowManager
    public let isInProcess: Bool
    public let socketPath: String?

    private let adapterFactory: AgentRuntimeSession.AdapterFactory
    private let providerAvailabilityProbe: (@Sendable () async -> [AgentProviderAvailability])?
    private let idleTimeout: Duration
    private var sessions: [UUID: AgentRuntimeSession] = [:]
    private var cachedSummaries: [UUID: AgentRuntimeSessionSummary] = [:]
    private var summarySubscribers: [UUID: AsyncStream<[AgentRuntimeSessionSummary]>.Continuation] = [:]
    private var activeModelProbeTasks: [NativeAgentProviderID: Task<AgentModelCatalogSnapshot, Error>] = [:]
    private var sweeperTask: Task<Void, Never>?
    private var isDraining = false
    private var onDrainReady: (@Sendable () async -> Void)?

    public init(
        daemonID: String = UUID().uuidString,
        threadStore: AgentThreadStore = .shared,
        modelCatalogStore: AgentModelCatalogStore? = nil,
        isInProcess: Bool = false,
        socketPath: String? = nil,
        idleTimeout: Duration = .seconds(30 * 60),
        adapterFactory: @escaping AgentRuntimeSession.AdapterFactory = { $0.makeLocalAdapter() },
        providerAvailabilityProbe: (@Sendable () async -> [AgentProviderAvailability])? = nil,
        gitWorkflowManager: GitWorkflowManager? = nil
    ) {
        self.daemonID = daemonID
        self.threadStore = threadStore
        self.modelCatalogStore = modelCatalogStore ?? AgentModelCatalogStore(directory: threadStore.baseDirectory)
        self.gitWorkflowManager = gitWorkflowManager ?? GitWorkflowManager(threadStore: threadStore)
        self.isInProcess = isInProcess
        self.socketPath = socketPath
        self.idleTimeout = idleTimeout
        self.adapterFactory = adapterFactory
        self.providerAvailabilityProbe = providerAvailabilityProbe
    }

    public func startMaintenanceLoops() {
        guard sweeperTask == nil else { return }
        let interval = idleTimeout
        sweeperTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                await self?.sweepIdleSessions(olderThan: interval)
            }
        }
    }

    public func stopMaintenanceLoops() {
        sweeperTask?.cancel()
        sweeperTask = nil
    }

    // MARK: - Daemon Info & Draining

    public func setHostID(_ hostID: String?) {
        persistentHostID = hostID
    }

    public func daemonInfo() async -> AgentDaemonInfo {
        var runningTurns = 0
        for session in sessions.values {
            if await session.isRunningTurn {
                runningTurns += 1
            }
        }
        return AgentDaemonInfo(
            daemonID: daemonID,
            hostID: persistentHostID,
            protocolVersion: Self.protocolVersion,
            binaryVersion: Self.binaryVersion,
            pid: ProcessInfo.processInfo.processIdentifier,
            socketPath: socketPath,
            isInProcess: isInProcess,
            activeSessionCount: sessions.count,
            runningTurnCount: runningTurns,
            isDraining: isDraining
        )
    }

    public func beginDraining(onReady: (@Sendable () async -> Void)? = nil) async -> Bool {
        isDraining = true
        if let onReady {
            onDrainReady = onReady
        }
        return await checkDrainCompletion()
    }

    @discardableResult
    private func checkDrainCompletion() async -> Bool {
        guard isDraining else { return false }
        for session in sessions.values {
            if await session.isRunningTurn {
                return false
            }
            let summary = await session.currentSummary()
            if summary.subscriberCount > 0 {
                return false
            }
        }
        let callback = onDrainReady
        onDrainReady = nil
        if let callback {
            await callback()
        }
        return true
    }

    // MARK: - Thread Persistence (Single Authority)

    public func listThreads(
        workingDirectory: String? = nil,
        includeAllDirectories: Bool = false,
        query: String = ""
    ) async -> [AgentThreadSummary] {
        await threadStore.listSummaries(
            workingDirectory: workingDirectory,
            includeAllDirectories: includeAllDirectories,
            query: query
        )
    }

    /// A read never attaches a viewer, starts an agent, or changes the replay cursor.
    public func readThread(_ request: AgentThreadReadRequest) async throws -> AgentThreadReadResult {
        try request.validate()
        if let session = sessions[request.threadID] {
            let snapshot = await session.currentSnapshot()
            return try AgentThreadReadFormatter.response(for: snapshot, request: request)
        }
        guard let stored = await threadStore.loadThread(id: request.threadID) else {
            throw ThreadReadError.notFound
        }
        return try AgentThreadReadFormatter.response(for: stored, request: request)
    }

    public func loadThread(id: UUID) async -> PersistedAgentThread? {
        await threadStore.loadThread(id: id)
    }

    public func forkThread(threadID: UUID, throughTurnID: String) async throws -> AgentThreadSummary {
        let live = await sessions[threadID]?.currentSnapshot()
        return try await threadStore.forkThread(id: threadID, live: live, throughTurnID: throughTurnID)
    }

    public func saveThread(_ thread: PersistedAgentThread) async throws {
        try await threadStore.saveThread(thread)
    }

    public func deleteThread(id: UUID) async throws {
        await stopSession(threadID: id)
        try await threadStore.deleteThread(id: id)
    }

    public func togglePinThread(id: UUID) async throws {
        try await threadStore.togglePin(id: id)
    }

    public func archiveImage(at url: URL) -> URL? {
        threadStore.imageAttachmentStore.archiveImage(at: url)
    }

    public func uploadImageAttachment(data: Data, filename: String) -> AgentUploadedAttachment? {
        guard let url = threadStore.imageAttachmentStore.archiveImageData(data, filename: filename) else {
            return nil
        }
        return AgentUploadedAttachment(attachmentID: url.lastPathComponent, path: url.path)
    }

    public func fetchImageAttachment(pathOrID: String) -> AgentFetchedAttachment? {
        guard let loaded = threadStore.imageAttachmentStore.readManagedImage(pathOrID: pathOrID) else {
            return nil
        }
        return AgentFetchedAttachment(
            attachmentID: loaded.attachmentID,
            mimeType: loaded.mimeType,
            data: loaded.data
        )
    }

    public func listWorkspaceFiles(workingDirectory: String, query: String, limit: Int) async -> [String] {
        let clampedLimit = max(1, min(limit, 200))
        let rootPath = Self.resolveDaemonWorkingDirectory(workingDirectory)
        return await Task.detached(priority: .userInitiated) {
            Self.scanWorkspaceFiles(rootPath: rootPath, query: query, limit: clampedLimit)
        }.value
    }

    public func readWorkspaceFile(
        workingDirectory: String,
        path: String,
        maxBytes: Int = 256 * 1024
    ) async -> AgentWorkspaceFileContent? {
        let clampedMax = max(1024, min(maxBytes, 512 * 1024))
        let resolvedPath = Self.resolveDaemonFilePath(path, workingDirectory: workingDirectory)
        return await Task.detached(priority: .userInitiated) {
            Self.readRegularTextFile(atPath: resolvedPath, maxBytes: clampedMax)
        }.value
    }

    public func openFileInHostNeovim(
        workingDirectory: String,
        path: String,
        line: Int?,
        column: Int?,
        preferredPIDs: [Int32] = []
    ) async -> AgentNeovimOpenResult {
        let resolvedPath = Self.resolveDaemonFilePath(path, workingDirectory: workingDirectory)
        return await Task.detached(priority: .userInitiated) {
            HostNeovimOpener.openFile(
                resolvedPath: resolvedPath,
                line: line,
                column: column,
                preferredPIDs: preferredPIDs
            )
        }.value
    }

    public static func resolveDaemonFilePath(_ rawPath: String, workingDirectory: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if trimmed == "~" {
            return home
        }
        if trimmed.hasPrefix("~/") {
            return URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent(String(trimmed.dropFirst(2)))
                .standardizedFileURL.path
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
        let baseDir = resolveDaemonWorkingDirectory(workingDirectory)
        return URL(fileURLWithPath: baseDir, isDirectory: true)
            .appendingPathComponent(trimmed)
            .standardizedFileURL.path
    }

    private static func readRegularTextFile(atPath path: String, maxBytes: Int) -> AgentWorkspaceFileContent? {
        let url = URL(fileURLWithPath: path)
        let canonicalURL = url.resolvingSymlinksInPath()
        guard let values = try? canonicalURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true
        else {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: canonicalURL) else {
            return nil
        }
        defer { try? handle.close() }
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: maxBytes + 1) ?? Data()
        } catch {
            return nil
        }
        let truncated = chunk.count > maxBytes
        let payload = truncated ? chunk.prefix(maxBytes) : chunk[...]
        let totalBytes = values.fileSize ?? payload.count

        // Detect binary files via NUL byte in the first 8 KiB.
        let sampleLen = min(payload.count, 8192)
        if payload.prefix(sampleLen).contains(0) {
            return AgentWorkspaceFileContent(
                resolvedPath: path,
                content: "",
                truncated: truncated,
                byteCount: totalBytes,
                isBinary: true
            )
        }
        var text = String(decoding: payload, as: UTF8.self)
        if truncated, text.last == "\u{FFFD}" {
            text.removeLast()
        }
        return AgentWorkspaceFileContent(
            resolvedPath: path,
            content: text,
            truncated: truncated,
            byteCount: totalBytes,
            isBinary: false
        )
    }

    public func listAvailableProviders() async -> [AgentProviderAvailability] {
        if let providerAvailabilityProbe {
            return await providerAvailabilityProbe()
        }
        return await Task.detached(priority: .userInitiated) {
            Self.probeAvailableProvidersOnHost()
        }.value
    }

    public static func probeAvailableProvidersOnHost(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        adaptersDirectory: URL = SanttyHomePaths.adaptersDirectory(),
        allowShellProbe: Bool = true,
        includeFallbackDirectories: Bool = true
    ) -> [AgentProviderAvailability] {
        let enrichedEnv = LoginShellEnvironment.enrichedEnvironment(
            base: environment,
            allowShellProbe: allowShellProbe,
            includeFallbackDirectories: includeFallbackDirectories
        )
        let fm = FileManager.default
        var results: [AgentProviderAvailability] = []

        for descriptor in NativeAgentProviderDescriptor.builtInDefaults {
            let resolvedURL = try? LoginShellEnvironment.resolveExecutable(
                named: descriptor.executableName,
                environment: enrichedEnv,
                allowShellProbe: false,
                includeFallbackDirectories: includeFallbackDirectories
            ).url
            results.append(AgentProviderAvailability(
                providerID: descriptor.id,
                displayName: descriptor.displayName,
                protocolKind: descriptor.protocolKind,
                executableName: descriptor.executableName,
                defaultArguments: descriptor.defaultArguments,
                installed: resolvedURL != nil,
                resolvedExecutablePath: resolvedURL?.path,
                isManagedAdapter: false
            ))
        }

        // Also scan host-local managed ACP adapters inside `~/.santty/adapters/*/manifest.json`.
        if let children = try? fm.contentsOfDirectory(
            at: adaptersDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            struct AdapterManifest: Decodable {
                let id: String
                let name: String
                let executablePath: String
                let arguments: [String]?
            }
            let decoder = JSONDecoder()
            var managedEntries: [AgentProviderAvailability] = []
            for dir in children {
                let manifestURL = dir.appendingPathComponent("manifest.json")
                guard let data = try? Data(contentsOf: manifestURL),
                      let manifest = try? decoder.decode(AdapterManifest.self, from: data),
                      !manifest.id.isEmpty
                else { continue }
                let pid = NativeAgentProviderID(rawValue: manifest.id)
                let index = results.firstIndex { $0.providerID == pid }
                let builtIn = index.map { results[$0] }
                let executableExists = fm.isExecutableFile(atPath: manifest.executablePath)
                let entry = AgentProviderAvailability(
                    providerID: pid,
                    displayName: builtIn?.displayName ?? manifest.name,
                    protocolKind: .acp,
                    executableName: manifest.executablePath,
                    defaultArguments: manifest.arguments ?? builtIn?.defaultArguments ?? [],
                    installed: executableExists,
                    resolvedExecutablePath: executableExists ? manifest.executablePath : nil,
                    isManagedAdapter: true
                )
                if let index {
                    guard results[index].protocolKind == .acp, executableExists else { continue }
                    results[index] = entry
                } else {
                    managedEntries.append(entry)
                }
            }
            managedEntries.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            results.append(contentsOf: managedEntries)
        }

        return results
    }

    /// Resolves a launchSpec against any host-local managed adapter manifest in `~/.santty/adapters/`
    /// when `executableOverridePath` is nil (so remote Linux hosts find adapters installed there).
    public static func resolvingHostManagedAdapter(
        for spec: AgentProviderLaunchSpec,
        adaptersDirectory: URL = SanttyHomePaths.adaptersDirectory()
    ) -> AgentProviderLaunchSpec {
        guard spec.executableOverridePath == nil else { return spec }
        let manifestURL = adaptersDirectory
            .appendingPathComponent(spec.providerID.rawValue, isDirectory: true)
            .appendingPathComponent("manifest.json")
        struct AdapterManifest: Decodable {
            let executablePath: String
            let arguments: [String]?
            let environment: [String: String]?
        }
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(AdapterManifest.self, from: data),
              FileManager.default.isExecutableFile(atPath: manifest.executablePath)
        else {
            return spec
        }
        var mergedEnv = spec.extraEnvironment
        if let manifestEnv = manifest.environment {
            for (key, value) in manifestEnv where key != "SANTTY_PANE_ID" && key != "SANTTY_THREAD_ID" && key != "SANTTY_CONTROL_SOCKET" {
                mergedEnv[key] = value
            }
        }
        return AgentProviderLaunchSpec(
            providerID: spec.providerID,
            displayName: spec.displayName,
            protocolKind: spec.protocolKind,
            executableName: manifest.executablePath,
            defaultArguments: manifest.arguments ?? spec.defaultArguments,
            executableOverridePath: manifest.executablePath,
            extraEnvironment: mergedEnv
        )
    }

    public static func resolveDaemonWorkingDirectory(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if trimmed.isEmpty || trimmed == "~" {
            return home
        }
        if trimmed.hasPrefix("~/") {
            return (home as NSString).appendingPathComponent(String(trimmed.dropFirst(2)))
        }
        return trimmed
    }

    private static func scanWorkspaceFiles(rootPath: String, query: String, limit: Int) -> [String] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootPath, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let ignoredDirs: Set<String> = [
            ".git", "node_modules", ".build", ".swiftpm", "Derived", "DerivedData",
            "target", "__pycache__", ".venv", "venv", ".next", "dist", "build",
        ]
        let lowerQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let deadline = Date().addingTimeInterval(0.35)
        let maxScanned = 4_000
        var scanned = 0
        var matches: [String] = []
        matches.reserveCapacity(min(limit, 64))

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        for case let fileURL as URL in enumerator {
            scanned += 1
            if scanned > maxScanned || (scanned % 128 == 0 && Date() > deadline) {
                break
            }
            let name = fileURL.lastPathComponent
            let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                if ignoredDirs.contains(name) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            guard fullPath.hasPrefix(rootPrefix) else { continue }
            let relative = String(fullPath.dropFirst(rootPrefix.count))
            if lowerQuery.isEmpty || relative.lowercased().contains(lowerQuery) {
                matches.append(relative)
                if matches.count >= limit {
                    break
                }
            }
        }
        return matches.sorted()
    }

    // MARK: - Runtime Sessions

    public func listRuntimeSessions() async -> [AgentRuntimeSessionSummary] {
        var result: [AgentRuntimeSessionSummary] = []
        result.reserveCapacity(sessions.count)
        for (id, session) in sessions {
            let summary = await session.currentSummary()
            cachedSummaries[id] = summary
            result.append(summary)
        }
        return Self.sortedSummaries(result)
    }

    public func subscribeRuntimeSessions() async -> AsyncStream<[AgentRuntimeSessionSummary]> {
        let subID = UUID()
        let (stream, continuation) = AsyncStream<[AgentRuntimeSessionSummary]>.makeStream(
            bufferingPolicy: .bufferingNewest(8)
        )
        summarySubscribers[subID] = continuation
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.removeSummarySubscriber(subID) }
        }
        let initial = await listRuntimeSessions()
        continuation.yield(initial)
        return stream
    }

    private func removeSummarySubscriber(_ id: UUID) {
        summarySubscribers.removeValue(forKey: id)
    }

    public func ensureSession(_ request: AgentSessionEnsureRequest) async throws -> AgentSessionEnsureResponse {
        let session = sessionOrCreate(
            threadID: request.threadID,
            launchSpec: request.launchSpec,
            workingDirectory: request.workingDirectory,
            permissionMode: request.permissionMode
        )
        let response = try await session.ensureConnected(request)
        let summary = await session.currentSummary()
        cachedSummaries[request.threadID] = summary
        broadcastSummaries()
        return response
    }

    public func subscribeSession(
        threadID: UUID,
        epoch: UInt64?,
        afterSeq: UInt64?
    ) async throws -> AgentSessionSubscription {
        guard let session = sessions[threadID] else {
            throw AgentTransportError("No active session for thread \(threadID.uuidString)", kind: .closed)
        }
        return await session.subscribe(epoch: epoch, afterSeq: afterSeq)
    }

    public func sendTurn(_ request: AgentSessionSendTurnRequest) async throws {
        guard let session = sessions[request.threadID] else {
            throw AgentTransportError("Session is not active for thread \(request.threadID.uuidString)", kind: .closed)
        }
        try await session.sendTurn(request)
    }

    public func refreshSubscriptionUsage(threadID: UUID) async {
        await sessions[threadID]?.refreshSubscriptionUsage()
    }

    public func cancelTurn(threadID: UUID) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.cancelTurn()
    }

    public func respondToApproval(
        threadID: UUID,
        requestID: String,
        decision: AgentApprovalDecision
    ) async throws -> AgentInteractionRespondStatus {
        guard let session = sessions[threadID] else { return .notFound }
        return try await session.respondToApproval(requestID: requestID, decision: decision)
    }

    public func respondToQuestion(
        threadID: UUID,
        requestID: String,
        resolution: AgentQuestionResolution
    ) async throws -> AgentInteractionRespondStatus {
        guard let session = sessions[threadID] else { return .notFound }
        return try await session.respondToQuestion(requestID: requestID, resolution: resolution)
    }

    public func setModel(threadID: UUID, modelID: String, reasoningEffort: String?) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.setModel(modelID: modelID, reasoningEffort: reasoningEffort)
    }

    public func setPermissionMode(threadID: UUID, mode: NativeAgentPermissionMode) async throws {
        guard let session = sessions[threadID] else { return }
        try await session.setPermissionMode(mode)
    }

    public func switchProvider(_ request: AgentSessionSwitchProviderRequest) async throws -> AgentSessionEnsureResponse {
        let session = sessionOrCreate(
            threadID: request.threadID,
            launchSpec: request.launchSpec,
            workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            permissionMode: request.permissionMode ?? .ask
        )
        let response = try await session.switchProvider(request)
        cachedSummaries[request.threadID] = await session.currentSummary()
        broadcastSummaries()
        return response
    }

    public func stopSession(threadID: UUID) async {
        guard let session = sessions.removeValue(forKey: threadID) else { return }
        cachedSummaries.removeValue(forKey: threadID)
        await session.stop()
        broadcastSummaries()
        _ = await checkDrainCompletion()
    }

    public func stopAllSessions() async {
        stopMaintenanceLoops()
        let all = Array(sessions.values)
        sessions.removeAll()
        cachedSummaries.removeAll()
        for session in all {
            await session.stop()
        }
        broadcastSummaries()
    }

    // MARK: - Internal Helpers

    private func sessionOrCreate(
        threadID: UUID,
        launchSpec: AgentProviderLaunchSpec,
        workingDirectory: String,
        permissionMode: NativeAgentPermissionMode
    ) -> AgentRuntimeSession {
        if let existing = sessions[threadID] {
            return existing
        }
        let session = AgentRuntimeSession(
            threadID: threadID,
            launchSpec: launchSpec,
            workingDirectory: workingDirectory,
            permissionMode: permissionMode,
            threadStore: threadStore,
            daemonSocketPath: socketPath,
            adapterFactory: adapterFactory,
            onSummaryChange: { [weak self] summary in
                await self?.handleSessionSummaryChange(summary)
            },
            onModelsDiscovered: { [weak self] providerID, models in
                guard let self else { return }
                _ = await self.modelCatalogStore.updateModels(models, for: providerID)
            }
        )
        sessions[threadID] = session
        return session
    }

    // MARK: - Server-Managed Model Catalog & Favorites

    public func modelCatalogSnapshot() async -> AgentModelCatalogSnapshot {
        await modelCatalogStore.currentSnapshot()
    }

    public func subscribeModelCatalog() async -> (snapshot: AgentModelCatalogSnapshot, stream: AsyncStream<AgentModelCatalogSnapshot>) {
        await modelCatalogStore.subscribe()
    }

    public func setModelFavorite(
        providerID: NativeAgentProviderID,
        modelID: String,
        isFavorite: Bool
    ) async -> AgentModelCatalogSnapshot {
        await modelCatalogStore.setFavorite(providerID: providerID, modelID: modelID, isFavorite: isFavorite)
    }

    public func updateModelCatalogCache(
        providerID: NativeAgentProviderID,
        models: [NativeAgentModelInfo]
    ) async -> AgentModelCatalogSnapshot {
        await modelCatalogStore.updateModels(models, for: providerID)
    }

    /// Probes an installed provider on the host to discover its available models, persists
    /// them to `modelCatalogStore`, and broadcasts the updated snapshot to all subscribers.
    public func probeProviderModels(providerID: NativeAgentProviderID) async throws -> AgentModelCatalogSnapshot {
        // 1. Reuse models from any already-running session for this provider.
        for session in sessions.values {
            let snap = await session.currentSnapshot()
            if snap.providerID == providerID, !snap.availableModels.isEmpty {
                return await modelCatalogStore.updateModels(snap.availableModels, for: providerID)
            }
        }

        // 2. Coalesce concurrent probes for the same provider.
        if let existing = activeModelProbeTasks[providerID] {
            return try await existing.value
        }

        let providers = await listAvailableProviders()
        let spec: AgentProviderLaunchSpec
        if let match = providers.first(where: { $0.providerID == providerID }) {
            guard match.installed else {
                throw AgentTransportError(
                    "\(match.displayName) ('\(match.executableName)') is not installed on this host.",
                    kind: .remoteError
                )
            }
            spec = AgentProviderLaunchSpec(
                providerID: match.providerID,
                displayName: match.displayName,
                protocolKind: match.protocolKind,
                executableName: match.executableName,
                defaultArguments: match.defaultArguments,
                executableOverridePath: match.resolvedExecutablePath
            )
        } else if let builtIn = AgentProviderLaunchSpec.builtIn(for: providerID) {
            spec = Self.resolvingHostManagedAdapter(for: builtIn)
        } else {
            throw AgentTransportError("Unknown provider '\(providerID.rawValue)'.", kind: .remoteError)
        }

        let factory = adapterFactory
        let store = modelCatalogStore
        let cwd = FileManager.default.homeDirectoryForCurrentUser.path

        let task = Task<AgentModelCatalogSnapshot, Error> {
            let adapter = factory(spec)
            do {
                let startResult = try await withThrowingTaskGroup(of: AgentSessionStartResult.self) { group in
                    group.addTask {
                        try await adapter.startSession(AgentSessionStartRequest(
                            workingDirectory: cwd,
                            resumeSessionID: nil,
                            suppressHistoryReplay: true,
                            modelID: nil,
                            reasoningEffort: nil,
                            permissionMode: .ask
                        ))
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(15))
                        throw AgentTransportError("Timed out probing models for \(spec.displayName).", kind: .timeout)
                    }
                    guard let first = try await group.next() else {
                        throw AgentTransportError("Probe cancelled for \(spec.displayName).", kind: .closed)
                    }
                    group.cancelAll()
                    return first
                }
                await adapter.stop()
                if !startResult.models.isEmpty {
                    return await store.updateModels(startResult.models, for: providerID)
                }
                return await store.currentSnapshot()
            } catch {
                await adapter.stop()
                throw error
            }
        }

        activeModelProbeTasks[providerID] = task
        defer { activeModelProbeTasks.removeValue(forKey: providerID) }
        return try await task.value
    }

    private func handleSessionSummaryChange(_ summary: AgentRuntimeSessionSummary) async {
        guard sessions[summary.threadID] != nil else { return }
        cachedSummaries[summary.threadID] = summary
        broadcastSummaries()
        if isDraining {
            _ = await checkDrainCompletion()
        }
    }

    private func broadcastSummaries() {
        let sorted = Self.sortedSummaries(Array(cachedSummaries.values))
        for cont in summarySubscribers.values {
            cont.yield(sorted)
        }
    }

    private func sweepIdleSessions(olderThan timeout: Duration) async {
        let (seconds, attoseconds) = timeout.components
        let interval = Double(seconds) + Double(attoseconds) / 1e18
        let cutoff = Date().addingTimeInterval(-max(1, interval))
        var toStop: [UUID] = []
        for (id, session) in sessions {
            if await session.isIdleForSweep(olderThan: cutoff) {
                toStop.append(id)
            }
        }
        for id in toStop {
            await stopSession(threadID: id)
        }
        if isDraining {
            _ = await checkDrainCompletion()
        }
    }

    private static func sortedSummaries(_ list: [AgentRuntimeSessionSummary]) -> [AgentRuntimeSessionSummary] {
        list.sorted { lhs, rhs in
            let lhsAttention = lhs.hasPendingApproval || lhs.hasPendingQuestion
            let rhsAttention = rhs.hasPendingApproval || rhs.hasPendingQuestion
            if lhsAttention != rhsAttention { return lhsAttention }
            if lhs.isBusy != rhs.isBusy { return lhs.isBusy }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.threadID.uuidString < rhs.threadID.uuidString
        }
    }
}
