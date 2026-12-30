import Foundation
import XCTest
@testable import SanttyAgentClient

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

    func testAttachmentDigestUsesLowercaseSHA256Prefix() {
        XCTAssertEqual(PlatformSHA256.prefixHex(for: Data("hello world".utf8), byteCount: 16),
                       "b94d27b9934d3e08a52e52d7da7dabfa")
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

    func testSubscribeKeepsOnlyEarlyNotificationsBeyondReplay() async throws {
        let id = UUID()
        let hello = SanttyDaemonRPCResponse(id: 1, result: try SanttyDaemonWireCodec.encodeValue(AgentDaemonInfo(daemonID: "test", protocolVersion: SanttyDaemonVersion.protocolVersion, binaryVersion: SanttyDaemonVersion.binaryVersion, pid: 1, socketPath: "", isInProcess: false, activeSessionCount: 0, runningTurnCount: 0, isDraining: false)))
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

    func testHermesReconnectUsesConfirmedModelAfterAcceptedRPC() async throws {
        let id = UUID()
        let hello = AgentDaemonInfo(daemonID: "test", protocolVersion: SanttyDaemonVersion.protocolVersion,
            binaryVersion: SanttyDaemonVersion.binaryVersion, pid: 1, socketPath: "", isInProcess: false,
            activeSessionCount: 0, runningTurnCount: 0, isDraining: false)
        var state = AgentThreadCoreState(threadID: id, providerID: .hermes, workingDirectory: "/tmp")
        state.sessionID = "native"
        state.selectedModelID = "original"
        let ensured = AgentSessionEnsureResponse(threadID: id, epoch: 1, latestSeq: 1, snapshot: state)
        let payload = AgentSessionSubscribePayload(threadID: id, epoch: 1, latestSeq: 1, snapshot: nil, replayedEvents: [])
        func line(_ value: some Encodable) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        for confirmed in [false, true] {
            let output = tempDir.appendingPathComponent("reconnect-\(confirmed)")
            let notification = SanttyDaemonRPCNotification(method: SanttyDaemonMethod.notifySessionEvent,
                params: try SanttyDaemonWireCodec.encodeValue(AgentSessionEventEnvelope(
                    threadID: id, epoch: 1, seq: 2, event: .modelChanged(modelID: "accepted", reasoningEffort: nil))))
            // First process drops the transport after the acknowledgement. The next reports a swept session.
            let client = SanttyDaemonClient(transport: .customStdio(executablePath: "/bin/sh", arguments: [
                "-c", """
                if [ ! -f "$1.started" ]; then
                    : > "$1.started"
                    read -r request && printf '%s\\n' "$2"
                    read -r request && printf '%s\\n' "$3"
                    read -r request && printf '%s\\n' "$4"
                    read -r request && printf '%s\\n' "$5" '{"jsonrpc":"2.0","id":4,"result":{"ok":true}}'
                    sleep 0.1
                else
                    read -r request && printf '%s\\n' "$6"
                    read -r request && printf '%s\\n' "$7"
                    read -r request && printf '%s\\n' "$request" > "$1"
                    read -r request
                fi
                """, "fixture", output.path, try line(SanttyDaemonRPCSuccess(id: 1, result: hello)),
                try line(SanttyDaemonRPCSuccess(id: 2, result: ensured)),
                try line(SanttyDaemonRPCSuccess(id: 3, result: payload)), confirmed ? try line(notification) : "",
                try line(SanttyDaemonRPCSuccess(id: 5, result: hello)),
                try line(SanttyDaemonRPCResponse(id: 6, error: .init(message: "closed", kind: "closed")))
            ]))
            defer { Task { await client.disconnect() } }
            _ = try await client.ensureSession(.init(threadID: id, launchSpec: try XCTUnwrap(.builtIn(for: .hermes)),
                                                     workingDirectory: "/tmp", modelID: "unapproved"))
            let sub = try await client.subscribeSession(threadID: id, epoch: 1, afterSeq: 1)
            try await client.setModel(threadID: id, modelID: "requested", reasoningEffort: nil)
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: output.path) {
                try await Task.sleep(for: .milliseconds(40))
            }
            await client.disconnect()
            struct Reconnect: Decodable { let params: AgentSessionEnsureRequest }
            let request = try JSONDecoder().decode(Reconnect.self, from: Data(contentsOf: output)).params
            XCTAssertEqual(request.modelID, confirmed ? "accepted" : "original")
            XCTAssertEqual(request.resumeSessionID, "native")
            withExtendedLifetime(sub) {}
        }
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

    @MainActor
    func testHermesStartupAndBetweenTurnApprovalDoNotChangeHistory() throws {
        let spec = try XCTUnwrap(AgentProviderLaunchSpec.builtIn(for: .hermes))
        XCTAssertEqual(spec.providerID.rawValue, "hermes")
        XCTAssertEqual(spec.executableName, "hermes-acp")
        XCTAssertEqual(spec.defaultArguments, [])
        XCTAssertEqual(spec.protocolKind, .acp)
        var state = AgentThreadCoreState(providerID: .codex, workingDirectory: "/tmp", permissionMode: .fullAccess)
        XCTAssertTrue(state.prepareProviderSwitch(to: .hermes))
        XCTAssertEqual(state.permissionMode, .ask)
        XCTAssertEqual(state.availablePermissionModes, NativeAgentPermissionMode.allCases)
        XCTAssertEqual(AgentSessionSwitchProviderRequest(threadID: state.threadID, launchSpec: spec,
                                                         permissionMode: .fullAccess).permissionMode, .fullAccess)
        state.apply(.sessionReady(sessionID: "original", serverName: "hermes-agent", serverVersion: nil,
                                  capabilities: .init(supportsResume: true, supportsPermissionModes: true,
                                                      supportedPermissionModes: [.ask, .autoEdit, .fullAccess]),
                                  models: [.init(id: "new"), .init(id: "old")],
                                  selectedModelID: "old", selectedReasoningEffort: nil))
        XCTAssertEqual(state.availablePermissionModes, NativeAgentPermissionMode.allCases)
        XCTAssertTrue(state.updatePermissionMode(.fullAccess))
        XCTAssertTrue(state.updatePermissionMode(.autoEdit))
        var change = HermesModelChange()
        let request = AgentApprovalRequest(id: "1", toolCallID: nil, title: "Switch?", detail: nil, kind: .other,
            options: [.init(id: "allow_session", label: "Session", kind: .allowAlways),
                      .init(id: "allow_always", label: "Always", kind: .allowAlways),
                      .init(id: "reject", label: "Deny", kind: .rejectOnce)])
        for round in 0...1 {
            if round == 1 {
                state.beginUserTurn(turnID: "t", text: "hello")
                state.apply(.turnCompleted(turnID: "t", stopReason: .endTurn, usage: nil))
            }
            let before = state.turns
            state.apply(.approvalRequested(request))
            XCTAssertFalse(state.isBusy)
            XCTAssertTrue(change.blocksActions(in: state))
            XCTAssertEqual(state.pendingApprovals.first?.options.map(\.id), ["allow_session", "allow_always", "reject"])
            let denial = AgentSessionEvent.approvalResolved(requestID: "1", decision: .selected(optionID: "reject"))
            change.receive(denial, before: state)
            state.apply(denial)
            change.receive(.notice("Denied"), before: state)
            state.apply(.notice("Denied"))
            XCTAssertEqual(change.notice, "Denied")
            XCTAssertFalse(change.blocksActions(in: state))
            XCTAssertEqual(state.selectedModelID, "old")
            XCTAssertEqual(state.turns, before)
        }
        let persisted = state.snapshotForPersistence()
        state.restore(from: persisted)
        XCTAssertEqual(state.resumableNativeSessionID(for: .hermes), "original")
        state.apply(.approvalRequested(request))
        state.apply(.disconnected(reason: "Timed out"))
        XCTAssertFalse(state.hasPendingInteraction)
        XCTAssertEqual(state.providerBindings[.hermes]?.nativeSessionID, "original")
        XCTAssertEqual(state.turns.count, 1)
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
        let server = try await TestDaemon(
            home: tempDir, socket: socketPath, data: store.baseDirectory
        )
        defer { server.stop() }

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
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
        let santtydPath = try TestDaemon.resolveDaemonBinary()

        let socketPath = tempDir.appendingPathComponent("bridge.sock").path
        let storeDir = tempDir.appendingPathComponent("bridge-store", isDirectory: true)
        let store = AgentThreadStore(baseDirectory: storeDir)
        let server = try await TestDaemon(
            home: tempDir, socket: socketPath, data: store.baseDirectory
        )
        defer { server.stop() }

        // Connect using `.customStdio` running `santtyd --connect --socket <socketPath>` (same wire path as SSH!).
        let client = SanttyDaemonClient(transport: .customStdio(
            executablePath: santtydPath,
            arguments: ["--connect", "--socket", socketPath, "--data-dir", storeDir.path],
            displayName: "local-bridge-test"
        ))
        defer { Task { await client.disconnect() } }

        let info = try await client.daemonInfo()
        XCTAssertEqual(info.protocolVersion, SanttyDaemonVersion.protocolVersion)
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
        let fakeAdapters = tempDir.appendingPathComponent("adapters", isDirectory: true)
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

        let socketPath = tempDir.appendingPathComponent("providers.sock").path
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("providers-store", isDirectory: true))
        let server = try await TestDaemon(
            home: tempDir, socket: socketPath, data: store.baseDirectory, environment: ["PATH": fakeBin.path]
        )
        defer { server.stop() }

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await client.disconnect() } }
        let probed = try await client.listAvailableProviders()
        let codexEntry = try XCTUnwrap(probed.first(where: { $0.providerID == .codex }))
        XCTAssertTrue(codexEntry.installed)
        XCTAssertEqual(codexEntry.resolvedExecutablePath, fakeCodex.path)
        XCTAssertFalse(codexEntry.isManagedAdapter)

        let agyEntry = try XCTUnwrap(probed.first(where: { $0.providerID == .antigravity }))
        XCTAssertFalse(agyEntry.installed)
        XCTAssertNil(agyEntry.resolvedExecutablePath)

        XCTAssertEqual(probed.filter { $0.providerID == .opencode }.count, 1)
        XCTAssertEqual(probed.first { $0.providerID == .claudeCode }?.executableName, "claude-agent-acp")
        XCTAssertFalse(probed.contains { $0.providerID.rawValue == "freehand" })
        let opencodeEntry = try XCTUnwrap(probed.first(where: { $0.providerID == .opencode }))
        XCTAssertTrue(opencodeEntry.installed)
        XCTAssertTrue(opencodeEntry.isManagedAdapter)
        XCTAssertEqual(opencodeEntry.displayName, "OpenCode")
        XCTAssertEqual(opencodeEntry.defaultArguments, ["acp"])
    }

    func testDaemonCLIMaintenanceCommandsStartStatusRestartUpdateStop() async throws {
        let builtSanttyd = try TestDaemon.resolveDaemonBinary()

        // Work with a private copy of `santtyd` so `update --from` can atomically replace it safely.
        let binDir = tempDir.appendingPathComponent("managed-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let managedBin = binDir.appendingPathComponent("santtyd").path
        try FileManager.default.copyItem(atPath: builtSanttyd, toPath: managedBin)

        let socketPath = tempDir.appendingPathComponent("maint.sock").path
        let dataDir = tempDir.appendingPathComponent("maint-data", isDirectory: true).path

        func run(_ arguments: [String]) throws -> Int32 {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: managedBin)
            proc.environment = ProcessInfo.processInfo.environment.merging([
                "SANTTY_HOME": tempDir.path, "HOME": tempDir.path,
            ]) { _, new in new }
            proc.arguments = arguments + ["--socket", socketPath, "--data-dir", dataDir]
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        }
        defer { _ = try? run(["stop", "--force"]) }

        // 1. Stopped status exits 1.
        let initialStatus = try run(["status"])
        XCTAssertEqual(initialStatus, 1)

        // 2. Start detached daemon and inspect PID.
        let startCode = try run(["start"])
        XCTAssertEqual(startCode, 0)

        let runningStatus = try run(["status", "--json"])
        XCTAssertEqual(runningStatus, 0)

        let probe1 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let info1 = try await probe1.daemonInfo()
        await probe1.disconnect()
        XCTAssertGreaterThan(info1.pid, 0)

        // 3. Restart switches to a fresh PID.
        let restartCode = try run(["restart"])
        XCTAssertEqual(restartCode, 0)

        let probe2 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let info2 = try await probe2.daemonInfo()
        await probe2.disconnect()
        XCTAssertNotEqual(info2.pid, info1.pid)

        // 4. Reject invalid update binary without disturbing the running daemon.
        let bogusBinary = tempDir.appendingPathComponent("not-santtyd").path
        try Data("#!/bin/sh\necho bogus\n".utf8).write(to: URL(fileURLWithPath: bogusBinary))
        let badUpdateCode = try run(["update", "--from", bogusBinary])
        XCTAssertEqual(badUpdateCode, 1)

        let probeAfterBad = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let infoAfterBad = try await probeAfterBad.daemonInfo()
        await probeAfterBad.disconnect()
        XCTAssertEqual(infoAfterBad.pid, info2.pid, "Failed update must not disturb running daemon")

        // 5. Valid `update --from` atomically replaces the binary and restarts the running daemon.
        let replacementSource = tempDir.appendingPathComponent("santtyd-new").path
        try FileManager.default.copyItem(atPath: builtSanttyd, toPath: replacementSource)
        let updateCode = try run(["update", "--from", replacementSource])
        XCTAssertEqual(updateCode, 0)

        let probe3 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let info3 = try await probe3.daemonInfo()
        await probe3.disconnect()
        XCTAssertNotEqual(info3.pid, info2.pid, "Successful update should restart running daemon")

        // 6. `stop --drain` drains cleanly and leaves status = 1.
        let stopCode = try run(["stop", "--drain"])
        XCTAssertEqual(stopCode, 0)

        let finalStatus = try run(["status"])
        XCTAssertEqual(finalStatus, 1)
    }

    func testReadWorkspaceFileRPCRoundTrip() async throws {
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
        let server = try await TestDaemon(
            home: tempDir, socket: socketPath, data: store.baseDirectory
        )
        defer { server.stop() }

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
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

        let prefix = String(repeating: "a", count: 1023)
        try Data((prefix + "界").utf8).write(to: bigFile)
        let split = try await client.readWorkspaceFile(workingDirectory: repoDir.path, path: " big.txt ", maxBytes: 1)
        XCTAssertEqual(split?.content, prefix)
        XCTAssertEqual(split?.truncated, true)

        let missing = try await client.readWorkspaceFile(workingDirectory: repoDir.path, path: "does-not-exist.swift")
        XCTAssertNil(missing)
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
