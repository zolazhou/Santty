import AppKit
import Foundation
import XCTest
@testable import Santty

private actor ControlledIntegrationAdapter: AgentProviderAdapter {
    nonisolated let providerID: NativeAgentProviderID
    nonisolated let events: AsyncStream<AgentSessionEvent>
    private let continuation: AsyncStream<AgentSessionEvent>.Continuation

    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cancelCount = 0
    private(set) var promptCount = 0
    private var turnWaiters: [String: CheckedContinuation<Void, Error>] = [:]
    private var approvalWaiters: [String: CheckedContinuation<AgentApprovalDecision, Never>] = [:]

    init(providerID: NativeAgentProviderID = .codex) {
        self.providerID = providerID
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = continuation
    }

    func emit(_ event: AgentSessionEvent) {
        continuation.yield(event)
    }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        startCount += 1
        let result = AgentSessionStartResult(
            sessionID: request.resumeSessionID ?? "int-session-\(startCount)",
            serverName: "IntegrationMock",
            serverVersion: "1.0",
            capabilities: NativeAgentCapabilities(
                supportsResume: true,
                supportsModelSelection: true,
                supportsPermissionModes: true,
                supportedPermissionModes: NativeAgentPermissionMode.allCases
            ),
            models: [NativeAgentModelInfo(id: "m1", displayName: "Model 1")],
            selectedModelID: request.modelID ?? "m1",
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
        promptCount += 1
        continuation.yield(.turnStarted(turnID: request.turnID))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            turnWaiters[request.turnID] = cont
        }
    }

    func requestApproval(_ request: AgentApprovalRequest) async -> AgentApprovalDecision {
        continuation.yield(.approvalRequested(request))
        return await withCheckedContinuation { cont in
            approvalWaiters[request.id] = cont
        }
    }

    func finishTurn(_ turnID: String) {
        continuation.yield(.turnCompleted(turnID: turnID, stopReason: .endTurn, usage: nil))
        if let waiter = turnWaiters.removeValue(forKey: turnID) {
            waiter.resume()
        }
    }

    func refreshSubscriptionUsage() async {
        let usage = AgentSubscriptionUsage.codex(.object([
            "rateLimits": .object(["primary": .object(["usedPercent": .int(42)])]),
        ]))
        continuation.yield(.subscriptionUsageUpdated(usage))
    }

    func cancelTurn() async throws {
        cancelCount += 1
        for (tid, waiter) in turnWaiters {
            continuation.yield(.turnCompleted(turnID: tid, stopReason: .cancelled, usage: nil))
            waiter.resume()
        }
        turnWaiters.removeAll()
    }

    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {
        continuation.yield(.approvalResolved(requestID: requestID, decision: decision))
        if let waiter = approvalWaiters.removeValue(forKey: requestID) {
            waiter.resume(returning: decision)
        }
    }

    func setModel(_ modelID: String, reasoningEffort: String?) async throws {
        if providerID == .hermes {
            continuation.yield(.approvalRequested(.init(
                id: modelID, toolCallID: nil, title: "Switch model?", detail: nil, kind: .other,
                options: [.init(id: "allow_session", label: "Session", kind: .allowAlways),
                          .init(id: "allow_always", label: "Always", kind: .allowAlways),
                          .init(id: "reject", label: "Reject", kind: .rejectOnce)]
            )))
            return
        }
        continuation.yield(.modelChanged(modelID: modelID, reasoningEffort: reasoningEffort))
    }

    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {}

    func stop() async {
        stopCount += 1
        for (_, waiter) in turnWaiters {
            waiter.resume(throwing: CancellationError())
        }
        turnWaiters.removeAll()
        continuation.finish()
    }
}

@MainActor
final class SanttyDaemonIntegrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = URL(fileURLWithPath: "/tmp/santty-int-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testHermesModelAcknowledgementDoesNotCommitOrReopenTurn() async throws {
        let suite = "Hermes.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = NativeAgentSettingsStore(defaults: defaults)
        let adapter = ControlledIntegrationAdapter(providerID: .hermes)
        let store = AgentThreadStore(baseDirectory: tempDir)
        var existing = AgentThreadCoreState(providerID: .hermes, workingDirectory: tempDir.path)
        existing.turns = [AgentTurn(id: "one", providerID: .hermes, userText: "hello", status: .completed(.endTurn))]
        try await store.saveThread(existing.snapshotForPersistence())
        let client = MockAgentService(threadStore: store, adapterFactory: { _ in adapter })
        let pane = AgentSessionPaneController(providerID: .hermes, workingDirectory: tempDir.path,
                                              threadID: existing.threadID, settingsStore: settings, sessionService: client)
        let view = try XCTUnwrap(pane.hostView as? AgentSessionHostView)
        pane.startIfNeeded()
        for _ in 0..<100 where pane.state.selectedModelID != "m1" { try await Task.sleep(for: .milliseconds(20)) }
        let turns = pane.state.turns
        XCTAssertEqual(turns.count, 1)
        pane.selectModel("denied", reasoningEffort: nil)
        for _ in 0..<100 where pane.state.pendingApprovals.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(view.composerView.isShowingEmbeddedApproval)
        XCTAssertEqual(pane.restorationSnapshot.modelID, "m1")
        XCTAssertEqual(settings.lastUsedModelSelection(for: .hermes)?.modelID, "m1")
        pane.cancelActiveTurn()
        pane.sendUserMessage("blocked")
        view.approvalPanelView.skip()
        for _ in 0..<100 where pane.hasActiveTurn { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(view.headerView.displayedLeadingText, "Model change declined.")
        XCTAssertEqual(pane.state.turns, turns)
        XCTAssertEqual(pane.state.selectedModelID, "m1")
        let cancelCount = await adapter.cancelCount
        XCTAssertEqual(cancelCount, 0)
        pane.selectModel("accepted", reasoningEffort: nil)
        for _ in 0..<100 where pane.state.pendingApprovals.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        pane.respondToApproval(requestID: "accepted", decision: .selected(optionID: "allow_session"))
        for _ in 0..<100 where !pane.state.pendingApprovals.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(pane.hasActiveTurn)
        await adapter.emit(.modelChanged(modelID: "accepted", reasoningEffort: nil))
        for _ in 0..<100 where pane.hasActiveTurn { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(settings.lastUsedModelSelection(for: .hermes)?.modelID, "accepted")
        XCTAssertEqual(pane.restorationSnapshot.modelID, "accepted")
        XCTAssertEqual(pane.state.turns, turns)
        await client.stopSession(threadID: existing.threadID)
    }

    func testSubscriptionRefreshReachesLiveViewersWithoutPersistingQuota() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir)
        let client = MockAgentService(threadStore: store, adapterFactory: { _ in ControlledIntegrationAdapter() })
        let id = UUID()
        let request = AgentSessionEnsureRequest(threadID: id, launchSpec: try XCTUnwrap(.builtIn(for: .codex)),
                                                workingDirectory: tempDir.path)
        let initial = try await client.ensureSession(request)
        let sub = try await client.subscribeSession(threadID: id, epoch: initial.epoch, afterSeq: initial.latestSeq)
        let received = expectation(description: "subscription usage forwarded")
        let reader = Task {
            for await envelope in sub.events {
                if case let .subscriptionUsageUpdated(usage) = envelope.event {
                    XCTAssertEqual(usage?.windows.first?.usedPercent, 42)
                    received.fulfill()
                    break
                }
            }
        }
        defer { reader.cancel() }
        try await client.refreshSubscriptionUsage(threadID: id)
        await fulfillment(of: [received], timeout: 3)
        let live = try await client.ensureSession(request)
        XCTAssertEqual(live.snapshot.subscriptionUsage?.windows.first?.usedPercent, 42)
        let stored = await store.loadSessionEvents(threadID: id, epoch: initial.epoch, afterSeq: 0)
        XCTAssertFalse(stored.contains { if case .subscriptionUsageUpdated = $0.event { return true }; return false })
        await sub.unsubscribe()
    }

    func testForkWhileParentRunsOpensOneIndependentPane() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir)
        let adapter = ControlledIntegrationAdapter()
        var history = AgentThreadCoreState(providerID: .codex, workingDirectory: tempDir.path)
        history.turns = [AgentTurn(id: "one", userText: "first", status: .completed(.endTurn))]
        try await store.saveThread(history.snapshotForPersistence())
        let id = history.threadID
        let client = MockAgentService(threadStore: store, adapterFactory: { spec in
            spec.extraEnvironment["SANTTY_THREAD_ID"] == id.uuidString ? adapter : ControlledIntegrationAdapter()
        })
        let workspace = WorkspaceViewController()
        workspace.herdrCoreClient = HerdrCoreClient()
        workspace.nativeAgentSessionServiceForTesting = client
        workspace.debugLoadForTesting()
        workspace.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        workspace.openAgentSession(summary: history.snapshotForPersistence().summary)
        let parent = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        parent.startIfNeeded()
        for _ in 0..<80 {
            if case .ready = parent.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        parent.sendUserMessage("keep running")
        for _ in 0..<80 {
            if await adapter.promptCount == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let activeID = try XCTUnwrap(parent.state.turns.last?.id)
        do {
            _ = try await client.forkThread(threadID: id, throughTurnID: activeID)
            XCTFail("An active turn cannot be forked")
        } catch {}
        parent.forkThread(throughTurnID: "one")
        parent.forkThread(throughTurnID: "one")
        for _ in 0..<80 {
            if workspace.debugFocusedAgentSessionPaneController?.id != parent.id { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let child = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        XCTAssertNotEqual(parent.id, child.id)
        XCTAssertTrue(parent.hasActiveTurn)
        await adapter.finishTurn(activeID)
        child.startIfNeeded()
        for _ in 0..<80 {
            if case .ready = child.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(child.state.turns.map(\.id), ["one"])
        XCTAssertEqual(child.state.core.forkOrigin?.threadID, id)
        let summaries = await store.listSummaries()
        XCTAssertEqual(summaries.count, 2)
        let timeline = try XCTUnwrap((child.hostView as? AgentSessionHostView)?.timelineView)
        for _ in 0..<80 {
            if timeline.originAvailable { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(timeline.originAvailable)
        timeline.onOpenOrigin?()
        XCTAssertEqual(workspace.debugFocusedAgentSessionPaneController?.id, parent.id)
        try await child.closeHandle.finish(.detach)
        try await parent.closeHandle.finish(.detach)
    }

    func testReopeningLiveThreadDoesNotDisplayStaleSavedTurns() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir)
        let adapter = ControlledIntegrationAdapter()
        let service = MockAgentService(threadStore: store, adapterFactory: { _ in adapter })
        let id = UUID()
        _ = try await service.ensureSession(AgentSessionEnsureRequest(
            threadID: id, launchSpec: try XCTUnwrap(.builtIn(for: .codex)), workingDirectory: tempDir.path
        ))
        var stale = AgentThreadCoreState(threadID: id, providerID: .codex, workingDirectory: tempDir.path)
        stale.beginUserTurn(turnID: "stale", text: "obsolete")
        try await store.saveThread(stale.snapshotForPersistence())
        try await service.sendTurn(AgentSessionSendTurnRequest(
            threadID: id, turnID: "live", displayText: "current", wireText: "current"
        ))
        let pane = AgentSessionPaneController(
            providerID: .codex, workingDirectory: tempDir.path, threadID: id,
            imageStore: store.imageAttachmentStore, sessionService: service
        )
        let onChange = pane.state.onChange
        pane.state.onChange = { [weak pane] in
            XCTAssertFalse(pane?.state.turns.contains { $0.id == "stale" } == true)
            onChange?()
        }
        pane.startIfNeeded()
        for _ in 0..<80 {
            if case .ready = pane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(pane.state.turns.map(\.id), ["live"])
        XCTAssertTrue(pane.state.isBusy)
        let starts = await adapter.startCount
        XCTAssertEqual(starts, 1)
        await adapter.finishTurn("live")
        try await pane.closeHandle.finish(.detach)
    }

    func testMultiPaneSyncAndSharedCloseDoesNotStopLiveSession() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("sync-store", isDirectory: true))
        let adapter = ControlledIntegrationAdapter(providerID: .codex)
        let service = MockAgentService(
            threadStore: store,
            adapterFactory: { _ in adapter }
        )

        let sharedThreadID = UUID()
        let paneA = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: tempDir.path,
            threadID: sharedThreadID,
            imageStore: store.imageAttachmentStore,
            sessionService: service
        )
        let paneB = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: tempDir.path,
            threadID: sharedThreadID,
            imageStore: store.imageAttachmentStore,
            sessionService: service
        )
        var paneBOpen = true
        paneA.isSessionSharedWithOtherPane = { paneBOpen }
        paneB.isSessionSharedWithOtherPane = { false }

        paneA.startIfNeeded()
        paneB.startIfNeeded()

        for _ in 0..<40 {
            if case .ready = paneA.state.connectionState, case .ready = paneB.state.connectionState {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(paneA.state.connectionState, paneB.state.connectionState)

        // Pane A sends a message -> Pane B receives it and stays synced.
        paneA.sendUserMessage("Sync test prompt")
        for _ in 0..<40 {
            if paneB.state.turns.first?.userText == "Sync test prompt" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(paneB.state.turns.count, 1)
        XCTAssertEqual(paneB.state.turns.first?.userText, "Sync test prompt")

        let turnID = try XCTUnwrap(paneA.state.turns.first?.id)
        await adapter.emit(.textDelta(turnID: turnID, itemID: "m1", delta: "Streamed to both"))
        for _ in 0..<40 {
            if case let .assistantText(_, text, _) = paneB.state.turns.first?.items.first, text == "Streamed to both" {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        // Complete the turn, then close idle Pane A while Pane B is still open:
        // backend adapter must NOT be stopped because Pane B still shares the session.
        await adapter.finishTurn(turnID)
        for _ in 0..<40 {
            if case .completed = paneB.state.turns.first?.status { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        try await paneA.closeHandle.finish(.terminate)
        let stopsAfterPaneA = await adapter.stopCount
        XCTAssertEqual(stopsAfterPaneA, 0, "Closing one pane must not stop a session still open in another pane")

        // Closing the final pane B with .detach still keeps the backend alive.
        paneBOpen = false
        try await paneB.closeHandle.finish(.detach)
        let stopsAfterDetach = await adapter.stopCount
        XCTAssertEqual(stopsAfterDetach, 0, "Detach close (window close / background) must keep backend running")
    }

    private func installOfflineAgent() throws {
        let adapter = tempDir.appendingPathComponent("adapters/opencode")
        try FileManager.default.createDirectory(at: adapter, withIntermediateDirectories: true)
        let script = TestDaemon.repoRootURL().appendingPathComponent("SanttyDaemon/tests/interactive.py")
        let manifest: [String: Any] = [
            "id": "opencode", "name": "Offline", "executablePath": "/usr/bin/python3",
            "arguments": [script.path, "acp"]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: adapter.appendingPathComponent("manifest.json"))
    }

    func testRelayWorkspaceTerminalAndAgentWithoutSSH() async throws {
        guard let hc = try? HerdrCoreTransport.executable() else { throw XCTSkip("hc required on the test host") }
        try installOfflineAgent()
        var env = ["HOME": tempDir.path, "SANTTY_HOME": tempDir.path, "SHELL": "/bin/sh",
                   "PATH": tempDir.path + ":/usr/bin:/bin", "HC_SOCKET": tempDir.appendingPathComponent("core.sock").path,
                   "HC_SESSION": "relaytest", "XDG_STATE_HOME": tempDir.path, "XDG_CONFIG_HOME": tempDir.path]
        env["XDG_RUNTIME_DIR"] = tempDir.path
        try FileManager.default.createSymbolicLink(at: tempDir.appendingPathComponent("hc"), withDestinationURL: hc)
        defer {
            let stop = Process()
            stop.executableURL = hc
            stop.arguments = ["server", "stop"]
            stop.environment = env
            stop.standardError = FileHandle.nullDevice
            if (try? stop.run()) != nil { stop.waitUntilExit() }
        }
        let relayPort = try TestDaemon.pickUnusedLocalPort()
        let relay = try await TestDaemon.startRelay(port: relayPort, hostToken: "host-test", clientToken: "client-test")
        defer { relay.stopTestProcess() }
        let daemon = try await TestDaemon(home: tempDir, environment: env)
        defer { daemon.stop() }
        let local = SanttyDaemonClient(socketPath: daemon.socketPath, autoLaunch: false)
        defer { Task { await local.disconnect() } }
        _ = try await local.mobileConfigure(.init(enabled: true, bindHost: "127.0.0.1", port: TestDaemon.pickUnusedLocalPort(),
            relayEnabled: true, relayURL: "http://127.0.0.1:\(relayPort)", relayHostToken: "host-test", relayClientToken: "client-test"))
        for _ in 0..<100 {
            if try await local.mobileStatus().relay?.state == "connected" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let pairing = try await local.mobileCreatePairing()
        try await WorkspacePorts.pair(target: "box", data: JSONEncoder().encode(pairing), environment: env)
        let registry = SanttyAgentServiceRegistry.shared
        let legacy = try await registry.connectMachine(PairedMachine(name: "box", home: tempDir), home: tempDir)
        XCTAssertEqual(legacy.relayHostID, pairing.payload.relayHostID)
        XCTAssertTrue(try registry.machineClient(for: legacy).socketPath.hasPrefix("relay://"))
        await registry.disconnectRemote(coreID: legacy.id)

        let fresh = try await local.mobileCreatePairing()
        let json = try JSONEncoder().encode(fresh)
        let preview = try PairedMachine.Pairing(String(decoding: json, as: UTF8.self))
        XCTAssertEqual(preview.machine.name, fresh.payload.hostName)
        XCTAssertEqual(preview.machine.transports.map(\.kind), [.relay], "Never connect to the Mac's own loopback")
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        var payload = try XCTUnwrap(record["payload"] as? [String: Any])
        var hints = try XCTUnwrap(payload["endpoints"] as? [[String: Any]])
        for (kind, address) in [("lan", "192.168.1.4"), ("tailscale", "100.64.0.8")] {
            hints.append(["kind": kind, "host": address, "port": 47821, "path": "/ws", "useTLS": false])
        }
        payload["endpoints"] = hints
        record["payload"] = payload
        let full = try PairedMachine.Pairing(String(decoding: JSONSerialization.data(withJSONObject: record), as: UTF8.self))
        let machine = try await full.pair(using: full.machine.transports)
        XCTAssertEqual(try machine.connectors().count, 3)
        let reversed = try machine.replacingTransports(machine.transports.reversed())
        try await registry.saveMachine(reversed, home: tempDir)
        let reloaded = try XCTUnwrap(PairedMachine.saved(home: tempDir).first)
        XCTAssertEqual(reloaded.transports, reversed.transports)
        let relayOnly = try reloaded.replacingTransports(preview.machine.transports)
        try await registry.saveMachine(relayOnly, home: tempDir)
        XCTAssertEqual(try relayOnly.connectors().count, 1)
        let machines = PairedMachine.saved(home: tempDir)
        XCTAssertEqual(machines.map(\.id), [machine.id], "Use one row even with an existing CLI target")
        do {
            _ = try await registry.connectMachine(machine, home: tempDir)
            XCTFail("Installed an outdated machine after its transports changed")
        } catch {
            XCTAssertTrue(error is HerdrCoreError)
        }
        let remote = try await registry.connectMachine(XCTUnwrap(machines.first), home: tempDir)
        XCTAssertEqual(remote.machineID, fresh.payload.relayHostID)
        XCTAssertEqual(remote.id, legacy.id)
        XCTAssertNil(registry.sshTarget(for: remote))
        await registry.disconnectRemote(coreID: remote.id)
        XCTAssertThrowsError(try PairedMachine(name: "box", pinnedHostID: "different", home: tempDir))
        XCTAssertFalse(PairedMachine.validName("../box"))
        let saved = try JSONEncoder().encode(remote)
        let restored = try JSONDecoder().decode(HerdrRemote.self, from: saved)
        let core = HerdrCoreClient(executable: URL(fileURLWithPath: "/nonexistent/hc"))
        for field in ["token", "routes", "transport", "url", "192.168.1.4"] {
            XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(field))
        }
        let client = try registry.machineClient(for: restored, home: tempDir)
        let service = await registry.resolveRemoteService(for: restored, using: core)
        XCTAssertTrue((service as? SanttyDaemonClient) === client)
        XCTAssertEqual(client.socketPath, "machine://" + machine.id)
        XCTAssertNil(core.details)
        let owner = try NativeTerminalPaneSession.herdr(paneID: UUID(), driver: GhosttyVTDriver(), client: core,
            workingDirectory: nil, binding: nil, remote: restored, beforeRun: {})
        let session = try XCTUnwrap(owner.herdrSession)
        try owner.startIfNeeded(viewport: .init(columns: 80, rows: 24))
        func waitForLive() async throws {
            for _ in 0..<160 {
                if session.state == .live { return }
                if case .failed = session.state { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTFail("Relay terminal did not connect: \(session.state)")
            throw CancellationError()
        }
        try await waitForLive()
        let binding = try XCTUnwrap(session.binding)
        try await registry.saveMachine(machine, home: tempDir)
        try await registry.saveMachine(reversed, home: tempDir)
        XCTAssertEqual(session.state, .live)
        XCTAssertEqual(session.binding, binding)
        try await registry.saveMachine(machine, home: tempDir)
        let matches = try await client.relayBindings(core: remote.id, paneID: owner.paneID)
        XCTAssertEqual(matches, [binding])
        XCTAssertTrue(session.writeInput(Data("printf 'RELAY-%s\\n' WORKS\r".utf8)))
        let thread = UUID()
        let initial = try await service.ensureSession(.init(threadID: thread, launchSpec: try XCTUnwrap(.builtIn(for: .opencode)),
                                                           workingDirectory: "~"))
        let sub = try await service.subscribeSession(threadID: thread, epoch: initial.epoch, afterSeq: initial.latestSeq)
        let response = expectation(description: "Agent response through Relay")
        let reader = Task {
            for await entry in sub.events {
                if case .textDelta(_, _, "done") = entry.event { response.fulfill(); break }
            }
        }
        defer { reader.cancel() }
        try await service.sendTurn(.init(threadID: thread, displayText: "hello", wireText: "hello"))
        await fulfillment(of: [response], timeout: 6)
        await sub.unsubscribe()
        XCTAssertTrue(try owner.driver.readScreenText().contains("RELAY-WORKS"))
        let target = tempDir.appendingPathComponent("targets/\(machine.target).json")
        let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any])
        XCTAssertNil(file["pairingCode"])
        let token = try XCTUnwrap(file["token"] as? String)
        let ws = try XCTUnwrap(SanttyMobilePairingClient.webSocketURL(host: "127.0.0.1", port: fresh.payload.port))
        let direct = SanttyDaemonConnector(socketPath: client.socketPath, isRemoteTransport: true) {
            WebSocketDaemonConnection(url: ws, bearerToken: token)
        }
        let wrongHost = SanttyDaemonClient(connector: direct, expectedHostID: "wrong")
        do { _ = try await wrongHost.herdrStatus(); XCTFail("Accepted the wrong machine") }
        catch { XCTAssertEqual((error as? AgentTransportError)?.kind, .protocolError) }
        let offline = SanttyDaemonConnector(socketPath: client.socketPath, isRemoteTransport: true) {
            throw AgentTransportError("offline", kind: .closed)
        }
        try await client.updateRoutes([offline, direct], hostID: XCTUnwrap(machine.hostID))
        for _ in 0..<100 where session.state == .live { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(session.writeInput(Data("do not replay\r".utf8)))
        try await waitForLive()
        XCTAssertEqual(session.binding, binding)
        let resumed = try await client.relayBindings(core: remote.id, paneID: owner.paneID)
        XCTAssertEqual(resumed, [binding])
        let chat = try await service.ensureSession(.init(threadID: thread, launchSpec: try XCTUnwrap(.builtIn(for: .opencode)),
                                                        workingDirectory: "~"))
        XCTAssertEqual(chat.epoch, initial.epoch)
        try await service.stopSession(threadID: thread)
        try await session.closeTerminal()

        let offlineMachine = try relayOnly.replacingTransports([])
        try await registry.saveMachine(offlineMachine, home: tempDir)
        let empty = try XCTUnwrap(PairedMachine.saved(home: tempDir).first)
        XCTAssertTrue(empty.transports.isEmpty)
        XCTAssertNil(empty.firstRelay)
        XCTAssertThrowsError(try empty.makeClient())
        do { _ = try await client.daemonInfo(); XCTFail("Connected through a removed transport") }
        catch { XCTAssertEqual((error as? AgentTransportError)?.kind, .closed) }
        try await registry.saveMachine(relayOnly, home: tempDir)
        let restoredInfo = try await client.daemonInfo()
        XCTAssertEqual(restoredInfo.hostID, machine.hostID)
        try await registry.removeMachine(relayOnly, home: tempDir)
        XCTAssertTrue(PairedMachine.saved(home: tempDir).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertNoThrow(try PairedMachine(name: "box", home: tempDir))
        do { _ = try await client.daemonInfo(); XCTFail("Used a deleted machine's credentials") }
        catch { XCTAssertEqual((error as? AgentTransportError)?.kind, .closed) }
        await registry.disconnectRemote(coreID: remote.id)
        XCTAssertThrowsError(try registry.machineClient(for: restored, home: tempDir))
    }

    func testMobileAgentSplitsBesideBackgroundPaneAndClosesOnlyNewPane() async throws {
        try installOfflineAgent()
        let daemon = try await TestDaemon(home: tempDir)
        defer { daemon.stop() }
        let desktop = SanttyDaemonClient(socketPath: daemon.socketPath, autoLaunch: false)
        defer { Task { await desktop.disconnect() } }
        let gateway = try await desktop.mobileConfigure(.init(enabled: true, bindHost: "127.0.0.1", port: TestDaemon.pickUnusedLocalPort()))
        let pairing = try await desktop.mobileCreatePairing()
        let paired = try await SanttyMobilePairingClient.pair(
            host: "127.0.0.1", port: gateway.port, pairingCode: pairing.payload.pairingCode, deviceName: "Test"
        )
        let url = try XCTUnwrap(SanttyMobilePairingClient.webSocketURL(host: "127.0.0.1", port: gateway.port))
        let mobile = SanttyDaemonClient(webSocketURL: url, bearerToken: paired.token)
        defer { Task { await mobile.disconnect() } }

        let workspace = WorkspaceViewController()
        workspace.herdrCoreClient = HerdrCoreClient()
        workspace.nativeAgentSessionServiceForTesting = desktop
        workspace.debugLoadForTesting()
        workspace.startDaemonAgentMonitoring()
        let terminalID = try XCTUnwrap(workspace.debugFocusedPaneID)
        let terminal = try XCTUnwrap(workspace.debugPaneController(for: terminalID))
        workspace.newAgentSessionPane(nil)
        let pane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        let originalThreadID = pane.state.threadID
        let workspaceID = try XCTUnwrap(workspace.savedWorkspace().localWorkspaceID)
        workspace.newWorkspace(nil)
        let before = workspace.savedWorkspace()
        let tab = try XCTUnwrap(before.otherLocalWorkspaces?.first { $0.id == workspaceID }?.tabs.first)
        for axis in [SplitAxis.horizontal, .vertical] {
            let layout = try XCTUnwrap(workspace.savedWorkspace().otherLocalWorkspaces?.first?.tabs.first?.layout)
            let source: any PaneControlling = axis == .horizontal ? pane : terminal
            source.hostView.setFrameSize(axis == .horizontal
                ? NSSize(width: 800, height: 400) : NSSize(width: 400, height: 800))
            let target = MobileAgentPaneTarget(anchorPaneID: source.id)
            let id = UUID()
            _ = try await mobile.ensureSession(.init(
                threadID: id, launchSpec: try XCTUnwrap(.builtIn(for: .opencode)),
                workingDirectory: tempDir.path, mobilePaneTarget: target
            ))
            let sub = try await mobile.subscribeSession(threadID: id, epoch: nil, afterSeq: nil)
            for _ in 0..<100 {
                if workspace.savedWorkspace().otherLocalWorkspaces?.first?.tabs.first?.panes.count == 3 { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            await sub.unsubscribe()
            let after = workspace.savedWorkspace()
            XCTAssertEqual(after.localWorkspaceID, before.localWorkspaceID)
            XCTAssertEqual(after.selectedTabID, before.selectedTabID)
            let background = try XCTUnwrap(after.otherLocalWorkspaces?.first { $0.id == workspaceID })
            XCTAssertEqual(background.tabs.count, 1)
            let split = try XCTUnwrap(background.tabs.first)
            XCTAssertEqual(split.id, tab.id)
            XCTAssertEqual(split.layout, layout.insertingSplit(for: source.id, axis: axis, newPaneID: target.newPaneID))
            XCTAssertEqual(split.panes.count, 3)
            XCTAssertEqual(split.panes.first { $0.id == pane.id }?.agentSession?.threadID, originalThreadID)
            XCTAssertEqual(split.panes.first { $0.id == target.newPaneID }?.agentSession?.threadID, id)
            try await mobile.stopSession(threadID: id)
            for _ in 0..<100 {
                if workspace.savedWorkspace().otherLocalWorkspaces?.first?.tabs.first?.panes.count == 2 { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            let remaining = workspace.savedWorkspace().otherLocalWorkspaces?.first?.tabs.first?.layout
            XCTAssertEqual(remaining, split.layout?.closingPane(target.newPaneID)?.root)
            XCTAssertEqual(remaining?.paneIDsInTraversalOrder, layout.paneIDsInTraversalOrder)
            XCTAssertEqual(workspace.savedWorkspace().selectedTabID, before.selectedTabID)
        }
    }

    func testRunningPaneCloseDetachSurfacesInAgentsPanelAndReopensLiveSession() async throws {
        let socketPath = tempDir.appendingPathComponent("ws-daemon.sock").path
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("ws-store", isDirectory: true))
        let adapter = ControlledIntegrationAdapter(providerID: .codex)
        let client = MockAgentService(
            threadStore: store,
            socketPath: socketPath,
            adapterFactory: { spec in
                XCTAssertEqual(spec.extraEnvironment["SANTTY_DAEMON_SOCKET"], socketPath)
                return adapter
            }
        )

        let workspace = WorkspaceViewController()
        workspace.herdrCoreClient = HerdrCoreClient()
        workspace.nativeAgentSessionServiceForTesting = client
        workspace.debugLoadForTesting()
        workspace.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        workspace.startDaemonAgentMonitoring()

        // Create a NativeAgent pane and start a long-running turn.
        workspace.newAgentSessionPane(nil)
        let agentPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        agentPane.startIfNeeded()
        let threadID = agentPane.state.threadID

        for _ in 0..<40 {
            if case .ready = agentPane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        agentPane.sendUserMessage("Background build task")
        for _ in 0..<40 {
            let prompts = await adapter.promptCount
            if agentPane.hasActiveTurn && prompts == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(agentPane.hasActiveTurn)

        // User chooses "Keep Running in Background" (.detach) on close prompt.
        var promptInvoked = false
        workspace.runningAgentClosePromptHandler = { _ in
            promptInvoked = true
            return .detach
        }
        workspace.closePane(nil)
        XCTAssertTrue(promptInvoked)

        // Wait for pane close commit + daemon summary to surface in Agents panel as `.daemonThread(threadID)`.
        for _ in 0..<60 {
            let hasDaemonRow = workspace.debugAgentSnapshots.contains { $0.target == .daemonThread(threadID) }
            if hasDaemonRow { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            workspace.debugAgentSnapshots.contains { $0.target == .daemonThread(threadID) && $0.displayState == .running },
            "Detached running santtyd session should appear in Agents panel"
        )
        let stopsAfterDetach = await adapter.stopCount
        XCTAssertEqual(stopsAfterDetach, 0)

        // A read should see the live, unsaved delta without reattaching the pane.
        let turnID = try XCTUnwrap(agentPane.state.turns.first?.id)
        await adapter.emit(.textDelta(turnID: turnID, itemID: "background", delta: "Detached output"))
        var latest = ""
        for _ in 0..<40 {
            latest = try await client.readThread(AgentThreadReadRequest(threadID: threadID)).text
            if latest.contains("Detached output") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(latest.contains("Detached output"))
        let sessions = try await client.listRuntimeSessions()
        XCTAssertEqual(sessions.first(where: { $0.threadID == threadID })?.subscriberCount, 0)

        // While detached, backend emits an approval request -> Agents panel shows waitingForUser.
        let req = AgentApprovalRequest(
            id: "bg-appr-1",
            toolCallID: "tc-1",
            title: "Apply patch",
            detail: "git apply",
            kind: .edit,
            options: [AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce)]
        )
        let approvalTask = Task { await adapter.requestApproval(req) }

        for _ in 0..<60 {
            let waiting = workspace.debugAgentSnapshots.contains {
                $0.target == .daemonThread(threadID) && $0.displayState == .waitingForUser
            }
            if waiting { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            workspace.debugAgentSnapshots.contains {
                $0.target == .daemonThread(threadID) && $0.displayState == .waitingForUser
            }
        )

        // Clicking the Agents panel entry reopens a live pane attached to that thread with the pending approval!
        workspace.navigateToAgent(.daemonThread(threadID))
        let reopenedPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        reopenedPane.startIfNeeded()
        XCTAssertEqual(reopenedPane.state.threadID, threadID)

        for _ in 0..<60 {
            if reopenedPane.state.pendingApprovals.contains(where: { $0.id == "bg-appr-1" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            reopenedPane.state.pendingApprovals.contains(where: { $0.id == "bg-appr-1" }),
            "Expected bg-appr-1 in reopenedPane. connectionState=\(reopenedPane.state.connectionState), turns=\(reopenedPane.state.turns.count), approvals=\(reopenedPane.state.pendingApprovals.map(\.id)), threadID=\(reopenedPane.state.threadID)"
        )

        // Approving from the reopened pane delivers the decision to the original running backend!
        reopenedPane.respondToApproval(requestID: "bg-appr-1", decision: .selected(optionID: "allow"))
        let decision = await approvalTask.value
        XCTAssertEqual(decision, .selected(optionID: "allow"))
    }

    func testRunningPaneCloseStopTurnAndCloseTerminatesBackend() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("stop-store", isDirectory: true))
        let adapter = ControlledIntegrationAdapter(providerID: .codex)
        let service = MockAgentService(
            threadStore: store,
            adapterFactory: { _ in adapter }
        )

        let workspace = WorkspaceViewController()
        workspace.herdrCoreClient = HerdrCoreClient()
        workspace.nativeAgentSessionServiceForTesting = service
        workspace.debugLoadForTesting()
        workspace.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)

        workspace.newAgentSessionPane(nil)
        let agentPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        agentPane.startIfNeeded()
        for _ in 0..<40 {
            if case .ready = agentPane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        agentPane.sendUserMessage("Cancelable work")
        for _ in 0..<40 {
            if agentPane.hasActiveTurn { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        // User chooses "Stop Turn & Close" (.terminate).
        workspace.runningAgentClosePromptHandler = { _ in .terminate }
        workspace.closePane(nil)

        for _ in 0..<60 {
            let cancels = await adapter.cancelCount
            let stops = await adapter.stopCount
            if cancels > 0 && stops > 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let cancelCount = await adapter.cancelCount
        let stopCount = await adapter.stopCount
        XCTAssertGreaterThan(cancelCount, 0)
        XCTAssertGreaterThan(stopCount, 0)
    }

    func testRemoteHermesRestoresAfterColdMachineLookup() async throws {
        try await checkRemoteHermesRestore(retry: false)
    }

    func testRemoteHermesRetriesMissingMachineWithoutLosingHistory() async throws {
        try await checkRemoteHermesRestore(retry: true)
    }

    private func checkRemoteHermesRestore(retry: Bool) async throws {
        let remote = HerdrRemote(id: UUID().uuidString, name: "zpc")
        let workspace = WorkspaceViewController()
        workspace.herdrCoreClient = HerdrCoreClient()
        let store = AgentThreadStore(baseDirectory: tempDir)
        var saved = AgentThreadCoreState(providerID: .hermes, workingDirectory: "/home/dev")
        saved.turns = [AgentTurn(id: "one", providerID: .hermes, userText: "saved", status: .completed(.endTurn))]
        try await store.saveThread(saved.snapshotForPersistence())
        let adapter = ControlledIntegrationAdapter(providerID: .hermes)
        let service = MockAgentService(threadStore: store, adapterFactory: { _ in adapter })
        var available = false
        var successfulLookups = 0
        workspace.remoteNativeAgentSessionServiceForTesting = { requested in
            XCTAssertEqual(requested.id, remote.id)
            if available {
                successfulLookups += 1
                return service
            }
            return SanttyAgentServiceRegistry.shared.service(for: requested, machines: [])
        }
        let pane = workspace.makeAgentSessionPaneController(
            providerID: .hermes, workingDirectory: saved.workingDirectory, remote: remote,
            threadID: saved.threadID, resumeSessionID: "original"
        )
        available = !retry
        pane.startIfNeeded()
        if retry {
            for _ in 0..<100 {
                if case .failed = pane.state.connectionState { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard case let .failed(message) = pane.state.connectionState else {
                return XCTFail("Expected missing machine")
            }
            XCTAssertTrue(message.contains("zpc"))
            XCTAssertFalse(message.contains("hermes-acp"), message)
            available = true
            let view = try XCTUnwrap(pane.hostView as? AgentSessionHostView)
            view.timelineView.onRetryConnection?()
        }
        for _ in 0..<100 {
            if case .ready = pane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pane.state.connectionState, .ready(sessionID: "original"))
        XCTAssertEqual(successfulLookups, 1)
        XCTAssertEqual(pane.state.threadID, saved.threadID)
        XCTAssertEqual(pane.state.turns.map(\.id), ["one"])
        let starts = await adapter.startCount
        XCTAssertEqual(starts, 1)
        try await pane.closeHandle.finish(.detach)
    }

    func testRemoteWorkspaceNativeAgentIsolationAndBackgroundAggregation() async throws {
        // 1. Remote launchSpec must never include local Mac executable override or local CLI socket.
        let settings = NativeAgentSettingsStore(defaults: UserDefaults(suiteName: "santty-remote-test-\(UUID().uuidString)")!)
        settings.setExecutableOverride("/opt/homebrew/bin/codex", for: .codex)
        let remoteSpec = try XCTUnwrap(settings.launchSpec(for: .codex, isRemote: true))
        XCTAssertNil(remoteSpec.executableOverridePath)
        XCTAssertNil(remoteSpec.extraEnvironment["SANTTY_CONTROL_SOCKET"])
        XCTAssertEqual(remoteSpec.executableName, "codex")

        // 2. Remote workspace restores and routes NativeAgent panes to the remote daemon service,
        //    and detached background turns aggregate under `.remoteDaemonThread(coreID:threadID:)`.
        let remote = HerdrRemote(id: "linux-box-1", name: "Linux Dev")
        let remoteStore = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("remote-threads", isDirectory: true))
        let remoteAdapter = ControlledIntegrationAdapter(providerID: .codex)
        let remoteService = MockAgentService(
            threadStore: remoteStore,
            adapterFactory: { _ in remoteAdapter }
        )

        let localStore = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("local-threads", isDirectory: true))
        let localService = MockAgentService(
            threadStore: localStore,
            adapterFactory: { _ in ControlledIntegrationAdapter(providerID: .codex) }
        )

        let workspace = WorkspaceViewController()
        workspace.herdrCoreClient = HerdrCoreClient()
        workspace.nativeAgentSessionServiceForTesting = localService
        workspace.remoteNativeAgentSessionServiceForTesting = { reqRemote in
            XCTAssertEqual(reqRemote.id, remote.id)
            return remoteService
        }
        workspace.debugLoadForTesting()
        workspace.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)

        let tabID = UUID()
        let paneID = UUID()
        let savedPane = SavedWorkspace.Pane(
            id: paneID,
            kind: .agentSession,
            title: "Codex",
            cwd: "/home/dev/project",
            agentSession: .init(providerID: "codex")
        )
        let savedTab = SavedWorkspace.Tab(
            id: tabID,
            layout: .panel(paneID),
            panes: [savedPane],
            focusedPaneID: paneID,
            customTitle: nil,
            autoResize: [:],
            detachedPaneIDs: [],
            activeDetachedPaneID: nil,
            floating: nil,
            floatingSizes: [:]
        )
        var saved = SavedWorkspace(selectedTabID: tabID, tabs: [savedTab])
        saved.workspaceKind = .herdr
        saved.herdrRemote = remote
        XCTAssertNoThrow(try saved.validate())

        try workspace.restoreWorkspace(saved)
        let remotePane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        XCTAssertEqual(remotePane.remote, remote)
        XCTAssertTrue(remotePane.isRemote)
        XCTAssertEqual(remotePane.workingDirectory, "/home/dev/project")

        remotePane.startIfNeeded()
        for _ in 0..<40 {
            if case .ready = remotePane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(remotePane.state.connectionState, .ready(sessionID: "int-session-1"))

        let threadID = remotePane.state.threadID
        remotePane.sendUserMessage("Run remote linux build")
        for _ in 0..<40 {
            if remotePane.hasActiveTurn { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let openRequest = CLIRequest(command: "thread.read", threadID: threadID, openThreadOnly: true)
        let openRead = try await workspace.handleCLIReadRequest(openRequest)
        XCTAssertTrue(try XCTUnwrap(openRead.text).contains("Run remote linux build"))

        // Open a second split pane so closing the remote Agent pane doesn't close the window,
        // and choose "Keep Running in Background" (.detach).
        workspace.newBrowserPane(nil)
        workspace.navigateToAgent(.nativePane(remotePane.id))
        workspace.runningAgentClosePromptHandler = { _ in .detach }
        workspace.closePane(nil)

        let expectedTarget = AgentSessionTarget.remoteDaemonThread(coreID: remote.id, threadID: threadID)
        for _ in 0..<60 {
            if workspace.debugAgentSnapshots.contains(where: { $0.target == expectedTarget && $0.displayState == .running }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(
            workspace.debugAgentSnapshots.contains { $0.target == expectedTarget && $0.displayState == .running },
            "Detached remote session must appear in Agents panel isolated by coreID"
        )

        do {
            _ = try await workspace.handleCLIReadRequest(openRequest)
            XCTFail("--app must not fall back to local history when the remote pane closes")
        } catch let error as CLIError {
            XCTAssertEqual(error.code, "thread_not_found")
        }

        // Clicking the remote daemon entry reopens a remote pane bound to that same threadID!
        workspace.navigateToAgent(expectedTarget)
        let reopened = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        XCTAssertEqual(reopened.remote, remote)
        XCTAssertEqual(reopened.state.threadID, threadID)

        reopened.startIfNeeded()
        let turnID = try XCTUnwrap(remotePane.state.turns.last?.id)
        await remoteAdapter.finishTurn(turnID)
        for _ in 0..<80 {
            if reopened.state.turns.last?.canFork == true { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        reopened.forkThread(throughTurnID: turnID)
        for _ in 0..<80 {
            if workspace.debugFocusedAgentSessionPaneController?.id != reopened.id { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let fork = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        XCTAssertNotEqual(fork.id, reopened.id)
        XCTAssertEqual(fork.remote, remote)
        let childID = fork.state.threadID
        let remoteHistory = await remoteStore.loadThread(id: childID)
        let localHistory = await localStore.loadThread(id: childID)
        XCTAssertEqual(remoteHistory?.forkOrigin?.threadID, threadID)
        XCTAssertNil(localHistory)
    }

    func testRemotePaneAutoSelectsInstalledProviderOrShowsGuidanceWhenNoneInstalled() async throws {
        // Case A: Remote Linux host only has `codex` installed; Mac pane starts with `.antigravity`
        //         and must seamlessly auto-switch to `.codex`.
        let remoteA = HerdrRemote(id: "linux-codex-only", name: "Codex Box")
        let codexOnlyAvailability = [
            AgentProviderAvailability(
                providerID: .antigravity,
                displayName: "Antigravity",
                protocolKind: .acp,
                executableName: "agy",
                installed: false
            ),
            AgentProviderAvailability(
                providerID: .codex,
                displayName: "Codex",
                protocolKind: .codexAppServer,
                executableName: "codex",
                installed: true,
                resolvedExecutablePath: "/usr/local/bin/codex"
            ),
        ]
        let storeA = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("remote-fallback-a", isDirectory: true))
        let serviceA = MockAgentService(
            threadStore: storeA,
            adapterFactory: { spec in ControlledIntegrationAdapter(providerID: spec.providerID) },
            providerAvailabilityProbe: { codexOnlyAvailability }
        )

        let paneA = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: "/home/dev/app",
            remote: remoteA,
            imageStore: storeA.imageAttachmentStore,
            sessionService: serviceA
        )
        paneA.startIfNeeded()
        for _ in 0..<40 {
            if case .ready = paneA.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(paneA.state.providerID, .codex)
        XCTAssertEqual(paneA.state.connectionState, .ready(sessionID: "int-session-1"))
        try await paneA.closeHandle.finish(.detach)

        // Case B: Remote Linux host has ZERO agents installed -> clear actionable guidance error.
        let remoteB = HerdrRemote(id: "linux-empty", name: "Empty Box")
        let noneAvailability = [
            AgentProviderAvailability(
                providerID: .antigravity,
                displayName: "Antigravity",
                protocolKind: .acp,
                executableName: "agy",
                installed: false
            ),
            AgentProviderAvailability(
                providerID: .codex,
                displayName: "Codex",
                protocolKind: .codexAppServer,
                executableName: "codex",
                installed: false
            ),
        ]
        let storeB = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("remote-fallback-b", isDirectory: true))
        let serviceB = MockAgentService(
            threadStore: storeB,
            adapterFactory: { spec in ControlledIntegrationAdapter(providerID: spec.providerID) },
            providerAvailabilityProbe: { noneAvailability }
        )
        let paneB = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: "/home/dev/app",
            remote: remoteB,
            imageStore: storeB.imageAttachmentStore,
            sessionService: serviceB
        )
        paneB.startIfNeeded()
        for _ in 0..<40 {
            if case .failed = paneB.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        if case let .failed(message) = paneB.state.connectionState {
            XCTAssertTrue(message.contains("Empty Box"), "Unexpected error message: \(message)")
        } else {
            XCTFail("Expected .failed state when no agents exist on remote host, got \(paneB.state.connectionState)")
        }
        try await paneB.closeHandle.finish(.detach)
    }

    func testStreamingStatusDeduplicationBrandIconCachingAndZeroLstatRemoteTitle() async throws {
        // 1. NativeAgentSessionUpdate deduplicates timestamp-only changes during streaming.
        let paneID = PaneID()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 1_001)
        let base = NativeAgentSessionUpdate(
            paneID: paneID,
            agent: AgentKind(rawValue: "antigravity", displayName: "Antigravity"),
            title: "Build",
            workingDirectory: "/home/zola/project",
            state: .running,
            message: nil,
            updatedAt: t0
        )
        let sameContentNewTimestamp = NativeAgentSessionUpdate(
            paneID: paneID,
            agent: base.agent,
            title: base.title,
            workingDirectory: base.workingDirectory,
            state: .running,
            message: nil,
            updatedAt: t1
        )
        let changedToolMessage = NativeAgentSessionUpdate(
            paneID: paneID,
            agent: base.agent,
            title: base.title,
            workingDirectory: base.workingDirectory,
            state: .running,
            message: "Running cargo test",
            updatedAt: t1
        )
        XCTAssertTrue(base.hasSameDisplayState(as: sameContentNewTimestamp))
        XCTAssertFalse(base.hasSameDisplayState(as: changedToolMessage))

        // 2. Streaming text deltas on a live pane must NOT repeatedly emit `onAgentStatusChange`.
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("stream-dedupe", isDirectory: true))
        let adapter = ControlledIntegrationAdapter(providerID: .antigravity)
        let service = MockAgentService(
            threadStore: store,
            adapterFactory: { _ in adapter }
        )
        let pane = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: "/home/zola/.pi/agent",
            remote: HerdrRemote(id: "core-perf", name: "dellpc"),
            imageStore: store.imageAttachmentStore,
            sessionService: service
        )
        var statusPublishCount = 0
        pane.onAgentStatusChange = { _, _ in
            statusPublishCount += 1
        }
        // Computing displayTitle on a macOS autofs `/home/...` path must not hit `lstat`.
        let titleStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<20 {
            XCTAssertEqual(pane.displayTitle, "Antigravity · agent (dellpc)")
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - titleStart) * 1000
        XCTAssertLessThan(elapsedMs, 50, "20x displayTitle on /home/... took \(elapsedMs) ms (unexpected filesystem stat)")

        pane.state.beginUserTurn(turnID: "t1", text: "Hi")
        let countBeforeStreaming = statusPublishCount
        for i in 0..<25 {
            pane.state.apply(.textDelta(turnID: "t1", itemID: "msg-1", delta: "chunk-\(i) "))
        }
        XCTAssertEqual(
            statusPublishCount,
            countBeforeStreaming,
            "Streaming text deltas must not spam onAgentStatusChange when status fields are unchanged"
        )
        try await pane.closeHandle.finish(.detach)

        // 3. BrandIcon caches pre-rasterized bitmap images per (icon, size) instead of copying PDFs.
        if let first = BrandIcon.antigravity.image(size: 18),
           let second = BrandIcon.antigravity.image(size: 18) {
            XCTAssertTrue(first === second, "BrandIcon.image(size:) must return the cached NSImage instance")
            XCTAssertFalse(
                first.representations.contains { $0 is NSPDFImageRep },
                "Cached BrandIcon image must be pre-rasterized instead of retaining NSPDFImageRep"
            )
        }
    }

    func testOpenThreadResubscribesAfterDaemonRestartWithoutSendingPrompt() async throws {
        let daemon = try await TestDaemon(home: tempDir)
        defer { daemon.stop() }
        let client = SanttyDaemonClient(socketPath: daemon.socketPath, autoLaunch: false)
        defer { Task { await client.disconnect() } }
        let id = UUID()
        let script = TestDaemon.repoRootURL().appendingPathComponent("SanttyDaemon/tests/interactive.py")
        let spec = AgentProviderLaunchSpec(providerID: .opencode, displayName: "Offline", protocolKind: .acp,
                                           executableName: "/usr/bin/python3", defaultArguments: [script.path, "acp"])
        _ = try await client.ensureSession(.init(threadID: id, launchSpec: spec, workingDirectory: tempDir.path))
        let sub = try await client.subscribeSession(threadID: id, epoch: nil, afterSeq: nil)
        daemon.stop()
        let replacement = try await TestDaemon(home: tempDir)
        defer { replacement.stop() }

        // Observe from a separate client so no foreground request triggers the reconnect.
        let observer = SanttyDaemonClient(socketPath: replacement.socketPath, autoLaunch: false)
        defer { Task { await observer.disconnect() } }
        for _ in 0..<100 {
            if try await observer.listRuntimeSessions().contains(where: { $0.threadID == id && $0.subscriberCount == 1 }) {
                await sub.unsubscribe()
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("The open thread did not automatically reconnect")
    }

    func testPaneAutoReconnectsWhenDaemonSessionBecomesInactiveBeforeSendTurn() async throws {
        let store = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("pane-autoreconnect", isDirectory: true))
        let adapter1 = ControlledIntegrationAdapter(providerID: .codex)
        let adapter2 = ControlledIntegrationAdapter(providerID: .codex)
        final class AdapterCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var index = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                let value = index
                index += 1
                return value
            }
        }
        let counter = AdapterCounter()
        let service = MockAgentService(
            threadStore: store,
            adapterFactory: { _ in counter.next() == 0 ? adapter1 : adapter2 }
        )

        let pane = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: tempDir.path,
            imageStore: store.imageAttachmentStore,
            sessionService: service
        )
        pane.startIfNeeded()
        for _ in 0..<40 {
            if case .ready = pane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(pane.state.connectionState, .ready(sessionID: "int-session-1"))

        // Simulate daemon restart / idle sweep dropping the active session while pane stays open.
        try await service.stopSession(threadID: pane.state.threadID)

        // Sending a new prompt should transparently reconnect + re-ensure and deliver to adapter2!
        pane.sendUserMessage("可以推进 Phase 1.2 了")
        for _ in 0..<60 {
            if await adapter2.promptCount == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let deliveredCount = await adapter2.promptCount
        XCTAssertEqual(deliveredCount, 1, "Pane must auto-reconnect and deliver prompt after inactive session error")
        XCTAssertTrue(pane.state.turns.last?.status.isActive == true)
        let hasInactiveError = pane.state.turns.flatMap(\.items).contains { item in
            if case let .error(_, message) = item {
                return message.contains("Session is not active")
            }
            return false
        }
        XCTAssertFalse(hasInactiveError, "Should not display 'Session is not active' error when auto-reconnect succeeds")

        if let activeTurnID = pane.state.turns.last?.id {
            await adapter2.finishTurn(activeTurnID)
        }
        try await pane.closeHandle.finish(.detach)
    }

    func testInlineCodeFilePathsRenderAsFileChipsWithoutFalsePositives() throws {
        // Positive matches (typical Pi / LLM inline-code file citations)
        XCTAssertEqual(MarkdownFileLink.parseInlineCode("README.md")?.filePath, "README.md")
        XCTAssertEqual(MarkdownFileLink.parseInlineCode("Cargo.toml")?.filePath, "Cargo.toml")
        let withLine = try XCTUnwrap(MarkdownFileLink.parseInlineCode("src/chunker.rs:42"))
        XCTAssertEqual(withLine.filePath, "src/chunker.rs")
        XCTAssertEqual(withLine.iconKind, .rust)
        XCTAssertEqual(MarkdownFileLink.parseInlineCode("/home/zola/app/Makefile")?.filePath, "/home/zola/app/Makefile")
        XCTAssertEqual(MarkdownFileLink.parseInlineCode("./scripts/build.sh")?.filePath, "./scripts/build.sh")

        // Negative cases (must stay plain inline code, never become file chips)
        XCTAssertNil(MarkdownFileLink.parseInlineCode("state.count"))
        XCTAssertNil(MarkdownFileLink.parseInlineCode("true/false"))
        XCTAssertNil(MarkdownFileLink.parseInlineCode("--from"))
        XCTAssertNil(MarkdownFileLink.parseInlineCode("v1.3.0"))
        XCTAssertNil(MarkdownFileLink.parseInlineCode("keys/"))
        XCTAssertNil(MarkdownFileLink.parseInlineCode("https://example.com/README.md"))
        XCTAssertNil(MarkdownFileLink.parseInlineCode("git status"))
        XCTAssertNil(MarkdownFileLink.parseInlineCode(".swift"))

        // Verify prose rendering attaches `.santtyFileLink` to inline-code file path, not plain identifier.
        let rendered = MarkdownAttributedRenderer.shared.renderProse(
            "Updated `README.md` while keeping `state.count` unchanged.",
            baseFontSize: 13,
            cacheable: false
        )
        let ns = rendered.string as NSString
        let readmeRange = ns.range(of: "README.md")
        XCTAssertNotEqual(readmeRange.location, NSNotFound)
        let linkAttr = rendered.attribute(.santtyFileLink, at: readmeRange.location, effectiveRange: nil) as? MarkdownFileLink
        XCTAssertEqual(linkAttr?.filePath, "README.md")

        let countRange = ns.range(of: "state.count")
        XCTAssertNotEqual(countRange.location, NSNotFound)
        XCTAssertNil(rendered.attribute(.santtyFileLink, at: countRange.location, effectiveRange: nil))
    }
}
