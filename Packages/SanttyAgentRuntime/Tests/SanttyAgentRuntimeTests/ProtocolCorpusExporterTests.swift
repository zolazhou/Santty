import Foundation
import XCTest
@testable import SanttyAgentClient
@testable import SanttyAgentRuntime

#if canImport(CryptoKit)
import CryptoKit
#endif

/// Phase 0 golden corpus exporter & verifier for the Rust `santtyd` migration.
///
/// - Run with `SANTTY_EXPORT_CORPUS=1 swift test --package-path Packages/SanttyAgentRuntime --filter ProtocolCorpusExporterTests/testExportProtocolCorpusIfRequested`
///   on macOS to regenerate `contracts/corpus/` deterministically.
/// - Runs `testVerifyCommittedProtocolCorpus` automatically during normal `swift test` to ensure
///   all committed fixtures remain 100% decodable by `SanttyAgentClient`.
/// - Run with `SANTTY_VERIFY_RUST_ROUNDTRIP_DIR=/path/to/rust/roundtrip` on macOS to assert
///   Rust-emitted JSON/SQLite round-trips back into exact Swift `Equatable` values.
final class ProtocolCorpusExporterTests: XCTestCase {
    private static let fixedDate1 = Date(timeIntervalSince1970: 1_760_000_000.25)
    private static let fixedDate2 = Date(timeIntervalSince1970: 1_760_000_120.5)
    private static let fixedDate3 = Date(timeIntervalSince1970: 1_760_000_600.0)

    private static let fixedThreadID1 = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private static let fixedThreadID2 = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")!
    private static let fixedWorkspaceID = UUID(uuidString: "22222222-3333-4444-8555-666666666666")!
    private static let fixedRemoteWorkspaceID = UUID(uuidString: "33333333-4444-4555-8666-777777777777")!
    private static let fixedTabID1 = UUID(uuidString: "44444444-5555-4666-8777-888888888888")!
    private static let fixedTabID2 = UUID(uuidString: "55555555-6666-4777-8888-999999999999")!
    private static let fixedPaneID1 = UUID(uuidString: "66666666-7777-4888-8999-AAAAAAAAAAAA")!
    private static let fixedPaneID2 = UUID(uuidString: "77777777-8888-4999-8AAA-BBBBBBBBBBBB")!
    private static let fixedPaneID3 = UUID(uuidString: "88888888-9999-4AAA-8BBB-CCCCCCCCCCCC")!
    private static let fixedPaneID4 = UUID(uuidString: "99999999-AAAA-4BBB-8CCC-DDDDDDDDDDDD")!
    private static let fixedAttachmentID = UUID(uuidString: "12345678-1234-4234-8234-1234567890AB")!

    private static func repoRootURL() -> URL {
        // Packages/SanttyAgentRuntime/Tests/SanttyAgentRuntimeTests/ProtocolCorpusExporterTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func corpusRootURL() -> URL {
        repoRootURL().appendingPathComponent("contracts/corpus", isDirectory: true)
    }

    private static func makeCanonicalEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return enc
    }

    private static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var data = try makeCanonicalEncoder().encode(value)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }

    private static func writeRawJSON(_ object: Any, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Exporter Entry Point

    func testExportProtocolCorpusIfRequested() async throws {
        guard ProcessInfo.processInfo.environment["SANTTY_EXPORT_CORPUS"] == "1" else {
            return
        }

        let root = Self.corpusRootURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        try exportManifest(to: root)
        try exportEnvelopes(to: root)
        try exportAllRPCMethods(to: root)
        try exportEnumFixtures(to: root)
        try exportHerdrFrames(to: root)
        try exportRelayFrames(to: root)
        try exportRelayE2EVectors(to: root)
        try exportBonjourVectors(to: root)
        try await exportDiskFiles(to: root)
        try await exportSQLiteCorpus(to: root)
        try await exportReplayFixtures(to: root)
    }

    // MARK: - Verifier Entry Point (Always Runs in `swift test`)

    func testVerifyCommittedProtocolCorpus() async throws {
        let root = Self.corpusRootURL()
        let manifestURL = root.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw XCTSkip("contracts/corpus/manifest.json not yet exported")
        }

        let decoder = JSONDecoder()

        // 1. Verify manifest
        let manifest = try decoder.decode(CorpusManifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(manifest.protocolVersion, SanttyDaemonVersion.protocolVersion)
        XCTAssertEqual(manifest.sqliteSchemaVersion, AgentThreadStore.currentSchemaVersion)
        XCTAssertEqual(manifest.rpcMethods.count, Self.allRPCMethodNames.count)
        XCTAssertEqual(manifest.notifications.count, Self.allNotificationNames.count)

        // 2. Verify RPC envelopes & methods
        let envelopes = try decoder.decode(
            CorpusEnvelopes.self,
            from: Data(contentsOf: root.appendingPathComponent("rpc/envelopes.json"))
        )
        XCTAssertEqual(envelopes.request.jsonrpc, "2.0")
        XCTAssertEqual(envelopes.errorWithKind.error?.kind, AgentTransportError.Kind.unauthorized.rawValue)

        let methods = try decoder.decode(
            CorpusMethodsBundle.self,
            from: Data(contentsOf: root.appendingPathComponent("rpc/methods.json"))
        )
        XCTAssertEqual(Set(methods.methods.keys), Set(Self.allRPCMethodNames))
        XCTAssertEqual(Set(methods.notifications.keys), Set(Self.allNotificationNames))

        // 3. Verify exhaustive enum fixtures decode cleanly
        let events = try decoder.decode(
            [AgentSessionEvent].self,
            from: Data(contentsOf: root.appendingPathComponent("enums/agent_session_events.json"))
        )
        XCTAssertEqual(events.count, Self.sampleAllSessionEvents().count)
        XCTAssertEqual(events, Self.sampleAllSessionEvents())

        let enumBundle = try decoder.decode(
            CorpusThreadAndTimelineEnums.self,
            from: Data(contentsOf: root.appendingPathComponent("enums/thread_and_timeline.json"))
        )
        XCTAssertEqual(enumBundle, Self.sampleThreadAndTimelineEnums())

        // 4. Verify binary frame fixtures
        let herdrVectors = try decoder.decode(
            [CorpusHerdrFrameVector].self,
            from: Data(contentsOf: root.appendingPathComponent("binary/herdr_frames.json"))
        )
        XCTAssertEqual(herdrVectors.count, 5)
        for vector in herdrVectors {
            let bytes = try XCTUnwrap(Data(base64Encoded: vector.encodedBase64))
            XCTAssertEqual(Self.hexString(bytes), vector.encodedHex)
            let decoded = try HerdrBridgeFrame.decode(bytes)
            XCTAssertEqual(decoded.channel, vector.channel)
            XCTAssertEqual(decoded.kind, vector.kind)
            XCTAssertEqual(decoded.payload, Data(base64Encoded: vector.payloadBase64))
        }

        let relayBundle = try decoder.decode(
            CorpusRelayBundle.self,
            from: Data(contentsOf: root.appendingPathComponent("binary/relay_frames.json"))
        )
        XCTAssertEqual(relayBundle.frames.count, 8)
        for vector in relayBundle.frames {
            let bytes = try XCTUnwrap(Data(base64Encoded: vector.encodedBase64))
            XCTAssertEqual(Self.hexString(bytes), vector.encodedHex)
            let decoded = try RelayTunnelFrame.decode(bytes)
            XCTAssertEqual(decoded.kind.rawValue, vector.kind)
            XCTAssertEqual(decoded.streamID, vector.streamID)
            XCTAssertEqual(decoded.payload, Data(base64Encoded: vector.payloadBase64))
        }

        // 5. Verify committed SQLite corpus opens read-only via AgentThreadStore
        let sqliteURL = root.appendingPathComponent("sqlite/threads.sqlite")
        let expectedSQLite = try decoder.decode(
            CorpusSQLiteExpected.self,
            from: Data(contentsOf: root.appendingPathComponent("sqlite/expected.json"))
        )
        let readOnlyStore = AgentThreadStore(databaseURL: sqliteURL)
        let loaded1 = await readOnlyStore.loadSavedThreadReadOnly(id: Self.fixedThreadID1)
        let loaded2 = await readOnlyStore.loadSavedThreadReadOnly(id: Self.fixedThreadID2)
        XCTAssertEqual(loaded1, expectedSQLite.thread1)
        XCTAssertEqual(loaded2, expectedSQLite.thread2)

        // 6. Optional Layer 3 check: verify Rust-re-serialized outputs when SANTTY_VERIFY_RUST_ROUNDTRIP_DIR is set
        if let rustDir = ProcessInfo.processInfo.environment["SANTTY_VERIFY_RUST_ROUNDTRIP_DIR"], !rustDir.isEmpty {
            let rustRoot = URL(fileURLWithPath: rustDir, isDirectory: true)
            func read<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
                try decoder.decode(type, from: Data(contentsOf: rustRoot.appendingPathComponent(name)))
            }
            let rustEvents = try read([AgentSessionEvent].self, "enums/agent_session_events.json")
            XCTAssertEqual(rustEvents, events, "Rust round-tripped AgentSessionEvent mismatch")
            let rustEnums = try read(CorpusThreadAndTimelineEnums.self, "enums/thread_and_timeline.json")
            XCTAssertEqual(rustEnums, enumBundle, "Rust round-tripped thread_and_timeline enums mismatch")
            let session = try SanttyDaemonWireCodec.decodeValue(
                AgentSessionEnsureResponse.self, from: methods.methods["session.ensure"]?.result
            )
            XCTAssertEqual(try read(AgentSessionEnsureResponse.self, "session.json"), session)
            let rustStore = AgentThreadStore(databaseURL: rustRoot.appendingPathComponent("sqlite/threads.sqlite"))
            let rustThread1 = await rustStore.loadSavedThreadReadOnly(id: Self.fixedThreadID1)
            let rustThread2 = await rustStore.loadSavedThreadReadOnly(id: Self.fixedThreadID2)
            XCTAssertEqual(rustThread1, expectedSQLite.thread1)
            XCTAssertEqual(rustThread2, expectedSQLite.thread2)
            #if canImport(CryptoKit)
            let signatures = try read([String].self, "signatures.json")
            try verifyRelayVectors(rustSignatures: signatures)
            #endif
        }
    }

    // MARK: - Canonical Method & Notification Lists

    private static let allRPCMethodNames: [String] = [
        SanttyDaemonMethod.daemonHello,
        SanttyDaemonMethod.daemonDrain,
        SanttyDaemonMethod.threadList,
        SanttyDaemonMethod.threadRead,
        SanttyDaemonMethod.threadGet,
        SanttyDaemonMethod.threadFork,
        SanttyDaemonMethod.threadSave,
        SanttyDaemonMethod.threadDelete,
        SanttyDaemonMethod.threadTogglePin,
        SanttyDaemonMethod.attachmentArchiveImage,
        SanttyDaemonMethod.attachmentUpload,
        SanttyDaemonMethod.attachmentGet,
        SanttyDaemonMethod.workspaceListFiles,
        SanttyDaemonMethod.workspaceReadFile,
        SanttyDaemonMethod.workspaceOpenInNeovim,
        SanttyDaemonMethod.providersList,
        SanttyDaemonMethod.modelsCatalog,
        SanttyDaemonMethod.modelsSubscribe,
        SanttyDaemonMethod.modelsProbe,
        SanttyDaemonMethod.modelsSetFavorite,
        SanttyDaemonMethod.modelsUpdateCache,
        SanttyDaemonMethod.sessionList,
        SanttyDaemonMethod.sessionsSubscribe,
        SanttyDaemonMethod.sessionsUnsubscribe,
        SanttyDaemonMethod.sessionEnsure,
        SanttyDaemonMethod.sessionSubscribe,
        SanttyDaemonMethod.sessionUnsubscribe,
        SanttyDaemonMethod.turnSend,
        SanttyDaemonMethod.turnCancel,
        SanttyDaemonMethod.approvalRespond,
        SanttyDaemonMethod.questionRespond,
        SanttyDaemonMethod.sessionRefreshSubscriptionUsage,
        SanttyDaemonMethod.sessionSetModel,
        SanttyDaemonMethod.sessionSetPermissionMode,
        SanttyDaemonMethod.sessionSwitchProvider,
        SanttyDaemonMethod.sessionStop,
        SanttyDaemonMethod.gitStatus,
        SanttyDaemonMethod.gitGenerateCommitMessage,
        SanttyDaemonMethod.gitRunStackedAction,
        SanttyDaemonMethod.gitCancelAction,
        SanttyDaemonMethod.herdrStatus,
        SanttyDaemonMethod.herdrTerminalList,
        SanttyDaemonMethod.herdrTerminalRun,
        SanttyDaemonMethod.herdrTerminalAttach,
        SanttyDaemonMethod.herdrTerminalDetach,
        SanttyDaemonMethod.herdrTerminalKill,
        SanttyDaemonMethod.herdrEventsSubscribe,
        SanttyDaemonMethod.workspaceSnapshot,
        SanttyDaemonMethod.workspaceSubscribe,
        SanttyDaemonMethod.mobileStatus,
        SanttyDaemonMethod.mobileConfigure,
        SanttyDaemonMethod.mobilePairCreate,
        SanttyDaemonMethod.mobileDeviceRevoke,
        SanttyDaemonMethod.mobileEndpoints,
    ]

    private static let allNotificationNames: [String] = [
        SanttyDaemonMethod.notifySessionEvent,
        SanttyDaemonMethod.notifySessionsUpdated,
        SanttyDaemonMethod.notifyHeartbeat,
        SanttyDaemonMethod.notifyGitProgress,
        SanttyDaemonMethod.notifyHerdrEvent,
        SanttyDaemonMethod.notifyWorkspacesUpdated,
        SanttyDaemonMethod.notifyModelsUpdated,
    ]

    // MARK: - Section Exporters

    private struct CorpusManifest: Codable, Equatable {
        let corpusVersion: Int
        let protocolVersion: Int
        let binaryVersion: String
        let sqliteSchemaVersion: Int
        let swiftReferenceDateEpochOffsetSeconds: Double
        let rpcMethods: [String]
        let notifications: [String]
        let files: [String]
    }

    private func exportManifest(to root: URL) throws {
        let manifest = CorpusManifest(
            corpusVersion: 1,
            protocolVersion: SanttyDaemonVersion.protocolVersion,
            binaryVersion: SanttyDaemonVersion.binaryVersion,
            sqliteSchemaVersion: AgentThreadStore.currentSchemaVersion,
            swiftReferenceDateEpochOffsetSeconds: 978_307_200.0,
            rpcMethods: Self.allRPCMethodNames,
            notifications: Self.allNotificationNames,
            files: [
                "manifest.json",
                "rpc/envelopes.json",
                "rpc/methods.json",
                "enums/agent_session_events.json",
                "enums/thread_and_timeline.json",
                "binary/herdr_frames.json",
                "binary/relay_frames.json",
                "binary/relay_e2e_vectors.json",
                "binary/bonjour_txt.json",
                "files/mobile-server.json",
                "files/mobile-server-expected.json",
                "files/mobile-server-legacy.json",
                "files/model-catalog.json",
                "files/model-catalog-expected.json",
                "files/workspace-v10.json",
                "files/workspace-v10-expected.json",
                "files/adapter-manifest.json",
                "sqlite/threads.sqlite",
                "sqlite/expected.json",
                "replay/pi_tool_diffs.json",
                "replay/git_status_fixture.json",
                "replay/adapter_transcripts.json",
            ]
        )
        try Self.writeJSON(manifest, to: root.appendingPathComponent("manifest.json"))
    }

    private struct CorpusEnvelopes: Codable {
        let request: SanttyDaemonRPCRequest
        let requestNoParams: SanttyDaemonRPCRequest
        let successResponse: SanttyDaemonRPCResponse
        let errorWithKind: SanttyDaemonRPCResponse
        let errorWithoutKind: SanttyDaemonRPCResponse
        let notification: SanttyDaemonRPCNotification
        let transportErrorKinds: [String]
        let threadReadErrorCodes: [String: Int]
    }

    private func exportEnvelopes(to root: URL) throws {
        let bundle = CorpusEnvelopes(
            request: SanttyDaemonRPCRequest(
                id: 7,
                method: SanttyDaemonMethod.threadGet,
                params: try SanttyDaemonWireCodec.encodeValue(DaemonThreadIDParams(threadID: Self.fixedThreadID1))
            ),
            requestNoParams: SanttyDaemonRPCRequest(id: 1, method: SanttyDaemonMethod.daemonHello, params: nil),
            successResponse: SanttyDaemonRPCResponse(
                id: 1,
                result: try SanttyDaemonWireCodec.encodeValue(DaemonEmptyResult(ok: true)),
                error: nil
            ),
            errorWithKind: SanttyDaemonRPCResponse(
                id: 2,
                result: nil,
                error: SanttyDaemonRPCError(
                    code: -32000,
                    message: "Invalid Bearer token",
                    kind: AgentTransportError.Kind.unauthorized.rawValue
                )
            ),
            errorWithoutKind: SanttyDaemonRPCResponse(
                id: 3,
                result: nil,
                error: SanttyDaemonRPCError(
                    code: ThreadReadError.notFound.rpcCode,
                    message: ThreadReadError.notFound.localizedDescription,
                    kind: nil
                )
            ),
            notification: SanttyDaemonRPCNotification(
                method: SanttyDaemonMethod.notifyHeartbeat,
                params: .object(["ts": .int(1_760_000_000)])
            ),
            transportErrorKinds: [
                AgentTransportError.Kind.notInstalled.rawValue,
                AgentTransportError.Kind.invalidExecutable.rawValue,
                AgentTransportError.Kind.launchFailed.rawValue,
                AgentTransportError.Kind.closed.rawValue,
                AgentTransportError.Kind.timeout.rawValue,
                AgentTransportError.Kind.protocolError.rawValue,
                AgentTransportError.Kind.remoteError.rawValue,
                AgentTransportError.Kind.unsupported.rawValue,
                AgentTransportError.Kind.unauthorized.rawValue,
            ],
            threadReadErrorCodes: [
                "invalid": ThreadReadError.invalid("bad").rpcCode,
                "notFound": ThreadReadError.notFound.rpcCode,
            ]
        )
        try Self.writeJSON(bundle, to: root.appendingPathComponent("rpc/envelopes.json"))
    }

    private struct CorpusMethodEntry: Codable {
        let params: AgentJSONValue?
        let result: AgentJSONValue
    }

    private struct CorpusMethodsBundle: Codable {
        let methods: [String: CorpusMethodEntry]
        let notifications: [String: AgentJSONValue]
    }

    private func exportAllRPCMethods(to root: URL) throws {
        func enc<T: Encodable>(_ value: T) throws -> AgentJSONValue {
            try SanttyDaemonWireCodec.encodeValue(value)
        }

        let thread1 = Self.samplePersistedThread1()
        let coreState = Self.sampleCoreState()
        let launchSpec = AgentProviderLaunchSpec(
            providerID: .codex,
            displayName: "Codex",
            protocolKind: .codexAppServer,
            executableName: "codex",
            defaultArguments: ["app-server", "--stdio"],
            executableOverridePath: "/usr/local/bin/codex",
            extraArguments: ["--profile", "default"],
            extraEnvironment: ["TERM_PROGRAM": "Santty"]
        )
        let modelInfo = NativeAgentModelInfo(
            id: "gpt-5.4",
            displayName: "GPT-5.4",
            detail: "Reasoning model",
            reasoningOptions: [
                .init(id: "low", label: "Low"),
                .init(id: "high", label: "High", variantModelID: "gpt-5.4-high"),
            ],
            defaultReasoningID: "high"
        )
        let catalogSnapshot = AgentModelCatalogSnapshot(
            revision: 3,
            modelsByProvider: ["codex": [modelInfo]],
            favorites: [AgentModelFavorite(providerID: .codex, modelID: "gpt-5.4")]
        )
        let sessionSummary = AgentRuntimeSessionSummary(
            threadID: Self.fixedThreadID1,
            providerID: .codex,
            providerDisplayName: "Codex",
            title: "Rust Migration Thread",
            workingDirectory: "/workspace/santty",
            connectionState: .ready(sessionID: "codex-sess-1"),
            isBusy: false,
            hasPendingApproval: false,
            hasPendingQuestion: false,
            statusMessage: nil,
            lastAssistantSummary: "Implemented schema tests.",
            lastNotableEvent: AgentRuntimeSessionNotableEvent(
                deduplicationKey: "turn-1:completed",
                kind: .turnCompleted,
                verb: "Completed",
                body: "Implemented schema tests."
            ),
            subscriberCount: 2,
            epoch: 1,
            latestSeq: 12,
            updatedAt: Self.fixedDate2
        )
        let ensureResponse = AgentSessionEnsureResponse(
            threadID: Self.fixedThreadID1,
            epoch: 1,
            latestSeq: 12,
            snapshot: coreState
        )
        let eventEnvelope = AgentSessionEventEnvelope(
            threadID: Self.fixedThreadID1,
            epoch: 1,
            seq: 13,
            event: .textDelta(turnID: "turn-2", itemID: "item-1", delta: "Hello")
        )
        let subscribePayload = AgentSessionSubscribePayload(
            threadID: Self.fixedThreadID1,
            epoch: 1,
            latestSeq: 13,
            snapshot: coreState,
            replayedEvents: [eventEnvelope]
        )
        let herdrMachine = HerdrBridgeMachine(
            id: "remote-core-01",
            name: "linux-box",
            state: "connected",
            why: nil,
            target: "zola@100.64.0.10",
            host: "100.64.0.10",
            version: "0.9.0"
        )
        let herdrTerminal = HerdrBridgeTerminal(
            coreID: "local-core-01",
            address: "t1",
            remote: false,
            pid: 4242,
            title: "zsh",
            cwd: "/workspace/santty",
            state: "live",
            reason: nil,
            foreground: HerdrBridgeTerminalForeground(pid: 4300, name: "cargo", cwd: "/workspace/santty"),
            cols: 120,
            rows: 40,
            exitCode: nil,
            status: HerdrBridgeProgramStatus(
                state: "working",
                app: "codex",
                title: "Building",
                msg: "Running cargo test",
                kind: "agent",
                progress: 60
            ),
            records: [
                "child-1": HerdrBridgeProgramStatus(state: "done", app: "claude", title: "Review", msg: "LGTM", kind: "agent", progress: 100)
            ],
            reported: true,
            turn: 4,
            statusMs: 1_760_000_000_000,
            parent: nil,
            template: "default"
        )
        let herdrEvent = HerdrBridgeEventPayload(
            kind: .snapshot,
            coreID: "local-core-01",
            coreName: "MacBook Pro",
            terminals: [herdrTerminal],
            terminal: herdrTerminal,
            removedRoutedAddress: nil,
            machines: [herdrMachine],
            error: nil
        )
        let workspaceSnap = Self.sampleWorkspaceSnapshot()
        let endpointHints: [MobileEndpointHint] = [
            MobileEndpointHint(kind: .lan, host: "192.168.1.25", port: 47821, useTLS: false, path: "/ws", label: "Wi-Fi", interfaceName: "en0"),
            MobileEndpointHint(kind: .tailscale, host: "100.64.0.9", port: 47821, useTLS: false, path: "/ws", label: "Tailscale", interfaceName: "utun4"),
            MobileEndpointHint(
                kind: .relay,
                host: "relay.example.com",
                port: 443,
                useTLS: true,
                path: "/v1/hosts/0123456789abcdef0123456789abcdef/ws",
                label: "Relay",
                relayURL: "https://relay.example.com",
                relayHostID: "0123456789abcdef0123456789abcdef",
                hostPubKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                relayToken: "client-tok"
            ),
        ]
        let mobileStatus = MobileServerStatus(
            enabled: true,
            listening: true,
            bindHost: "0.0.0.0",
            port: 47821,
            hostName: "linux-dev",
            daemonID: "DEADBEEF-0000-4000-8000-000000000001",
            hostID: "CAFEBABE-0000-4000-8000-000000000002",
            hostPubKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            relayHostID: "0123456789abcdef0123456789abcdef",
            addresses: ["192.168.1.25", "100.64.0.9"],
            endpoints: endpointHints,
            devices: [
                MobileDeviceSummary(
                    id: "DEV-0001",
                    name: "iPhone 17 Pro",
                    createdAtMs: 1_760_000_000_000,
                    lastSeenAtMs: 1_760_000_100_000
                ),
            ],
            lastError: nil,
            relay: MobileRelayStatus(
                enabled: true,
                state: "connected",
                relayURL: "https://relay.example.com",
                relayHostID: "0123456789abcdef0123456789abcdef",
                hostPubKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                latencyMs: 24,
                activeStreams: 1,
                lastError: nil,
                hasHostToken: true,
                hasClientToken: true
            )
        )
        let gitStatusVal = GitWorkingTreeStatus(
            isGitRepository: true,
            repoRoot: "/workspace/santty",
            branch: "feat/rust-santtyd",
            isDetachedHead: false,
            isUnbornHead: false,
            upstreamRef: "origin/feat/rust-santtyd",
            aheadCount: 2,
            behindCount: 0,
            defaultBranch: "main",
            inProgressOperation: nil,
            hasMergeConflicts: false,
            files: [
                GitChangedFile(
                    path: "SanttyDaemon/src/main.rs",
                    previousPath: nil,
                    kind: .added,
                    isStaged: true,
                    isUnstaged: false,
                    isUntracked: false,
                    isUnmerged: false,
                    addedLines: 42,
                    removedLines: 0,
                    isBinary: false
                ),
            ],
            hostKind: .github,
            existingPullRequest: GitPullRequestSummary(
                number: 128,
                title: "feat: rust santtyd",
                url: "https://github.com/zolazhou/Santty/pull/128",
                baseBranch: "main",
                headBranch: "feat/rust-santtyd",
                hostKind: .github
            )
        )
        let gitProgress = GitActionProgressEvent(
            actionID: "act-1",
            workingDirectory: "/workspace/santty",
            action: .commitPushPR,
            kind: .phaseStarted,
            phase: .commit,
            phases: [.branch, .commit, .push, .pr],
            label: "Committing changes",
            outputLine: nil,
            errorMessage: nil,
            createdBranch: "feat/rust-santtyd"
        )
        let gitStackedResult = GitStackedActionResult(
            action: .commitPushPR,
            branch: GitBranchStepResult(status: .created, name: "feat/rust-santtyd"),
            commit: GitCommitStepResult(status: .created, commitSha: "abcdef1234567890", subject: "feat: rust santtyd", indexSyncFailed: false),
            push: GitPushStepResult(status: .pushed, remoteName: "origin", branchName: "feat/rust-santtyd", upstreamRef: "origin/feat/rust-santtyd"),
            pr: GitPRStepResult(
                status: .created,
                url: "https://github.com/zolazhou/Santty/pull/128",
                number: 128,
                title: "feat: rust santtyd",
                baseBranch: "main",
                headBranch: "feat/rust-santtyd",
                hostKind: .github
            ),
            summaryTitle: "Committed, pushed & created PR #128",
            summaryDetail: "feat/rust-santtyd"
        )

        let emptyOK = try enc(DaemonEmptyResult(ok: true))
        let methods: [String: CorpusMethodEntry] = [
            SanttyDaemonMethod.daemonHello: .init(
                params: nil,
                result: try enc(AgentDaemonInfo(
                    daemonID: "DEADBEEF-0000-4000-8000-000000000001",
                    hostID: "CAFEBABE-0000-4000-8000-000000000002",
                    protocolVersion: SanttyDaemonVersion.protocolVersion,
                    binaryVersion: SanttyDaemonVersion.binaryVersion,
                    pid: 12345,
                    socketPath: "/home/zola/.santty/run/santtyd.sock",
                    isInProcess: false,
                    activeSessionCount: 1,
                    runningTurnCount: 0,
                    isDraining: false
                ))
            ),
            SanttyDaemonMethod.daemonDrain: .init(
                params: nil,
                result: try enc(DaemonDrainResult(drainedImmediately: false))
            ),
            SanttyDaemonMethod.threadList: .init(
                params: try enc(DaemonThreadListParams(workingDirectory: "/workspace/santty", includeAllDirectories: false, query: "migration")),
                result: try enc([thread1.summary])
            ),
            SanttyDaemonMethod.threadRead: .init(
                params: try enc(AgentThreadReadRequest(threadID: Self.fixedThreadID1, startTurn: 1, endTurn: 2, includeTools: true)),
                result: try enc(try AgentThreadReadFormatter.response(
                    for: thread1,
                    request: AgentThreadReadRequest(threadID: Self.fixedThreadID1, startTurn: 1, endTurn: 2, includeTools: true)
                ))
            ),
            SanttyDaemonMethod.threadGet: .init(
                params: try enc(DaemonThreadIDParams(threadID: Self.fixedThreadID1)),
                result: try enc(thread1)
            ),
            SanttyDaemonMethod.threadFork: .init(
                params: try enc(DaemonThreadForkParams(threadID: Self.fixedThreadID1, throughTurnID: "turn-1")),
                result: try enc(Self.samplePersistedThread2().summary)
            ),
            SanttyDaemonMethod.threadSave: .init(
                params: try enc(thread1),
                result: emptyOK
            ),
            SanttyDaemonMethod.threadDelete: .init(
                params: try enc(DaemonThreadIDParams(threadID: Self.fixedThreadID2)),
                result: emptyOK
            ),
            SanttyDaemonMethod.threadTogglePin: .init(
                params: try enc(DaemonThreadIDParams(threadID: Self.fixedThreadID1)),
                result: emptyOK
            ),
            SanttyDaemonMethod.attachmentArchiveImage: .init(
                params: try enc(DaemonArchiveImageParams(path: "/tmp/screenshot.png")),
                result: try enc(DaemonArchiveImageResult(path: "/home/zola/.santty/threads/attachments/abc123.png"))
            ),
            SanttyDaemonMethod.attachmentUpload: .init(
                params: try enc(DaemonUploadAttachmentParams(filename: "demo.png", base64Data: Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString())),
                result: try enc(DaemonUploadAttachmentResult(attachment: AgentUploadedAttachment(attachmentID: "abc123.png", path: "/home/zola/.santty/threads/attachments/abc123.png")))
            ),
            SanttyDaemonMethod.attachmentGet: .init(
                params: try enc(DaemonGetAttachmentParams(pathOrID: "abc123.png")),
                result: try enc(DaemonGetAttachmentResult(attachmentID: "abc123.png", mimeType: "image/png", base64Data: Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()))
            ),
            SanttyDaemonMethod.workspaceListFiles: .init(
                params: try enc(DaemonListWorkspaceFilesParams(workingDirectory: "/workspace/santty", query: "main", limit: 50)),
                result: try enc(DaemonListWorkspaceFilesResult(files: ["SanttyDaemon/src/main.rs", "SanttyRelay/src/main.rs"]))
            ),
            SanttyDaemonMethod.workspaceReadFile: .init(
                params: try enc(DaemonReadWorkspaceFileParams(workingDirectory: "/workspace/santty", path: "Cargo.toml", maxBytes: 65536)),
                result: try enc(DaemonReadWorkspaceFileResult(file: AgentWorkspaceFileContent(
                    resolvedPath: "/workspace/santty/Cargo.toml",
                    content: "[workspace]\n",
                    truncated: false,
                    byteCount: 12,
                    isBinary: false
                )))
            ),
            SanttyDaemonMethod.workspaceOpenInNeovim: .init(
                params: try enc(DaemonOpenInNeovimParams(workingDirectory: "/workspace/santty", path: "Cargo.toml", line: 12, column: 4, preferredPIDs: [4242])),
                result: try enc(AgentNeovimOpenResult(
                    opened: true,
                    resolvedPath: "/workspace/santty/Cargo.toml",
                    socketPath: "/run/user/1000/nvim.4242.0",
                    pid: 4242,
                    matchedPreferredPID: 4242,
                    workingDirectory: "/workspace/santty"
                ))
            ),
            SanttyDaemonMethod.providersList: .init(
                params: nil,
                result: try enc([
                    AgentProviderAvailability(
                        providerID: .codex,
                        displayName: "Codex",
                        protocolKind: .codexAppServer,
                        executableName: "codex",
                        defaultArguments: ["app-server", "--stdio"],
                        installed: true,
                        resolvedExecutablePath: "/usr/local/bin/codex",
                        isManagedAdapter: false
                    ),
                ])
            ),
            SanttyDaemonMethod.modelsCatalog: .init(params: nil, result: try enc(catalogSnapshot)),
            SanttyDaemonMethod.modelsSubscribe: .init(params: nil, result: try enc(catalogSnapshot)),
            SanttyDaemonMethod.modelsProbe: .init(
                params: try enc(DaemonProbeProviderModelsParams(providerID: .codex)),
                result: try enc(catalogSnapshot)
            ),
            SanttyDaemonMethod.modelsSetFavorite: .init(
                params: try enc(DaemonSetModelFavoriteParams(providerID: .codex, modelID: "gpt-5.4", isFavorite: true)),
                result: try enc(catalogSnapshot)
            ),
            SanttyDaemonMethod.modelsUpdateCache: .init(
                params: try enc(DaemonUpdateModelCatalogParams(providerID: .codex, models: [modelInfo])),
                result: try enc(catalogSnapshot)
            ),
            SanttyDaemonMethod.sessionList: .init(params: nil, result: try enc([sessionSummary])),
            SanttyDaemonMethod.sessionsSubscribe: .init(params: nil, result: try enc([sessionSummary])),
            SanttyDaemonMethod.sessionsUnsubscribe: .init(params: nil, result: emptyOK),
            SanttyDaemonMethod.sessionEnsure: .init(
                params: try enc(AgentSessionEnsureRequest(
                    threadID: Self.fixedThreadID1,
                    launchSpec: launchSpec,
                    workingDirectory: "/workspace/santty",
                    resumeSessionID: "codex-sess-1",
                    modelID: "gpt-5.4",
                    reasoningEffort: "high",
                    permissionMode: .autoEdit,
                    initialThread: thread1
                )),
                result: try enc(ensureResponse)
            ),
            SanttyDaemonMethod.sessionSubscribe: .init(
                params: try enc(DaemonSubscribeSessionParams(threadID: Self.fixedThreadID1, epoch: 1, afterSeq: 10)),
                result: try enc(subscribePayload)
            ),
            SanttyDaemonMethod.sessionUnsubscribe: .init(
                params: try enc(DaemonThreadIDParams(threadID: Self.fixedThreadID1)),
                result: emptyOK
            ),
            SanttyDaemonMethod.turnSend: .init(
                params: try enc(AgentSessionSendTurnRequest(
                    threadID: Self.fixedThreadID1,
                    turnID: "turn-2",
                    displayText: "Run tests",
                    wireText: "Run tests",
                    imagePaths: ["/home/zola/.santty/threads/attachments/abc123.png"],
                    attachments: [
                        AgentPromptAttachment(
                            id: Self.fixedAttachmentID,
                            url: URL(fileURLWithPath: "/home/zola/.santty/threads/attachments/abc123.png"),
                            displayName: "abc123.png",
                            isImage: true,
                            mimeType: "image/png"
                        ),
                    ],
                    delivery: .standard
                )),
                result: emptyOK
            ),
            SanttyDaemonMethod.turnCancel: .init(
                params: try enc(DaemonThreadIDParams(threadID: Self.fixedThreadID1)),
                result: emptyOK
            ),
            SanttyDaemonMethod.approvalRespond: .init(
                params: try enc(DaemonApprovalRespondParams(
                    threadID: Self.fixedThreadID1,
                    requestID: "appr-1",
                    decision: .selected(optionID: "allow_once")
                )),
                result: try enc(DaemonInteractionRespondResult(status: .applied))
            ),
            SanttyDaemonMethod.questionRespond: .init(
                params: try enc(DaemonQuestionRespondParams(
                    threadID: Self.fixedThreadID1,
                    requestID: "q-1",
                    resolution: .answered([
                        AgentQuestionAnswer(
                            questionID: "item-1",
                            selectedOptionIDs: ["opt-a"],
                            customText: nil,
                            displayValues: ["Option A"]
                        ),
                    ])
                )),
                result: try enc(DaemonInteractionRespondResult(status: .applied))
            ),
            SanttyDaemonMethod.sessionRefreshSubscriptionUsage: .init(
                params: try enc(DaemonThreadIDParams(threadID: Self.fixedThreadID1)),
                result: emptyOK
            ),
            SanttyDaemonMethod.sessionSetModel: .init(
                params: try enc(DaemonSetModelParams(threadID: Self.fixedThreadID1, modelID: "gpt-5.4", reasoningEffort: "high")),
                result: emptyOK
            ),
            SanttyDaemonMethod.sessionSetPermissionMode: .init(
                params: try enc(DaemonSetPermissionModeParams(threadID: Self.fixedThreadID1, mode: .auto)),
                result: emptyOK
            ),
            SanttyDaemonMethod.sessionSwitchProvider: .init(
                params: try enc(AgentSessionSwitchProviderRequest(
                    threadID: Self.fixedThreadID1,
                    launchSpec: launchSpec,
                    modelID: "gpt-5.4",
                    reasoningEffort: "medium",
                    permissionMode: .ask
                )),
                result: try enc(ensureResponse)
            ),
            SanttyDaemonMethod.sessionStop: .init(
                params: try enc(DaemonThreadIDParams(threadID: Self.fixedThreadID1)),
                result: emptyOK
            ),
            SanttyDaemonMethod.gitStatus: .init(
                params: try enc(DaemonGitStatusParams(workingDirectory: "/workspace/santty", includeRemotePRLookup: true)),
                result: try enc(gitStatusVal)
            ),
            SanttyDaemonMethod.gitGenerateCommitMessage: .init(
                params: try enc(GitGenerateCommitRequest(
                    workingDirectory: "/workspace/santty",
                    filePaths: ["SanttyDaemon/src/main.rs"],
                    includeBranch: true,
                    settings: GitWritingSettings(
                        styleMode: .conventionalCommits,
                        customInstructions: "Keep concise",
                        followChangeRequestTemplates: true,
                        writerCLI: .codex,
                        modelOverride: "gpt-5.4",
                        executableOverridePath: nil
                    ),
                    preferredProviderID: .codex
                )),
                result: try enc(GitCommitSuggestion(
                    subject: "feat: rust santtyd",
                    body: "- adds initial workspace",
                    branch: "feat/rust-santtyd",
                    commitMessage: "feat: rust santtyd\n\n- adds initial workspace",
                    writerUsed: "codex"
                ))
            ),
            SanttyDaemonMethod.gitRunStackedAction: .init(
                params: try enc(GitRunStackedActionRequest(
                    actionID: "act-1",
                    workingDirectory: "/workspace/santty",
                    action: .commitPushPR,
                    commitMessage: "feat: rust santtyd",
                    filePaths: ["SanttyDaemon/src/main.rs"],
                    featureBranch: true,
                    customBranchName: "feat/rust-santtyd",
                    expectedBranch: "main",
                    threadID: Self.fixedThreadID1,
                    settings: GitWritingSettings(),
                    preferredProviderID: .codex
                )),
                result: try enc(gitStackedResult)
            ),
            SanttyDaemonMethod.gitCancelAction: .init(
                params: try enc(DaemonGitCancelParams(actionID: "act-1")),
                result: emptyOK
            ),
            SanttyDaemonMethod.herdrStatus: .init(
                params: nil,
                result: try enc(HerdrBridgeStatusResult(
                    available: true,
                    coreID: "local-core-01",
                    coreName: "MacBook Pro",
                    version: "0.9.0",
                    error: nil,
                    machines: [herdrMachine]
                ))
            ),
            SanttyDaemonMethod.herdrTerminalList: .init(
                params: try enc(HerdrBridgeTerminalListParams(includeFinished: false, coreID: "local-core-01")),
                result: try enc(HerdrBridgeTerminalListResult(coreID: "local-core-01", terminals: [herdrTerminal]))
            ),
            SanttyDaemonMethod.herdrTerminalRun: .init(
                params: try enc(HerdrBridgeTerminalRunParams(workingDirectory: "/workspace/santty", remoteCoreID: nil, paneID: Self.fixedPaneID1)),
                result: try enc(HerdrBridgeTerminalRunResult(terminal: herdrTerminal))
            ),
            SanttyDaemonMethod.herdrTerminalAttach: .init(
                params: try enc(HerdrBridgeTerminalAttachParams(
                    coreID: "local-core-01",
                    address: "t1",
                    remote: false,
                    cols: 120,
                    rows: 40,
                    historyLines: 2000,
                    observe: false,
                    display: ["bg": .string("#000000"), "fg": .string("#ffffff")]
                )),
                result: try enc(HerdrBridgeTerminalAttachResult(channel: 1, terminal: herdrTerminal))
            ),
            SanttyDaemonMethod.herdrTerminalDetach: .init(
                params: try enc(HerdrBridgeTerminalDetachParams(channel: 1)),
                result: emptyOK
            ),
            SanttyDaemonMethod.herdrTerminalKill: .init(
                params: try enc(HerdrBridgeTerminalKillParams(coreID: "local-core-01", address: "t1", remote: false)),
                result: emptyOK
            ),
            SanttyDaemonMethod.herdrEventsSubscribe: .init(
                params: nil,
                result: try enc(herdrEvent)
            ),
            SanttyDaemonMethod.workspaceSnapshot: .init(
                params: nil,
                result: try enc(workspaceSnap)
            ),
            SanttyDaemonMethod.workspaceSubscribe: .init(
                params: nil,
                result: try enc(workspaceSnap)
            ),
            SanttyDaemonMethod.mobileStatus: .init(
                params: nil,
                result: try enc(mobileStatus)
            ),
            SanttyDaemonMethod.mobileConfigure: .init(
                params: try enc(MobileServerConfigureParams(
                    enabled: true,
                    bindHost: "0.0.0.0",
                    port: 47821,
                    relayEnabled: true,
                    relayURL: "https://relay.example.com",
                    relayHostToken: "sr_host_secret",
                    relayClientToken: "sr_client_secret"
                )),
                result: try enc(mobileStatus)
            ),
            SanttyDaemonMethod.mobilePairCreate: .init(
                params: nil,
                result: try enc(MobilePairCreateResult(
                    payload: MobilePairingQRPayload(
                        version: 1,
                        hostName: "linux-dev",
                        daemonID: "DEADBEEF-0000-4000-8000-000000000001",
                        hostID: "CAFEBABE-0000-4000-8000-000000000002",
                        hostPubKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                        relayHostID: "0123456789abcdef0123456789abcdef",
                        hosts: ["192.168.1.25", "100.64.0.9"],
                        port: 47821,
                        pairingCode: "123-456",
                        endpoints: endpointHints
                    ),
                    expiresAtMs: 1_760_000_300_000
                ))
            ),
            SanttyDaemonMethod.mobileDeviceRevoke: .init(
                params: try enc(MobileRevokeDeviceParams(deviceID: "DEV-0001")),
                result: try enc(mobileStatus)
            ),
            SanttyDaemonMethod.mobileEndpoints: .init(
                params: nil,
                result: try enc(MobileHostEndpointsResult(
                    hostID: "CAFEBABE-0000-4000-8000-000000000002",
                    hostName: "linux-dev",
                    port: 47821,
                    hostPubKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                    relayHostID: "0123456789abcdef0123456789abcdef",
                    endpoints: endpointHints
                ))
            ),
        ]

        let notifications: [String: AgentJSONValue] = [
            SanttyDaemonMethod.notifySessionEvent: try enc(eventEnvelope),
            SanttyDaemonMethod.notifySessionsUpdated: try enc([sessionSummary]),
            SanttyDaemonMethod.notifyHeartbeat: .object(["ts": .int(1_760_000_000)]),
            SanttyDaemonMethod.notifyGitProgress: try enc(gitProgress),
            SanttyDaemonMethod.notifyHerdrEvent: try enc(herdrEvent),
            SanttyDaemonMethod.notifyWorkspacesUpdated: try enc(workspaceSnap),
            SanttyDaemonMethod.notifyModelsUpdated: try enc(catalogSnapshot),
        ]

        let bundle = CorpusMethodsBundle(methods: methods, notifications: notifications)
        try Self.writeJSON(bundle, to: root.appendingPathComponent("rpc/methods.json"))
    }

    private struct CorpusThreadAndTimelineEnums: Codable, Equatable {
        let connectionStates: [AgentConnectionState]
        let turnStatuses: [AgentTurnStatus]
        let timelineItems: [AgentTimelineItem]
        let persistedTimelineItems: [PersistedTimelineItem]
        let persistedTurnStatuses: [PersistedTurnStatus]
        let approvalDecisions: [AgentApprovalDecision]
        let questionResolutions: [AgentQuestionResolution]
        let pendingHandoffs: [AgentPendingHandoff]
        let notableTransitions: [AgentNotableTransition]
        let layoutNodes: [MobileWorkspaceLayoutNode]
        let jsonValues: [AgentJSONValue]
    }

    private func exportEnumFixtures(to root: URL) throws {
        try Self.writeJSON(Self.sampleAllSessionEvents(), to: root.appendingPathComponent("enums/agent_session_events.json"))
        try Self.writeJSON(Self.sampleThreadAndTimelineEnums(), to: root.appendingPathComponent("enums/thread_and_timeline.json"))
    }

    // MARK: - Binary & Crypto Vectors

    private struct CorpusHerdrFrameVector: Codable, Equatable {
        let name: String
        let channel: UInt32
        let kind: UInt8
        let payloadBase64: String
        let encodedBase64: String
        let encodedHex: String
    }

    private func exportHerdrFrames(to root: URL) throws {
        let frames: [(String, HerdrBridgeFrame)] = [
            ("data", HerdrBridgeFrame(channel: 1, kind: HerdrBridgeFrame.Kind.data, payload: Data("echo hi\r\n".utf8))),
            ("credit", HerdrBridgeFrame(channel: 2, kind: HerdrBridgeFrame.Kind.credit, payload: HerdrBridgeFrame.creditPayload(bytes: 65536))),
            ("detach", HerdrBridgeFrame(channel: 3, kind: HerdrBridgeFrame.Kind.detach, payload: Data())),
            ("resize", HerdrBridgeFrame(channel: 4, kind: HerdrBridgeFrame.Kind.resize, payload: HerdrBridgeFrame.resizePayload(columns: 132, rows: 43))),
            ("displayFacts", HerdrBridgeFrame(channel: 5, kind: HerdrBridgeFrame.Kind.displayFacts, payload: Data("{\"bg\":\"#000000\"}".utf8))),
        ]
        let vectors = frames.map { name, frame in
            let encoded = frame.encoded()
            return CorpusHerdrFrameVector(
                name: name,
                channel: frame.channel,
                kind: frame.kind,
                payloadBase64: frame.payload.base64EncodedString(),
                encodedBase64: encoded.base64EncodedString(),
                encodedHex: Self.hexString(encoded)
            )
        }
        try Self.writeJSON(vectors, to: root.appendingPathComponent("binary/herdr_frames.json"))
    }

    private struct CorpusRelayFrameVector: Codable, Equatable {
        let name: String
        let kind: UInt8
        let streamID: UInt32
        let payloadBase64: String
        let encodedBase64: String
        let encodedHex: String
    }

    private struct CorpusRelayURLVector: Codable, Equatable {
        let input: String
        let normalizedBaseURL: String?
        let hostConnectURL: String?
        let clientConnectWSURL: String?
        let clientConnectPairURL: String?
    }

    private struct CorpusRelayBundle: Codable {
        let frames: [CorpusRelayFrameVector]
        let hostChallenge: RelayHostChallengeMessage
        let hostAuth: RelayHostAuthMessage
        let hostReady: RelayHostReadyMessage
        let hostAuthError: RelayHostAuthErrorMessage
        let openStreamMetadata: RelayOpenStreamMetadata
        let e2eAuthRequest: RelayE2EAuthRequest
        let e2eAuthOK: RelayE2EAuthOK
        let e2eErrorPayload: RelayE2EErrorPayload
        let pairRequest: MobilePairRequest
        let pairResponse: MobilePairResponse
        let urlVectors: [CorpusRelayURLVector]
    }

    private func exportRelayFrames(to root: URL) throws {
        let frames: [(String, RelayTunnelFrame)] = [
            ("open", RelayTunnelFrame(kind: .open, streamID: 1, payload: Data("{\"mode\":\"ws\"}".utf8))),
            ("openAck", RelayTunnelFrame.openAck(streamID: 1, initialCredit: RelayProtocolConstants.defaultStreamWindowBytes)),
            ("data", RelayTunnelFrame.data(streamID: 1, payload: Data("opaque-ciphertext".utf8))),
            ("credit", RelayTunnelFrame.credit(streamID: 1, bytes: 262_144)),
            ("close", RelayTunnelFrame.close(streamID: 1, code: RelayCloseCode.tooManyStreams, reason: "busy")),
            ("ping", RelayTunnelFrame.ping(RelayTunnelFrame.littleEndianBytes(UInt64(42)))),
            ("pong", RelayTunnelFrame.pong(RelayTunnelFrame.littleEndianBytes(UInt64(42)))),
            ("error", RelayTunnelFrame(kind: .error, streamID: 0, payload: Data("rate_limited".utf8))),
        ]
        let frameVectors = frames.map { name, frame in
            let encoded = frame.encoded()
            return CorpusRelayFrameVector(
                name: name,
                kind: frame.kind.rawValue,
                streamID: frame.streamID,
                payloadBase64: frame.payload.base64EncodedString(),
                encodedBase64: encoded.base64EncodedString(),
                encodedHex: Self.hexString(encoded)
            )
        }
        let sampleID = "0123456789abcdef0123456789abcdef"
        let urlInputs = [
            "https://relay.example.com/",
            "http://127.0.0.1:8080",
            "wss://relay.example.com:8443/base/",
            "relay.example.com:8443",
        ]
        let urlVectors = urlInputs.map { input in
            CorpusRelayURLVector(
                input: input,
                normalizedBaseURL: RelayURLBuilder.normalizeBaseURL(input),
                hostConnectURL: RelayURLBuilder.hostConnectURL(baseURL: input)?.absoluteString,
                clientConnectWSURL: RelayURLBuilder.clientConnectURL(baseURL: input, relayHostID: sampleID, mode: "ws")?.absoluteString,
                clientConnectPairURL: RelayURLBuilder.clientConnectURL(baseURL: input, relayHostID: sampleID, mode: "pair")?.absoluteString
            )
        }
        let bundle = CorpusRelayBundle(
            frames: frameVectors,
            hostChallenge: RelayHostChallengeMessage(
                type: "challenge",
                protocolVersion: RelayProtocolConstants.version,
                nonce: RelayBase64URL.encode(Data(0..<32)),
                serverTimeMs: 1_760_000_000_000
            ),
            hostAuth: RelayHostAuthMessage(
                protocolVersion: RelayProtocolConstants.version,
                hostPubKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                signature: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
                hostName: "linux-dev",
                maxConcurrentStreams: 32
            ),
            hostReady: RelayHostReadyMessage(
                type: "ready",
                relayHostId: sampleID,
                heartbeatIntervalMs: 20_000,
                maxFrameBytes: RelayProtocolConstants.defaultMaxFrameBytes,
                initialStreamWindowBytes: RelayProtocolConstants.defaultStreamWindowBytes
            ),
            hostAuthError: RelayHostAuthErrorMessage(
                type: "error",
                code: "invalid_signature",
                message: "Ed25519 verification failed"
            ),
            openStreamMetadata: RelayOpenStreamMetadata(mode: "ws"),
            e2eAuthRequest: RelayE2EAuthRequest(token: "bearer-secret-token"),
            e2eAuthOK: RelayE2EAuthOK(
                deviceID: "DEV-0001",
                hostID: "CAFEBABE-0000-4000-8000-000000000002",
                protocolVersion: SanttyDaemonVersion.protocolVersion
            ),
            e2eErrorPayload: RelayE2EErrorPayload(status: 401, message: "Invalid Bearer token"),
            pairRequest: MobilePairRequest(pairingCode: "123-456", deviceName: "iPhone 17 Pro"),
            pairResponse: MobilePairResponse(
                token: "tok-123",
                deviceID: "DEV-0001",
                daemonID: "DEADBEEF-0000-4000-8000-000000000001",
                hostID: "CAFEBABE-0000-4000-8000-000000000002",
                hostPubKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                relayHostID: sampleID,
                hostName: "linux-dev",
                protocolVersion: SanttyDaemonVersion.protocolVersion,
                endpoints: [MobileEndpointHint(kind: .lan, host: "192.168.1.25", port: 47821, label: "LAN")]
            ),
            urlVectors: urlVectors
        )
        try Self.writeJSON(bundle, to: root.appendingPathComponent("binary/relay_frames.json"))
    }

    private struct CorpusRelayE2EVectors: Codable {
        let hostSeedHex: String
        let hostSeedBase64URL: String
        let hostPubKeyHex: String
        let hostPubKeyBase64URL: String
        let relayHostID: String
        let hostAuthNonceHex: String
        let hostAuthServerTimeMs: UInt64
        let hostAuthSigningMessageHex: String
        let hostAuthSignatureHex: String
        let hostAuthSignatureBase64URL: String
        let clientEphPrivHex: String
        let clientEphPubHex: String
        let clientNonceHex: String
        let clientFlags: UInt8
        let clientHelloHex: String
        let serverEphPrivHex: String
        let serverEphPubHex: String
        let serverNonceHex: String
        let serverFlags: UInt8
        let serverHelloHex: String
        let transcriptHashHex: String
        let transcriptSignatureHex: String
        let c2sKeyHex: String
        let s2cKeyHex: String
        let c2sFrame0Kind: UInt8
        let c2sFrame0PlaintextHex: String
        let c2sFrame0SealedHex: String
        let s2cFrame0Kind: UInt8
        let s2cFrame0PlaintextHex: String
        let s2cFrame0SealedHex: String
        let s2cFrame1DeflateKind: UInt8
        let s2cFrame1DeflatePlaintextHex: String
        let s2cFrame1DeflateSealedHex: String
    }

    private func exportRelayE2EVectors(to root: URL) throws {
        #if canImport(CryptoKit)
        try Self.writeJSON(makeRelayVectors(), to: root.appendingPathComponent("binary/relay_e2e_vectors.json"))
        #endif
    }

    #if canImport(CryptoKit)
    private func verifyRelayVectors(rustSignatures: [String]) throws {
        let url = Self.corpusRootURL().appendingPathComponent("binary/relay_e2e_vectors.json")
        let golden = try JSONDecoder().decode(CorpusRelayE2EVectors.self, from: Data(contentsOf: url))
        let first = try makeRelayVectors()
        let second = try makeRelayVectors()
        XCTAssertEqual(first.hostAuthSigningMessageHex, golden.hostAuthSigningMessageHex)
        XCTAssertEqual(first.transcriptHashHex, golden.transcriptHashHex)
        XCTAssertEqual(first.c2sKeyHex, golden.c2sKeyHex)
        XCTAssertEqual(first.s2cKeyHex, golden.s2cKeyHex)
        XCTAssertEqual(first.c2sFrame0SealedHex, golden.c2sFrame0SealedHex)
        XCTAssertEqual(first.s2cFrame0SealedHex, golden.s2cFrame0SealedHex)
        XCTAssertEqual(first.s2cFrame1DeflateSealedHex, golden.s2cFrame1DeflateSealedHex)

        func bytes(_ hex: String) throws -> Data {
            let chars = Array(hex.utf8)
            guard chars.count.isMultiple(of: 2) else { throw CocoaError(.fileReadCorruptFile) }
            return try Data(stride(from: 0, to: chars.count, by: 2).map { i in
                try XCTUnwrap(UInt8(String(decoding: chars[i...i+1], as: UTF8.self), radix: 16))
            })
        }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: bytes(golden.hostPubKeyHex))
        // CryptoKit randomizes Ed25519 signatures even with fixed keys and messages.
        XCTAssertNotEqual(first.hostAuthSignatureHex, second.hostAuthSignatureHex)
        XCTAssertNotEqual(first.transcriptSignatureHex, second.transcriptSignatureHex)
        guard rustSignatures.count == 2 else { return XCTFail("Missing Rust signatures") }
        for (message, signatures) in [
            (golden.hostAuthSigningMessageHex, [golden.hostAuthSignatureHex, first.hostAuthSignatureHex,
                                                second.hostAuthSignatureHex, rustSignatures[0]]),
            (golden.transcriptHashHex, [golden.transcriptSignatureHex, first.transcriptSignatureHex,
                                        second.transcriptSignatureHex, rustSignatures[1]]),
        ] {
            let data = try bytes(message)
            for signature in signatures {
                let sig = try bytes(signature)
                XCTAssertTrue(key.isValidSignature(sig, for: data))
                XCTAssertFalse(key.isValidSignature(sig, for: data + Data([0])))
            }
        }
    }

    private func makeRelayVectors() throws -> CorpusRelayE2EVectors {
        let hostSeed = Data((1...32).map(UInt8.init))
        let identity = try RelayHostIdentity(seed: hostSeed)
        let authNonce = Data((0x10..<0x30).map(UInt8.init))
        let authTimeMs: UInt64 = 1_760_000_000_000
        let authMsg = RelayHostIdentity.hostAuthSigningMessage(
            nonce: authNonce,
            hostPubKey: identity.publicKeyData,
            serverTimeMs: authTimeMs
        )
        let authSig = try identity.signHostAuth(nonce: authNonce, serverTimeMs: authTimeMs)

        let clientEphPrivRaw = Data((0x40..<0x60).map(UInt8.init))
        let serverEphPrivRaw = Data((0x60..<0x80).map(UInt8.init))
        let clientEph = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: clientEphPrivRaw)
        let serverEph = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: serverEphPrivRaw)
        let clientNonce = Data((0x80..<0xA0).map(UInt8.init))
        let serverNonce = Data((0xA0..<0xC0).map(UInt8.init))
        let clientFlags: UInt8 = RelayE2EHelloFlags.supportsDeflate.rawValue
        let serverFlags: UInt8 = RelayE2EHelloFlags.supportsDeflate.rawValue

        var clientHello = Data(capacity: RelayE2EClientHandshake.clientHelloLength)
        clientHello.append(RelayE2EOuterKind.clientHello.rawValue)
        clientHello.append(RelayProtocolConstants.version)
        clientHello.append(clientFlags)
        clientHello.append(clientEph.publicKey.rawRepresentation)
        clientHello.append(clientNonce)

        var serverPrefix = Data(capacity: RelayE2EClientHandshake.serverHelloWithoutSigLength)
        serverPrefix.append(RelayE2EOuterKind.serverHello.rawValue)
        serverPrefix.append(RelayProtocolConstants.version)
        serverPrefix.append(serverFlags)
        serverPrefix.append(serverEph.publicKey.rawRepresentation)
        serverPrefix.append(serverNonce)

        let transcript = RelayE2EClientHandshake.computeTranscript(
            clientHello: clientHello,
            serverHelloWithoutSig: serverPrefix,
            hostPubKey: identity.publicKeyData
        )
        let transcriptSig = try identity.signTranscript(transcript)
        var serverHello = serverPrefix
        serverHello.append(transcriptSig)

        let shared = try clientEph.sharedSecretFromKeyAgreement(with: serverEph.publicKey)
        let (c2sKey, s2cKey) = RelayE2EClientHandshake.deriveSessionKeys(sharedSecret: shared, transcript: transcript)

        let clientCipher = RelayE2ECipherState(sendKey: c2sKey, recvKey: s2cKey, deflateEnabled: true)
        let serverCipher = RelayE2ECipherState(sendKey: s2cKey, recvKey: c2sKey, deflateEnabled: true)

        let c2sPlain0 = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"daemon.hello\"}".utf8)
        let c2sSealed0 = try clientCipher.seal(RelayE2EInnerFrame(kind: .appText, payload: c2sPlain0))
        let opened0 = try serverCipher.open(c2sSealed0)
        XCTAssertEqual(opened0.payload, c2sPlain0)

        let s2cPlain0 = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}".utf8)
        let s2cSealed0 = try serverCipher.seal(RelayE2EInnerFrame(kind: .appText, payload: s2cPlain0))
        let openedS0 = try clientCipher.open(s2cSealed0)
        XCTAssertEqual(openedS0.payload, s2cPlain0)

        let s2cPlain1 = Data(String(repeating: "Santty terminal output line 0123456789\r\n", count: 20).utf8)
        let s2cSealed1 = try serverCipher.seal(RelayE2EInnerFrame(kind: .appBinary, payload: s2cPlain1))
        let openedS1 = try clientCipher.open(s2cSealed1)
        XCTAssertEqual(openedS1.payload, s2cPlain1)

        let c2sKeyData = c2sKey.withUnsafeBytes { Data($0) }
        let s2cKeyData = s2cKey.withUnsafeBytes { Data($0) }

        return CorpusRelayE2EVectors(
            hostSeedHex: Self.hexString(hostSeed),
            hostSeedBase64URL: identity.seedBase64URL,
            hostPubKeyHex: Self.hexString(identity.publicKeyData),
            hostPubKeyBase64URL: identity.publicKeyBase64URL,
            relayHostID: identity.relayHostID,
            hostAuthNonceHex: Self.hexString(authNonce),
            hostAuthServerTimeMs: authTimeMs,
            hostAuthSigningMessageHex: Self.hexString(authMsg),
            hostAuthSignatureHex: Self.hexString(authSig),
            hostAuthSignatureBase64URL: RelayBase64URL.encode(authSig),
            clientEphPrivHex: Self.hexString(clientEph.rawRepresentation),
            clientEphPubHex: Self.hexString(clientEph.publicKey.rawRepresentation),
            clientNonceHex: Self.hexString(clientNonce),
            clientFlags: clientFlags,
            clientHelloHex: Self.hexString(clientHello),
            serverEphPrivHex: Self.hexString(serverEph.rawRepresentation),
            serverEphPubHex: Self.hexString(serverEph.publicKey.rawRepresentation),
            serverNonceHex: Self.hexString(serverNonce),
            serverFlags: serverFlags,
            serverHelloHex: Self.hexString(serverHello),
            transcriptHashHex: Self.hexString(transcript),
            transcriptSignatureHex: Self.hexString(transcriptSig),
            c2sKeyHex: Self.hexString(c2sKeyData),
            s2cKeyHex: Self.hexString(s2cKeyData),
            c2sFrame0Kind: RelayE2EInnerKind.appText.rawValue,
            c2sFrame0PlaintextHex: Self.hexString(c2sPlain0),
            c2sFrame0SealedHex: Self.hexString(c2sSealed0),
            s2cFrame0Kind: RelayE2EInnerKind.appText.rawValue,
            s2cFrame0PlaintextHex: Self.hexString(s2cPlain0),
            s2cFrame0SealedHex: Self.hexString(s2cSealed0),
            s2cFrame1DeflateKind: RelayE2EInnerKind.appBinary.rawValue,
            s2cFrame1DeflatePlaintextHex: Self.hexString(s2cPlain1),
            s2cFrame1DeflateSealedHex: Self.hexString(s2cSealed1)
        )
    }
    #endif

    private struct CorpusBonjourVectors: Codable {
        struct ClassifyCase: Codable {
            let host: String
            let kind: MobileEndpointKind
        }
        struct RawIfaceInput: Codable {
            let interfaceName: String?
            let ip: String
        }
        struct ExpectedIfaceOutput: Codable {
            let ip: String
            let interfaceName: String?
            let kind: MobileEndpointKind
            let label: String
        }
        let hostID: String
        let protocolVersion: Int
        let txtEncodedBase64: String
        let txtEncodedHex: String
        let txtParsed: [String: String]
        let classifyCases: [ClassifyCase]
        let prioritizeInput: [RawIfaceInput]
        let prioritizeExpected: [ExpectedIfaceOutput]
    }

    private func exportBonjourVectors(to root: URL) throws {
        let hostID = "8F4E62B0-1234-4567-89AB-CDEF01234567"
        let txt = MobileWebSocketServer.buildBonjourTXTRecord(hostID: hostID, protocolVersion: SanttyDaemonVersion.protocolVersion)
        let classifyHosts = [
            "192.168.1.25",
            "10.0.0.8",
            "172.16.4.2",
            "macbook.local",
            "100.64.12.9",
            "linux-box.tail1234.ts.net",
            "santty.example.com",
        ]
        let rawInputs: [(String?, String)] = [
            ("utun9", "198.18.0.1"),
            ("lo", "127.0.0.1"),
            ("virbr0", "192.168.122.1"),
            ("docker0", "172.17.0.1"),
            ("tailscale0", "100.98.75.80"),
            ("wg0", "10.8.0.2"),
            ("wlan0", "192.168.1.40"),
            ("eth0", "10.3.0.19"),
            ("eth1", "203.0.113.5"),
        ]
        let prioritized = MobileAuthStore.prioritizeReachableHostAddresses(rawInputs)
        let vectors = CorpusBonjourVectors(
            hostID: hostID,
            protocolVersion: SanttyDaemonVersion.protocolVersion,
            txtEncodedBase64: txt.base64EncodedString(),
            txtEncodedHex: Self.hexString(txt),
            txtParsed: MobileWebSocketServer.parseBonjourTXTRecord(txt),
            classifyCases: classifyHosts.map { .init(host: $0, kind: MobileAuthStore.classifyEndpointKind(for: $0)) },
            prioritizeInput: rawInputs.map { .init(interfaceName: $0.0, ip: $0.1) },
            prioritizeExpected: prioritized.map { .init(ip: $0.ip, interfaceName: $0.interfaceName, kind: $0.kind, label: $0.label) }
        )
        try Self.writeJSON(vectors, to: root.appendingPathComponent("binary/bonjour_txt.json"))
    }

    // MARK: - Disk File Fixtures

    private func exportDiskFiles(to root: URL) async throws {
        let filesDir = root.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)

        // 1. mobile-server.json + known plaintext bearer token check
        let knownBearerToken = "santty-corpus-bearer-token-0123456789abcdef"
        let tokenHashHex = PlatformSHA256.prefixHex(for: Data(knownBearerToken.utf8), byteCount: 32)
        let hostSeedBase64URL = RelayBase64URL.encode(Data((1...32).map(UInt8.init)))
        let mobileConfig = MobileServerConfiguration(
            hostID: "CAFEBABE-0000-4000-8000-000000000002",
            hostIdentitySeed: hostSeedBase64URL,
            enabled: true,
            bindHost: "0.0.0.0",
            port: 47821,
            devices: [
                MobilePairedDeviceRecord(
                    id: "DEV-0001",
                    name: "Zola's iPhone",
                    tokenHashHex: tokenHashHex,
                    createdAtMs: 1_760_000_000_000,
                    lastSeenAtMs: 1_760_000_100_000
                ),
            ],
            relay: MobileRelayConfiguration(
                enabled: true,
                relayURL: "https://relay.example.com",
                hostToken: "sr_host_secret",
                clientToken: "sr_client_secret"
            )
        )
        let mobileFileURL = filesDir.appendingPathComponent("mobile-server.json")
        try Self.writeJSON(mobileConfig, to: mobileFileURL)

        // Verify Swift MobileAuthStore actually authenticates the known plaintext bearer token from this file!
        let authStore = MobileAuthStore(configURL: mobileFileURL)
        let authed = await authStore.authenticate(bearerToken: knownBearerToken)
        XCTAssertEqual(authed?.id, "DEV-0001")
        // Re-write clean deterministic timestamps after authenticate mutated lastSeenAtMs
        try Self.writeJSON(mobileConfig, to: mobileFileURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: mobileFileURL.path)

        struct MobileServerExpected: Codable {
            let knownBearerToken: String
            let expectedDeviceID: String
            let expectedTokenHashHex: String
            let expectedHostPubKey: String?
            let expectedRelayHostID: String?
        }
        try Self.writeJSON(
            MobileServerExpected(
                knownBearerToken: knownBearerToken,
                expectedDeviceID: "DEV-0001",
                expectedTokenHashHex: tokenHashHex,
                expectedHostPubKey: await authStore.hostPubKeyBase64URL(),
                expectedRelayHostID: await authStore.relayHostID()
            ),
            to: filesDir.appendingPathComponent("mobile-server-expected.json")
        )

        try Self.writeRawJSON(
            [
                "bindHost": "0.0.0.0",
                "devices": [],
                "enabled": true,
                "port": 47821,
            ] as [String: Any],
            to: filesDir.appendingPathComponent("mobile-server-legacy.json")
        )

        // 2. model-catalog.json + expected snapshot
        let tempCatalogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-corpus-cat-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempCatalogDir) }
        let catalogStore = AgentModelCatalogStore(directory: tempCatalogDir)
        let models: [NativeAgentModelInfo] = [
            NativeAgentModelInfo(
                id: "gpt-5.4",
                displayName: "GPT-5.4",
                detail: "Default flagship",
                reasoningOptions: [.init(id: "low"), .init(id: "medium"), .init(id: "high")],
                defaultReasoningID: "medium"
            ),
            NativeAgentModelInfo(id: "gpt-5.4-mini", displayName: "GPT-5.4 Mini"),
        ]
        _ = await catalogStore.updateModels(models, for: .codex)
        _ = await catalogStore.setFavorite(providerID: .codex, modelID: "gpt-5.4", isFavorite: true)
        let catalogData = try Data(contentsOf: catalogStore.fileURL)
        try catalogData.write(to: filesDir.appendingPathComponent("model-catalog.json"), options: .atomic)
        let reloadedCatalog = AgentModelCatalogStore(directory: filesDir)
        try Self.writeJSON(
            await reloadedCatalog.currentSnapshot(),
            to: filesDir.appendingPathComponent("model-catalog-expected.json")
        )

        // 3. workspace-v10.json + WorkspaceSnapshotReader expected output
        let workspaceJSON: [String: Any] = [
            "version": 10,
            "localWorkspaceID": Self.fixedWorkspaceID.uuidString,
            "localWorkspaceName": "Main Dev",
            "workspaceKind": "herdr",
            "selectedTabID": Self.fixedTabID1.uuidString,
            "tabs": [[
                "id": Self.fixedTabID1.uuidString,
                "customTitle": "Backend",
                "focusedPaneID": Self.fixedPaneID1.uuidString,
                "layout": [
                    "split": [
                        "axis": "horizontal",
                        "fractions": [0.55, 0.45],
                        "children": [
                            ["panel": ["_0": Self.fixedPaneID1.uuidString]],
                            [
                                "split": [
                                    "axis": "vertical",
                                    "fractions": [0.48, 0.52],
                                    "children": [
                                        ["panel": ["_0": Self.fixedPaneID2.uuidString]],
                                        ["panel": ["_0": Self.fixedPaneID3.uuidString]],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
                "autoResize": [String: Any](),
                "detachedPaneIDs": [String](),
                "floatingSizes": [String: Any](),
                "panes": [
                    [
                        "id": Self.fixedPaneID1.uuidString,
                        "kind": "herdrTerminal",
                        "name": "API Shell",
                        "title": "zsh",
                        "cwd": "/workspace/santty",
                        "herdr": [
                            "coreID": "core-local-1",
                            "address": "t1",
                            "remote": false,
                        ],
                    ],
                    [
                        "id": Self.fixedPaneID2.uuidString,
                        "kind": "agentSession",
                        "title": "Codex",
                        "cwd": "/workspace/santty",
                        "agentSession": [
                            "providerID": "codex",
                            "threadID": Self.fixedThreadID1.uuidString,
                            "modelID": "gpt-5.4",
                            "reasoningEffort": "high",
                            "permissionMode": "autoEdit",
                        ],
                    ],
                    [
                        "id": Self.fixedPaneID3.uuidString,
                        "kind": "localTerminal",
                        "title": "Local Shell",
                    ],
                ],
            ]],
            "backgroundWorkspaces": [[
                "id": Self.fixedRemoteWorkspaceID.uuidString,
                "name": "Linux Box",
                "workspaceKind": "herdr",
                "herdrRemote": [
                    "id": "remote-core-01",
                    "name": "linux-box",
                ],
                "selectedTabID": Self.fixedTabID2.uuidString,
                "tabs": [[
                    "id": Self.fixedTabID2.uuidString,
                    "customTitle": "Remote",
                    "focusedPaneID": Self.fixedPaneID4.uuidString,
                    "panes": [[
                        "id": Self.fixedPaneID4.uuidString,
                        "kind": "browser",
                        "title": "Docs",
                        "browserURL": "https://docs.rs",
                    ]],
                ]],
            ]],
        ]
        let workspaceFileURL = filesDir.appendingPathComponent("workspace-v10.json")
        try Self.writeRawJSON(workspaceJSON, to: workspaceFileURL)

        let reader = WorkspaceSnapshotReader(fileURL: workspaceFileURL)
        await reader.start()
        let rawSnapshot = await reader.currentSnapshot()
        await reader.stop()
        // Normalize updatedAtMs for deterministic committed fixture
        let normalizedSnapshot = MobileWorkspaceSnapshot(
            available: rawSnapshot.available,
            revision: rawSnapshot.revision,
            updatedAtMs: 0,
            selectedWorkspaceID: rawSnapshot.selectedWorkspaceID,
            workspaces: rawSnapshot.workspaces
        )
        try Self.writeJSON(normalizedSnapshot, to: filesDir.appendingPathComponent("workspace-v10-expected.json"))

        // 4. adapter-manifest.json
        try Self.writeRawJSON(
            [
                "id": "opencode",
                "name": "OpenCode",
                "executablePath": "/usr/local/bin/opencode",
                "arguments": ["acp"],
                "environment": ["OPENCODE_MODE": "test"],
            ] as [String: Any],
            to: filesDir.appendingPathComponent("adapter-manifest.json")
        )
    }

    // MARK: - SQLite v5 Corpus

    private struct CorpusSQLiteExpected: Codable {
        let schemaVersion: Int
        let allSummaries: [AgentThreadSummary]
        let cwdFilteredSummaries: [AgentThreadSummary]
        let ftsQueryMigration: [AgentThreadSummary]
        let ftsQueryForked: [AgentThreadSummary]
        let thread1: PersistedAgentThread
        let thread2: PersistedAgentThread
        let thread1ReadNoTools: AgentThreadReadResult
        let thread1ReadWithTools: AgentThreadReadResult
        let thread1SessionEvents: [AgentSessionEventEnvelope]
    }

    private func exportSQLiteCorpus(to root: URL) async throws {
        let sqliteDir = root.appendingPathComponent("sqlite", isDirectory: true)
        try FileManager.default.createDirectory(at: sqliteDir, withIntermediateDirectories: true)
        let dbURL = sqliteDir.appendingPathComponent("threads.sqlite")
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(atPath: dbURL.path + suffix)
        }

        let thread1 = Self.samplePersistedThread1()
        let thread2 = Self.samplePersistedThread2()

        let expected: CorpusSQLiteExpected
        do {
            let store = AgentThreadStore(databaseURL: dbURL)
            try await store.saveThread(thread1)
            try await store.saveThread(thread2)
            try await store.appendSessionEvent(
                threadID: Self.fixedThreadID1,
                epoch: 1,
                seq: 1,
                event: .turnStarted(turnID: "turn-1")
            )
            try await store.appendSessionEvent(
                threadID: Self.fixedThreadID1,
                epoch: 1,
                seq: 2,
                event: .textDelta(turnID: "turn-1", itemID: "a1", delta: "Migrating santtyd to Rust")
            )
            try await store.appendSessionEvent(
                threadID: Self.fixedThreadID1,
                epoch: 1,
                seq: 3,
                event: .turnCompleted(turnID: "turn-1", stopReason: .endTurn, usage: AgentTokenUsage(inputTokens: 120, outputTokens: 45, cachedTokens: 20, costUSD: 0.004))
            )

            let schemaVersion = await store.schemaVersion()
            let allSummaries = await store.listSummaries(workingDirectory: nil, includeAllDirectories: true, query: "")
            let cwdFiltered = await store.listSummaries(workingDirectory: "/workspace/santty", includeAllDirectories: false, query: "")
            let ftsMigration = await store.listSummaries(workingDirectory: nil, includeAllDirectories: true, query: "migration")
            let ftsForked = await store.listSummaries(workingDirectory: nil, includeAllDirectories: true, query: "forked")
            let loaded1Opt = await store.loadThread(id: Self.fixedThreadID1)
            let loaded2Opt = await store.loadThread(id: Self.fixedThreadID2)
            let loaded1 = try XCTUnwrap(loaded1Opt)
            let loaded2 = try XCTUnwrap(loaded2Opt)
            let storedEvents = await store.loadSessionEvents(threadID: Self.fixedThreadID1, epoch: 1, afterSeq: 0)
            let sessionEvents = storedEvents.map {
                AgentSessionEventEnvelope(threadID: Self.fixedThreadID1, epoch: $0.epoch, seq: $0.seq, event: $0.event)
            }
            let readNoTools = try AgentThreadReadFormatter.response(
                for: loaded1,
                request: AgentThreadReadRequest(threadID: Self.fixedThreadID1, includeTools: false)
            )
            let readWithTools = try AgentThreadReadFormatter.response(
                for: loaded1,
                request: AgentThreadReadRequest(threadID: Self.fixedThreadID1, includeTools: true)
            )
            expected = CorpusSQLiteExpected(
                schemaVersion: schemaVersion,
                allSummaries: allSummaries,
                cwdFilteredSummaries: cwdFiltered,
                ftsQueryMigration: ftsMigration,
                ftsQueryForked: ftsForked,
                thread1: loaded1,
                thread2: loaded2,
                thread1ReadNoTools: readNoTools,
                thread1ReadWithTools: readWithTools,
                thread1SessionEvents: sessionEvents
            )
        }

        // Checkpoint WAL and switch to DELETE mode on disk so the committed single-file
        // `threads.sqlite` can be opened cleanly in both read-only mode (without `-shm`) and WAL mode.
        do {
            let db = try SQLiteDatabase(fileURL: dbURL, readOnly: false)
            try db.execute("PRAGMA wal_checkpoint(TRUNCATE);")
            try db.execute("PRAGMA journal_mode = DELETE;")
        }
        try? fm.removeItem(atPath: dbURL.path + "-wal")
        try? fm.removeItem(atPath: dbURL.path + "-shm")
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dbURL.path)

        try Self.writeJSON(expected, to: sqliteDir.appendingPathComponent("expected.json"))
    }

    // MARK: - Offline Replay Fixtures (Pi Tool Diffs + Git Status + ACP/Codex/Pi Transcripts)

    private struct CorpusPiToolDiffCase: Codable {
        let name: String
        let toolName: String
        let args: AgentJSONValue?
        let locations: [String]
        let result: AgentJSONValue?
        let expectedDiffs: [AgentFileDiff]
    }

    private struct CorpusGitStatusFixture: Codable {
        let branch: String
        let initialFiles: [String: String]
        let modifiedStagedFiles: [String: String]
        let modifiedUnstagedFiles: [String: String]
        let untrackedFiles: [String: String]
        let expectedStatus: GitWorkingTreeStatus
    }

    private struct CorpusAdapterTranscript: Codable {
        let adapter: String
        let providerID: String
        let workingDirectory: String
        let promptTurnID: String
        let promptText: String
        /// Each incoming line pushed from the mock CLI in response to client requests.
        let responsesByTrigger: [String: [AgentJSONValue]]
        let expectedEvents: [AgentSessionEvent]
    }

    private func exportReplayFixtures(to root: URL) async throws {
        let replayDir = root.appendingPathComponent("replay", isDirectory: true)
        try FileManager.default.createDirectory(at: replayDir, withIntermediateDirectories: true)

        // 1. Pi tool diff extraction vectors
        let piCases: [CorpusPiToolDiffCase] = [
            {
                let args: AgentJSONValue = .object([
                    "path": .string("README.md"),
                    "edits": .array([
                        .object(["oldText": .string("old-1"), "newText": .string("new-1")]),
                        .object(["oldText": .string("old-2"), "newText": .string("new-2")]),
                    ]),
                ])
                return CorpusPiToolDiffCase(
                    name: "multi_edit",
                    toolName: "edit",
                    args: args,
                    locations: ["README.md"],
                    result: nil,
                    expectedDiffs: PiRPCProtocol.extractToolDiffs(toolName: "edit", args: args, locations: ["README.md"])
                )
            }(),
            {
                let args: AgentJSONValue = .object([
                    "path": .string("src/main.rs"),
                    "oldText": .string("let x = 1;"),
                    "newText": .string("let x = 2;"),
                ])
                let res: AgentJSONValue = .object(["details": .object(["firstChangedLine": .int(42)])])
                return CorpusPiToolDiffCase(
                    name: "single_edit_with_line",
                    toolName: "edit",
                    args: args,
                    locations: ["src/main.rs"],
                    result: res,
                    expectedDiffs: PiRPCProtocol.extractToolDiffs(toolName: "edit", args: args, locations: ["src/main.rs"], result: res)
                )
            }(),
            {
                let args: AgentJSONValue = .object([
                    "path": .string("notes.md"),
                    "content": .string("# Hello\n"),
                ])
                return CorpusPiToolDiffCase(
                    name: "write_new_file",
                    toolName: "write",
                    args: args,
                    locations: ["notes.md"],
                    result: nil,
                    expectedDiffs: PiRPCProtocol.extractToolDiffs(toolName: "write", args: args, locations: ["notes.md"])
                )
            }(),
            {
                let args: AgentJSONValue = .object(["path": .string("README.md")])
                return CorpusPiToolDiffCase(
                    name: "read_produces_no_diffs",
                    toolName: "read",
                    args: args,
                    locations: ["README.md"],
                    result: nil,
                    expectedDiffs: PiRPCProtocol.extractToolDiffs(toolName: "read", args: args, locations: ["README.md"])
                )
            }(),
        ]
        try Self.writeJSON(piCases, to: replayDir.appendingPathComponent("pi_tool_diffs.json"))

        // 2. Deterministic Git status fixture
        let gitRepo = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-corpus-git-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: gitRepo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: gitRepo) }

        let runGit: ([String]) async throws -> Void = { args in
            let res = try await GitProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: args,
                workingDirectory: gitRepo.path,
                environment: ProcessInfo.processInfo.environment
            )
            guard res.exitCode == 0 else {
                throw NSError(domain: "CorpusGit", code: Int(res.exitCode), userInfo: [NSLocalizedDescriptionKey: res.stderrText])
            }
        }
        try await runGit(["init", "-b", "main"])
        try await runGit(["config", "user.name", "Santty Corpus"])
        try await runGit(["config", "user.email", "corpus@santty.dev"])
        try "alpha\nbeta\n".write(to: gitRepo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "one\ntwo\n".write(to: gitRepo.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await runGit(["add", "-A"])
        try await runGit(["commit", "-m", "initial"])

        try "alpha\nbeta\ngamma\n".write(to: gitRepo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await runGit(["add", "a.txt"])
        try "one\nchanged\n".write(to: gitRepo.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "brand new\n".write(to: gitRepo.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)

        let rawGitStatus = try await GitVcsEngine.readStatus(in: gitRepo.path, includeRemotePRLookup: false)
        let normalizedGitStatus = GitWorkingTreeStatus(
            isGitRepository: rawGitStatus.isGitRepository,
            repoRoot: "<REPO_ROOT>",
            branch: rawGitStatus.branch,
            isDetachedHead: rawGitStatus.isDetachedHead,
            isUnbornHead: rawGitStatus.isUnbornHead,
            upstreamRef: rawGitStatus.upstreamRef,
            aheadCount: rawGitStatus.aheadCount,
            behindCount: rawGitStatus.behindCount,
            defaultBranch: rawGitStatus.defaultBranch,
            inProgressOperation: rawGitStatus.inProgressOperation,
            hasMergeConflicts: rawGitStatus.hasMergeConflicts,
            files: rawGitStatus.files,
            hostKind: rawGitStatus.hostKind,
            existingPullRequest: rawGitStatus.existingPullRequest
        )
        let gitFixture = CorpusGitStatusFixture(
            branch: "main",
            initialFiles: ["a.txt": "alpha\nbeta\n", "b.txt": "one\ntwo\n"],
            modifiedStagedFiles: ["a.txt": "alpha\nbeta\ngamma\n"],
            modifiedUnstagedFiles: ["b.txt": "one\nchanged\n"],
            untrackedFiles: ["c.txt": "brand new\n"],
            expectedStatus: normalizedGitStatus
        )
        try Self.writeJSON(gitFixture, to: replayDir.appendingPathComponent("git_status_fixture.json"))

        // 3. Offline Adapter Replay Transcripts (ACP + Codex + Pi) run against live Swift adapters!
        let transcripts = [
            try await recordACPTranscript(),
            try await recordCodexTranscript(),
            try await recordPiTranscript(),
        ]
        try Self.writeJSON(transcripts, to: replayDir.appendingPathComponent("adapter_transcripts.json"))
    }

    // MARK: - Live Swift Adapter Transcript Recorders

    private final class ScriptedLineTransport: AgentLineTransport, @unchecked Sendable {
        let incomingLines: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private let lock = NSLock()
        private var handler: (@Sendable (Data) -> Void)?

        init() {
            let (stream, cont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
            self.incomingLines = stream
            self.continuation = cont
        }

        func setHandler(_ fn: @escaping @Sendable (Data) -> Void) {
            lock.withLock { handler = fn }
        }

        func pushJSON(_ val: AgentJSONValue) {
            if let data = try? JSONEncoder().encode(val) {
                continuation.yield(data)
            }
        }

        func sendLine(_ line: Data) async throws {
            let fn = lock.withLock { handler }
            fn?(line)
        }

        func recentStderr() async -> String { "" }
        func close() async { continuation.finish() }
    }

    private func recordACPTranscript() async throws -> CorpusAdapterTranscript {
        let transport = ScriptedLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }

        var recordedEvents: [AgentSessionEvent] = []
        let collector = Task { () -> [AgentSessionEvent] in
            var list: [AgentSessionEvent] = []
            for await ev in adapter.events {
                list.append(ev)
                if case .turnCompleted = ev { break }
            }
            return list
        }

        let initResult: AgentJSONValue = .object([
            "protocolVersion": .int(1),
            "agentInfo": .object(["name": .string("Antigravity ACP Server"), "version": .string("1.5.22")]),
            "agentCapabilities": .object(["loadSession": .bool(true), "promptCapabilities": .object(["image": .bool(true)])]),
        ])
        let newSessionResult: AgentJSONValue = .object([
            "sessionId": .string("sess-42"),
            "models": .object([
                "currentModelId": .string("gemini-pro"),
                "availableModels": .array([.object(["modelId": .string("gemini-pro"), "name": .string("Gemini Pro")])]),
            ]),
        ])
        let thoughtNotif: AgentJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("session/update"),
            "params": .object([
                "sessionId": .string("sess-42"),
                "update": .object([
                    "sessionUpdate": .string("agent_thought_chunk"),
                    "content": .object(["type": .string("text"), "text": .string("Checking files...")]),
                ]),
            ]),
        ])
        let toolStartNotif: AgentJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("session/update"),
            "params": .object([
                "sessionId": .string("sess-42"),
                "update": .object([
                    "sessionUpdate": .string("tool_call"),
                    "toolCallId": .string("tc-1"),
                    "title": .string("Run cargo test"),
                    "kind": .string("execute"),
                    "status": .string("in_progress"),
                    "rawInput": .object(["command": .string("cargo test")]),
                ]),
            ]),
        ])
        let toolDoneNotif: AgentJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("session/update"),
            "params": .object([
                "sessionId": .string("sess-42"),
                "update": .object([
                    "sessionUpdate": .string("tool_call_update"),
                    "toolCallId": .string("tc-1"),
                    "status": .string("completed"),
                    "content": .array([.object(["type": .string("content"), "content": .object(["type": .string("text"), "text": .string("ok")])])]),
                ]),
            ]),
        ])
        let textChunkNotif: AgentJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("session/update"),
            "params": .object([
                "sessionId": .string("sess-42"),
                "update": .object([
                    "sessionUpdate": .string("agent_message_chunk"),
                    "content": .object(["type": .string("text"), "text": .string("All tests passed.")]),
                ]),
            ]),
        ])
        let promptResult: AgentJSONValue = .object(["stopReason": .string("end_turn")])

        transport.setHandler { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int else { return }
            switch method {
            case "initialize":
                transport?.pushJSON(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(id)), "result": initResult]))
            case "session/new":
                transport?.pushJSON(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(id)), "result": newSessionResult]))
            case "session/prompt":
                transport?.pushJSON(thoughtNotif)
                transport?.pushJSON(toolStartNotif)
                transport?.pushJSON(toolDoneNotif)
                transport?.pushJSON(textChunkNotif)
                transport?.pushJSON(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(id)), "result": promptResult]))
            default:
                break
            }
        }

        _ = try await adapter.startSession(AgentSessionStartRequest(workingDirectory: "/tmp/replay-acp", permissionMode: .ask))
        try await adapter.sendPrompt(AgentPromptRequest(turnID: "turn-acp-1", text: "Run tests"))
        recordedEvents = await collector.value
        await adapter.stop()

        return CorpusAdapterTranscript(
            adapter: "acp",
            providerID: NativeAgentProviderID.antigravity.rawValue,
            workingDirectory: "/tmp/replay-acp",
            promptTurnID: "turn-acp-1",
            promptText: "Run tests",
            responsesByTrigger: [
                "initialize": [.object(["result": initResult])],
                "session/new": [.object(["result": newSessionResult])],
                "session/prompt": [
                    thoughtNotif,
                    toolStartNotif,
                    toolDoneNotif,
                    textChunkNotif,
                    .object(["result": promptResult]),
                ],
            ],
            expectedEvents: recordedEvents
        )
    }

    private func recordCodexTranscript() async throws -> CorpusAdapterTranscript {
        let transport = ScriptedLineTransport()
        let adapter = CodexAppServerAdapter { _ in transport }

        let collector = Task { () -> [AgentSessionEvent] in
            var list: [AgentSessionEvent] = []
            for await ev in adapter.events {
                list.append(ev)
                if case .turnCompleted = ev { break }
            }
            return list
        }

        let initResult: AgentJSONValue = .object(["userAgent": .string("codex-cli/0.172.0")])
        let modelsResult: AgentJSONValue = .object([
            "data": .array([
                .object(["id": .string("gpt-5.4"), "displayName": .string("GPT-5.4"), "isDefault": .bool(true)]),
            ]),
        ])
        let threadResult: AgentJSONValue = .object(["thread": .object(["id": .string("thr_abc")])])
        let turnStartResult: AgentJSONValue = .object(["turn": .object(["id": .string("srv_turn_1")])])
        let reasonDelta: AgentJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("item/reasoning/summaryTextDelta"),
            "params": .object(["threadId": .string("thr_abc"), "turnId": .string("srv_turn_1"), "itemId": .string("rsn_1"), "delta": .string("Inspecting...")]),
        ])
        let msgDelta: AgentJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("item/agentMessage/delta"),
            "params": .object(["threadId": .string("thr_abc"), "turnId": .string("srv_turn_1"), "itemId": .string("msg_1"), "delta": .string("Done.")]),
        ])
        let turnDone: AgentJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("turn/completed"),
            "params": .object(["threadId": .string("thr_abc"), "turn": .object(["id": .string("srv_turn_1"), "status": .string("completed")])]),
        ])

        transport.setHandler { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int else { return }
            switch method {
            case "initialize":
                transport?.pushJSON(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(id)), "result": initResult]))
            case "model/list":
                transport?.pushJSON(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(id)), "result": modelsResult]))
            case "thread/start":
                transport?.pushJSON(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(id)), "result": threadResult]))
            case "skills/list":
                transport?.pushJSON(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(id)), "result": .object(["data": .array([])])]))
            case "turn/start":
                transport?.pushJSON(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(id)), "result": turnStartResult]))
                transport?.pushJSON(reasonDelta)
                transport?.pushJSON(msgDelta)
                transport?.pushJSON(turnDone)
            default:
                break
            }
        }

        _ = try await adapter.startSession(AgentSessionStartRequest(workingDirectory: "/tmp/replay-codex", permissionMode: .ask))
        try await adapter.sendPrompt(AgentPromptRequest(turnID: "turn-codex-1", text: "Check"))
        let recordedEvents = await collector.value
        await adapter.stop()

        return CorpusAdapterTranscript(
            adapter: "codex",
            providerID: NativeAgentProviderID.codex.rawValue,
            workingDirectory: "/tmp/replay-codex",
            promptTurnID: "turn-codex-1",
            promptText: "Check",
            responsesByTrigger: [
                "initialize": [.object(["result": initResult])],
                "model/list": [.object(["result": modelsResult])],
                "thread/start": [.object(["result": threadResult])],
                "skills/list": [.object(["result": .object(["data": .array([])])])],
                "turn/start": [
                    .object(["result": turnStartResult]),
                    reasonDelta,
                    msgDelta,
                    turnDone,
                ],
            ],
            expectedEvents: recordedEvents
        )
    }

    private func recordPiTranscript() async throws -> CorpusAdapterTranscript {
        let transport = ScriptedLineTransport()
        let adapter = PiRPCAdapter { _ in transport }

        let collector = Task { () -> [AgentSessionEvent] in
            var list: [AgentSessionEvent] = []
            for await ev in adapter.events {
                list.append(ev)
                if case .turnCompleted = ev { break }
            }
            return list
        }

        let stateData: AgentJSONValue = .object([
            "sessionId": .string("pi-sess-1"),
            "sessionFile": .string("/tmp/pi-sess-1.jsonl"),
            "model": .object(["provider": .string("anthropic"), "id": .string("claude-sonnet-4-5")]),
        ])
        let modelsData: AgentJSONValue = .object([
            "models": .array([
                .object(["provider": .string("anthropic"), "id": .string("claude-sonnet-4-5"), "name": .string("Claude Sonnet 4.5")]),
            ]),
        ])
        let thinkDelta: AgentJSONValue = .object([
            "type": .string("message_update"),
            "assistantMessageEvent": .object(["type": .string("thinking_delta"), "delta": .string("Reading...")]),
        ])
        let textDelta: AgentJSONValue = .object([
            "type": .string("message_update"),
            "assistantMessageEvent": .object(["type": .string("text_delta"), "delta": .string("Looks good.")]),
        ])
        let agentEnd: AgentJSONValue = .object([
            "type": .string("agent_end"),
            "messages": .array([]),
        ])

        transport.setHandler { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { return }
            let id = obj["id"] as? String ?? ""
            switch type {
            case "get_state":
                transport?.pushJSON(.object(["type": .string("response"), "id": .string(id), "command": .string("get_state"), "success": .bool(true), "data": stateData]))
            case "get_available_models":
                transport?.pushJSON(.object(["type": .string("response"), "id": .string(id), "command": .string("get_available_models"), "success": .bool(true), "data": modelsData]))
            case "get_commands":
                transport?.pushJSON(.object(["type": .string("response"), "id": .string(id), "command": .string("get_commands"), "success": .bool(true), "data": .object(["commands": .array([])])]))
            case "get_session_stats":
                transport?.pushJSON(.object(["type": .string("response"), "id": .string(id), "command": .string("get_session_stats"), "success": .bool(true), "data": .object([:])]))
            case "prompt":
                transport?.pushJSON(.object(["type": .string("response"), "id": .string(id), "command": .string("prompt"), "success": .bool(true), "data": .object([:])]))
                transport?.pushJSON(thinkDelta)
                transport?.pushJSON(textDelta)
                transport?.pushJSON(agentEnd)
            default:
                break
            }
        }

        _ = try await adapter.startSession(AgentSessionStartRequest(workingDirectory: "/tmp/replay-pi", permissionMode: .ask))
        try await adapter.sendPrompt(AgentPromptRequest(turnID: "turn-pi-1", text: "Review"))
        let recordedEvents = await collector.value
        await adapter.stop()

        return CorpusAdapterTranscript(
            adapter: "pi",
            providerID: NativeAgentProviderID.pi.rawValue,
            workingDirectory: "/tmp/replay-pi",
            promptTurnID: "turn-pi-1",
            promptText: "Review",
            responsesByTrigger: [
                "get_state": [.object(["data": stateData])],
                "get_available_models": [.object(["data": modelsData])],
                "get_commands": [.object(["data": .object(["commands": .array([])])])],
                "get_session_stats": [.object(["data": .object([:])])],
                "prompt": [
                    .object(["data": .object([:])]),
                    thinkDelta,
                    textDelta,
                    agentEnd,
                ],
            ],
            expectedEvents: recordedEvents
        )
    }

    // MARK: - Canonical Fixture Builders

    private static func sampleApprovalRequest() -> AgentApprovalRequest {
        AgentApprovalRequest(
            id: "appr-1",
            toolCallID: "tc-1",
            title: "Run cargo test",
            subtitle: "Shell command",
            detail: "cargo test --workspace",
            kind: .execute,
            options: [
                AgentApprovalOption(id: "allow_once", label: "Allow once", kind: .allowOnce),
                AgentApprovalOption(id: "reject_once", label: "Reject", kind: .rejectOnce),
            ],
            diffs: [
                AgentFileDiff(path: "Cargo.toml", oldText: "a", newText: "b", unifiedPatch: "@@ -1 +1 @@\n-a\n+b\n", startLine: 1),
            ],
            expiresAt: fixedDate3
        )
    }

    private static func sampleQuestionRequest() -> AgentQuestionRequest {
        AgentQuestionRequest(
            id: "q-1",
            toolCallID: "tc-2",
            title: "Choose target",
            questions: [
                AgentQuestionItem(
                    id: "item-1",
                    header: "Target",
                    prompt: "Select deployment target",
                    inputKind: .singleSelect,
                    options: [
                        AgentQuestionOption(id: "linux", label: "Linux", description: "Static musl"),
                        AgentQuestionOption(id: "macos", label: "macOS", description: "Universal"),
                    ],
                    allowsOther: true,
                    isSecret: false,
                    isRequired: true,
                    placeholder: "Enter target",
                    defaultValue: "linux"
                ),
            ],
            expiresAt: fixedDate3
        )
    }

    private static func sampleToolCall() -> AgentToolCallSnapshot {
        AgentToolCallSnapshot(
            id: "tc-1",
            title: "Edit Cargo.toml",
            kind: .edit,
            status: .completed,
            locations: ["Cargo.toml"],
            rawInput: .object(["path": .string("Cargo.toml")]),
            outputText: "Updated successfully",
            diffs: [
                AgentFileDiff(
                    path: "Cargo.toml",
                    oldText: "[workspace]\n",
                    newText: "[workspace]\nresolver = \"2\"\n",
                    unifiedPatch: "@@ -1 +1,2 @@\n [workspace]\n+resolver = \"2\"\n",
                    startLine: 1
                ),
            ]
        )
    }

    private static func sampleAllSessionEvents() -> [AgentSessionEvent] {
        let approval = sampleApprovalRequest()
        let question = sampleQuestionRequest()
        let toolCall = sampleToolCall()
        let subWindow = AgentSubscriptionUsage.Window(
            "win-1",
            pool: "default",
            label: "5 hours",
            percent: 42.5,
            minutes: 300,
            reset: fixedDate3,
            model: "gpt-5.4"
        )!
        // Note: AgentSubscriptionUsage.checkedAt defaults to Date(); construct deterministically via JSON round-trip
        let subUsageJSON = """
        {"checkedAt":\(fixedDate1.timeIntervalSinceReferenceDate),"plan":"Pro","windows":[{"id":"win-1","label":"5 hours","minutes":300,"model":"gpt-5.4","pool":"default","resetsAt":\(fixedDate3.timeIntervalSinceReferenceDate),"usedPercent":42.5}]}
        """
        let subUsage = try! JSONDecoder().decode(AgentSubscriptionUsage.self, from: Data(subUsageJSON.utf8))
        _ = subWindow

        return [
            .sessionReady(
                sessionID: "sess-1",
                serverName: "Codex",
                serverVersion: "0.172.0",
                capabilities: NativeAgentCapabilities(
                    supportsResume: true,
                    supportsSessionList: true,
                    supportsImageInput: true,
                    supportsModelSelection: true,
                    supportsPermissionModes: true,
                    supportedPermissionModes: [.ask, .autoEdit, .auto, .fullAccess],
                    supportsSteering: true,
                    supportsSlashCommands: true
                ),
                models: [
                    NativeAgentModelInfo(
                        id: "gpt-5.4",
                        displayName: "GPT-5.4",
                        detail: "Flagship",
                        reasoningOptions: [.init(id: "high", label: "High")],
                        defaultReasoningID: "high"
                    ),
                ],
                selectedModelID: "gpt-5.4",
                selectedReasoningEffort: "high"
            ),
            .commandsUpdated([
                AgentSlashCommand(name: "plan", description: "Plan work", inputHint: "<goal>", kind: .command, insertionText: "/plan "),
                AgentSlashCommand(name: "skill:santty", description: "Santty skill", inputHint: nil, kind: .skill, insertionText: "/skill:santty "),
            ]),
            .modelChanged(modelID: "gpt-5.4", reasoningEffort: "medium"),
            .permissionModeChanged(.autoEdit),
            .subscriptionUsageUpdated(subUsage),
            .subscriptionUsageUpdated(nil),
            .contextUsageUpdated(AgentContextUsage(usedTokens: 12_000, contextWindow: 200_000, costUSD: 0.05)),
            .providerSwitched(
                fromProvider: .codex,
                toProvider: .claudeCode,
                pendingHandoff: .delta(fromProvider: .codex, sinceTurnID: "turn-1")
            ),
            .userTurnSubmitted(
                turnID: "turn-1",
                text: "Build Rust daemon",
                imagePaths: ["/home/zola/.santty/threads/attachments/abc.png"],
                providerID: .codex,
                modelID: "gpt-5.4"
            ),
            .turnStarted(turnID: "turn-1"),
            .textDelta(turnID: "turn-1", itemID: "item-1", delta: "Hello "),
            .thinkingDelta(turnID: "turn-1", itemID: "think-1", delta: "Planning..."),
            .toolCallStarted(turnID: "turn-1", call: toolCall),
            .toolCallUpdated(
                turnID: "turn-1",
                callID: "tc-1",
                title: "Edit Cargo.toml",
                kind: .edit,
                status: .completed,
                locations: ["Cargo.toml"],
                rawInput: .object(["path": .string("Cargo.toml")]),
                outputText: "OK",
                diffs: toolCall.diffs
            ),
            .approvalRequested(approval),
            .approvalAutoApproved(approval, decision: .selected(optionID: "allow_once")),
            .approvalResolved(requestID: "appr-1", decision: .selected(optionID: "allow_once"), timedOut: false),
            .questionRequested(question),
            .questionResolved(
                requestID: "q-1",
                resolution: .answered([AgentQuestionAnswer(questionID: "item-1", selectedOptionIDs: ["linux"], customText: nil, displayValues: ["Linux"])]),
                timedOut: false
            ),
            .planUpdated(turnID: "turn-1", entries: [
                AgentPlanEntry(content: "Write protocol crate", status: .inProgress, priority: "high"),
            ]),
            .turnCompleted(
                turnID: "turn-1",
                stopReason: .endTurn,
                usage: AgentTokenUsage(inputTokens: 100, outputTokens: 50, cachedTokens: 20, costUSD: 0.002)
            ),
            .turnChangesSummaryUpdated(
                turnID: "turn-1",
                summary: AgentTurnChangesSummary(
                    files: [
                        AgentTurnFileChange(
                            path: "Cargo.toml",
                            previousPath: nil,
                            kind: .modified,
                            addedLines: 1,
                            removedLines: 0,
                            isBinary: false,
                            unifiedPatch: "@@ -1 +1,2 @@\n [workspace]\n+resolver = \"2\"\n"
                        ),
                    ],
                    repoRootPath: "/workspace/santty"
                )
            ),
            .notice("Reconnected cleanly"),
            .error(message: "Temporary timeout", recoverable: true),
            .disconnected(reason: "EOF"),
        ]
    }

    private static func sampleThreadAndTimelineEnums() -> CorpusThreadAndTimelineEnums {
        let approval = sampleApprovalRequest()
        let question = sampleQuestionRequest()
        let toolCall = sampleToolCall()
        let qAnswer = AgentQuestionAnswer(questionID: "item-1", selectedOptionIDs: ["linux"], customText: nil, displayValues: ["Linux"])

        return CorpusThreadAndTimelineEnums(
            connectionStates: [
                .idle,
                .connecting,
                .ready(sessionID: "sess-1"),
                .failed("process exited"),
                .closed,
            ],
            turnStatuses: [
                .running,
                .waitingApproval,
                .completed(.endTurn),
                .completed(.cancelled),
                .failed("timeout"),
            ],
            timelineItems: [
                .assistantText(id: "a1", text: "Done", isStreaming: false),
                .thinking(id: "th1", text: "Reasoning", isStreaming: false, startedAt: fixedDate1, durationSeconds: 2.5),
                .toolCall(toolCall),
                .approval(request: approval, resolution: .selected(optionID: "allow_once")),
                .approval(request: approval, resolution: nil),
                .question(request: question, resolution: .answered([qAnswer])),
                .question(request: question, resolution: nil),
                .plan(id: "p1", entries: [AgentPlanEntry(content: "Step 1", status: .completed, priority: "high")]),
                .handoff(id: "h1", fromProvider: .codex, toProvider: .claudeCode),
                .notice(id: "n1", text: "Note"),
                .error(id: "e1", text: "Oops"),
            ],
            persistedTimelineItems: [
                .assistantText(id: "a1", text: "Done"),
                .thinking(id: "th1", text: "Reasoning", durationSeconds: 2.5),
                .toolCall(PersistedToolCall(from: toolCall)),
                .resolvedApproval(id: "appr-1", title: "Run cargo test", outcomeLabel: "Allow once"),
                .resolvedQuestion(request: question, resolution: .answered([qAnswer])),
                .plan(id: "p1", entries: [PersistedPlanEntry(from: AgentPlanEntry(content: "Step 1", status: .completed, priority: "high"))]),
                .handoff(id: "h1", fromProvider: .codex, toProvider: .claudeCode),
                .notice(id: "n1", text: "Note"),
                .error(id: "e1", text: "Oops"),
            ],
            persistedTurnStatuses: [
                .completed(.endTurn),
                .completed(.maxTokens),
                .failed("crash"),
            ],
            approvalDecisions: [
                .selected(optionID: "allow_once"),
                .cancelled,
            ],
            questionResolutions: [
                .answered([qAnswer]),
                .cancelled,
            ],
            pendingHandoffs: [
                .full(fromProvider: .codex),
                .full(fromProvider: nil),
                .delta(fromProvider: .codex, sinceTurnID: "turn-1"),
            ],
            notableTransitions: [
                .waitingApproval(request: approval),
                .waitingQuestion(request: question),
                .turnCompleted(turnID: "turn-1", stopReason: .endTurn),
                .turnFailed(turnID: "turn-1", message: "failed"),
            ],
            layoutNodes: [
                .panel(fixedPaneID1),
                .split(
                    axis: .horizontal,
                    children: [
                        .panel(fixedPaneID1),
                        .split(axis: .vertical, children: [.panel(fixedPaneID2), .panel(fixedPaneID3)], fractions: [0.5, 0.5]),
                    ],
                    fractions: [0.6, 0.4]
                ),
            ],
            jsonValues: [
                .null,
                .bool(true),
                .int(42),
                .double(3.5),
                .string("hello"),
                .array([.int(1), .string("two")]),
                .object(["k": .bool(false)]),
            ]
        )
    }

    private static func samplePersistedThread1() -> PersistedAgentThread {
        let summary = AgentThreadSummary(
            id: fixedThreadID1,
            title: "Rust Migration Thread",
            workingDirectory: "/workspace/santty",
            activeProviderID: .codex,
            activeModelID: "gpt-5.4",
            activeReasoningEffort: "high",
            turnCount: 1,
            lastPreview: "Implemented Rust protocol corpus and SQLite v5 compatibility.",
            createdAt: fixedDate1,
            updatedAt: fixedDate2,
            isPinned: true,
            isArchived: false
        )
        let turn1 = AgentTurn(
            id: "turn-1",
            providerID: .codex,
            modelID: "gpt-5.4",
            userText: "Plan the santtyd Rust migration with zero manual verification",
            userImages: ["abc123.png"],
            status: .completed(.endTurn),
            items: [
                .thinking(id: "th1", text: "Designing four-layer verification", isStreaming: false, startedAt: fixedDate1, durationSeconds: 1.5),
                .toolCall(sampleToolCall()),
                .approval(request: sampleApprovalRequest(), resolution: .selected(optionID: "allow_once")),
                .question(
                    request: sampleQuestionRequest(),
                    resolution: .answered([AgentQuestionAnswer(questionID: "item-1", selectedOptionIDs: ["linux"], displayValues: ["Linux"])])
                ),
                .plan(id: "p1", entries: [AgentPlanEntry(content: "Export corpus", status: .completed, priority: "high")]),
                .handoff(id: "h1", fromProvider: .codex, toProvider: .claudeCode),
                .notice(id: "n1", text: "Corpus verified"),
                .assistantText(id: "a1", text: "Implemented Rust protocol corpus and SQLite v5 compatibility.", isStreaming: false),
            ],
            usage: AgentTokenUsage(inputTokens: 120, outputTokens: 45, cachedTokens: 20, costUSD: 0.004),
            changesSummary: AgentTurnChangesSummary(
                files: [
                    AgentTurnFileChange(
                        path: "Cargo.toml",
                        kind: .modified,
                        addedLines: 1,
                        removedLines: 0,
                        unifiedPatch: "@@ -1 +1,2 @@\n [workspace]\n+resolver = \"2\"\n"
                    ),
                ],
                repoRootPath: "/workspace/santty"
            ),
            startedAt: fixedDate1,
            finishedAt: fixedDate2
        )
        return PersistedAgentThread(
            summary: summary,
            providerBindings: [
                "codex": ProviderSessionBinding(
                    providerID: .codex,
                    nativeSessionID: "codex-sess-1",
                    lastSyncedTurnID: "turn-1",
                    updatedAt: fixedDate2
                ),
            ],
            turns: [PersistedAgentTurn(from: turn1)],
            forkOrigin: nil
        )
    }

    private static func samplePersistedThread2() -> PersistedAgentThread {
        let summary = AgentThreadSummary(
            id: fixedThreadID2,
            title: "Forked Linux Experiment",
            workingDirectory: "/workspace/other",
            activeProviderID: .claudeCode,
            activeModelID: "claude-sonnet-4-6",
            activeReasoningEffort: nil,
            turnCount: 1,
            lastPreview: "Forked branch ready for mDNS testing.",
            createdAt: fixedDate2,
            updatedAt: fixedDate3,
            isPinned: false,
            isArchived: false
        )
        let turn1 = AgentTurn(
            id: "turn-fork-1",
            providerID: .claudeCode,
            modelID: "claude-sonnet-4-6",
            userText: "Try pure Rust mdns-sd discovery",
            status: .completed(.endTurn),
            items: [
                .assistantText(id: "a2", text: "Forked branch ready for mDNS testing.", isStreaming: false),
            ],
            startedAt: fixedDate2,
            finishedAt: fixedDate3
        )
        return PersistedAgentThread(
            summary: summary,
            providerBindings: [:],
            turns: [PersistedAgentTurn(from: turn1)],
            forkOrigin: AgentThreadForkOrigin(
                threadID: fixedThreadID1,
                turnID: "turn-1",
                title: "Rust Migration Thread",
                turnNumber: 1
            )
        )
    }

    private static func sampleCoreState() -> AgentThreadCoreState {
        var state = AgentThreadCoreState(
            threadID: fixedThreadID1,
            providerID: .codex,
            workingDirectory: "/workspace/santty",
            permissionMode: .autoEdit
        )
        state.restore(from: samplePersistedThread1())
        state.connectionState = .ready(sessionID: "codex-sess-1")
        state.sessionID = "codex-sess-1"
        state.serverName = "Codex"
        state.serverVersion = "0.172.0"
        state.revision = 5
        return state
    }

    private static func sampleWorkspaceSnapshot() -> MobileWorkspaceSnapshot {
        MobileWorkspaceSnapshot(
            available: true,
            revision: 1,
            updatedAtMs: 1_760_000_000_000,
            selectedWorkspaceID: fixedWorkspaceID,
            workspaces: [
                MobileWorkspaceItem(
                    id: fixedWorkspaceID,
                    name: "Main Dev",
                    kind: .herdr,
                    isSidebar: false,
                    remoteCoreID: nil,
                    remoteCoreName: nil,
                    selectedTabID: fixedTabID1,
                    tabs: [
                        MobileWorkspaceTab(
                            id: fixedTabID1,
                            title: "Backend",
                            focusedPaneID: fixedPaneID1,
                            panes: [
                                MobileWorkspacePane(
                                    id: fixedPaneID1,
                                    kind: .herdrTerminal,
                                    name: "API Shell",
                                    title: "zsh",
                                    cwd: "/workspace/santty",
                                    herdr: MobileWorkspaceHerdrBinding(coreID: "core-local-1", address: "t1", remote: false, viewerOnly: false)
                                ),
                                MobileWorkspacePane(
                                    id: fixedPaneID2,
                                    kind: .agentSession,
                                    title: "Codex",
                                    cwd: "/workspace/santty",
                                    agentSession: MobileWorkspaceAgentSession(
                                        providerID: "codex",
                                        threadID: fixedThreadID1,
                                        modelID: "gpt-5.4",
                                        reasoningEffort: "high",
                                        permissionMode: "autoEdit"
                                    )
                                ),
                            ],
                            layout: .split(axis: .horizontal, children: [.panel(fixedPaneID1), .panel(fixedPaneID2)], fractions: [0.5, 0.5])
                        ),
                    ]
                ),
            ]
        )
    }
}
