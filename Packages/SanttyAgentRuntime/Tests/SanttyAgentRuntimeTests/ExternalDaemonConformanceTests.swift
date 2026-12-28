import Foundation
import XCTest
@testable import SanttyAgentClient
@testable import SanttyAgentRuntime

/// Parameterized black-box conformance suite that exercises the real production `SanttyDaemonClient`
/// against an external `santtyd` binary.
///
/// - Default: automatically discovers the built Swift `santtyd` binary adjacent to the test bundle
///   (baseline verification).
/// - Rust target: set `SANTTYD_BIN=/path/to/target/release/santtyd` to run the exact same suite
///   against the Rust daemon binary with zero manual verification.
final class ExternalDaemonConformanceTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        // Keep path short so AF_UNIX sun_path (<104 chars on macOS) always fits.
        tempDir = URL(fileURLWithPath: "/tmp/santty-ext-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - Daemon Harness

    private final class RunningExternalDaemon {
        let binaryPath: String
        let homeDir: URL
        let socketPath: String
        let dataDir: URL
        let process: Process
        let stderrPipe: Pipe

        init(
            binaryPath: String,
            homeDir: URL,
            socketPath: String,
            dataDir: URL,
            process: Process,
            stderrPipe: Pipe
        ) {
            self.binaryPath = binaryPath
            self.homeDir = homeDir
            self.socketPath = socketPath
            self.dataDir = dataDir
            self.process = process
            self.stderrPipe = stderrPipe
        }

        func stop() {
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(5)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                process.waitUntilExit()
            }
        }
    }

    private static func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func resolveDaemonBinary() throws -> String {
        if let override = ProcessInfo.processInfo.environment["SANTTYD_BIN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            guard FileManager.default.isExecutableFile(atPath: override) else {
                XCTFail("SANTTYD_BIN points to non-executable path: \(override)")
                throw XCTSkip("Invalid SANTTYD_BIN")
            }
            return override
        }

        let bundleDir = Bundle(for: ExternalDaemonConformanceTests.self).bundleURL.deletingLastPathComponent()
        let candidates = [
            bundleDir.appendingPathComponent("santtyd").path,
            bundleDir.deletingLastPathComponent().appendingPathComponent("santtyd").path,
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        throw XCTSkip("No santtyd binary found (build `santtyd` or set SANTTYD_BIN)")
    }

    private static func locateSanttyRelayBinary() -> URL? {
        let root = repoRootURL()
        let candidates = [
            root.appendingPathComponent("target/debug/santty-relay"),
            root.appendingPathComponent("target/release/santty-relay"),
            root.appendingPathComponent("SanttyRelay/target/debug/santty-relay"),
            root.appendingPathComponent("SanttyRelay/target/release/santty-relay"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func startExternalDaemon(
        label: String,
        preseedHome: ((URL) throws -> Void)? = nil
    ) async throws -> RunningExternalDaemon {
        let bin = try Self.resolveDaemonBinary()
        let homeDir = tempDir.appendingPathComponent("home-\(label)", isDirectory: true)
        let santtyHome = homeDir.appendingPathComponent(".santty", isDirectory: true)
        let runDir = santtyHome.appendingPathComponent("run", isDirectory: true)
        let dataDir = santtyHome.appendingPathComponent("threads", isDirectory: true)
        let workspaceDir = santtyHome.appendingPathComponent("workspace", isDirectory: true)
        for dir in [runDir, dataDir, workspaceDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try preseedHome?(homeDir)

        let socketPath = runDir.appendingPathComponent("santtyd.sock").path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["run", "--socket", socketPath, "--data-dir", dataDir.path]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = homeDir.path
        env["SANTTY_HOME"] = santtyHome.path
        env["SANTTY_DAEMON_SOCKET"] = socketPath
        env["SANTTY_DAEMON_DATA_DIR"] = dataDir.path
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()

        let daemon = RunningExternalDaemon(
            binaryPath: bin,
            homeDir: homeDir,
            socketPath: socketPath,
            dataDir: dataDir,
            process: proc,
            stderrPipe: errPipe
        )

        // Wait until socket responds to daemon.hello
        let probe = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await probe.disconnect() } }
        var ready = false
        for _ in 0..<80 {
            if !proc.isRunning { break }
            if (try? await probe.daemonInfo()) != nil {
                ready = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard ready else {
            daemon.stop()
            let stderrText = String(data: errPipe.fileHandleForReading.availableData, encoding: .utf8) ?? ""
            XCTFail("External santtyd (\(bin)) failed to become ready at \(socketPath). stderr: \(stderrText)")
            throw CancellationError()
        }
        return daemon
    }

    private func runCLI(
        binaryPath: String,
        arguments: [String],
        homeDir: URL,
        socketPath: String,
        dataDir: URL
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        let santtyHome = homeDir.appendingPathComponent(".santty", isDirectory: true)
        env["HOME"] = homeDir.path
        env["SANTTY_HOME"] = santtyHome.path
        env["SANTTY_DAEMON_SOCKET"] = socketPath
        env["SANTTY_DAEMON_DATA_DIR"] = dataDir.path
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    private static func pickUnusedLocalPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { _ = close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return UInt16(bigEndian: bound.sin_port)
    }

    // MARK: - 1. CLI Lifecycle + Stdio Connect Bridge

    func testExternalDaemonCLILifecycleAndStdioConnectBridge() async throws {
        let bin = try Self.resolveDaemonBinary()
        let homeDir = tempDir.appendingPathComponent("cli-home", isDirectory: true)
        let santtyHome = homeDir.appendingPathComponent(".santty", isDirectory: true)
        let runDir = santtyHome.appendingPathComponent("run", isDirectory: true)
        let dataDir = santtyHome.appendingPathComponent("threads", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let socketPath = runDir.appendingPathComponent("cli.sock").path

        defer {
            _ = try? runCLI(
                binaryPath: bin,
                arguments: ["stop", "--force", "--socket", socketPath, "--data-dir", dataDir.path],
                homeDir: homeDir,
                socketPath: socketPath,
                dataDir: dataDir
            )
        }

        // version
        let ver = try runCLI(binaryPath: bin, arguments: ["--version"], homeDir: homeDir, socketPath: socketPath, dataDir: dataDir)
        XCTAssertEqual(ver.exitCode, 0)
        XCTAssertTrue(ver.stdout.hasPrefix("santtyd "))

        // stopped status -> exit 1
        let st0 = try runCLI(binaryPath: bin, arguments: ["status", "--socket", socketPath], homeDir: homeDir, socketPath: socketPath, dataDir: dataDir)
        XCTAssertEqual(st0.exitCode, 1)

        // start
        let started = try runCLI(binaryPath: bin, arguments: ["start", "--socket", socketPath, "--data-dir", dataDir.path], homeDir: homeDir, socketPath: socketPath, dataDir: dataDir)
        XCTAssertEqual(started.exitCode, 0, "start stderr: \(started.stderr)")

        // status --json
        let st1 = try runCLI(binaryPath: bin, arguments: ["status", "--json", "--socket", socketPath], homeDir: homeDir, socketPath: socketPath, dataDir: dataDir)
        XCTAssertEqual(st1.exitCode, 0)
        XCTAssertTrue(st1.stdout.contains("\"running\" : true") || st1.stdout.contains("\"running\":true") || st1.stdout.contains("\"running\": true"))

        // UDS client hello
        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        let info1 = try await client.daemonInfo()
        await client.disconnect()
        XCTAssertEqual(info1.protocolVersion, SanttyDaemonVersion.protocolVersion)
        XCTAssertGreaterThan(info1.pid, 0)

        // `--connect` stdio bridge
        let bridgeProc = Process()
        bridgeProc.executableURL = URL(fileURLWithPath: bin)
        bridgeProc.arguments = ["--connect", "--socket", socketPath, "--data-dir", dataDir.path]
        let inPipe = Pipe()
        let outPipe = Pipe()
        bridgeProc.standardInput = inPipe
        bridgeProc.standardOutput = outPipe
        bridgeProc.standardError = FileHandle.nullDevice
        try bridgeProc.run()
        defer {
            if bridgeProc.isRunning { bridgeProc.terminate() }
            bridgeProc.waitUntilExit()
        }
        let reqData = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"daemon.hello\"}\n".utf8)
        inPipe.fileHandleForWriting.write(reqData)
        var replyBytes = Data()
        while replyBytes.last != 0x0A {
            let chunk = outPipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            replyBytes.append(chunk)
            if replyBytes.contains(0x0A) { break }
        }
        inPipe.fileHandleForWriting.closeFile()
        let bridgeText = String(decoding: replyBytes, as: UTF8.self)
        XCTAssertTrue(
            bridgeText.contains("\"protocolVersion\":\(SanttyDaemonVersion.protocolVersion)")
                || bridgeText.contains("\"protocolVersion\" : \(SanttyDaemonVersion.protocolVersion)"),
            "Unexpected --connect bridge reply: \(bridgeText)"
        )

        // stop --drain
        let stopped = try runCLI(binaryPath: bin, arguments: ["stop", "--drain", "--socket", socketPath], homeDir: homeDir, socketPath: socketPath, dataDir: dataDir)
        XCTAssertEqual(stopped.exitCode, 0)
    }

    // MARK: - 2. Threads, FTS5, Fork, Attachments, Model Catalog & Workspace Files

    func testExternalDaemonThreadsCorpusCrossReadWriteAndAttachments() async throws {
        let corpusSQLite = Self.repoRootURL().appendingPathComponent("contracts/corpus/sqlite/threads.sqlite")
        guard FileManager.default.fileExists(atPath: corpusSQLite.path) else {
            throw XCTSkip("contracts/corpus/sqlite/threads.sqlite not present")
        }

        let workDir = tempDir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("fn main() {}\n".utf8).write(to: workDir.appendingPathComponent("src/main.rs"))

        let daemon = try await startExternalDaemon(label: "threads") { homeDir in
            let dst = homeDir.appendingPathComponent(".santty/threads/threads.sqlite")
            try FileManager.default.copyItem(at: corpusSQLite, to: dst)
        }
        defer { daemon.stop() }

        let client = SanttyDaemonClient(socketPath: daemon.socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await client.disconnect() } }

        // 1. Read committed Swift-written SQLite threads through external daemon
        let all = try await client.listThreads(workingDirectory: nil, includeAllDirectories: true, query: "")
        XCTAssertEqual(all.count, 2)
        XCTAssertTrue(all[0].isPinned)

        let fts = try await client.listThreads(workingDirectory: nil, includeAllDirectories: true, query: "migration")
        XCTAssertEqual(fts.count, 1)
        let thread1ID = fts[0].id

        let loadedOpt = try await client.loadThread(id: thread1ID)
        let loaded = try XCTUnwrap(loadedOpt)
        XCTAssertEqual(loaded.summary.title, "Rust Migration Thread")
        XCTAssertEqual(loaded.turns.count, 1)

        // 2. Fork thread & toggle pin
        let forked = try await client.forkThread(threadID: thread1ID, throughTurnID: "turn-1")
        XCTAssertNotEqual(forked.id, thread1ID)
        let forkedLoadedOpt = try await client.loadThread(id: forked.id)
        let forkedLoaded = try XCTUnwrap(forkedLoadedOpt)
        XCTAssertEqual(forkedLoaded.forkOrigin?.threadID, thread1ID)
        XCTAssertEqual(forkedLoaded.forkOrigin?.turnID, "turn-1")

        try await client.togglePinThread(id: forked.id)
        let afterPin = try await client.listThreads(workingDirectory: nil, includeAllDirectories: true, query: "")
        XCTAssertEqual(afterPin.count, 3)

        // 3. Attachments upload + fetch
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let uploadedOpt = try await client.uploadImageAttachment(data: pngBytes, filename: "conformance.png")
        let uploaded = try XCTUnwrap(uploadedOpt)
        let fetchedOpt = try await client.fetchImageAttachment(pathOrID: uploaded.attachmentID)
        let fetched = try XCTUnwrap(fetchedOpt)
        XCTAssertEqual(fetched.data, pngBytes)
        XCTAssertEqual(fetched.mimeType, "image/png")

        // 4. Workspace file listing & reading
        let files = try await client.listWorkspaceFiles(workingDirectory: workDir.path, query: "main", limit: 20)
        XCTAssertTrue(files.contains("src/main.rs"))
        let fileContentOpt = try await client.readWorkspaceFile(workingDirectory: workDir.path, path: "src/main.rs", maxBytes: 4096)
        let fileContent = try XCTUnwrap(fileContentOpt)
        XCTAssertEqual(fileContent.content, "fn main() {}\n")
        XCTAssertFalse(fileContent.truncated)

        // 5. Model catalog cache & favorites
        let updatedCatalog = try await client.updateModelCatalogCache(
            providerID: .codex,
            models: [NativeAgentModelInfo(id: "gpt-5.4", displayName: "GPT-5.4")]
        )
        XCTAssertEqual(updatedCatalog.models(for: .codex).map(\.id), ["gpt-5.4"])
        let favCatalog = try await client.setModelFavorite(providerID: .codex, modelID: "gpt-5.4", isFavorite: true)
        XCTAssertTrue(favCatalog.favoriteKeys.contains("codex::gpt-5.4"))

        // 6. Stop daemon and verify Swift AgentThreadStore reads the mutated DB cleanly!
        await client.disconnect()
        daemon.stop()

        let swiftStore = AgentThreadStore(baseDirectory: daemon.dataDir)
        let swiftReloaded = await swiftStore.loadThread(id: forked.id)
        XCTAssertEqual(swiftReloaded?.forkOrigin?.threadID, thread1ID)
        XCTAssertEqual(swiftReloaded?.summary.isPinned, true)
    }

    // MARK: - 3. Mobile Gateway: Pairing, WebSocket Auth, Workspace Projection, Revoke

    func testExternalDaemonMobileGatewayPairingWebSocketAndRevoke() async throws {
        let corpusWorkspace = Self.repoRootURL().appendingPathComponent("contracts/corpus/files/workspace-v10.json")
        let daemon = try await startExternalDaemon(label: "mobile") { homeDir in
            if FileManager.default.fileExists(atPath: corpusWorkspace.path) {
                let dst = homeDir.appendingPathComponent(".santty/workspace/workspace.json")
                try FileManager.default.copyItem(at: corpusWorkspace, to: dst)
            }
        }
        defer { daemon.stop() }

        let localClient = SanttyDaemonClient(socketPath: daemon.socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await localClient.disconnect() } }

        let port = try Self.pickUnusedLocalPort()
        let configured = try await localClient.mobileConfigure(
            MobileServerConfigureParams(enabled: true, bindHost: "127.0.0.1", port: port)
        )
        XCTAssertTrue(configured.enabled)
        XCTAssertTrue(configured.listening)
        XCTAssertEqual(configured.port, port)

        let pairCreated = try await localClient.mobileCreatePairing()
        XCTAssertFalse(pairCreated.payload.pairingCode.isEmpty)

        let paired = try await SanttyMobilePairingClient.pair(
            host: "127.0.0.1",
            port: port,
            pairingCode: pairCreated.payload.pairingCode,
            deviceName: "Conformance iPhone"
        )
        XCTAssertEqual(paired.protocolVersion, SanttyDaemonVersion.protocolVersion)
        XCTAssertFalse(paired.token.isEmpty)

        let wsURL = try XCTUnwrap(SanttyMobilePairingClient.webSocketURL(host: "127.0.0.1", port: port))
        let mobileClient = SanttyDaemonClient(webSocketURL: wsURL, bearerToken: paired.token, displayName: "Conformance iPhone")
        defer { Task { await mobileClient.disconnect() } }

        let mobileInfo = try await mobileClient.daemonInfo()
        XCTAssertEqual(mobileInfo.hostID, configured.hostID)

        let endpoints = try await mobileClient.mobileEndpoints()
        XCTAssertEqual(endpoints.hostID, configured.hostID)
        XCTAssertEqual(endpoints.port, port)

        let wsSnap = try await mobileClient.workspaceSnapshot()
        XCTAssertTrue(wsSnap.available)
        XCTAssertFalse(wsSnap.workspaces.isEmpty)

        // Local-only management RPC must be rejected over WebSocket.
        do {
            _ = try await mobileClient.mobileStatus()
            XCTFail("Expected mobile.status over WebSocket to be rejected")
        } catch {
            // Expected
        }

        // Revoke device and confirm reconnection with revoked token fails.
        _ = try await localClient.mobileRevokeDevice(deviceID: paired.deviceID)
        await mobileClient.disconnect()

        let revokedClient = SanttyDaemonClient(
            webSocketURL: wsURL,
            bearerToken: paired.token,
            displayName: "Revoked",
            helloTimeout: .seconds(3)
        )
        defer { Task { await revokedClient.disconnect() } }
        do {
            _ = try await revokedClient.daemonInfo()
            XCTFail("Expected revoked token to fail")
        } catch {
            // Expected
        }
    }

    // MARK: - 4. Git Workflow RPC + Streaming Progress

    func testExternalDaemonGitStatusAndStackedCommit() async throws {
        let repo = tempDir.appendingPathComponent("git-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let runGit: ([String]) async throws -> Void = { args in
            let res = try await GitProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: args,
                workingDirectory: repo.path,
                environment: ProcessInfo.processInfo.environment
            )
            XCTAssertEqual(res.exitCode, 0, res.stderrText)
        }
        try await runGit(["init", "-b", "main"])
        try await runGit(["config", "user.name", "Santty Conformance"])
        try await runGit(["config", "user.email", "conformance@santty.dev"])
        try "v1\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await runGit(["add", "-A"])
        try await runGit(["commit", "-m", "initial"])
        try "v2\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let daemon = try await startExternalDaemon(label: "git")
        defer { daemon.stop() }

        let client = SanttyDaemonClient(socketPath: daemon.socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await client.disconnect() } }

        let status = try await client.gitStatus(workingDirectory: repo.path, includeRemotePRLookup: false)
        XCTAssertTrue(status.isGitRepository)
        XCTAssertEqual(status.branch, "main")
        XCTAssertEqual(status.files.map(\.path), ["README.md"])

        final class ProgressCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var kinds: [GitActionProgressKind] = []
            func append(_ kind: GitActionProgressKind) { lock.withLock { kinds.append(kind) } }
            func all() -> [GitActionProgressKind] { lock.withLock { kinds } }
        }
        let progress = ProgressCollector()

        let result = try await client.gitRunStackedAction(
            GitRunStackedActionRequest(
                actionID: "ext-git-1",
                workingDirectory: repo.path,
                action: .commit,
                commitMessage: "feat: conformance commit"
            )
        ) { ev in
            progress.append(ev.kind)
        }
        XCTAssertEqual(result.commit.status, .created)
        XCTAssertFalse(result.commit.commitSha?.isEmpty ?? true)
        XCTAssertTrue(progress.all().contains(.actionFinished))
    }

    // MARK: - 5. Live End-to-End Relay Tunnel (External Daemon <-> Real Rust `santty-relay` <-> Swift Client)

    #if canImport(CryptoKit) && !os(Linux)
    func testExternalDaemonLiveRelayEndToEnd() async throws {
        guard let relayBinaryURL = Self.locateSanttyRelayBinary() else {
            throw XCTSkip("santty-relay binary not built; build SanttyRelay to run live relay conformance")
        }

        let relayPort = try Self.pickUnusedLocalPort()
        let relayToken = "sr_ext_host_secret"
        let relayClientToken = "sr_ext_client_secret"
        let relayProc = Process()
        relayProc.executableURL = relayBinaryURL
        relayProc.arguments = [
            "--listen", "127.0.0.1:\(relayPort)",
            "--host-tokens", relayToken,
            "--client-tokens", relayClientToken,
            "--require-client-token",
            "--rate-limit-per-min", "0",
        ]
        relayProc.standardError = Pipe()
        try relayProc.run()
        defer {
            if relayProc.isRunning {
                relayProc.terminate()
                relayProc.waitUntilExit()
            }
        }

        let relayBaseURL = "http://127.0.0.1:\(relayPort)"
        let healthURL = URL(string: "\(relayBaseURL)/health")!
        var relayReady = false
        for _ in 0..<40 {
            if let (_, resp) = try? await URLSession.shared.data(from: healthURL),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                relayReady = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(relayReady, "santty-relay did not become healthy")

        let daemon = try await startExternalDaemon(label: "relay")
        defer { daemon.stop() }

        let localClient = SanttyDaemonClient(socketPath: daemon.socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await localClient.disconnect() } }

        let mobilePort = try Self.pickUnusedLocalPort()
        _ = try await localClient.mobileConfigure(
            MobileServerConfigureParams(
                enabled: true,
                bindHost: "127.0.0.1",
                port: mobilePort,
                relayEnabled: true,
                relayURL: relayBaseURL,
                relayHostToken: relayToken,
                relayClientToken: relayClientToken
            )
        )

        var connected: MobileServerStatus?
        for _ in 0..<50 {
            let st = try await localClient.mobileStatus()
            if st.relay?.state == "connected" {
                connected = st
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let status = try XCTUnwrap(connected, "External santtyd did not connect to santty-relay")
        let hostPubKey = try XCTUnwrap(status.hostPubKey)
        let relayHostID = try XCTUnwrap(status.relayHostID)

        let pairCreated = try await localClient.mobileCreatePairing()
        let paired = try await RelayWebSocketDaemonConnection.pairOverRelay(
            relayURL: relayBaseURL,
            relayHostID: relayHostID,
            hostPubKey: hostPubKey,
            relayToken: relayClientToken,
            pairingCode: pairCreated.payload.pairingCode,
            deviceName: "Relay Conformance iPhone"
        )
        XCTAssertFalse(paired.token.isEmpty)

        let relayClient = SanttyDaemonClient(
            relayURL: relayBaseURL,
            relayHostID: relayHostID,
            hostPubKey: hostPubKey,
            bearerToken: paired.token,
            relayToken: relayClientToken,
            displayName: "Relay Conformance"
        )
        defer { Task { await relayClient.disconnect() } }

        let info = try await relayClient.daemonInfo()
        XCTAssertEqual(info.hostID, status.hostID)
        let endpoints = try await relayClient.mobileEndpoints()
        XCTAssertEqual(endpoints.relayHostID, relayHostID)
    }
    #endif
}
