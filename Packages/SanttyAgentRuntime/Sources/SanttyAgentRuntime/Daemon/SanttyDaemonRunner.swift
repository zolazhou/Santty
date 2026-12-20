import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Standalone `santtyd` daemon entry point (used on both macOS and Linux).
///
/// Subcommands:
/// - `run` (or omitted): starts the foreground Unix Domain Socket daemon (single-instance `flock`).
/// - `start`: spawns the detached background daemon if not running and waits until ready.
/// - `stop`: stops the running daemon (`--drain` waits for idle, `--force` escalates to SIGKILL).
/// - `restart`: stops the running daemon and launches a fresh detached instance from disk.
/// - `status`: prints running state, PID, version, active sessions (`--json`, `--providers`).
/// - `update`: updates the `santtyd` binary (from `--from <path|url>` or GitHub Releases on Linux)
///   and restarts the running daemon unless `--no-restart` is passed.
/// - `connect` / `--connect`: stdio bridge mode for remote SSH clients (`ssh -T host santtyd --connect`).
/// - `version` / `--version`: prints binary and protocol version.
/// - `help` / `-h` / `--help`: prints usage help.
public enum SanttyDaemonCLI {
    private enum Command: Equatable {
        case runForeground
        case connectBridge
        case start
        case stop
        case restart
        case status
        case update
        case version
        case help
    }

    private struct Options {
        var command: Command = .runForeground
        var socketPath: String = SanttyDaemonPaths.defaultSocketPath()
        var dataDir: URL = SanttyDaemonPaths.defaultThreadStoreDirectory()
        var idleTimeoutSeconds: Int = 30 * 60
        var drain: Bool = false
        var force: Bool = false
        var noWait: Bool = false
        var noRestart: Bool = false
        var jsonOutput: Bool = false
        var includeProviders: Bool = false
        var timeoutSeconds: Int?
        var updateSource: String?
        var updateRepo: String?
        var updateVersionTag: String?
        var executableOverride: String?
        var unknownArgument: String?
    }

    private static let defaultUpdateRepo = "zolazhou/Santty"

    // Consume the proxy's display hint once. It must not leak into agents or detached daemons.
    static let commandName: String = {
        let fromProxy = ProcessInfo.processInfo.environment["SANTTYD_CLI_NAME"] == "santty server"
        unsetenv("SANTTYD_CLI_NAME")
        return fromProxy ? "santty server" : "santtyd"
    }()

    public static func run(arguments: [String] = CommandLine.arguments) async -> Int32 {
        _ = commandName
        if arguments.dropFirst().first == "thread" {
            signal(SIGPIPE, SIG_IGN)
            return await runThreadCommand(Array(arguments.dropFirst(2)))
        }
        if arguments.dropFirst().first == "mobile" {
            signal(SIGPIPE, SIG_IGN)
            return await runMobileCommand(Array(arguments.dropFirst(2)))
        }
        let options = parseOptions(arguments: arguments)
        if let unknown = options.unknownArgument {
            fputs("santtyd: unknown argument '\(unknown)' (run '\(commandName) help' for usage)\n", stderr)
            return 2
        }

        // Ignore SIGPIPE process-wide so broken client sockets return EPIPE instead of killing santtyd.
        signal(SIGPIPE, SIG_IGN)

        switch options.command {
        case .help:
            printUsage()
            return 0

        case .version:
            print("santtyd \(AgentRuntimeManager.binaryVersion) (protocol \(AgentRuntimeManager.protocolVersion))")
            return 0

        case .connectBridge:
            return await runConnectBridge(
                executableHint: options.executableOverride ?? arguments.first,
                socketPath: options.socketPath,
                dataDir: options.dataDir,
                idleTimeoutSeconds: options.idleTimeoutSeconds
            )

        case .start:
            return await runStartCommand(
                executableHint: options.executableOverride ?? arguments.first,
                options: options
            )

        case .stop:
            return await runStopCommand(options: options)

        case .restart:
            return await runRestartCommand(
                executableHint: options.executableOverride ?? arguments.first,
                options: options
            )

        case .status:
            return await runStatusCommand(options: options)

        case .update:
            return await runUpdateCommand(
                executableHint: options.executableOverride ?? arguments.first,
                options: options
            )

        case .runForeground:
            return await runForegroundDaemon(options: options)
        }
    }

    // MARK: - Option Parsing & Help

    private static func parseOptions(arguments: [String]) -> Options {
        var options = Options()
        var commandSet = false
        var index = 1

        while index < arguments.count {
            let arg = arguments[index]
            if !commandSet, !arg.hasPrefix("-") {
                switch arg {
                case "run":
                    options.command = .runForeground
                    commandSet = true
                    index += 1
                    continue
                case "start":
                    options.command = .start
                    commandSet = true
                    index += 1
                    continue
                case "stop":
                    options.command = .stop
                    commandSet = true
                    index += 1
                    continue
                case "restart":
                    options.command = .restart
                    commandSet = true
                    index += 1
                    continue
                case "status":
                    options.command = .status
                    commandSet = true
                    index += 1
                    continue
                case "update":
                    options.command = .update
                    commandSet = true
                    index += 1
                    continue
                case "connect":
                    options.command = .connectBridge
                    commandSet = true
                    index += 1
                    continue
                case "version":
                    options.command = .version
                    commandSet = true
                    index += 1
                    continue
                case "help":
                    options.command = .help
                    commandSet = true
                    index += 1
                    continue
                default:
                    options.unknownArgument = arg
                    return options
                }
            }

            switch arg {
            case "--socket" where index + 1 < arguments.count:
                options.socketPath = arguments[index + 1]
                index += 2
            case "--data-dir" where index + 1 < arguments.count:
                options.dataDir = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
                index += 2
            case "--idle-timeout" where index + 1 < arguments.count:
                if let parsed = Int(arguments[index + 1]), parsed > 0 {
                    options.idleTimeoutSeconds = parsed
                }
                index += 2
            case "--timeout" where index + 1 < arguments.count:
                if let parsed = Int(arguments[index + 1]), parsed > 0 {
                    options.timeoutSeconds = parsed
                }
                index += 2
            case "--from" where index + 1 < arguments.count:
                options.updateSource = arguments[index + 1]
                index += 2
            case "--repo" where index + 1 < arguments.count:
                options.updateRepo = arguments[index + 1]
                index += 2
            case "--version" where options.command == .update && index + 1 < arguments.count && !arguments[index + 1].hasPrefix("-"):
                options.updateVersionTag = arguments[index + 1]
                index += 2
            case "--tag" where index + 1 < arguments.count:
                options.updateVersionTag = arguments[index + 1]
                index += 2
            case "--executable" where index + 1 < arguments.count:
                options.executableOverride = arguments[index + 1]
                index += 2
            case "--connect":
                options.command = .connectBridge
                commandSet = true
                index += 1
            case "--version", "-v":
                options.command = .version
                commandSet = true
                index += 1
            case "--help", "-h":
                options.command = .help
                commandSet = true
                index += 1
            case "--drain":
                options.drain = true
                index += 1
            case "--force", "-f":
                options.force = true
                index += 1
            case "--no-wait":
                options.noWait = true
                index += 1
            case "--no-restart":
                options.noRestart = true
                index += 1
            case "--json":
                options.jsonOutput = true
                index += 1
            case "--providers":
                options.includeProviders = true
                index += 1
            default:
                options.unknownArgument = arg
                return options
            }
        }
        return options
    }

    private static func printUsage() {
        let text = """
        santtyd \(AgentRuntimeManager.binaryVersion) (protocol \(AgentRuntimeManager.protocolVersion))
        Persistent NativeAgent runtime daemon for Santty.

        USAGE:
          \(commandName) [COMMAND] [OPTIONS]

        COMMANDS:
          run                Run the daemon in the foreground (default when no command is given)
          start              Start the daemon in the background if not already running
          stop               Stop the running daemon
          restart            Restart the daemon using the current santtyd binary on disk
          status             Show daemon status, PID, version, and active session counts
          update             Update the santtyd binary and restart the running daemon
          connect            Bridge stdin/stdout to the Unix socket daemon (alias: --connect)
          thread read <id>   Read a Native Agent thread (see thread --help)
          mobile <cmd>       Manage mobile WebSocket access and device pairing (see mobile --help)
          version            Print binary and protocol version (alias: --version)
          help               Show this help message (alias: -h, --help)

        COMMON OPTIONS:
          --socket <path>           Override Unix socket path (default: ~/.santty/run/santtyd.sock)
          --data-dir <dir>          Override thread store directory (default: ~/.santty/threads)
          --idle-timeout <sec>      Idle session sweep timeout in seconds (default: 1800)

        STOP / RESTART OPTIONS:
          --drain                   Request graceful drain (wait for active turns/clients to finish)
          --force, -f               Escalate to SIGKILL if graceful stop times out
          --timeout <sec>           Seconds to wait for shutdown (default: 10, or 30 with --drain)
          --no-wait                 With stop --drain, return immediately after marking draining

        STATUS OPTIONS:
          --json                    Emit JSON status output
          --providers               Include probed agent CLI availability on this host

        UPDATE OPTIONS:
          --from <path|url>         Install from a local binary path or direct HTTP(S) URL
          --repo <owner/repo>       GitHub repo for Linux release downloads (default: \(defaultUpdateRepo))
          --tag <tag>               Specific release tag (e.g. v1.3.0; default: latest)
          --no-restart              Replace binary without restarting a running daemon
          --drain / --force         Passed through when restarting the running daemon
        """
        print(text)
    }

    // MARK: - Foreground Daemon

    private static func runForegroundDaemon(options: Options) async -> Int32 {
        // Ignore SIGHUP in daemon mode so a daemon auto-spawned from an SSH `--connect` session
        // continues running uninterrupted after the SSH session disconnects.
        signal(SIGHUP, SIG_IGN)

        let lockPath = SanttyDaemonPaths.lockPath(forSocketPath: options.socketPath)
        let lock: SanttyDaemonLock
        do {
            guard let acquired = try SanttyDaemonLock.tryAcquire(at: lockPath) else {
                // Another santtyd instance already owns this socket.
                return 0
            }
            lock = acquired
        } catch {
            fputs("santtyd: failed acquiring lock: \(error.localizedDescription)\n", stderr)
            return 1
        }
        defer { _ = lock }

        let threadStore = AgentThreadStore(baseDirectory: options.dataDir)
        let manager = AgentRuntimeManager(
            threadStore: threadStore,
            isInProcess: false,
            socketPath: options.socketPath,
            idleTimeout: .seconds(options.idleTimeoutSeconds)
        )

        let (shutdownStream, shutdownCont) = AsyncStream<Void>.makeStream()
        let server = SanttyDaemonServer(
            socketPath: options.socketPath,
            manager: manager,
            onDrainExit: {
                shutdownCont.yield(())
                shutdownCont.finish()
            }
        )

        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        sigInt.setEventHandler {
            shutdownCont.yield(())
            shutdownCont.finish()
        }
        sigTerm.setEventHandler {
            shutdownCont.yield(())
            shutdownCont.finish()
        }
        sigInt.resume()
        sigTerm.resume()

        do {
            try await server.start()
        } catch {
            fputs("santtyd: failed starting server: \(error.localizedDescription)\n", stderr)
            return 1
        }

        for await _ in shutdownStream {
            break
        }
        sigInt.cancel()
        sigTerm.cancel()
        await server.stop()
        return 0
    }

    // MARK: - Maintenance Subcommands (`status`, `start`, `stop`, `restart`, `update`)

    private struct StatusJSONPayload: Codable {
        let running: Bool
        let socketPath: String
        let info: AgentDaemonInfo?
        let providers: [AgentProviderAvailability]?
    }

    private static func probeRunningDaemon(socketPath: String) async -> (info: AgentDaemonInfo?, providers: [AgentProviderAvailability]?) {
        let client = SanttyDaemonClient(
            socketPath: socketPath,
            autoLaunch: false,
            autoDrainOnVersionMismatch: false
        )
        defer { Task { await client.disconnect() } }
        guard let info = try? await client.daemonInfo() else {
            return (nil, nil)
        }
        return (info, nil)
    }

    private static func runStatusCommand(options: Options) async -> Int32 {
        let client = SanttyDaemonClient(
            socketPath: options.socketPath,
            autoLaunch: false,
            autoDrainOnVersionMismatch: false
        )
        defer { Task { await client.disconnect() } }

        let info = try? await client.daemonInfo()
        let providers: [AgentProviderAvailability]?
        if options.includeProviders, info != nil {
            providers = try? await client.listAvailableProviders()
        } else {
            providers = nil
        }

        if options.jsonOutput {
            let payload = StatusJSONPayload(
                running: info != nil,
                socketPath: options.socketPath,
                info: info,
                providers: providers
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(payload), let json = String(data: data, encoding: .utf8) {
                print(json)
            }
            return info != nil ? 0 : 1
        }

        guard let info else {
            let lockPath = SanttyDaemonPaths.lockPath(forSocketPath: options.socketPath)
            if SanttyDaemonLock.isLocked(at: lockPath), let pid = SanttyDaemonLock.readLockPID(at: lockPath) {
                print("santtyd: lock held by pid \(pid), but socket is unresponsive (\(options.socketPath))")
            } else {
                print("santtyd: stopped (\(options.socketPath))")
            }
            return 1
        }

        let stateLabel = info.isDraining ? "draining" : "running"
        print("santtyd: \(stateLabel)")
        print("  pid:             \(info.pid)")
        print("  version:         \(info.binaryVersion) (protocol \(info.protocolVersion))")
        print("  socket:          \(info.socketPath ?? options.socketPath)")
        print("  active sessions: \(info.activeSessionCount) (running turns: \(info.runningTurnCount))")
        if info.binaryVersion != AgentRuntimeManager.binaryVersion {
            print("  note:            on-disk binary is \(AgentRuntimeManager.binaryVersion); run '\(commandName) restart' to switch")
        }
        if let providers {
            let installed = providers.filter(\.installed).map(\.displayName)
            let missing = providers.filter { !$0.installed }.map(\.displayName)
            print("  installed agents: \(installed.isEmpty ? "none" : installed.joined(separator: ", "))")
            if !missing.isEmpty {
                print("  missing agents:   \(missing.joined(separator: ", "))")
            }
        }
        return 0
    }

    private static func runStartCommand(executableHint: String?, options: Options) async -> Int32 {
        if let existing = await probeRunningDaemon(socketPath: options.socketPath).info {
            print("santtyd is already running (pid \(existing.pid), version \(existing.binaryVersion), socket \(options.socketPath))")
            return 0
        }
        guard let started = await spawnAndWaitForDaemon(executableHint: executableHint, options: options) else {
            return 1
        }
        print("santtyd started (pid \(started.pid), version \(started.binaryVersion), socket \(options.socketPath))")
        return 0
    }

    private enum StopOutcome {
        case notRunning
        case stopped(previousInfo: AgentDaemonInfo?, pid: Int32)
        case stillDraining(info: AgentDaemonInfo)
        case failed(String)
    }

    private static func performStop(options: Options) async -> StopOutcome {
        let lockPath = SanttyDaemonPaths.lockPath(forSocketPath: options.socketPath)
        let client = SanttyDaemonClient(
            socketPath: options.socketPath,
            autoLaunch: false,
            autoDrainOnVersionMismatch: false
        )
        let info = try? await client.daemonInfo()

        let lockHeld = SanttyDaemonLock.isLocked(at: lockPath)
        let targetPID: Int32? = info?.pid ?? (lockHeld ? SanttyDaemonLock.readLockPID(at: lockPath) : nil)

        guard let pid = targetPID else {
            await client.disconnect()
            // Clean up any stale socket file left behind by an unclean exit.
            if !lockHeld, FileManager.default.fileExists(atPath: options.socketPath) {
                _ = unlink(options.socketPath)
            }
            return .notRunning
        }

        if options.drain, let info {
            let result: DaemonDrainResult?
            do {
                result = try await client.requestDrain()
            } catch {
                await client.disconnect()
                // If the daemon had zero active sessions, `daemon.drain` can trigger
                // immediate shutdown before the RPC reply flushes.
                if await waitForDaemonExit(pid: pid, lockPath: lockPath, timeoutSeconds: 2) {
                    cleanupStaleSocketIfUnlocked(socketPath: options.socketPath, lockPath: lockPath)
                    return .stopped(previousInfo: info, pid: pid)
                }
                return .failed("failed requesting drain: \(error.localizedDescription)")
            }
            await client.disconnect()
            if options.noWait && result?.drainedImmediately != true {
                return .stillDraining(info: info)
            }
            let waitSeconds = options.timeoutSeconds ?? 30
            if await waitForDaemonExit(pid: pid, lockPath: lockPath, timeoutSeconds: waitSeconds) {
                cleanupStaleSocketIfUnlocked(socketPath: options.socketPath, lockPath: lockPath)
                return .stopped(previousInfo: info, pid: pid)
            }
            if !options.force {
                return .stillDraining(info: info)
            }
        } else {
            await client.disconnect()
        }

        // Graceful SIGTERM so the daemon persists threads and terminates child adapters cleanly.
        if kill(pid, SIGTERM) != 0 {
            let err = PlatformPOSIX.currentErrno()
            if err == ESRCH {
                cleanupStaleSocketIfUnlocked(socketPath: options.socketPath, lockPath: lockPath)
                return .stopped(previousInfo: info, pid: pid)
            }
            return .failed("failed sending SIGTERM to pid \(pid): \(PlatformPOSIX.errorString(err))")
        }

        let waitSeconds = options.timeoutSeconds ?? 10
        if await waitForDaemonExit(pid: pid, lockPath: lockPath, timeoutSeconds: waitSeconds) {
            cleanupStaleSocketIfUnlocked(socketPath: options.socketPath, lockPath: lockPath)
            return .stopped(previousInfo: info, pid: pid)
        }

        if options.force {
            _ = kill(pid, SIGKILL)
            if await waitForDaemonExit(pid: pid, lockPath: lockPath, timeoutSeconds: 3) {
                cleanupStaleSocketIfUnlocked(socketPath: options.socketPath, lockPath: lockPath)
                return .stopped(previousInfo: info, pid: pid)
            }
        }

        return .failed("timed out waiting for santtyd (pid \(pid)) to exit; retry with --force")
    }

    private static func runStopCommand(options: Options) async -> Int32 {
        switch await performStop(options: options) {
        case .notRunning:
            print("santtyd is not running.")
            return 0
        case let .stopped(previousInfo, pid):
            if let previousInfo {
                print("santtyd stopped (pid \(pid), version \(previousInfo.binaryVersion)).")
            } else {
                print("santtyd stopped (pid \(pid)).")
            }
            return 0
        case let .stillDraining(info):
            if options.noWait {
                print("santtyd (pid \(info.pid)) is draining and will exit once active sessions/turns finish.")
                return 0
            }
            fputs("santtyd (pid \(info.pid)) is still draining active sessions/turns; wait longer or use --force.\n", stderr)
            return 1
        case let .failed(reason):
            fputs("santtyd: \(reason)\n", stderr)
            return 1
        }
    }

    private static func runRestartCommand(executableHint: String?, options: Options) async -> Int32 {
        let previousInfo: AgentDaemonInfo?
        let previousPID: Int32?

        switch await performStop(options: options) {
        case .notRunning:
            previousInfo = nil
            previousPID = nil
        case let .stopped(info, pid):
            previousInfo = info
            previousPID = pid
        case let .stillDraining(info):
            fputs("santtyd (pid \(info.pid)) is still draining active sessions/turns; cannot restart yet (use --force to interrupt).\n", stderr)
            return 1
        case let .failed(reason):
            fputs("santtyd: \(reason)\n", stderr)
            return 1
        }

        guard let started = await spawnAndWaitForDaemon(executableHint: executableHint, options: options) else {
            return 1
        }

        if let previousPID {
            let oldVer = previousInfo?.binaryVersion ?? "unknown"
            print("santtyd restarted: pid \(previousPID) (\(oldVer)) -> pid \(started.pid) (\(started.binaryVersion))")
        } else {
            print("santtyd started (pid \(started.pid), version \(started.binaryVersion), socket \(options.socketPath))")
        }
        return 0
    }

    private static func runUpdateCommand(executableHint: String?, options: Options) async -> Int32 {
        guard let targetBinaryPath = resolveSelfExecutablePath(argv0: executableHint) else {
            fputs("santtyd: unable to locate current santtyd executable path\n", stderr)
            return 1
        }

        let wasRunningInfo = await probeRunningDaemon(socketPath: options.socketPath).info

        // Determine update source: explicit `--from`, or platform default.
        let resolvedSource: String?
        if let explicit = options.updateSource?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            resolvedSource = explicit
        } else {
            #if os(Linux)
            let repo = options.updateRepo
                ?? ProcessInfo.processInfo.environment["SANTTY_UPDATE_REPO"]
                ?? defaultUpdateRepo
            let arch = currentLinuxArchName()
            let assetName = "santtyd-linux-\(arch)"
            if let tag = options.updateVersionTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
                resolvedSource = "https://github.com/\(repo)/releases/download/\(tag)/\(assetName)"
            } else {
                resolvedSource = "https://github.com/\(repo)/releases/latest/download/\(assetName)"
            }
            #else
            resolvedSource = nil
            #endif
        }

        guard let source = resolvedSource else {
            // macOS without `--from`: if Santty.app updated the on-disk binary, restart the older running daemon.
            if let running = wasRunningInfo, running.binaryVersion != AgentRuntimeManager.binaryVersion {
                print("On-disk santtyd (\(AgentRuntimeManager.binaryVersion)) is newer than running daemon (\(running.binaryVersion)); restarting...")
                return await runRestartCommand(executableHint: targetBinaryPath, options: options)
            }
            print("santtyd \(AgentRuntimeManager.binaryVersion) on macOS is bundled with Santty.app.")
            print("Use 'Santty -> Check for Updates...' to upgrade, or pass '--from <path-or-url>' to install a specific binary.")
            return 0
        }

        let targetDir = (targetBinaryPath as NSString).deletingLastPathComponent
        let stagingPath = (targetDir as NSString).appendingPathComponent(".santtyd.update.\(ProcessInfo.processInfo.processIdentifier)")
        defer {
            if FileManager.default.fileExists(atPath: stagingPath) {
                try? FileManager.default.removeItem(atPath: stagingPath)
            }
        }

        if source.hasPrefix("https://") || source.hasPrefix("http://") {
            print("Downloading santtyd from \(source)...")
            do {
                try downloadFile(from: source, to: stagingPath)
            } catch {
                fputs("santtyd: download failed: \(error.localizedDescription)\n", stderr)
                return 1
            }
        } else {
            let expandedSource = (source as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expandedSource) else {
                fputs("santtyd: update source not found: \(expandedSource)\n", stderr)
                return 1
            }
            do {
                if FileManager.default.fileExists(atPath: stagingPath) {
                    try FileManager.default.removeItem(atPath: stagingPath)
                }
                try FileManager.default.copyItem(atPath: expandedSource, toPath: stagingPath)
            } catch {
                fputs("santtyd: failed staging binary from \(expandedSource): \(error.localizedDescription)\n", stderr)
                return 1
            }
        }

        // Verify the staged binary is executable and responds cleanly to `--version`.
        let newVersionLine: String
        do {
            newVersionLine = try installStagedBinaryAtomically(stagedPath: stagingPath, targetPath: targetBinaryPath)
        } catch {
            fputs("santtyd: \(error.localizedDescription)\n", stderr)
            return 1
        }

        print("Installed \(newVersionLine) -> \(targetBinaryPath)")

        if options.noRestart {
            if wasRunningInfo != nil {
                print("Daemon is still running the previous binary; run '\(commandName) restart' when ready.")
            }
            return 0
        }

        if wasRunningInfo != nil {
            return await runRestartCommand(executableHint: targetBinaryPath, options: options)
        }
        return 0
    }

    /// Validates a staged `santtyd` binary (chmod + `--version` check) and atomically renames it over `targetPath`.
    public static func installStagedBinaryAtomically(stagedPath: String, targetPath: String) throws -> String {
        guard chmod(stagedPath, 0o755) == 0 else {
            let err = PlatformPOSIX.currentErrno()
            throw UnixSocketError.system(operation: "chmod staged santtyd", errnoValue: err)
        }
        let versionOutput = try probeBinaryVersion(executablePath: stagedPath)
        guard versionOutput.hasPrefix("santtyd ") else {
            throw AgentTransportError(
                "Downloaded file is not a valid santtyd executable (unexpected --version output: '\(versionOutput)')",
                kind: .invalidExecutable
            )
        }
        guard rename(stagedPath, targetPath) == 0 else {
            let err = PlatformPOSIX.currentErrno()
            throw UnixSocketError.system(operation: "Replace santtyd binary at \(targetPath)", errnoValue: err)
        }
        return versionOutput
    }

    private static func probeBinaryVersion(executablePath: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["--version"]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AgentTransportError(
                "Staged binary failed --version check (exit \(process.terminationStatus))\(errText.isEmpty ? "" : ": \(errText)")",
                kind: .invalidExecutable
            )
        }
        return String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func downloadFile(from urlString: String, to destinationPath: String) throws {
        let tool: (executable: String, arguments: [String])
        if let curl = try? LoginShellEnvironment.resolveExecutable(named: "curl", allowShellProbe: false) {
            tool = (
                curl.url.path,
                ["-fsSL", "--connect-timeout", "15", "--max-time", "300", "-o", destinationPath, urlString]
            )
        } else if let wget = try? LoginShellEnvironment.resolveExecutable(named: "wget", allowShellProbe: false) {
            tool = (
                wget.url.path,
                ["-q", "--timeout=15", "-O", destinationPath, urlString]
            )
        } else {
            throw AgentTransportError(
                "Neither 'curl' nor 'wget' was found on PATH; download the binary manually and pass '--from <path>'.",
                kind: .notInstalled
            )
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool.executable)
        process.arguments = tool.arguments
        let errPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        try process.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AgentTransportError(
                "HTTP download exited with status \(process.terminationStatus)\(errText.isEmpty ? "" : ": \(errText)")",
                kind: .launchFailed
            )
        }
    }

    private static func currentLinuxArchName() -> String {
        #if arch(arm64)
        return "aarch64"
        #else
        return "x86_64"
        #endif
    }

    private static func spawnAndWaitForDaemon(
        executableHint: String?,
        options: Options
    ) async -> AgentDaemonInfo? {
        guard let selfExec = resolveSelfExecutablePath(argv0: executableHint) else {
            fputs("santtyd: unable to locate executable to start daemon\n", stderr)
            return nil
        }
        let spawnArgs = [
            "--socket", options.socketPath,
            "--data-dir", options.dataDir.path,
            "--idle-timeout", "\(options.idleTimeoutSeconds)",
        ]
        do {
            _ = try UnixSocketSupport.spawnDetached(executablePath: selfExec, arguments: spawnArgs)
        } catch {
            fputs("santtyd: failed starting daemon: \(error.localizedDescription)\n", stderr)
            return nil
        }

        for attempt in 0..<60 {
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if let info = await probeRunningDaemon(socketPath: options.socketPath).info {
                return info
            }
        }
        fputs("santtyd: daemon did not become ready at \(options.socketPath)\n", stderr)
        return nil
    }

    private static func waitForDaemonExit(pid: Int32, lockPath: String, timeoutSeconds: Int) async -> Bool {
        let iterations = max(1, timeoutSeconds * 20)
        for _ in 0..<iterations {
            // Reap if this process itself spawned the daemon (prevents zombie `kill(pid, 0) == 0`).
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            if !SanttyDaemonLock.isLocked(at: lockPath) {
                return true
            }
            let processAlive = kill(pid, 0) == 0 || PlatformPOSIX.currentErrno() == EPERM
            if !processAlive {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        var status: Int32 = 0
        _ = waitpid(pid, &status, WNOHANG)
        if !SanttyDaemonLock.isLocked(at: lockPath) {
            return true
        }
        return !(kill(pid, 0) == 0 || PlatformPOSIX.currentErrno() == EPERM)
    }

    private static func cleanupStaleSocketIfUnlocked(socketPath: String, lockPath: String) {
        guard !SanttyDaemonLock.isLocked(at: lockPath) else { return }
        if FileManager.default.fileExists(atPath: socketPath) {
            _ = unlink(socketPath)
        }
    }

    // MARK: - `--connect` Stdio <-> Unix Socket Bridge

    private static func runConnectBridge(
        executableHint: String?,
        socketPath: String,
        dataDir: URL,
        idleTimeoutSeconds: Int
    ) async -> Int32 {
        let sockFD: Int32
        if let existingFD = try? UnixSocketSupport.connectSocket(to: socketPath) {
            sockFD = existingFD
        } else {
            guard let selfExec = resolveSelfExecutablePath(argv0: executableHint) else {
                fputs("santtyd: unable to locate executable to auto-start daemon\n", stderr)
                return 1
            }
            let spawnArgs = [
                "--socket", socketPath,
                "--data-dir", dataDir.path,
                "--idle-timeout", "\(idleTimeoutSeconds)",
            ]
            do {
                _ = try UnixSocketSupport.spawnDetached(executablePath: selfExec, arguments: spawnArgs)
            } catch {
                fputs("santtyd: failed auto-starting daemon: \(error.localizedDescription)\n", stderr)
                return 1
            }

            var connectedFD: Int32?
            var lastError: Error?
            for attempt in 0..<40 {
                if attempt > 0 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                do {
                    connectedFD = try UnixSocketSupport.connectSocket(to: socketPath)
                    break
                } catch {
                    lastError = error
                }
            }
            guard let fd = connectedFD else {
                fputs("santtyd: failed connecting to daemon at \(socketPath): \(lastError?.localizedDescription ?? "timeout")\n", stderr)
                return 1
            }
            sockFD = fd
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            final class BridgeFinishBox: @unchecked Sendable {
                private let lock = NSLock()
                private var finished = false
                private let sockFD: Int32
                private let cont: CheckedContinuation<Void, Never>

                init(sockFD: Int32, cont: CheckedContinuation<Void, Never>) {
                    self.sockFD = sockFD
                    self.cont = cont
                }

                func finishOnce() {
                    lock.lock()
                    let shouldResume = !finished
                    finished = true
                    lock.unlock()
                    if shouldResume {
                        _ = shutdown(sockFD, Int32(SHUT_RDWR))
                        _ = PlatformPOSIX.close(fd: sockFD)
                        cont.resume()
                    }
                }
            }

            let box = BridgeFinishBox(sockFD: sockFD, cont: cont)

            // stdin -> Unix socket
            DispatchQueue(label: "Santty.daemon.bridge.in", qos: .userInitiated).async {
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let count = buffer.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return PlatformPOSIX.read(fd: STDIN_FILENO, buffer: base, count: raw.count)
                    }
                    if count > 0 {
                        if !writeAll(fd: sockFD, bytes: buffer, count: count) {
                            break
                        }
                    } else if count == 0 {
                        _ = shutdown(sockFD, Int32(SHUT_WR))
                        break
                    } else {
                        let err = PlatformPOSIX.currentErrno()
                        if err == EINTR { continue }
                        break
                    }
                }
                box.finishOnce()
            }

            // Unix socket -> stdout
            DispatchQueue(label: "Santty.daemon.bridge.out", qos: .userInitiated).async {
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let count = buffer.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return PlatformPOSIX.read(fd: sockFD, buffer: base, count: raw.count)
                    }
                    if count > 0 {
                        if !writeAll(fd: STDOUT_FILENO, bytes: buffer, count: count) {
                            break
                        }
                    } else if count == 0 {
                        break
                    } else {
                        let err = PlatformPOSIX.currentErrno()
                        if err == EINTR { continue }
                        break
                    }
                }
                box.finishOnce()
            }
        }
        return 0
    }

    private static func writeAll(fd: Int32, bytes: [UInt8], count: Int) -> Bool {
        var offset = 0
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            while offset < count {
                let written = PlatformPOSIX.write(fd: fd, buffer: base.advanced(by: offset), count: count - offset)
                if written > 0 {
                    offset += written
                } else {
                    let err = PlatformPOSIX.currentErrno()
                    if err == EINTR { continue }
                    return false
                }
            }
            return true
        }
    }

    private static func resolveSelfExecutablePath(argv0: String?) -> String? {
        if let argv0, !argv0.isEmpty {
            if argv0.contains("/"),
               let resolved = PlatformPOSIX.resolveRealpath(argv0),
               FileManager.default.isExecutableFile(atPath: resolved)
            {
                return resolved
            }
        }
        #if os(Linux)
        if let procSelf = PlatformPOSIX.resolveRealpath("/proc/self/exe"),
           FileManager.default.isExecutableFile(atPath: procSelf)
        {
            return procSelf
        }
        #endif
        if let bundleExec = Bundle.main.executablePath,
           FileManager.default.isExecutableFile(atPath: bundleExec)
        {
            return bundleExec
        }
        if let argv0, !argv0.isEmpty,
           let resolved = try? LoginShellEnvironment.resolveExecutable(named: argv0)
        {
            return resolved.url.path
        }
        return nil
    }
}
