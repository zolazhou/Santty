import AppKit
import XCTest

@testable import Santty

final class CLITests: XCTestCase {
    @MainActor
    func testInstanceDiscoveryUsesLiveHintOrUniqueCandidateAndRejectsAmbiguity() throws {
        func probe(_ path: String) throws -> CLIResponse {
            if path == "stale" { throw CLIError("Socket closed") }
            return CLIResponse(tabs: [])
        }
        XCTAssertEqual(try CLIInstanceDiscovery.resolve(explicit: "chosen", inherited: nil, candidates: []) { _ in
            XCTFail("An explicit socket must not probe other instances")
            return CLIResponse()
        }, "chosen")
        XCTAssertEqual(try CLIInstanceDiscovery.resolve(explicit: nil, inherited: "live", candidates: ["other"], probe: probe), "live")
        XCTAssertEqual(try CLIInstanceDiscovery.resolve(explicit: nil, inherited: "stale", candidates: ["live"], probe: probe), "live")
        XCTAssertThrowsError(try CLIInstanceDiscovery.resolve(explicit: nil, inherited: "stale", candidates: ["first", "second"], probe: probe))
        XCTAssertThrowsError(try CLIInstanceDiscovery.resolve(explicit: nil, inherited: "stale", candidates: [], probe: probe))
    }

    @MainActor
    func testPaneNamesStaySeparateFromTitlesAndSurvivePanePresentationChanges() throws {
        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        let paneID = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.debugSetPaneTitle("zsh", for: paneID)
        workspace.debugSetFocusedPaneName("  API 中文  ")
        func pane() throws -> CLIPane {
            try XCTUnwrap(workspace.handleCLIRequest(CLIRequest(command: "list"))
                .tabs?.flatMap(\.panes).first { $0.id == paneID })
        }
        XCTAssertEqual(try pane().name, "API 中文")
        workspace.debugSetPaneTitle("swift run", for: paneID)
        XCTAssertEqual(try pane().name, "API 中文")
        XCTAssertEqual(try pane().title, "swift run")
        workspace.debugSplitFocusedPane(along: .horizontal)
        workspace.debugFocusPane(withID: paneID)
        workspace.debugPerformCommand(withID: "pane.move.right")
        workspace.debugToggleFloatingPane()
        XCTAssertEqual(try pane().name, "API 中文")
        XCTAssertNil(try pane().rect)
        workspace.debugToggleFloatingPane()
        workspace.debugDetachFocusedPane()
        XCTAssertEqual(try pane().name, "API 中文")
        XCTAssertNil(try pane().rect)
        workspace.debugToggleDetachedPane(at: 0)
        workspace.debugAttachFocusedDetachedPane()
        workspace.debugFocusPane(withID: paneID)
        workspace.debugPerformCommand(withID: "pane.browser.convert")
        XCTAssertEqual(try pane().name, "API 中文")
        XCTAssertEqual(try pane().kind, "browser")
        workspace.debugPerformCommand(withID: "pane.terminal.convert")
        XCTAssertEqual(try pane().name, "API 中文")

        let named = try pane()
        let encoded = try JSONEncoder().encode(named)
        XCTAssertEqual(try JSONDecoder().decode(CLIPane.self, from: encoded).name, "API 中文")
        workspace.debugSetFocusedPaneName(" \n ")
        let unnamed = try pane()
        XCTAssertNil(unnamed.name)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(unnamed)) as? [String: Any])
        XCTAssertTrue(json["name"] is NSNull)
        var legacy = json
        legacy.removeValue(forKey: "name")
        legacy.removeValue(forKey: "rect")
        let decoded = try JSONDecoder().decode(CLIPane.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(decoded.name)
        XCTAssertNil(decoded.rect)
    }

    func testSearchThenReadUsesTheSameLineNumbers() throws {
        let text = "ready\nError: first\n\nerror: second\nregex.* is literal\n完成\n"
        let paneID = UUID()
        let search = try CLITextSnapshot.response(
            text,
            request: CLIRequest(
                command: "search", paneID: paneID, query: "error", ignoreCase: true, limit: 1))
        XCTAssertEqual(search.matches?.map(\.line), [2])
        XCTAssertEqual(search.matches?.first?.text, "Error: first")
        XCTAssertEqual(search.totalMatches, 2)
        XCTAssertEqual(search.totalLines, 6)
        XCTAssertEqual(search.truncated, true)

        let range = try CLITextSnapshot.response(
            text,
            request: CLIRequest(
                command: "read", paneID: paneID, startLine: 2, endLine: 4))
        XCTAssertEqual(range.text, "Error: first\n\nerror: second")
        XCTAssertEqual(range.startLine, 2)
        XCTAssertEqual(range.endLine, 4)
        XCTAssertEqual(range.totalLines, search.totalLines)
        XCTAssertEqual(range.truncated, false)
        let tail = try CLITextSnapshot.response(
            text,
            request: CLIRequest(
                command: "read", paneID: paneID, tail: 2))
        XCTAssertEqual(tail.startLine, 5)
        XCTAssertEqual(tail.endLine, 6)
        let literal = try CLITextSnapshot.response(
            text,
            request: CLIRequest(
                command: "search", paneID: paneID, query: ".*"))
        XCTAssertEqual(literal.matches?.map(\.line), [5])
        let sensitive = try CLITextSnapshot.response(
            text,
            request: CLIRequest(
                command: "search", paneID: paneID, query: "error"))
        XCTAssertEqual(sensitive.matches?.map(\.line), [4])
        let missing = try CLITextSnapshot.response(
            text,
            request: CLIRequest(
                command: "search", paneID: paneID, query: "missing"))
        XCTAssertEqual(missing.matches?.count, 0)
        XCTAssertEqual(missing.totalMatches, 0)
        XCTAssertEqual(missing.truncated, false)
    }

    func testRangesAndSearchRespectBoundaries() throws {
        let paneID = UUID()
        let empty = try CLITextSnapshot.response(
            "",
            request: CLIRequest(
                command: "search", paneID: paneID, query: "x"))
        XCTAssertEqual(empty.totalLines, 0)
        let clamped = try CLITextSnapshot.response(
            "one\ntwo",
            request: CLIRequest(
                command: "read", paneID: paneID, startLine: 2, endLine: 100))
        XCTAssertEqual(clamped.text, "two")
        XCTAssertEqual(clamped.endLine, 2)
        XCTAssertThrowsError(
            try CLITextSnapshot.response(
                "one",
                request: CLIRequest(
                    command: "read", paneID: paneID, startLine: 2, endLine: 3)))
        for request in [
            CLIRequest(command: "read", paneID: paneID, startLine: 0, endLine: 3),
            CLIRequest(command: "read", paneID: paneID, startLine: 3, endLine: 2),
            CLIRequest(command: "read", paneID: paneID, startLine: 1),
            CLIRequest(command: "read", paneID: paneID, startLine: 1, endLine: Int.max),
            CLIRequest(command: "read", paneID: paneID, tail: 5, startLine: 1, endLine: 3),
            CLIRequest(command: "search", paneID: paneID, query: ""),
            CLIRequest(command: "search", paneID: paneID, query: "a\nb"),
            CLIRequest(command: "search", paneID: paneID, query: "x", limit: 0),
            CLIRequest(command: "list", startLine: 1, endLine: 2),
        ] {
            XCTAssertThrowsError(try request.validate())
        }
        let huge = "x" + String(repeating: "😀", count: 100_000)
        let search = try CLITextSnapshot.response(
            huge + "\nx",
            request: CLIRequest(
                command: "search", paneID: paneID, query: "x"))
        XCTAssertEqual(search.totalMatches, 2)
        XCTAssertEqual(search.matches?.count, 1)
        XCTAssertEqual(search.matches?.first?.truncated, true)
        XCTAssertEqual(search.truncated, true)
        let range = try CLITextSnapshot.response(
            huge,
            request: CLIRequest(
                command: "read", paneID: paneID, startLine: 1, endLine: 1))
        XCTAssertEqual(range.text, search.matches?.first?.text)
        XCTAssertLessThanOrEqual(try XCTUnwrap(range.text).utf8.count, CLITextSnapshot.maximumBytes)
        XCTAssertFalse(try XCTUnwrap(range.text).contains("�"))
        XCTAssertEqual(range.startLine, 1)
        XCTAssertEqual(range.endLine, 1)
        XCTAssertEqual(range.truncated, true)
    }

    func testLimitsPreserveBlankLinesAndUnicode() throws {
        let response = try CLITextSnapshot.response(
            "old\n中文\n\nlast\n\n", request: CLIRequest(command: "read", paneID: UUID(), tail: 3))
        XCTAssertEqual(response.text, "中文\n\nlast")
        XCTAssertEqual(response.truncated, true)
        let large = try CLITextSnapshot.response(
            String(repeating: "😀", count: 100_000),
            request: CLIRequest(command: "read", paneID: UUID(), tail: 1))
        XCTAssertLessThanOrEqual(try XCTUnwrap(large.text).utf8.count, CLITextSnapshot.maximumBytes)
        XCTAssertFalse(try XCTUnwrap(large.text).contains("�"))
        XCTAssertEqual(large.truncated, true)
        XCTAssertEqual(
            try CLITextSnapshot.response(
                "", request: CLIRequest(command: "read", paneID: UUID(), tail: 1)
            ).text, "")
        XCTAssertThrowsError(try CLIRequest(command: "read", paneID: UUID(), tail: 0).validate())
        XCTAssertThrowsError(
            try CLIRequest(command: "read", paneID: UUID(), tail: 10_001).validate())
        XCTAssertThrowsError(try CLIRequest(command: "read").validate())
        XCTAssertThrowsError(try CLIRequest(command: "execute").validate())
    }

    @MainActor
    func testListsInactiveTabsAndRejectsUnknownOrBrowserPanesWithoutChangingFocus() throws {
        let workspace = WorkspaceViewController()
        _ = workspace.view
        workspace.debugNewTab()
        let selected = workspace.debugSelectedTabID
        let pane = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.debugPerformCommand(withID: "pane.browser.convert")
        let response = try workspace.handleCLIRequest(CLIRequest(command: "list"))
        XCTAssertEqual(response.tabs?.filter { $0.region != "sidebar" }.count, 2)
        XCTAssertEqual(response.tabs?.filter(\.isSelected).count, 1)
        XCTAssertThrowsError(
            try workspace.handleCLIRequest(CLIRequest(command: "read", paneID: pane)))
        XCTAssertThrowsError(
            try workspace.handleCLIRequest(CLIRequest(command: "read", paneID: UUID())))
        XCTAssertEqual(workspace.debugSelectedTabID, selected)
        XCTAssertEqual(workspace.debugFocusedPaneID, pane)
    }

    @MainActor
    func testShellSetupEnablesCLIAccessOnlyAfterSuccessfulInstall() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appendingPathComponent(".local/bin/santty")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: link)
        var enabled = false
        func install() throws {
            try GeneralSettingsPane.installAndEnableCLI(homeURL: root) {
                XCTAssertTrue(CLIInstaller.isInstalled(homeURL: root))
                enabled = true
            }
        }

        XCTAssertThrowsError(try install())
        XCTAssertFalse(enabled)
        try FileManager.default.removeItem(at: link)
        try install()
        XCTAssertTrue(enabled)
        enabled = false
        try install()
        XCTAssertTrue(enabled)
    }

    func testInstallIsIdempotentAndProtectsExistingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Santty.app")
        let helper = app.appendingPathComponent("Contents/Helpers/santty")
        try FileManager.default.createDirectory(
            at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        XCTAssertFalse(CLIInstaller.isInstalled(appURL: app, homeURL: root))
        try CLIInstaller.install(appURL: app, homeURL: root)
        try CLIInstaller.install(appURL: app, homeURL: root)
        XCTAssertTrue(CLIInstaller.isInstalled(appURL: app, homeURL: root))
        let link = root.appendingPathComponent(".local/bin/santty")
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: link.path), helper.path)
        try FileManager.default.removeItem(at: link)
        try Data("keep".utf8).write(to: link)
        XCTAssertFalse(CLIInstaller.isInstalled(appURL: app, homeURL: root))
        XCTAssertThrowsError(try CLIInstaller.install(appURL: app, homeURL: root))
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "keep")
    }

    private static func runCLI(
        _ helper: URL, _ cliArguments: [String], input: Data? = nil, environment: [String: String] = [:]
    ) async throws -> (Int32, Data, Data) {
        try await Task.detached {
            let process = Process()
            process.executableURL = helper
            process.arguments = cliArguments
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            let stdin = Pipe()
            process.standardInput = stdin
            try process.run()
            if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
            try stdin.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (
                process.terminationStatus, data,
                errors.fileHandleForReading.readDataToEndOfFile()
            )
        }.value
    }

    func testServerAndThreadCommandsThroughInstalledLink() async throws {
        let root = URL(fileURLWithPath: "/tmp/santty-cli-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try CLIInstaller.install(homeURL: root)
        let link = root.appendingPathComponent(".local/bin/santty")
        let socket = root.appendingPathComponent("agent test.sock").path
        let env = ["SANTTY_CONTROL_SOCKET": root.appendingPathComponent("stale.sock").path,
                   "SANTTY_DAEMON_DATA_DIR": root.appendingPathComponent("threads").path,
                   "SANTTY_DAEMON_SOCKET": socket, "PATH": root.appendingPathComponent(".local/bin").path]
        let help = try await Self.runCLI(link, ["server", "--help"], environment: env)
        XCTAssertEqual(help.0, 0)
        XCTAssertTrue(String(decoding: help.1, as: UTF8.self).contains("santty server [COMMAND]"))
        let unknown = try await Self.runCLI(link, ["server", "nonexistent"], environment: env)
        XCTAssertEqual(unknown.0, 2)
        XCTAssertTrue(unknown.1.isEmpty)
        XCTAssertTrue(String(decoding: unknown.2, as: UTF8.self).contains("santty server help"))
        let stopped = try await Self.runCLI(link, ["server", "status", "--json"], environment: env)
        XCTAssertEqual(stopped.0, 1)
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: stopped.1) as? [String: Any])
        XCTAssertEqual(status["socketPath"] as? String, socket)
        XCTAssertEqual(status["running"] as? Bool, false)

        let offline = try await Self.runCLI(link, ["thread", "read", UUID().uuidString, "--json"], environment: env)
        XCTAssertEqual(offline.0, 1)
        let failure = try JSONDecoder().decode(CLIResponse.self, from: offline.1)
        XCTAssertEqual(failure.errorCode, "operation_failed")
        XCTAssertTrue(try XCTUnwrap(failure.error).contains("not running at \(socket)"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: socket))
        XCTAssertFalse(FileManager.default.fileExists(atPath: SanttyDaemonPaths.lockPath(forSocketPath: socket)))

        let standalone = root.appendingPathComponent("standalone")
        try FileManager.default.copyItem(at: link.resolvingSymlinksInPath(), to: standalone)
        let missing = try await Self.runCLI(standalone, ["server", "version"], environment: env)
        XCTAssertEqual(missing.0, 127)
        XCTAssertTrue(missing.1.isEmpty)
        XCTAssertTrue(String(decoding: missing.2, as: UTF8.self).contains("santtyd"))

        // The foreground proxy must pass binary stdin and stdout through untouched.
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("santtyd"), withDestinationURL: URL(fileURLWithPath: "/bin/cat")
        )
        let bytes = Data([0x00, 0xFF, 0x20, 0x0A])
        let forwarded = try await Self.runCLI(standalone, ["server"], input: bytes, environment: env)
        XCTAssertEqual(forwarded.0, 0)
        XCTAssertEqual(forwarded.1, bytes)
        XCTAssertTrue(forwarded.2.isEmpty)

        let store = AgentThreadStore(baseDirectory: root.appendingPathComponent("threads"))
        let id = UUID()
        try await store.saveThread(PersistedAgentThread(
            summary: AgentThreadSummary(id: id, title: "Saved", workingDirectory: root.path,
                                        activeProviderID: .codex, turnCount: 2, lastPreview: ""),
            providerBindings: [:],
            turns: ["One", "第二轮"].map {
                PersistedAgentTurn(from: AgentTurn(id: $0, providerID: .codex, userText: $0, status: .completed(.endTurn)))
            }
        ))
        let server = try await TestDaemon(home: root, socket: socket, data: store.baseDirectory)
        defer { server.stop() }
        let client = SanttyDaemonClient(socketPath: socket, autoLaunch: false)
        defer { Task { await client.disconnect() } }
        let args = ["thread", "read", id.uuidString, "--start-turn", "2", "--json"]
        let read = try await Self.runCLI(link, args, environment: env)
        XCTAssertEqual(read.0, 0, String(decoding: read.2, as: UTF8.self))
        let response = try JSONDecoder().decode(CLIResponse.self, from: read.1)
        XCTAssertEqual(response.version, 2)
        XCTAssertEqual(response.threadID, id)
        XCTAssertEqual(response.startTurn, 2)
        XCTAssertEqual(response.endTurn, 2)
        XCTAssertEqual(response.totalTurns, 2)
        let text = try XCTUnwrap(response.text)
        XCTAssertTrue(text.contains("第二轮"))
        XCTAssertFalse(text.contains("One"))
        let nested = try await Self.runCLI(link, ["server"] + args + ["--socket", socket],
                                      environment: ["SANTTY_DAEMON_SOCKET": "/tmp/unused-\(id).sock"])
        XCTAssertEqual(nested.1, read.1)
        for (arguments, code) in [
            (["thread", "read", UUID().uuidString], "thread_not_found"),
            (["thread", "read", id.uuidString, "--start-turn", "2", "--start-turn", "1"], "invalid_request"),
            (["thread", "read", id.uuidString, "--start-turn", "3"], "invalid_request"),
            (["thread", "read", id.uuidString, "--start-turn", "1", "--end-turn", "1001"], "invalid_request")
        ] {
            let result = try await Self.runCLI(link, arguments + ["--json"], environment: env)
            XCTAssertEqual(result.0, 1)
            XCTAssertEqual(try JSONDecoder().decode(CLIResponse.self, from: result.1).errorCode, code)
        }
        let sessions = try await client.listRuntimeSessions()
        XCTAssertTrue(sessions.isEmpty)
    }

    func testThreadReadRejectsOldDaemonWithoutDrainingIt() async throws {
        let root = URL(fileURLWithPath: "/tmp/santty-old-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appendingPathComponent("daemon.sock").path
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw CLITransport.systemError("Create test socket") }
        defer { close(listener) }
        try UnixSocketSupport.withSocketAddress(socket) { address, length in
            guard Darwin.bind(listener, address, length) == 0, listen(listener, 1) == 0 else {
                throw CLITransport.systemError("Listen on test socket")
            }
        }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/santty")
        async let command = Self.runCLI(
            helper, ["thread", "read", UUID().uuidString, "--socket", socket, "--json"]
        )
        // Emulate a compatible but older binary. Record every RPC until the CLI disconnects.
        let methods = try await Task.detached {
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 5000) > 0 else { throw CLIError("No daemon connection") }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { throw CLITransport.systemError("Accept test connection") }
            CLITransport.configure(fd)
            let connection = UnixSocketLineConnection(fd: fd)
            defer { connection.close() }
            var methods: [String] = []
            for await line in connection.incomingLines {
                let rpc = try JSONDecoder().decode(SanttyDaemonRPCRequest.self, from: line)
                methods.append(rpc.method)
                let reply: SanttyDaemonRPCResponse
                if rpc.method == SanttyDaemonMethod.daemonHello {
                    let info = AgentDaemonInfo(
                        daemonID: "older", protocolVersion: SanttyDaemonVersion.protocolVersion,
                        binaryVersion: "0.0.1", pid: getpid(), socketPath: socket, isInProcess: false,
                        activeSessionCount: 1, runningTurnCount: 1, isDraining: false
                    )
                    reply = SanttyDaemonRPCResponse(id: rpc.id, result: try SanttyDaemonWireCodec.encodeValue(info))
                } else {
                    reply = SanttyDaemonRPCResponse(
                        id: rpc.id, error: SanttyDaemonRPCError(message: "Unknown method", kind: "unsupported")
                    )
                }
                try await connection.sendLine(JSONEncoder().encode(reply))
            }
            return methods
        }.value
        let result = try await command
        XCTAssertEqual(methods, [SanttyDaemonMethod.daemonHello, SanttyDaemonMethod.threadRead])
        XCTAssertEqual(result.0, 1)
        let failure = try JSONDecoder().decode(CLIResponse.self, from: result.1)
        XCTAssertEqual(failure.errorCode, "operation_failed")
        XCTAssertTrue(try XCTUnwrap(failure.error).contains("Update and restart it when idle"))
    }

    func testMachineMigrationTakesOnlySharedPermissionsAndDoesNotRestoreRevokedAccess() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let remote = HerdrRemote(id: "core", name: "Linux")
        let a = UUID(), b = UUID()
        let grant = CLIMachineGrant(remote: remote, workspaceIDs: [a, b])
        let old = "remoteCLI.\(a.uuidString).\(remote.id)"
        for suffix in [".read", ".control", ".input", ".relay"] {
            defaults.set(true, forKey: old + suffix)
        }
        let single = CLIMachineGrant(remote: remote, workspaceIDs: [a])
        single.migrateWorkspacePermissions(in: defaults)
        for suffix in [".read", ".control", ".input", ".relay"] {
            XCTAssertTrue(defaults.bool(forKey: single.key + suffix))
        }
        defaults.removeObject(forKey: grant.key + ".read")
        grant.migrateWorkspacePermissions(in: defaults)
        XCTAssertFalse(defaults.bool(forKey: grant.key + ".read"))
        defaults.removeObject(forKey: grant.key + ".read")
        defaults.set(true, forKey: "remoteCLI.\(b.uuidString).\(remote.id).read")
        defaults.set(true, forKey: "remoteCLI.\(b.uuidString).\(remote.id).control")
        grant.migrateWorkspacePermissions(in: defaults)
        XCTAssertTrue(defaults.bool(forKey: grant.key + ".read"))
        XCTAssertTrue(defaults.bool(forKey: grant.key + ".control"))
        XCTAssertFalse(defaults.bool(forKey: grant.key + ".input"))
        XCTAssertFalse(defaults.bool(forKey: grant.key + ".relay"))
        defaults.set(false, forKey: grant.key + ".read")
        grant.migrateWorkspacePermissions(in: defaults)
        XCTAssertFalse(defaults.bool(forKey: grant.key + ".read"))
    }

    @MainActor
    func testLocalDaemonInheritsGlobalPermissionsButRelayNeedsOptIn() async throws {
        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        let local = workspace.debugSelectedWorkspace
        XCTAssertTrue(workspace.createRemoteHerdrWorkspace(.init(id: "other", name: "Linux")))
        let router = CLICommandRouter()
        let origin = CLIOrigin(remoteID: nil, relay: false)
        let relay = CLIOrigin(remoteID: nil, relay: true)
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        var settings = previous
        settings["cliAccessEnabled"] = true
        settings["cliControlEnabled"] = true
        settings["cliInputEnabled"] = false
        settings[CLIMachineGrant.localKey + ".relay"] = false
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        let list = CLIRequest(command: "list")
        let result = await router.handle(list, workspace: workspace, origin: origin)
        XCTAssertEqual(result.tabs?.map(\.workspaceID), [local])
        let caps = await router.handle(CLIRequest(command: "capabilities"), workspace: workspace, origin: origin)
        XCTAssertEqual(caps.capabilities?.controlEnabled, true)
        XCTAssertEqual(caps.capabilities?.inputEnabled, false)
        let denied = await router.handle(list, workspace: workspace, origin: relay)
        XCTAssertEqual(denied.errorCode, "permission_denied")
        settings[CLIMachineGrant.localKey + ".relay"] = true
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        let paired = await router.handle(list, workspace: workspace, origin: relay)
        XCTAssertEqual(paired.tabs?.map(\.workspaceID), [local])
        settings["cliAccessEnabled"] = false
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        let disabled = await router.handle(list, workspace: workspace, origin: origin)
        XCTAssertEqual(disabled.errorCode, "permission_denied")
    }

    @MainActor
    func testReverseCLIThroughStdioRestrictsMachineAndRechecksPermissions() async throws {
        let home = URL(fileURLWithPath: "/tmp/santty-app-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try await TestDaemon(home: home)
        defer { daemon.stop() }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/santty")
        let client = SanttyDaemonClient(transport: .customStdio(executablePath: helper.path,
            arguments: ["server", "--connect", "--socket", daemon.socketPath],
            environment: ["SANTTY_HOME": home.path, "HOME": home.path]))
        defer { Task { await client.disconnect() } }
        let server = CLIControlServer()
        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        let localPane = try XCTUnwrap(workspace.debugFocusedPaneID)
        let remote = HerdrRemote(id: UUID().uuidString, name: "Linux")
        XCTAssertTrue(workspace.createRemoteHerdrWorkspace(remote))
        let first = workspace.debugSelectedWorkspace
        server.workspace = workspace
        let grant = try XCTUnwrap(workspace.cliMachines[remote.id])
        let pane = try XCTUnwrap(workspace.debugFocusedPaneID)
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        var settings = previous
        settings["cliAccessEnabled"] = true
        settings["cliControlEnabled"] = true
        settings["cliInputEnabled"] = true
        settings[grant.key + ".read"] = true
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        await server.registerAppControl(client: client, remoteID: remote.id, relay: false)
        func call(_ arguments: [String]) async throws -> CLIResponse {
            let (_, data, _) = try await Self.runCLI(helper, arguments + ["--json"], environment: [
                "SANTTY_TARGET": "app:" + CLIControlServer.appID.uuidString,
                "SANTTY_PANE_ID": pane.uuidString, "SANTTY_DAEMON_SOCKET": daemon.socketPath
            ])
            return try JSONDecoder().decode(CLIResponse.self, from: data)
        }
        let list = try await call(["list"])
        XCTAssertEqual(list.tabs?.map(\.workspaceID), [first], list.error ?? "")
        let local = try await call(["read", localPane.uuidString])
        XCTAssertEqual(local.errorCode, "permission_denied")
        let args = ["pane", "split", "self", "--direction", "right", "--type", "agents"]
        let denied = try await call(args)
        XCTAssertEqual(denied.errorCode, "permission_denied")
        settings[grant.key + ".control"] = true
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        let created = try await call(args)
        XCTAssertEqual(created.status, "created", created.error ?? "")
        let replay = try await call(args + ["--request-id", try XCTUnwrap(created.requestID)])
        XCTAssertEqual(replay.paneID, created.paneID)
        XCTAssertEqual(workspace.debugPaneIDsInTraversalOrder.count, 2)
        XCTAssertEqual(workspace.debugFocusedPaneID, pane)
        let input = try await call(["pane", "send-key", "self", "Enter"])
        XCTAssertEqual(input.errorCode, "permission_denied")
        let close = ["pane", "close", try XCTUnwrap(created.paneID).uuidString]
        let closed = try await call(close)
        XCTAssertEqual(closed.status, "closed")
        let closedAgain = try await call(close + ["--request-id", try XCTUnwrap(closed.requestID)])
        XCTAssertEqual(closedAgain.status, "closed")
        workspace.addSidebarWorkspaces(nil)
        let sidebar = try XCTUnwrap(workspace.cliTabSnapshots().first { $0.region == "sidebar" }?.panes.first)
        let outside = try await call(["read", sidebar.id.uuidString])
        XCTAssertEqual(outside.errorCode, "permission_denied")
        XCTAssertTrue(workspace.createRemoteHerdrWorkspace(.init(id: remote.id, name: "Renamed")))
        let second = workspace.debugSelectedWorkspace
        let secondPane = try XCTUnwrap(workspace.debugFocusedPaneID)
        XCTAssertTrue(workspace.createRemoteHerdrWorkspace(.init(id: UUID().uuidString, name: remote.name)))
        let otherPane = try XCTUnwrap(workspace.debugFocusedPaneID)
        let expanded = try await call(["list"])
        XCTAssertEqual(Set(try XCTUnwrap(expanded.tabs).compactMap(\.workspaceID)), [first, second])
        XCTAssertEqual(expanded.tabs?.count, 2)
        let renamed = try await call(["pane", "rename", secondPane.uuidString, "Shared"])
        XCTAssertNil(renamed.error, renamed.error ?? "")
        let other = try await call(["pane", "rename", otherPane.uuidString, "Outside"])
        XCTAssertEqual(other.errorCode, "permission_denied")
        settings[grant.key + ".read"] = false
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        let revoked = try await call(["list"])
        XCTAssertEqual(revoked.errorCode, "permission_denied")
    }

    @MainActor
    func testBundledCLIConnectsToWorkspace() async throws {
        let server = CLIControlServer.shared
        let previousWorkspace = server.workspace
        let defaults = UserDefaults.standard
        let previousArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var arguments = previousArguments
        arguments["cliAccessEnabled"] = true
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        server.workspace = workspace
        workspace.debugSetFocusedPaneName("API 中文")
        server.start()
        defer {
            server.stop()
            server.workspace = previousWorkspace
            defaults.setVolatileDomain(previousArguments, forName: UserDefaults.argumentDomain)
            server.start()
        }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/santty")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path))
        let path = CLITransport.socketPath
        func run(_ cliArguments: [String], input: Data? = nil) async throws -> (Int32, Data, Data) {
            try await Self.runCLI(helper, cliArguments + ["--socket", path], input: input)
        }
        let result = try await run(["list", "--json"])
        XCTAssertEqual(result.0, 0, String(decoding: result.2, as: UTF8.self))
        guard result.0 == 0 else { return }
        let response = try JSONDecoder().decode(CLIResponse.self, from: result.1)
        XCTAssertEqual(response.tabs?.first?.id, workspace.debugSelectedTabID)
        XCTAssertEqual(response.tabs?.first?.panes.first?.id, workspace.debugFocusedPaneID)
        XCTAssertEqual(response.tabs?.first?.panes.first?.name, "API 中文")
        XCTAssertEqual(response.tabs?.first?.panes.first?.rect, [0, 0, 1, 1])
        let appRead = try await run(["thread", "read", UUID().uuidString, "--app", "--json"])
        XCTAssertEqual(appRead.0, 1)
        XCTAssertEqual(try JSONDecoder().decode(CLIResponse.self, from: appRead.1).errorCode, "thread_not_found")
        let legacy = try await run(["thread", "read", UUID().uuidString, "--json"])
        XCTAssertEqual(try JSONDecoder().decode(CLIResponse.self, from: legacy.1).errorCode, "thread_not_found")
        let plain = try await run(["list"])
        XCTAssertEqual(plain.0, 0)
        XCTAssertTrue(String(decoding: plain.1, as: UTF8.self).contains("name=API 中文"))
        workspace.debugSetFocusedPaneName("")
        let unnamed = try await run(["list", "--json"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: unnamed.1) as? [String: Any])
        let tab = try XCTUnwrap((object["tabs"] as? [[String: Any]])?.first)
        let pane = try XCTUnwrap((tab["panes"] as? [[String: Any]])?.first)
        XCTAssertTrue(pane["name"] is NSNull)
        for args in [
            ["read", UUID().uuidString, "--start-line", "2", "--end-line", "4"],
            ["search", UUID().uuidString, "error", "--ignore-case", "--limit", "5"],
        ] {
            let failure = try await run(args)
            XCTAssertEqual(failure.0, 1)
            XCTAssertTrue(String(decoding: failure.2, as: UTF8.self).contains("Pane not found"))
        }
        let invalid = try await run([
            "read", UUID().uuidString, "--tail", "5", "--start-line", "1", "--end-line", "3",
        ])
        XCTAssertEqual(invalid.0, 1)
        XCTAssertTrue(String(decoding: invalid.2, as: UTF8.self).contains("cannot be combined"))

        let capabilities = try await run(["capabilities", "--json"])
        XCTAssertEqual(capabilities.0, 0)
        let advertised = try JSONDecoder().decode(CLIResponse.self, from: capabilities.1)
        XCTAssertTrue(advertised.capabilities?.commands.contains("pane.split") == true)
        arguments["cliControlEnabled"] = false
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let target = try XCTUnwrap(workspace.debugFocusedPaneID).uuidString
        let denied = try await run(["pane", "rename", target, "API", "--json"])
        XCTAssertEqual(denied.0, 1)
        XCTAssertEqual(try JSONDecoder().decode(CLIResponse.self, from: denied.1).errorCode, "permission_denied")
        arguments["cliControlEnabled"] = true
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let split = try await run(["pane", "split", target, "--direction", "right", "--type", "agents", "--json"])
        XCTAssertEqual(split.0, 0, String(decoding: split.1 + split.2, as: UTF8.self))
        let created = try JSONDecoder().decode(CLIResponse.self, from: split.1)
        let createdID = try XCTUnwrap(created.paneID).uuidString
        let token = try XCTUnwrap(created.requestID)
        let retry = try await run(["pane", "split", target, "--direction", "right", "--type", "agents", "--request-id", token, "--json"])
        XCTAssertEqual(retry.0, 0)
        XCTAssertEqual(try JSONDecoder().decode(CLIResponse.self, from: retry.1).paneID, created.paneID)
        XCTAssertEqual(workspace.debugPaneIDsInTraversalOrder.count, 2)
        let renamed = try await run(["pane", "rename", createdID, "Worker", "--json"])
        XCTAssertEqual(renamed.0, 0)
        arguments["cliInputEnabled"] = true
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let nonterminal = try await run(["pane", "send-text", createdID, "--stdin", "--json"], input: Data("hello 中文".utf8))
        XCTAssertEqual(nonterminal.0, 1)
        XCTAssertEqual(try JSONDecoder().decode(CLIResponse.self, from: nonterminal.1).errorCode, "not_terminal")
        let invalidUTF8 = try await run(["pane", "send-text", target, "--stdin", "--json"], input: Data([0xff]))
        XCTAssertEqual(invalidUTF8.0, 1)
        XCTAssertEqual(try JSONDecoder().decode(CLIResponse.self, from: invalidUTF8.1).errorCode, "invalid_request")
        let closed = try await run(["pane", "close", createdID, "--json"])
        XCTAssertEqual(closed.0, 0)
        XCTAssertEqual(workspace.debugPaneIDsInTraversalOrder.count, 1)
        let badKey = try await run(["pane", "send-key", target, "Cmd+Q", "--json"])
        XCTAssertEqual(badKey.0, 1)
        XCTAssertEqual(try JSONDecoder().decode(CLIResponse.self, from: badKey.1).errorCode, "invalid_request")

    }

    @MainActor
    func testNativeSnapshotIncludesScrollbackAndDoesNotChangeViewportOrClipboard() async throws {
        let driver = try GhosttyVTDriver(columns:80,rows:15)
        let output = NativeTerminalOutput(driver:driver) { _ in }
        output.receive(Data((1...120).map { "server-log-\($0)\r\n" }.joined().utf8))
        let top = max(0,try driver.totalRows-driver.rows)
        let before = try driver.snapshot(topRow:top)
        let changeCount = NSPasteboard.general.changeCount
        let id = UUID(), service = NativeTerminalReadService(paneID:id,driver:driver)
        let response = try await service.response(.init(command:"read",paneID:id))
        let text = try XCTUnwrap(response.text)
        XCTAssertTrue(text.contains("server-log-1\n")); XCTAssertTrue(text.contains("server-log-120"))
        XCTAssertFalse(before.rows.keys.sorted().map { before.rows[$0]!.cells.compactMap(\.text).joined() }.joined(separator:"\n").contains("server-log-1\n"))
        let after = try driver.snapshot(topRow:top)
        XCTAssertEqual(after.rows.mapValues(\.cells),before.rows.mapValues(\.cells))
        XCTAssertEqual(NSPasteboard.general.changeCount,changeCount)
        XCTAssertTrue(try CLITextSnapshot.response(text,request:.init(command:"read",paneID:id,tail:3)).text?.contains("server-log-120") == true)
        let wrapped = "WRAP-"+String(repeating:"w",count:driver.columns+7)
        output.receive(Data(("\r\n"+wrapped+"\r\nA\u{1b}[8mSECRET\u{1b}[0mZ\r\n").utf8))
        let contract = try driver.readScreenText()
        XCTAssertTrue(contract.contains(wrapped)); XCTAssertTrue(contract.contains("ASECRETZ"))
    }

    func testThreadReadCLIArgumentsValidationAndFormatting() throws {
        let threadID = UUID()
        let parsed = try CLIInvocation.parse([
            "thread", "read", threadID.uuidString,
            "--start-turn", "2", "--end-turn", "3",
            "--include-tools", "--json",
        ])
        XCTAssertEqual(parsed.request.command, "thread.read")
        XCTAssertEqual(parsed.request.threadID, threadID)
        XCTAssertEqual(parsed.request.startTurn, 2)
        XCTAssertEqual(parsed.request.endTurn, 3)
        XCTAssertEqual(parsed.request.includeTools, true)
        XCTAssertTrue(parsed.json)
        XCTAssertFalse(parsed.request.isMutation)

        // Invalid invocations & cross-command option leaks must be rejected.
        for badArgs in [
            ["thread", "read"],
            ["thread", "read", "not-a-uuid"],
            ["thread", "read", threadID.uuidString, "--start-turn", "0"],
            ["thread", "read", threadID.uuidString, "--start-turn", "4", "--end-turn", "2"],
            ["thread", "read", threadID.uuidString, "--tail", "10"],
            ["list", "--start-turn", "1"],
            ["capabilities", "--include-tools"],
        ] {
            XCTAssertThrowsError(try CLIInvocation.parse(badArgs), "Expected rejection for \(badArgs)")
        }

        let thread = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: threadID,
                title: "Parser refactor",
                workingDirectory: "/tmp/repo",
                activeProviderID: .codex,
                turnCount: 3,
                lastPreview: "Done"
            ),
            providerBindings: [:],
            turns: [
                PersistedAgentTurn(from: AgentTurn(
                    id: "t1",
                    providerID: .antigravity,
                    userText: "First goal",
                    status: .completed(.endTurn),
                    items: [
                        .thinking(id: "th1", text: "HIDDEN_THOUGHT", isStreaming: false),
                        .assistantText(id: "a1", text: "First reply", isStreaming: false),
                    ]
                )),
                PersistedAgentTurn(from: AgentTurn(
                    id: "t2",
                    providerID: .codex,
                    userText: "Edit lexer",
                    status: .completed(.endTurn),
                    items: [
                        .toolCall(AgentToolCallSnapshot(
                            id: "tc2",
                            title: "Edit Lexer.swift",
                            kind: .edit,
                            status: .completed,
                            outputText: "TOOL_RAW_OUTPUT_42",
                            diffs: [AgentFileDiff(path: "Lexer.swift", oldText: "a", newText: "b", unifiedPatch: "@@ -1 +1 @@\n-a\n+b")]
                        )),
                        .assistantText(id: "a2", text: "Updated Lexer.swift", isStreaming: false),
                    ]
                )),
                PersistedAgentTurn(from: AgentTurn(
                    id: "t3",
                    providerID: .codex,
                    userText: "Verify",
                    status: .completed(.cancelled),
                    items: []
                )),
            ]
        )

        let summaryResp = try AgentThreadReadFormatter.response(
            for: thread,
            request: CLIRequest(command: "thread.read", threadID: threadID, startTurn: 1, endTurn: 2)
        )
        XCTAssertEqual(summaryResp.threadID, threadID)
        XCTAssertEqual(summaryResp.title, "Parser refactor")
        XCTAssertEqual(summaryResp.startTurn, 1)
        XCTAssertEqual(summaryResp.endTurn, 2)
        XCTAssertEqual(summaryResp.totalTurns, 3)
        XCTAssertEqual(summaryResp.truncated, false)
        let summaryText = try XCTUnwrap(summaryResp.text)
        XCTAssertTrue(summaryText.contains("First goal"))
        XCTAssertTrue(summaryText.contains("Edit Lexer.swift"))
        XCTAssertFalse(summaryText.contains("HIDDEN_THOUGHT"))
        XCTAssertFalse(summaryText.contains("TOOL_RAW_OUTPUT_42"))

        let withToolsResp = try AgentThreadReadFormatter.response(
            for: thread,
            request: CLIRequest(command: "thread.read", threadID: threadID, startTurn: 2, endTurn: 2, includeTools: true)
        )
        let withToolsText = try XCTUnwrap(withToolsResp.text)
        XCTAssertTrue(withToolsText.contains("TOOL_RAW_OUTPUT_42"))
        XCTAssertTrue(withToolsText.contains("@@ -1 +1 @@"))

        XCTAssertThrowsError(
            try AgentThreadReadFormatter.response(
                for: thread,
                request: CLIRequest(command: "thread.read", threadID: threadID, startTurn: 9)
            )
        )

        // Verify UTF-8-safe 256 KiB ceiling.
        let hugeThread = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: threadID,
                title: "Huge",
                workingDirectory: "/tmp/repo",
                activeProviderID: .codex,
                turnCount: 1,
                lastPreview: ""
            ),
            providerBindings: [:],
            turns: [
                PersistedAgentTurn(from: AgentTurn(
                    id: "big",
                    providerID: .codex,
                    userText: String(repeating: "😀", count: 100_000),
                    status: .completed(.endTurn),
                    items: []
                )),
            ]
        )
        let hugeResp = try AgentThreadReadFormatter.response(
            for: hugeThread,
            request: CLIRequest(command: "thread.read", threadID: threadID)
        )
        XCTAssertEqual(hugeResp.truncated, true)
        let hugeText = try XCTUnwrap(hugeResp.text)
        XCTAssertLessThanOrEqual(hugeText.utf8.count, AgentThreadReadFormatter.maximumBytes)
        XCTAssertFalse(hugeText.contains("\u{FFFD}"))
    }

    @MainActor
    func testWorkspaceCLIReadHandlesPersistedThreadWithoutChangingFocus() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SanttyCLIThreadRead-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = AgentThreadStore(baseDirectory: tempDir)
        let threadID = UUID()
        try await store.saveThread(PersistedAgentThread(
            summary: AgentThreadSummary(
                id: threadID,
                title: "Saved thread",
                workingDirectory: tempDir.path,
                activeProviderID: .antigravity,
                turnCount: 2,
                lastPreview: "Second"
            ),
            providerBindings: [:],
            turns: [
                PersistedAgentTurn(from: AgentTurn(id: "t1", providerID: .antigravity, userText: "Alpha", status: .completed(.endTurn))),
                PersistedAgentTurn(from: AgentTurn(id: "t2", providerID: .codex, userText: "Beta", status: .completed(.endTurn))),
            ]
        ))

        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        let focusedBefore = workspace.debugFocusedPaneID

        // A missing store must stay missing after a legacy read.
        let empty = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("missing"))
        do {
            _ = try await workspace.handleCLIReadRequest(
                CLIRequest(command: "thread.read", threadID: threadID), threadStore: SavedThreadReader(databaseURL: empty.databaseURL)
            )
            XCTFail("Expected thread_not_found error")
        } catch let error as CLIError {
            XCTAssertEqual(error.code, "thread_not_found")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.baseDirectory.path))

        let router = CLICommandRouter()
        XCTAssertTrue(router.capabilities.commands.contains("thread.read"))

        let response = try await workspace.handleCLIReadRequest(
            CLIRequest(command: "thread.read", threadID: threadID, startTurn: 2, endTurn: 2),
            threadStore: SavedThreadReader(databaseURL: store.databaseURL)
        )
        XCTAssertEqual(workspace.debugFocusedPaneID, focusedBefore)
        XCTAssertEqual(response.startTurn, 2)
        XCTAssertEqual(response.endTurn, 2)
        XCTAssertEqual(response.totalTurns, 2)
        XCTAssertTrue(try XCTUnwrap(response.text).contains("Beta"))
        XCTAssertFalse(try XCTUnwrap(response.text).contains("Alpha"))

        do {
            _ = try await workspace.handleCLIReadRequest(
                CLIRequest(command: "thread.read", threadID: UUID()),
                threadStore: SavedThreadReader(databaseURL: store.databaseURL)
            )
            XCTFail("Expected thread_not_found error")
        } catch let error as CLIError {
            XCTAssertEqual(error.code, "thread_not_found")
        }
    }
}
