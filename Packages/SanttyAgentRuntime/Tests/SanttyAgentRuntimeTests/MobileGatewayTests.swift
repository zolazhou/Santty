import Foundation
import XCTest
@testable import SanttyAgentClient
@testable import SanttyAgentRuntime

final class MobileGatewayTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("santty-mob-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testMobileAuthStorePairingRateLimitAndRevoke() async throws {
        let dir = try makeTempDir("auth")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MobileAuthStore(configURL: dir.appendingPathComponent("mobile.json"))
        let (code, _) = await store.createPairingCode(ttlSeconds: 120)

        // Wrong attempts should eventually invalidate the pairing code.
        for _ in 0..<5 {
            let bad = try await store.exchangePairingCode("000-000", deviceName: "Bad")
            if code != "000-000" {
                XCTAssertNil(bad)
            }
        }
        if code != "000-000" {
            let exhausted = try await store.exchangePairingCode(code, deviceName: "Late")
            XCTAssertNil(exhausted)
        }

        // Fresh pairing code succeeds once, then cannot be reused.
        let (freshCode, _) = await store.createPairingCode(ttlSeconds: 120)
        let paired = try await store.exchangePairingCode(freshCode, deviceName: "Zola's iPhone")
        XCTAssertNotNil(paired)
        XCTAssertEqual(paired?.device.name, "Zola's iPhone")

        let reuse = try await store.exchangePairingCode(freshCode, deviceName: "Second")
        XCTAssertNil(reuse)

        guard let token = paired?.token, let deviceID = paired?.device.id else {
            return XCTFail("Expected token")
        }
        let authed = await store.authenticate(bearerToken: token)
        XCTAssertEqual(authed?.id, deviceID)
        let wrongAuth = await store.authenticate(bearerToken: token + "x")
        XCTAssertNil(wrongAuth)

        let revoked = try await store.revokeDevice(id: deviceID)
        XCTAssertTrue(revoked)
        let afterRevoke = await store.authenticate(bearerToken: token)
        XCTAssertNil(afterRevoke)
    }

    func testPrioritizeReachableHostAddressesFiltersProxyTUNAndOrdersLANBeforeTailscale() {
        let filtered = MobileAuthStore.prioritizeReachableHostAddresses([
            "198.18.0.1",
            "198.19.255.10",
            "169.254.12.34",
            "127.0.0.1",
            "0.0.0.0",
            "224.0.0.251",
            "100.98.75.80",
            "203.0.113.5",
            "192.168.31.173",
            "192.168.31.173",
            "10.0.0.5",
        ])

        XCTAssertEqual(filtered, ["192.168.31.173", "10.0.0.5", "100.98.75.80", "203.0.113.5"])
        XCTAssertFalse(MobileAuthStore.localHostAddresses().contains { $0.hasPrefix("198.18.") || $0.hasPrefix("198.19.") })
    }

    func testPrioritizeReachableHostAddressEntriesClassifiesInterfacesAndOrdersPhysicalFirst() throws {
        let entries = MobileAuthStore.prioritizeReachableHostAddresses(
            [
                ("utun9", "198.18.0.1"),
                ("lo0", "127.0.0.1"),
                ("bridge100", "192.168.64.1"),
                ("docker0", "172.17.0.1"),
                ("utun4", "100.98.75.80"),
                ("utun5", "10.8.0.2"),
                ("en0", "10.3.0.19"),
                ("en4", "192.168.1.40"),
                ("en0", "10.3.0.19"),
                ("en5", "203.0.113.5"),
            ],
            hardwareLabels: [
                "en0": "Wi-Fi",
                "en4": "Ethernet",
                "en5": "Ethernet",
            ]
        )

        XCTAssertEqual(entries, [
            MobileHostAddress(ip: "10.3.0.19", interfaceName: "en0", kind: .lan, label: "Wi-Fi"),
            MobileHostAddress(ip: "192.168.1.40", interfaceName: "en4", kind: .lan, label: "Ethernet"),
            MobileHostAddress(ip: "100.98.75.80", interfaceName: "utun4", kind: .tailscale, label: "Tailscale"),
            MobileHostAddress(ip: "10.8.0.2", interfaceName: "utun5", kind: .lan, label: "VPN"),
            MobileHostAddress(ip: "192.168.64.1", interfaceName: "bridge100", kind: .lan, label: "Bridge"),
            MobileHostAddress(ip: "172.17.0.1", interfaceName: "docker0", kind: .lan, label: "Container"),
            MobileHostAddress(ip: "203.0.113.5", interfaceName: "en5", kind: .custom, label: "Ethernet"),
        ])

        // Verify MobileEndpointHint backwards-compatible decoding without interfaceName and round-trip with it.
        let legacyJSON = Data("""
        {"kind":"lan","host":"10.3.0.19","port":47821,"useTLS":false,"path":"/ws","label":"LAN"}
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(MobileEndpointHint.self, from: legacyJSON)
        XCTAssertNil(decodedLegacy.interfaceName)
        XCTAssertEqual(decodedLegacy.label, "LAN")

        let hintWithIface = MobileEndpointHint(
            kind: .tailscale,
            host: "100.98.75.80",
            port: 47821,
            label: "Tailscale",
            interfaceName: "utun4"
        )
        let encoded = try JSONEncoder().encode(hintWithIface)
        let decoded = try JSONDecoder().decode(MobileEndpointHint.self, from: encoded)
        XCTAssertEqual(decoded, hintWithIface)
        XCTAssertEqual(decoded.interfaceName, "utun4")
    }

    func testWebSocketGatewayPairingAuthWorkspaceProjectionAndRevoke() async throws {
        let dir = try makeTempDir("ws")
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("santtyd.sock").path
        let mobileConfigURL = dir.appendingPathComponent("mobile-server.json")
        let workspaceFileURL = dir.appendingPathComponent("workspace.json")

        let paneHerdrID = UUID()
        let paneAgentID = UUID()
        let paneLocalID = UUID()
        let threadID = UUID()
        let tabID = UUID()
        let workspaceID = UUID()

        let workspaceJSON: [String: Any] = [
            "version": 10,
            "localWorkspaceID": workspaceID.uuidString,
            "localWorkspaceName": "Main Dev",
            "workspaceKind": "herdr",
            "selectedTabID": tabID.uuidString,
            "tabs": [[
                "id": tabID.uuidString,
                "customTitle": "Backend",
                "focusedPaneID": paneHerdrID.uuidString,
                "layout": [
                    "split": [
                        "axis": "horizontal",
                        "fractions": [0.55, 0.45],
                        "children": [
                            ["panel": ["_0": paneHerdrID.uuidString]],
                            [
                                "split": [
                                    "axis": "vertical",
                                    "fractions": [0.48, 0.52],
                                    "children": [
                                        ["panel": ["_0": paneAgentID.uuidString]],
                                        ["panel": ["_0": paneLocalID.uuidString]],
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
                        "id": paneHerdrID.uuidString,
                        "kind": "herdrTerminal",
                        "name": "API Shell",
                        "title": "zsh",
                        "cwd": "/tmp",
                        "herdr": [
                            "coreID": "core123",
                            "address": "t1",
                            "remote": false,
                        ],
                    ],
                    [
                        "id": paneAgentID.uuidString,
                        "kind": "agentSession",
                        "title": "Codex",
                        "cwd": "/tmp",
                        "agentSession": [
                            "providerID": "codex",
                            "threadID": threadID.uuidString,
                        ],
                    ],
                    [
                        "id": paneLocalID.uuidString,
                        "kind": "localTerminal",
                        "title": "Local",
                    ],
                ],
            ]],
        ]
        let workspaceData = try JSONSerialization.data(withJSONObject: workspaceJSON)
        try workspaceData.write(to: workspaceFileURL, options: .atomic)

        let threadStore = AgentThreadStore(baseDirectory: dir.appendingPathComponent("threads"))
        let manager = AgentRuntimeManager(threadStore: threadStore, isInProcess: false, socketPath: socketPath)
        let server = SanttyDaemonServer(
            socketPath: socketPath,
            manager: manager,
            mobileConfigURL: mobileConfigURL,
            workspaceFileURL: workspaceFileURL
        )
        try await server.start()
        defer { Task { await server.stop() } }

        // Enable mobile gateway on an ephemeral port using the local Unix socket client.
        let localClient = SanttyDaemonClient(
            socketPath: socketPath,
            autoLaunch: false,
            autoDrainOnVersionMismatch: false
        )
        defer { Task { await localClient.disconnect() } }

        let port = UInt16.random(in: 49200...59900)
        let status = try await localClient.mobileConfigure(
            MobileServerConfigureParams(enabled: true, bindHost: "127.0.0.1", port: port)
        )
        XCTAssertTrue(status.enabled)
        XCTAssertTrue(status.listening)
        XCTAssertEqual(status.port, port)

        // Create pairing code via local Unix client.
        let pairCreated = try await localClient.mobileCreatePairing()
        XCTAssertFalse(pairCreated.payload.pairingCode.isEmpty)

        // Pair over HTTP POST /pair.
        let paired = try await SanttyMobilePairingClient.pair(
            host: "127.0.0.1",
            port: port,
            pairingCode: pairCreated.payload.pairingCode,
            deviceName: "Test iPhone"
        )
        XCTAssertEqual(paired.protocolVersion, SanttyDaemonVersion.protocolVersion)
        XCTAssertFalse(paired.token.isEmpty)

        // Connect over WebSocket with invalid token -> must fail.
        let wsURL = try XCTUnwrap(SanttyMobilePairingClient.webSocketURL(host: "127.0.0.1", port: port))
        let badClient = SanttyDaemonClient(webSocketURL: wsURL, bearerToken: "invalid-token", displayName: "Bad")
        defer { Task { await badClient.disconnect() } }
        do {
            _ = try await badClient.daemonInfo()
            XCTFail("Unauthenticated WebSocket connection should fail")
        } catch {
            // Expected 401 failure.
        }

        // Connect over WebSocket with paired Bearer token.
        let mobileClient = SanttyDaemonClient(webSocketURL: wsURL, bearerToken: paired.token, displayName: "Test iPhone")
        defer { Task { await mobileClient.disconnect() } }

        let info = try await mobileClient.daemonInfo()
        XCTAssertEqual(info.daemonID, paired.daemonID)
        XCTAssertEqual(info.protocolVersion, SanttyDaemonVersion.protocolVersion)

        // Mobile client must NOT be allowed to call local-only mobile management RPCs.
        do {
            _ = try await mobileClient.mobileStatus()
            XCTFail("Remote WebSocket client should not be permitted to call mobile.status")
        } catch {
            // Expected rejection.
        }

        // Workspace projection must reflect workspace.json without creating workspace.json.lock.
        let snapshot = try await mobileClient.workspaceSnapshot()
        XCTAssertTrue(snapshot.available)
        XCTAssertEqual(snapshot.workspaces.count, 1)
        XCTAssertEqual(snapshot.workspaces.first?.name, "Main Dev")
        XCTAssertEqual(snapshot.workspaces.first?.tabs.first?.title, "Backend")
        XCTAssertEqual(snapshot.workspaces.first?.tabs.first?.panes.count, 3)
        XCTAssertEqual(snapshot.workspaces.first?.tabs.first?.panes[0].herdr?.address, "t1")
        XCTAssertEqual(snapshot.workspaces.first?.tabs.first?.panes[1].agentSession?.threadID, threadID)
        XCTAssertEqual(snapshot.workspaces.first?.tabs.first?.panes[2].kind, .localTerminal)
        let expectedLayout = MobileWorkspaceLayoutNode.split(
            axis: .horizontal,
            children: [
                .panel(paneHerdrID),
                .split(
                    axis: .vertical,
                    children: [.panel(paneAgentID), .panel(paneLocalID)],
                    fractions: [0.48, 0.52]
                ),
            ],
            fractions: [0.55, 0.45]
        )
        XCTAssertEqual(snapshot.workspaces.first?.tabs.first?.layout, expectedLayout)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspaceFileURL.appendingPathExtension("lock").path))

        // Verify legacy snapshots without a `layout` key remain decodable.
        let legacyTabJSON = Data("""
        {"id":"\(tabID.uuidString)","title":"Legacy","focusedPaneID":null,"panes":[]}
        """.utf8)
        let legacyTab = try JSONDecoder().decode(MobileWorkspaceTab.self, from: legacyTabJSON)
        XCTAssertNil(legacyTab.layout)
        XCTAssertEqual(legacyTab.title, "Legacy")

        // Revoking the device from local client immediately drops the mobile connection.
        let afterRevoke = try await localClient.mobileRevokeDevice(deviceID: paired.deviceID)
        XCTAssertTrue(afterRevoke.devices.isEmpty)
    }

    func testHerdrBridgeTerminalStreamOverWebSocket() async throws {
        let hcExecutable: URL
        do { hcExecutable = try HerdrDaemonTransport.locateExecutable() }
        catch { throw XCTSkip("hc is required for the HerdrBridge WebSocket integration test") }

        let dir = try makeTempDir("herdr-ws")
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("HC_") }
        env["HC_SESSION"] = "mobile-test"
        env["HC_SOCKET"] = dir.appendingPathComponent("core.sock").path
        env["XDG_STATE_HOME"] = dir.appendingPathComponent("state").path
        env["XDG_CONFIG_HOME"] = dir.appendingPathComponent("config").path
        env["XDG_RUNTIME_DIR"] = dir.path
        let isolatedEnv = env

        defer {
            let stop = Process()
            stop.executableURL = hcExecutable
            stop.arguments = ["server", "stop"]
            stop.environment = isolatedEnv
            stop.standardOutput = FileHandle.nullDevice
            stop.standardError = FileHandle.nullDevice
            try? stop.run()
            stop.waitUntilExit()
            try? FileManager.default.removeItem(at: dir)
        }

        let socketPath = dir.appendingPathComponent("santtyd.sock").path
        let threadStore = AgentThreadStore(baseDirectory: dir.appendingPathComponent("threads"))
        let manager = AgentRuntimeManager(threadStore: threadStore, isInProcess: false, socketPath: socketPath)
        let server = SanttyDaemonServer(
            socketPath: socketPath,
            manager: manager,
            mobileConfigURL: dir.appendingPathComponent("mobile.json"),
            workspaceFileURL: dir.appendingPathComponent("workspace.json"),
            herdrExecutableOverride: hcExecutable.path,
            herdrEnvironment: isolatedEnv
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let localClient = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await localClient.disconnect() } }

        let port = UInt16.random(in: 49200...59900)
        _ = try await localClient.mobileConfigure(.init(enabled: true, bindHost: "127.0.0.1", port: port))
        let pairInfo = try await localClient.mobileCreatePairing()
        let paired = try await SanttyMobilePairingClient.pair(
            host: "127.0.0.1",
            port: port,
            pairingCode: pairInfo.payload.pairingCode,
            deviceName: "iOS Term Test"
        )

        let wsURL = try XCTUnwrap(SanttyMobilePairingClient.webSocketURL(host: "127.0.0.1", port: port))
        let mobileClient = SanttyDaemonClient(webSocketURL: wsURL, bearerToken: paired.token, displayName: "iOS Term Test")
        defer { Task { await mobileClient.disconnect() } }

        let herdrStatus = try await mobileClient.herdrStatus()
        XCTAssertTrue(herdrStatus.available)
        XCTAssertNotNil(herdrStatus.coreID)

        let created = try await mobileClient.herdrTerminalRun(workingDirectory: dir.path)
        XCTAssertTrue(created.terminal.isLive)

        let attached = try await mobileClient.herdrTerminalAttach(
            HerdrBridgeTerminalAttachParams(
                coreID: created.terminal.coreID,
                address: created.terminal.address,
                remote: false,
                cols: 80,
                rows: 24,
                historyLines: 200,
                observe: false
            )
        )

        let marker = "SANTTY_IOS_BRIDGE_OK_\(UUID().uuidString.prefix(8))"
        let expectation = XCTestExpectation(description: "Received marker over binary WebSocket channel")
        final class OutputRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var buffer = Data()
            private var done = false
            func append(_ data: Data, marker: String) -> Bool {
                lock.withLock {
                    buffer.append(data)
                    if !done, String(decoding: buffer, as: UTF8.self).contains(marker) {
                        done = true
                        return true
                    }
                    return false
                }
            }
        }
        let recorder = OutputRecorder()

        await mobileClient.registerBinaryChannel(attached.channel) { result in
            guard case let .success(frame) = result, frame.kind == HerdrBridgeFrame.Kind.data else { return }
            let byteCount = frame.payload.count
            if byteCount > 0 {
                Task {
                    try? await mobileClient.sendBinaryFrame(
                        HerdrBridgeFrame(
                            channel: attached.channel,
                            kind: HerdrBridgeFrame.Kind.credit,
                            payload: HerdrBridgeFrame.creditPayload(bytes: byteCount)
                        )
                    )
                }
            }
            if recorder.append(frame.payload, marker: marker) {
                expectation.fulfill()
            }
        }

        // Send command over binary channel (kind 0).
        try await mobileClient.sendBinaryFrame(
            HerdrBridgeFrame(
                channel: attached.channel,
                kind: HerdrBridgeFrame.Kind.data,
                payload: Data("echo \(marker)\r".utf8)
            )
        )

        await fulfillment(of: [expectation], timeout: 10)
        await mobileClient.herdrTerminalDetach(channel: attached.channel)
        try await mobileClient.herdrTerminalKill(
            coreID: created.terminal.coreID,
            address: created.terminal.address,
            remote: false
        )
    }

    func testServerManagedModelCatalogProbeAndFavoritesSyncAcrossClients() async throws {
        final class MockProbeAdapter: AgentProviderAdapter, @unchecked Sendable {
            let providerID: NativeAgentProviderID
            let models: [NativeAgentModelInfo]
            let events: AsyncStream<AgentSessionEvent>
            private let continuation: AsyncStream<AgentSessionEvent>.Continuation

            init(providerID: NativeAgentProviderID, models: [NativeAgentModelInfo]) {
                self.providerID = providerID
                self.models = models
                let (stream, cont) = AsyncStream<AgentSessionEvent>.makeStream()
                self.events = stream
                self.continuation = cont
            }

            func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
                AgentSessionStartResult(
                    sessionID: "probe-\(providerID.rawValue)",
                    serverName: providerID.rawValue,
                    serverVersion: "1.0",
                    capabilities: NativeAgentCapabilities(supportsModelSelection: true),
                    models: models,
                    selectedModelID: models.first?.id,
                    selectedReasoningEffort: models.first?.defaultReasoningID,
                    didFallbackToNewSession: false
                )
            }

            func sendPrompt(_ request: AgentPromptRequest) async throws {}
            func cancelTurn() async throws {}
            func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {}
            func setModel(_ modelID: String, reasoningEffort: String?) async throws {}
            func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {}
            func stop() async { continuation.finish() }
        }

        let dir = try makeTempDir("model-catalog")
        defer { try? FileManager.default.removeItem(at: dir) }

        let codexModels = [
            NativeAgentModelInfo(
                id: "gpt-5.4",
                displayName: "GPT-5.4",
                reasoningOptions: [.init(id: "low"), .init(id: "medium"), .init(id: "high")],
                defaultReasoningID: "medium"
            ),
            NativeAgentModelInfo(id: "gpt-5.4-mini", displayName: "GPT-5.4 Mini"),
        ]
        let claudeModels = [
            NativeAgentModelInfo(id: "claude-sonnet-4-6", displayName: "Claude Sonnet 4.6"),
        ]

        let socketPath = dir.appendingPathComponent("santtyd.sock").path
        let threadsDir = dir.appendingPathComponent("threads")
        let threadStore = AgentThreadStore(baseDirectory: threadsDir)
        let manager = AgentRuntimeManager(
            threadStore: threadStore,
            isInProcess: false,
            socketPath: socketPath,
            adapterFactory: { spec in
                if spec.providerID == .claudeCode {
                    return MockProbeAdapter(providerID: .claudeCode, models: claudeModels)
                }
                return MockProbeAdapter(providerID: spec.providerID, models: codexModels)
            },
            providerAvailabilityProbe: {
                [
                    AgentProviderAvailability(
                        providerID: .codex,
                        displayName: "Codex",
                        protocolKind: .codexAppServer,
                        executableName: "codex",
                        defaultArguments: [],
                        installed: true,
                        resolvedExecutablePath: "/usr/bin/true"
                    ),
                    AgentProviderAvailability(
                        providerID: .claudeCode,
                        displayName: "Claude Code",
                        protocolKind: .acp,
                        executableName: "claude-agent-acp",
                        defaultArguments: [],
                        installed: true,
                        resolvedExecutablePath: "/usr/bin/true"
                    ),
                ]
            }
        )
        let server = SanttyDaemonServer(
            socketPath: socketPath,
            manager: manager,
            mobileConfigURL: dir.appendingPathComponent("mobile.json"),
            workspaceFileURL: dir.appendingPathComponent("workspace.json")
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let localClient = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await localClient.disconnect() } }

        let port = UInt16.random(in: 49200...59900)
        _ = try await localClient.mobileConfigure(.init(enabled: true, bindHost: "127.0.0.1", port: port))
        let pairInfo = try await localClient.mobileCreatePairing()
        let paired = try await SanttyMobilePairingClient.pair(
            host: "127.0.0.1",
            port: port,
            pairingCode: pairInfo.payload.pairingCode,
            deviceName: "Catalog iPhone"
        )

        let wsURL = try XCTUnwrap(SanttyMobilePairingClient.webSocketURL(host: "127.0.0.1", port: port))
        let mobileClient = SanttyDaemonClient(webSocketURL: wsURL, bearerToken: paired.token, displayName: "Catalog iPhone")
        defer { Task { await mobileClient.disconnect() } }

        // Subscribe on mobile client and verify server pushes both probe & favorite updates.
        let catalogStream = await mobileClient.subscribeModelCatalog()
        let sawProbedAndFavorited = XCTestExpectation(description: "Mobile subscriber received probed models and synced favorite")
        let collector = Task {
            for await snap in catalogStream {
                if snap.models(for: .claudeCode).map(\.id) == ["claude-sonnet-4-6"],
                   snap.favoriteKeys.contains("codex::gpt-5.4") {
                    sawProbedAndFavorited.fulfill()
                    break
                }
            }
        }
        defer { collector.cancel() }

        // Wait briefly for initial subscription handshake.
        try await Task.sleep(for: .milliseconds(100))

        // 1. Mobile probes Claude models on the host -> server probes adapter, caches & broadcasts.
        let afterProbe = try await mobileClient.probeProviderModels(providerID: .claudeCode)
        XCTAssertEqual(afterProbe.models(for: .claudeCode).map(\.id), ["claude-sonnet-4-6"])

        // 2. Local client updates Codex catalog & stars a model -> server persists & pushes to mobile.
        _ = try await localClient.updateModelCatalogCache(providerID: .codex, models: codexModels)
        let afterFav = try await localClient.setModelFavorite(
            providerID: .codex,
            modelID: "gpt-5.4",
            isFavorite: true
        )
        XCTAssertTrue(afterFav.favoriteKeys.contains("codex::gpt-5.4"))

        await fulfillment(of: [sawProbedAndFavorited], timeout: 5)

        // 3. Verify persistence across restart by reading fresh store from disk.
        let reloaded = AgentModelCatalogStore(directory: threadsDir)
        let diskSnap = await reloaded.currentSnapshot()
        XCTAssertEqual(diskSnap.models(for: .codex).map(\.id), ["gpt-5.4", "gpt-5.4-mini"])
        XCTAssertEqual(diskSnap.models(for: .claudeCode).map(\.id), ["claude-sonnet-4-6"])
        XCTAssertEqual(diskSnap.favorites, [AgentModelFavorite(providerID: .codex, modelID: "gpt-5.4")])
    }

    func testPersistentHostIDSurvivesRestartAndLegacyUpgrade() async throws {
        let dir = try makeTempDir("hostid")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("mobile-server.json")

        // 1. Legacy mobile-server.json without `hostID` upgrades cleanly and persists a stable hostID.
        let legacyJSON = """
        {
          "bindHost": "0.0.0.0",
          "devices": [],
          "enabled": true,
          "port": 47821
        }
        """
        try Data(legacyJSON.utf8).write(to: configURL, options: .atomic)

        let store1 = MobileAuthStore(configURL: configURL)
        let generatedHostID = await store1.persistentHostID()
        XCTAssertFalse(generatedHostID.isEmpty)

        // 2. Reloading after daemon restart keeps the exact same hostID.
        let store2 = MobileAuthStore(configURL: configURL)
        let reloadedHostID = await store2.persistentHostID()
        XCTAssertEqual(reloadedHostID, generatedHostID)
    }

    func testBonjourTXTRecordRoundTripAndEndpointClassification() {
        let hostID = "8F4E62B0-1234-4567-89AB-CDEF01234567"
        let encoded = MobileWebSocketServer.buildBonjourTXTRecord(hostID: hostID, protocolVersion: 7)
        let parsed = MobileWebSocketServer.parseBonjourTXTRecord(encoded)
        XCTAssertEqual(parsed["hid"], hostID)
        XCTAssertEqual(parsed["v"], "7")

        XCTAssertEqual(MobileAuthStore.classifyEndpointKind(for: "192.168.1.25"), .lan)
        XCTAssertEqual(MobileAuthStore.classifyEndpointKind(for: "10.0.0.8"), .lan)
        XCTAssertEqual(MobileAuthStore.classifyEndpointKind(for: "172.16.4.2"), .lan)
        XCTAssertEqual(MobileAuthStore.classifyEndpointKind(for: "macbook.local"), .lan)
        XCTAssertEqual(MobileAuthStore.classifyEndpointKind(for: "100.64.12.9"), .tailscale)
        XCTAssertEqual(MobileAuthStore.classifyEndpointKind(for: "macbook.tail1234.ts.net"), .tailscale)
        XCTAssertEqual(MobileAuthStore.classifyEndpointKind(for: "santty.example.com"), .custom)
    }

    func testAuthenticatedMobileEndpointsRPCAndPersistentHostIDAcrossRestarts() async throws {
        let dir = try makeTempDir("endpoints")
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("santtyd.sock").path
        let mobileConfigURL = dir.appendingPathComponent("mobile-server.json")
        let threadsDir = dir.appendingPathComponent("threads")
        let port = UInt16.random(in: 49200...59900)

        // Start server instance #1 and pair a mobile device.
        let manager1 = AgentRuntimeManager(threadStore: AgentThreadStore(baseDirectory: threadsDir), isInProcess: false, socketPath: socketPath)
        let server1 = SanttyDaemonServer(
            socketPath: socketPath,
            manager: manager1,
            mobileConfigURL: mobileConfigURL,
            workspaceFileURL: dir.appendingPathComponent("workspace.json")
        )
        try await server1.start()

        let local1 = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let status1 = try await local1.mobileConfigure(.init(enabled: true, bindHost: "127.0.0.1", port: port))
        let hostID1 = try XCTUnwrap(status1.hostID)
        XCTAssertFalse(hostID1.isEmpty)

        let pairCreated = try await local1.mobileCreatePairing()
        XCTAssertEqual(pairCreated.payload.hostID, hostID1)

        let paired = try await SanttyMobilePairingClient.pair(
            host: "127.0.0.1",
            port: port,
            pairingCode: pairCreated.payload.pairingCode,
            deviceName: "Roaming iPhone"
        )
        XCTAssertEqual(paired.hostID, hostID1)
        XCTAssertNotNil(paired.endpoints)

        let wsURL = try XCTUnwrap(SanttyMobilePairingClient.webSocketURL(host: "127.0.0.1", port: port))
        let mobile1 = SanttyDaemonClient(webSocketURL: wsURL, bearerToken: paired.token, displayName: "Roaming iPhone")
        let info1 = try await mobile1.daemonInfo()
        XCTAssertEqual(info1.hostID, hostID1)

        // Authenticated mobile client CAN call mobile.endpoints (unlike local-only mobile.status).
        let epResult = try await mobile1.mobileEndpoints()
        XCTAssertEqual(epResult.hostID, hostID1)
        XCTAssertEqual(epResult.port, port)

        await mobile1.disconnect()
        await local1.disconnect()
        await server1.stop()

        // Start server instance #2 (new ephemeral daemonID, same mobile-server.json).
        let manager2 = AgentRuntimeManager(threadStore: AgentThreadStore(baseDirectory: threadsDir), isInProcess: false, socketPath: socketPath)
        let server2 = SanttyDaemonServer(
            socketPath: socketPath,
            manager: manager2,
            mobileConfigURL: mobileConfigURL,
            workspaceFileURL: dir.appendingPathComponent("workspace.json")
        )
        try await server2.start()
        defer { Task { await server2.stop() } }

        // Existing token still authenticates without re-pairing and sees the exact same hostID.
        let mobile2 = SanttyDaemonClient(webSocketURL: wsURL, bearerToken: paired.token, displayName: "Roaming iPhone")
        defer { Task { await mobile2.disconnect() } }
        let info2 = try await mobile2.daemonInfo()
        XCTAssertNotEqual(info2.daemonID, info1.daemonID)
        XCTAssertEqual(info2.hostID, hostID1)
    }

    func testHerdrBridgeParsesRealHerdrCoreJSONRPCEventStream() async throws {
        let bridge = HerdrBridge()
        let coreID = "core-local"
        let coreName = "Mac"

        // 1. created event adds a live terminal.
        let createdLine = Data("""
        {"method":"event","params":{"seq":1,"terminal":"t1b6","type":"created","data":{"address":"t1b6","pid":1234,"title":"codex","cwd":"/tmp","state":"live","cols":80,"rows":24}}}
        """.utf8)
        await bridge.handleEventLine(createdLine, localCoreID: coreID, localCoreName: coreName)
        var cached = await bridge.cachedTerminalsForTesting()
        XCTAssertEqual(cached["t1b6"]?.isLive, true)
        XCTAssertEqual(cached["t1b6"]?.title, "codex")

        // 2. status event updates both root status and child records.
        let statusLine = Data("""
        {"method":"event","params":{"seq":2,"terminal":"t1b6","type":"status","data":{"status":{"app":"codex","state":"working","title":"Reviewing"},"records":{"sub1":{"app":"claude","state":"blocked","msg":"Need approval"}},"reported":true}}}
        """.utf8)
        await bridge.handleEventLine(statusLine, localCoreID: coreID, localCoreName: coreName)
        cached = await bridge.cachedTerminalsForTesting()
        XCTAssertEqual(cached["t1b6"]?.status?.state, "working")
        XCTAssertEqual(cached["t1b6"]?.records?["sub1"]?.state, "blocked")

        // 3. stale sequence event is ignored.
        let staleLine = Data("""
        {"method":"event","params":{"seq":2,"terminal":"t1b6","type":"title","data":{"title":"stale"}}}
        """.utf8)
        await bridge.handleEventLine(staleLine, localCoreID: coreID, localCoreName: coreName)
        cached = await bridge.cachedTerminalsForTesting()
        XCTAssertEqual(cached["t1b6"]?.title, "codex")

        // 4. finished event marks terminal non-live immediately.
        let finishedLine = Data("""
        {"method":"event","params":{"seq":3,"terminal":"t1b6","type":"finished","data":{"exit_code":0,"reason":"exited"}}}
        """.utf8)
        await bridge.handleEventLine(finishedLine, localCoreID: coreID, localCoreName: coreName)
        cached = await bridge.cachedTerminalsForTesting()
        XCTAssertEqual(cached["t1b6"]?.state, "finished")
        XCTAssertEqual(cached["t1b6"]?.isLive, false)
        XCTAssertEqual(cached["t1b6"]?.exitCode, 0)

        // 5. lost event keeps state=="live" with non-nil reason -> isLive must be false.
        let created2 = Data("""
        {"method":"event","params":{"seq":4,"terminal":"t2","type":"created","data":{"address":"t2","title":"zsh","cwd":"/tmp","state":"live","cols":80,"rows":24}}}
        """.utf8)
        await bridge.handleEventLine(created2, localCoreID: coreID, localCoreName: coreName)
        let lostLine = Data("""
        {"method":"event","params":{"seq":5,"terminal":"t2","type":"lost","data":{"reason":"disconnected"}}}
        """.utf8)
        await bridge.handleEventLine(lostLine, localCoreID: coreID, localCoreName: coreName)
        cached = await bridge.cachedTerminalsForTesting()
        XCTAssertEqual(cached["t2"]?.state, "live")
        XCTAssertEqual(cached["t2"]?.reason, "disconnected")
        XCTAssertEqual(cached["t2"]?.isLive, false)

        // 6. removed event deletes terminal from cache.
        let removedLine = Data("""
        {"method":"event","params":{"seq":6,"terminal":"t1b6","type":"removed","data":{}}}
        """.utf8)
        await bridge.handleEventLine(removedLine, localCoreID: coreID, localCoreName: coreName)
        cached = await bridge.cachedTerminalsForTesting()
        XCTAssertNil(cached["t1b6"])

        // 7. missed event replaces snapshot completely.
        let missedLine = Data("""
        {"method":"missed","params":{"seq":10,"terminals":[{"address":"t9","title":"fresh","cwd":"/tmp","state":"live","cols":100,"rows":30}]}}
        """.utf8)
        await bridge.handleEventLine(missedLine, localCoreID: coreID, localCoreName: coreName)
        cached = await bridge.cachedTerminalsForTesting()
        XCTAssertEqual(Set(cached.keys), ["t9"])
        XCTAssertEqual(cached["t9"]?.isLive, true)
    }
}
