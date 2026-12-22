import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Persistent Unix Domain Socket + optional LAN/Tailscale WebSocket JSON-RPC 2.0 server
/// hosting `AgentRuntimeManager`, `HerdrBridge`, and read-only `WorkspaceSnapshotReader`.
public actor SanttyDaemonServer {
    private static let logger = AgentRuntimeLogger(category: "SanttyDaemonServer")

    public let socketPath: String
    public let manager: AgentRuntimeManager
    public let mobileAuthStore: MobileAuthStore
    public let herdrBridge: HerdrBridge
    public let workspaceReader: WorkspaceSnapshotReader

    private let onDrainExit: (@Sendable () async -> Void)?
    private var mobileWebSocketServer: MobileWebSocketServer?
    #if canImport(CryptoKit) && !os(Linux)
    private var mobileRelayClient: MobileRelayClient?
    #endif
    private var listeningFD: Int32 = -1
    private var acceptQueue: DispatchQueue?
    private var isRunning = false
    private var clients: [UUID: ClientSession] = [:]

    public init(
        socketPath: String,
        manager: AgentRuntimeManager,
        mobileConfigURL: URL? = nil,
        workspaceFileURL: URL = SanttyHomePaths.workspaceFileURL(),
        herdrExecutableOverride: String? = nil,
        herdrEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        onDrainExit: (@Sendable () async -> Void)? = nil
    ) {
        self.socketPath = socketPath
        self.manager = manager
        self.mobileAuthStore = MobileAuthStore(configURL: mobileConfigURL)
        self.herdrBridge = HerdrBridge(executableOverride: herdrExecutableOverride, environment: herdrEnvironment)
        self.workspaceReader = WorkspaceSnapshotReader(fileURL: workspaceFileURL)
        self.onDrainExit = onDrainExit
    }

    public func start() async throws {
        guard !isRunning else { return }
        let fd = try UnixSocketSupport.createListeningSocket(at: socketPath)
        self.listeningFD = fd
        self.isRunning = true
        let persistentHostID = await mobileAuthStore.persistentHostID()
        await manager.setHostID(persistentHostID)
        await manager.startMaintenanceLoops()
        await workspaceReader.start()

        let wsServer = MobileWebSocketServer(
            authStore: mobileAuthStore,
            daemonIDProvider: { [manager] in
                await manager.daemonInfo().daemonID
            },
            onAuthenticatedConnection: { [weak self] deviceID, connection in
                await self?.registerWebSocketClient(deviceID: deviceID, connection: connection)
            }
        )
        self.mobileWebSocketServer = wsServer

        #if canImport(CryptoKit) && !os(Linux)
        let relayClient = MobileRelayClient(
            authStore: mobileAuthStore,
            daemonIDProvider: { [manager] in
                await manager.daemonInfo().daemonID
            },
            boundPortProvider: { [wsServer, mobileAuthStore] in
                if let bound = await wsServer.boundPort() {
                    return bound
                }
                return await mobileAuthStore.currentConfig().port
            },
            onAuthenticatedConnection: { [weak self] deviceID, connection in
                await self?.registerWebSocketClient(deviceID: deviceID, connection: connection)
            }
        )
        self.mobileRelayClient = relayClient
        #endif

        let mobileConfig = await mobileAuthStore.currentConfig()
        if mobileConfig.enabled || !mobileConfig.devices.isEmpty {
            _ = try? await mobileAuthStore.ensureHostIDPersisted()
        }
        if mobileConfig.enabled {
            do {
                try await wsServer.start(bindHost: mobileConfig.bindHost, port: mobileConfig.port)
            } catch {
                Self.logger.error("Failed starting mobile WebSocket listener: \(error.localizedDescription)")
            }
            #if canImport(CryptoKit) && !os(Linux)
            await relayClient.apply(config: mobileConfig.relay, gatewayEnabled: true)
            #endif
        }

        let queue = DispatchQueue(label: "Santty.daemon.accept", qos: .userInitiated)
        self.acceptQueue = queue
        queue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
        Self.logger.info("santtyd listening on \(socketPath)")
    }

    public func stop() async {
        guard isRunning else { return }
        isRunning = false
        let fd = listeningFD
        listeningFD = -1
        if fd >= 0 {
            _ = shutdown(fd, Int32(SHUT_RDWR))
            _ = PlatformPOSIX.close(fd: fd)
        }
        unlink(socketPath)

        #if canImport(CryptoKit) && !os(Linux)
        await mobileRelayClient?.stop()
        mobileRelayClient = nil
        #endif
        await mobileWebSocketServer?.stop()
        mobileWebSocketServer = nil
        await workspaceReader.stop()
        await herdrBridge.stop()

        let activeClients = Array(clients.values)
        clients.removeAll()
        for client in activeClients {
            await client.close()
        }
        await manager.stopAllSessions()
        Self.logger.info("santtyd stopped")
    }

    public func mobileStatus() async -> MobileServerStatus {
        #if canImport(CryptoKit) && !os(Linux)
        let relayStatus: MobileRelayStatus? = if let mobileRelayClient {
            await mobileRelayClient.status()
        } else {
            nil
        }
        #else
        let relayStatus: MobileRelayStatus? = nil
        #endif
        if let mobileWebSocketServer {
            return await mobileWebSocketServer.status(relayStatus: relayStatus)
        }
        let cfg = await mobileAuthStore.currentConfig()
        let info = await manager.daemonInfo()
        let hostPubKey = await mobileAuthStore.hostPubKeyBase64URL()
        let relayHostID = await mobileAuthStore.relayHostID()
        let endpoints = await mobileAuthStore.advertisedEndpointHints(port: cfg.port)
        return MobileServerStatus(
            enabled: cfg.enabled,
            listening: false,
            bindHost: cfg.bindHost,
            port: cfg.port,
            hostName: MobileAuthStore.currentHostDisplayName(),
            daemonID: info.daemonID,
            hostID: cfg.hostID,
            hostPubKey: hostPubKey,
            relayHostID: relayHostID,
            addresses: MobileAuthStore.localHostAddresses(),
            endpoints: endpoints,
            devices: cfg.devices.map(\.summary),
            relay: relayStatus
        )
    }

    public func mobileEndpoints() async -> MobileHostEndpointsResult {
        if let mobileWebSocketServer {
            return await mobileWebSocketServer.endpointsSnapshot()
        }
        let cfg = await mobileAuthStore.currentConfig()
        let hostPubKey = await mobileAuthStore.hostPubKeyBase64URL()
        let relayHostID = await mobileAuthStore.relayHostID()
        let endpoints = await mobileAuthStore.advertisedEndpointHints(port: cfg.port)
        return MobileHostEndpointsResult(
            hostID: cfg.hostID,
            hostName: MobileAuthStore.currentHostDisplayName(),
            port: cfg.port,
            hostPubKey: hostPubKey,
            relayHostID: relayHostID,
            endpoints: endpoints
        )
    }

    public func configureMobileServer(_ params: MobileServerConfigureParams) async throws -> MobileServerStatus {
        let updated = try await mobileAuthStore.updateConfig(
            enabled: params.enabled,
            bindHost: params.bindHost,
            port: params.port,
            relayEnabled: params.relayEnabled,
            relayURL: params.relayURL,
            relayHostToken: params.relayHostToken,
            relayClientToken: params.relayClientToken
        )
        if let mobileWebSocketServer {
            if updated.enabled {
                try await mobileWebSocketServer.start(bindHost: updated.bindHost, port: updated.port)
            } else {
                await mobileWebSocketServer.stop()
                await disconnectAllWebSocketClients()
            }
        }
        #if canImport(CryptoKit) && !os(Linux)
        if let mobileRelayClient {
            await mobileRelayClient.apply(config: updated.relay, gatewayEnabled: updated.enabled)
        }
        #endif
        return await mobileStatus()
    }

    public func createMobilePairing() async throws -> MobilePairCreateResult {
        let current = await mobileStatus()
        guard current.enabled, current.listening else {
            throw AgentTransportError("Enable Mobile access before creating a pairing code.", kind: .unsupported)
        }
        let (code, expiresAtMs) = await mobileAuthStore.createPairingCode(ttlSeconds: 300)
        let payload = MobilePairingQRPayload(
            hostName: current.hostName,
            daemonID: current.daemonID,
            hostID: current.hostID,
            hostPubKey: current.hostPubKey,
            relayHostID: current.relayHostID,
            hosts: current.addresses,
            port: current.port,
            pairingCode: code,
            endpoints: current.endpoints
        )
        return MobilePairCreateResult(payload: payload, expiresAtMs: expiresAtMs)
    }

    public func revokeMobileDevice(deviceID: String) async throws -> MobileServerStatus {
        _ = try await mobileAuthStore.revokeDevice(id: deviceID)
        await disconnectWebSocketClients(deviceID: deviceID)
        return await mobileStatus()
    }

    private func disconnectAllWebSocketClients() async {
        let toClose = clients.values.filter { $0.deviceID != nil }
        for client in toClose {
            await client.close()
        }
    }

    private func disconnectWebSocketClients(deviceID: String) async {
        let toClose = clients.values.filter { $0.deviceID == deviceID }
        for client in toClose {
            await client.close()
        }
    }

    private nonisolated func acceptLoop(fd: Int32) {
        while true {
            let clientFD = accept(fd, nil, nil)
            if clientFD < 0 {
                let err = PlatformPOSIX.currentErrno()
                if err == EINTR { continue }
                break
            }
            do {
                try UnixSocketSupport.verifySameUIDPeer(clientFD)
            } catch {
                _ = PlatformPOSIX.close(fd: clientFD)
                continue
            }
            Task { [weak self] in
                await self?.registerClient(fd: clientFD)
            }
        }
    }

    private func registerClient(fd: Int32) {
        guard isRunning else {
            _ = PlatformPOSIX.close(fd: fd)
            return
        }
        let clientID = UUID()
        let connection = UnixSocketLineConnection(fd: fd, labelPrefix: "Santty.daemon.client.\(clientID.uuidString.prefix(8))")
        installClientSession(id: clientID, connection: connection, isLocalTrustedPeer: true, deviceID: nil)
    }

    private func registerWebSocketClient(deviceID: String, connection: any SanttyDaemonBinaryStream) {
        guard isRunning else {
            connection.close()
            return
        }
        let clientID = UUID()
        installClientSession(id: clientID, connection: connection, isLocalTrustedPeer: false, deviceID: deviceID)
    }

    private func installClientSession(
        id clientID: UUID,
        connection: any SanttyDaemonLineStream,
        isLocalTrustedPeer: Bool,
        deviceID: String?
    ) {
        let session = ClientSession(
            id: clientID,
            deviceID: deviceID,
            isLocalTrustedPeer: isLocalTrustedPeer,
            connection: connection,
            manager: manager,
            server: self,
            herdrBridge: herdrBridge,
            workspaceReader: workspaceReader,
            onDrainExit: onDrainExit,
            onClosed: { [weak self] id in
                await self?.removeClient(id)
            }
        )
        clients[clientID] = session
        Task {
            await session.start()
        }
    }

    private func removeClient(_ id: UUID) {
        clients.removeValue(forKey: id)
    }
}

private actor ClientSession {
    let id: UUID
    nonisolated let deviceID: String?
    private let isLocalTrustedPeer: Bool
    private let connection: any SanttyDaemonLineStream
    private let manager: AgentRuntimeManager
    private weak var server: SanttyDaemonServer?
    private let herdrBridge: HerdrBridge
    private let workspaceReader: WorkspaceSnapshotReader
    private let onDrainExit: (@Sendable () async -> Void)?
    private let onClosed: @Sendable (UUID) async -> Void

    private var readerTask: Task<Void, Never>?
    private var binaryReaderTask: Task<Void, Never>?
    private var threadSubscriptions: [UUID: (subscription: AgentSessionSubscription, task: Task<Void, Never>)] = [:]
    private var sessionsSummaryTask: Task<Void, Never>?
    private var herdrEventsTask: Task<Void, Never>?
    private var workspaceTask: Task<Void, Never>?
    private var modelCatalogTask: Task<Void, Never>?
    private var nextClientChannel: UInt32 = 1
    private var herdrChannels: [UInt32: UInt32] = [:] // clientChannel -> hcChannel
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        id: UUID,
        deviceID: String?,
        isLocalTrustedPeer: Bool,
        connection: any SanttyDaemonLineStream,
        manager: AgentRuntimeManager,
        server: SanttyDaemonServer,
        herdrBridge: HerdrBridge,
        workspaceReader: WorkspaceSnapshotReader,
        onDrainExit: (@Sendable () async -> Void)?,
        onClosed: @escaping @Sendable (UUID) async -> Void
    ) {
        self.id = id
        self.deviceID = deviceID
        self.isLocalTrustedPeer = isLocalTrustedPeer
        self.connection = connection
        self.manager = manager
        self.server = server
        self.herdrBridge = herdrBridge
        self.workspaceReader = workspaceReader
        self.onDrainExit = onDrainExit
        self.onClosed = onClosed
    }

    func start() {
        readerTask = Task { [weak self] in
            guard let self else { return }
            for await line in self.connection.incomingLines {
                if Task.isCancelled { break }
                await self.handleIncomingLine(line)
            }
            await self.cleanup()
        }
        if let binaryConn = connection as? any SanttyDaemonBinaryStream {
            binaryReaderTask = Task { [weak self] in
                guard let self else { return }
                for await raw in binaryConn.incomingBinaryFrames {
                    if Task.isCancelled { break }
                    await self.handleIncomingBinaryFrame(raw)
                }
            }
        }
    }

    func close() async {
        connection.close()
        await cleanup()
    }

    private func cleanup() async {
        readerTask?.cancel()
        readerTask = nil
        binaryReaderTask?.cancel()
        binaryReaderTask = nil
        sessionsSummaryTask?.cancel()
        sessionsSummaryTask = nil
        herdrEventsTask?.cancel()
        herdrEventsTask = nil
        workspaceTask?.cancel()
        workspaceTask = nil
        modelCatalogTask?.cancel()
        modelCatalogTask = nil

        let activeHerdrChannels = Array(herdrChannels.values)
        herdrChannels.removeAll()
        for hcChannel in activeHerdrChannels {
            await herdrBridge.detachChannel(hcChannel)
        }

        let subs = Array(threadSubscriptions.values)
        threadSubscriptions.removeAll()
        for entry in subs {
            entry.task.cancel()
            await entry.subscription.unsubscribe()
        }
        await onClosed(id)
    }

    private func handleIncomingBinaryFrame(_ raw: Data) async {
        guard let frame = try? HerdrBridgeFrame.decode(raw) else { return }
        guard let hcChannel = herdrChannels[frame.channel] else { return }
        if frame.kind == HerdrBridgeFrame.Kind.detach {
            herdrChannels.removeValue(forKey: frame.channel)
            await herdrBridge.detachChannel(hcChannel)
        } else {
            await herdrBridge.forwardFrame(hcChannel: hcChannel, kind: frame.kind, payload: frame.payload)
        }
    }

    private func handleIncomingLine(_ line: Data) async {
        let request: SanttyDaemonRPCRequest
        do {
            request = try decoder.decode(SanttyDaemonRPCRequest.self, from: line)
        } catch {
            return
        }

        // Dispatch each request in a child task so slow RPC calls (e.g. session.ensure)
        // never head-of-line block other threads on the same client socket.
        Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await self.dispatch(request)
                try? await self.connection.sendLine(response)
            } catch let error as ThreadReadError {
                await self.sendResponse(SanttyDaemonRPCResponse(
                    id: request.id, result: nil,
                    error: SanttyDaemonRPCError(code: error.rpcCode, message: error.localizedDescription)
                ))
            } catch let transportError as AgentTransportError {
                let response = SanttyDaemonRPCResponse(
                    id: request.id,
                    result: nil,
                    error: SanttyDaemonRPCError(
                        code: -32000,
                        message: transportError.message,
                        kind: transportError.kind.rawValue
                    )
                )
                await self.sendResponse(response)
            } catch {
                let response = SanttyDaemonRPCResponse(
                    id: request.id,
                    result: nil,
                    error: SanttyDaemonRPCError(code: -32000, message: error.localizedDescription)
                )
                await self.sendResponse(response)
            }
        }
    }

    private func dispatch(_ request: SanttyDaemonRPCRequest) async throws -> Data {
        func reply<T: Codable>(_ result: T, compact: (() -> T?)? = nil) throws -> Data {
            var data = try encoder.encode(SanttyDaemonRPCSuccess(jsonrpc: "2.0", id: request.id, result: result))
            let limit = SanttyDaemonWireCodec.maxResponseBytes
            if data.count > limit, let smaller = compact?() {
                data = try encoder.encode(SanttyDaemonRPCSuccess(jsonrpc: "2.0", id: request.id, result: smaller))
            }
            guard data.count <= limit else {
                throw AgentTransportError("santtyd response for '\(request.method)' exceeds the \(limit / 1_048_576) MiB limit.")
            }
            return data
        }
        func sessionReply(_ response: AgentSessionEnsureResponse) throws -> Data {
            try reply(response) {
                AgentSessionEnsureResponse(
                    threadID: response.threadID, epoch: response.epoch, latestSeq: response.latestSeq,
                    snapshot: response.snapshot.compactingPastTools()
                )
            }
        }
        let params = request.params
        switch request.method {
        case SanttyDaemonMethod.daemonHello:
            return try reply(await manager.daemonInfo())

        case SanttyDaemonMethod.daemonDrain:
            let immediate = await manager.beginDraining(onReady: onDrainExit)
            return try reply(DaemonDrainResult(drainedImmediately: immediate))

        case SanttyDaemonMethod.threadList:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadListParams.self, from: params)
            let list = await manager.listThreads(
                workingDirectory: p.workingDirectory,
                includeAllDirectories: p.includeAllDirectories,
                query: p.query
            )
            return try reply(list)

        case SanttyDaemonMethod.threadRead:
            let request = try SanttyDaemonWireCodec.decodeValue(AgentThreadReadRequest.self, from: params)
            return try reply(await manager.readThread(request))

        case SanttyDaemonMethod.threadGet:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadIDParams.self, from: params)
            let thread = await manager.loadThread(id: p.threadID)
            return try reply(thread)

        case SanttyDaemonMethod.threadFork:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadForkParams.self, from: params)
            return try reply(await manager.forkThread(threadID: p.threadID, throughTurnID: p.throughTurnID))

        case SanttyDaemonMethod.threadSave:
            let thread = try SanttyDaemonWireCodec.decodeValue(PersistedAgentThread.self, from: params)
            try await manager.saveThread(thread)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.threadDelete:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadIDParams.self, from: params)
            try await manager.deleteThread(id: p.threadID)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.threadTogglePin:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadIDParams.self, from: params)
            try await manager.togglePinThread(id: p.threadID)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.attachmentArchiveImage:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonArchiveImageParams.self, from: params)
            let archived = await manager.archiveImage(at: URL(fileURLWithPath: p.path))
            return try reply(DaemonArchiveImageResult(path: archived?.path))

        case SanttyDaemonMethod.attachmentUpload:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonUploadAttachmentParams.self, from: params)
            guard let rawData = Data(base64Encoded: p.base64Data) else {
                throw AgentTransportError("Invalid base64 image data", kind: .protocolError)
            }
            let uploaded = await manager.uploadImageAttachment(data: rawData, filename: p.filename)
            return try reply(DaemonUploadAttachmentResult(attachment: uploaded))

        case SanttyDaemonMethod.attachmentGet:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonGetAttachmentParams.self, from: params)
            if let fetched = await manager.fetchImageAttachment(pathOrID: p.pathOrID) {
                return try reply(DaemonGetAttachmentResult(
                    attachmentID: fetched.attachmentID,
                    mimeType: fetched.mimeType,
                    base64Data: fetched.data.base64EncodedString()
                ))
            }
            return try reply(DaemonGetAttachmentResult(
                attachmentID: nil,
                mimeType: nil,
                base64Data: nil
            ))

        case SanttyDaemonMethod.workspaceListFiles:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonListWorkspaceFilesParams.self, from: params)
            let files = await manager.listWorkspaceFiles(
                workingDirectory: p.workingDirectory,
                query: p.query,
                limit: p.limit
            )
            return try reply(DaemonListWorkspaceFilesResult(files: files))

        case SanttyDaemonMethod.workspaceReadFile:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonReadWorkspaceFileParams.self, from: params)
            let file = await manager.readWorkspaceFile(
                workingDirectory: p.workingDirectory,
                path: p.path,
                maxBytes: p.maxBytes
            )
            return try reply(DaemonReadWorkspaceFileResult(file: file))

        case SanttyDaemonMethod.workspaceOpenInNeovim:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonOpenInNeovimParams.self, from: params)
            let result = await manager.openFileInHostNeovim(
                workingDirectory: p.workingDirectory,
                path: p.path,
                line: p.line,
                column: p.column,
                preferredPIDs: p.preferredPIDs
            )
            return try reply(result)

        case SanttyDaemonMethod.providersList:
            let providers = await manager.listAvailableProviders()
            return try reply(providers)

        case SanttyDaemonMethod.modelsCatalog:
            return try reply(await manager.modelCatalogSnapshot())

        case SanttyDaemonMethod.modelsSubscribe:
            let snapshot = await startModelCatalogSubscription()
            return try reply(snapshot)

        case SanttyDaemonMethod.modelsProbe:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonProbeProviderModelsParams.self, from: params)
            let snapshot = try await manager.probeProviderModels(providerID: p.providerID)
            return try reply(snapshot)

        case SanttyDaemonMethod.modelsSetFavorite:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonSetModelFavoriteParams.self, from: params)
            let snapshot = await manager.setModelFavorite(
                providerID: p.providerID,
                modelID: p.modelID,
                isFavorite: p.isFavorite
            )
            return try reply(snapshot)

        case SanttyDaemonMethod.modelsUpdateCache:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonUpdateModelCatalogParams.self, from: params)
            let snapshot = await manager.updateModelCatalogCache(providerID: p.providerID, models: p.models)
            return try reply(snapshot)

        case SanttyDaemonMethod.sessionList:
            let list = await manager.listRuntimeSessions()
            return try reply(list)

        case SanttyDaemonMethod.sessionsSubscribe:
            await startSessionsSummarySubscription()
            let list = await manager.listRuntimeSessions()
            return try reply(list)

        case SanttyDaemonMethod.sessionsUnsubscribe:
            sessionsSummaryTask?.cancel()
            sessionsSummaryTask = nil
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.sessionEnsure:
            let req = try SanttyDaemonWireCodec.decodeValue(AgentSessionEnsureRequest.self, from: params)
            return try sessionReply(await manager.ensureSession(req))

        case SanttyDaemonMethod.sessionSubscribe:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonSubscribeSessionParams.self, from: params)
            let payload = try await subscribeToThread(threadID: p.threadID, epoch: p.epoch, afterSeq: p.afterSeq)
            do {
                return try reply(payload) {
                    guard let snapshot = payload.snapshot else { return nil }
                    return AgentSessionSubscribePayload(
                        threadID: payload.threadID, epoch: payload.epoch, latestSeq: payload.latestSeq,
                        snapshot: snapshot.compactingPastTools(), replayedEvents: payload.replayedEvents
                    )
                }
            } catch {
                await unsubscribeFromThread(threadID: p.threadID)
                throw error
            }

        case SanttyDaemonMethod.sessionUnsubscribe:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadIDParams.self, from: params)
            await unsubscribeFromThread(threadID: p.threadID)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.turnSend:
            let req = try SanttyDaemonWireCodec.decodeValue(AgentSessionSendTurnRequest.self, from: params)
            try await manager.sendTurn(req)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.sessionRefreshSubscriptionUsage:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadIDParams.self, from: params)
            await manager.refreshSubscriptionUsage(threadID: p.threadID)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.turnCancel:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadIDParams.self, from: params)
            try await manager.cancelTurn(threadID: p.threadID)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.approvalRespond:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonApprovalRespondParams.self, from: params)
            let status = try await manager.respondToApproval(
                threadID: p.threadID,
                requestID: p.requestID,
                decision: p.decision
            )
            return try reply(DaemonInteractionRespondResult(status: status))

        case SanttyDaemonMethod.questionRespond:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonQuestionRespondParams.self, from: params)
            let status = try await manager.respondToQuestion(
                threadID: p.threadID,
                requestID: p.requestID,
                resolution: p.resolution
            )
            return try reply(DaemonInteractionRespondResult(status: status))

        case SanttyDaemonMethod.sessionSetModel:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonSetModelParams.self, from: params)
            try await manager.setModel(threadID: p.threadID, modelID: p.modelID, reasoningEffort: p.reasoningEffort)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.sessionSetPermissionMode:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonSetPermissionModeParams.self, from: params)
            try await manager.setPermissionMode(threadID: p.threadID, mode: p.mode)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.sessionSwitchProvider:
            let req = try SanttyDaemonWireCodec.decodeValue(AgentSessionSwitchProviderRequest.self, from: params)
            return try sessionReply(await manager.switchProvider(req))

        case SanttyDaemonMethod.sessionStop:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonThreadIDParams.self, from: params)
            await manager.stopSession(threadID: p.threadID)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.gitStatus:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonGitStatusParams.self, from: params)
            let status = try await manager.gitWorkflowManager.status(
                workingDirectory: p.workingDirectory,
                includeRemotePRLookup: p.includeRemotePRLookup
            )
            return try reply(status)

        case SanttyDaemonMethod.gitGenerateCommitMessage:
            let req = try SanttyDaemonWireCodec.decodeValue(GitGenerateCommitRequest.self, from: params)
            let suggestion = try await manager.gitWorkflowManager.generateCommitSuggestion(req)
            return try reply(suggestion)

        case SanttyDaemonMethod.gitRunStackedAction:
            let req = try SanttyDaemonWireCodec.decodeValue(GitRunStackedActionRequest.self, from: params)
            let result = try await manager.gitWorkflowManager.runStackedAction(req) { [weak self] event in
                guard let self else { return }
                Task {
                    if let encoded = try? SanttyDaemonWireCodec.encodeValue(event) {
                        await self.sendNotification(
                            SanttyDaemonRPCNotification(
                                method: SanttyDaemonMethod.notifyGitProgress,
                                params: encoded
                            )
                        )
                    }
                }
            }
            return try reply(result)

        case SanttyDaemonMethod.gitCancelAction:
            let p = try SanttyDaemonWireCodec.decodeValue(DaemonGitCancelParams.self, from: params)
            await manager.gitWorkflowManager.cancelAction(actionID: p.actionID)
            return try reply(DaemonEmptyResult())

        // MARK: - Herdr Bridge RPCs

        case SanttyDaemonMethod.herdrStatus:
            return try reply(await herdrBridge.status())

        case SanttyDaemonMethod.herdrTerminalList:
            let p = (try? SanttyDaemonWireCodec.decodeValue(HerdrBridgeTerminalListParams.self, from: params))
                ?? HerdrBridgeTerminalListParams()
            return try reply(await herdrBridge.listTerminals(includeFinished: p.includeFinished, coreID: p.coreID))

        case SanttyDaemonMethod.herdrTerminalRun:
            let p = (try? SanttyDaemonWireCodec.decodeValue(HerdrBridgeTerminalRunParams.self, from: params))
                ?? HerdrBridgeTerminalRunParams()
            return try reply(await herdrBridge.runTerminal(p))

        case SanttyDaemonMethod.herdrTerminalAttach:
            guard let binaryConn = connection as? any SanttyDaemonBinaryStream else {
                throw AgentTransportError("herdr.terminal.attach requires a binary-capable WebSocket connection", kind: .unsupported)
            }
            let p = try SanttyDaemonWireCodec.decodeValue(HerdrBridgeTerminalAttachParams.self, from: params)
            let clientChannel = nextClientChannel
            nextClientChannel &+= 1
            if nextClientChannel == 0 { nextClientChannel = 1 }

            let (hcChannel, terminal) = try await herdrBridge.attachTerminal(p) { [weak self, weak binaryConn] result in
                guard let self, let binaryConn else { return }
                Task {
                    switch result {
                    case let .success(frame):
                        let remapped = HerdrBridgeFrame(
                            channel: clientChannel,
                            kind: frame.kind,
                            payload: frame.payload
                        )
                        try? await binaryConn.sendBinaryFrame(remapped.encoded())
                        if frame.kind == HerdrBridgeFrame.Kind.detach {
                            await self.removeHerdrChannel(clientChannel)
                        }
                    case .failure:
                        let eof = HerdrBridgeFrame(channel: clientChannel, kind: HerdrBridgeFrame.Kind.detach)
                        try? await binaryConn.sendBinaryFrame(eof.encoded())
                        await self.removeHerdrChannel(clientChannel)
                    }
                }
            }
            herdrChannels[clientChannel] = hcChannel
            return try reply(HerdrBridgeTerminalAttachResult(channel: clientChannel, terminal: terminal))

        case SanttyDaemonMethod.herdrTerminalDetach:
            let p = try SanttyDaemonWireCodec.decodeValue(HerdrBridgeTerminalDetachParams.self, from: params)
            if let hcChannel = herdrChannels.removeValue(forKey: p.channel) {
                await herdrBridge.detachChannel(hcChannel)
            }
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.herdrTerminalKill:
            let p = try SanttyDaemonWireCodec.decodeValue(HerdrBridgeTerminalKillParams.self, from: params)
            try await herdrBridge.killTerminal(coreID: p.coreID, address: p.address, remote: p.remote)
            return try reply(DaemonEmptyResult())

        case SanttyDaemonMethod.herdrEventsSubscribe:
            let snapshot = await startHerdrEventsSubscription()
            return try reply(snapshot)

        // MARK: - Mac Workspace Read-Only Projection

        case SanttyDaemonMethod.workspaceSnapshot:
            return try reply(await workspaceReader.currentSnapshot())

        case SanttyDaemonMethod.workspaceSubscribe:
            let snapshot = await startWorkspaceSubscription()
            return try reply(snapshot)

        // MARK: - Authenticated Mobile Endpoint Discovery

        case SanttyDaemonMethod.mobileEndpoints:
            guard let server else {
                throw AgentTransportError("santtyd server is unavailable", kind: .closed)
            }
            return try reply(await server.mobileEndpoints())

        // MARK: - Local-only Mobile Gateway Management

        case SanttyDaemonMethod.mobileStatus:
            guard isLocalTrustedPeer, let server else {
                throw AgentTransportError("mobile.status is only available to local host clients", kind: .remoteError)
            }
            return try reply(await server.mobileStatus())

        case SanttyDaemonMethod.mobileConfigure:
            guard isLocalTrustedPeer, let server else {
                throw AgentTransportError("mobile.configure is only available to local host clients", kind: .remoteError)
            }
            let p = try SanttyDaemonWireCodec.decodeValue(MobileServerConfigureParams.self, from: params)
            return try reply(try await server.configureMobileServer(p))

        case SanttyDaemonMethod.mobilePairCreate:
            guard isLocalTrustedPeer, let server else {
                throw AgentTransportError("mobile.pair.create is only available to local host clients", kind: .remoteError)
            }
            return try reply(try await server.createMobilePairing())

        case SanttyDaemonMethod.mobileDeviceRevoke:
            guard isLocalTrustedPeer, let server else {
                throw AgentTransportError("mobile.device.revoke is only available to local host clients", kind: .remoteError)
            }
            let p = try SanttyDaemonWireCodec.decodeValue(MobileRevokeDeviceParams.self, from: params)
            return try reply(try await server.revokeMobileDevice(deviceID: p.deviceID))

        default:
            throw AgentTransportError("Unknown santtyd method: \(request.method)", kind: .unsupported)
        }
    }

    private func removeHerdrChannel(_ clientChannel: UInt32) {
        herdrChannels.removeValue(forKey: clientChannel)
    }

    private func startHerdrEventsSubscription() async -> HerdrBridgeEventPayload {
        herdrEventsTask?.cancel()
        let (snapshot, stream) = await herdrBridge.subscribeEvents()
        herdrEventsTask = Task { [weak self] in
            for await event in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                if let encoded = try? SanttyDaemonWireCodec.encodeValue(event) {
                    await self.sendNotification(SanttyDaemonRPCNotification(
                        method: SanttyDaemonMethod.notifyHerdrEvent,
                        params: encoded
                    ))
                }
            }
        }
        return snapshot
    }

    private func startWorkspaceSubscription() async -> MobileWorkspaceSnapshot {
        workspaceTask?.cancel()
        let (snapshot, stream) = await workspaceReader.subscribe()
        workspaceTask = Task { [weak self] in
            for await updated in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                if let encoded = try? SanttyDaemonWireCodec.encodeValue(updated) {
                    await self.sendNotification(SanttyDaemonRPCNotification(
                        method: SanttyDaemonMethod.notifyWorkspacesUpdated,
                        params: encoded
                    ))
                }
            }
        }
        return snapshot
    }

    private func startModelCatalogSubscription() async -> AgentModelCatalogSnapshot {
        modelCatalogTask?.cancel()
        let (snapshot, stream) = await manager.subscribeModelCatalog()
        modelCatalogTask = Task { [weak self] in
            for await updated in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                if let encoded = try? SanttyDaemonWireCodec.encodeValue(updated) {
                    await self.sendNotification(SanttyDaemonRPCNotification(
                        method: SanttyDaemonMethod.notifyModelsUpdated,
                        params: encoded
                    ))
                }
            }
        }
        return snapshot
    }

    private func subscribeToThread(
        threadID: UUID,
        epoch: UInt64?,
        afterSeq: UInt64?
    ) async throws -> AgentSessionSubscribePayload {
        if let existing = threadSubscriptions.removeValue(forKey: threadID) {
            existing.task.cancel()
            await existing.subscription.unsubscribe()
        }
        let subscription = try await manager.subscribeSession(
            threadID: threadID,
            epoch: epoch,
            afterSeq: afterSeq
        )
        let forwardTask = Task { [weak self] in
            for await envelope in subscription.events {
                if Task.isCancelled { break }
                guard let self else { break }
                if let encoded = try? SanttyDaemonWireCodec.encodeValue(envelope) {
                    await self.sendNotification(SanttyDaemonRPCNotification(
                        method: SanttyDaemonMethod.notifySessionEvent,
                        params: encoded
                    ))
                }
            }
        }
        threadSubscriptions[threadID] = (subscription, forwardTask)
        return subscription.initial
    }

    private func unsubscribeFromThread(threadID: UUID) async {
        if let existing = threadSubscriptions.removeValue(forKey: threadID) {
            existing.task.cancel()
            await existing.subscription.unsubscribe()
        }
    }

    private func startSessionsSummarySubscription() async {
        guard sessionsSummaryTask == nil else { return }
        let stream = await manager.subscribeRuntimeSessions()
        sessionsSummaryTask = Task { [weak self] in
            for await summaries in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                if let encoded = try? SanttyDaemonWireCodec.encodeValue(summaries) {
                    await self.sendNotification(SanttyDaemonRPCNotification(
                        method: SanttyDaemonMethod.notifySessionsUpdated,
                        params: encoded
                    ))
                }
            }
        }
    }

    private func sendResponse(_ response: SanttyDaemonRPCResponse) async {
        guard let data = try? encoder.encode(response) else { return }
        try? await connection.sendLine(data)
    }

    private func sendNotification(_ notification: SanttyDaemonRPCNotification) async {
        guard let data = try? encoder.encode(notification) else { return }
        try? await connection.sendLine(data)
    }
}

private extension AgentThreadCoreState {
    func compactingPastTools() -> Self {
        // Only the wire copy uses history-sized tool details. Keep active turns and approvals intact.
        var copy = self
        for index in turns.indices where !turns[index].status.isActive {
            copy.turns[index].items = turns[index].items.map { item in
                guard case let .toolCall(call) = item else { return item }
                return .toolCall(PersistedToolCall(from: call).toDomain())
            }
        }
        return copy
    }
}
