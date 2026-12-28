#if os(macOS)
import Foundation

/// Transport backing a local or SSH-bridged `SanttyDaemonClient` on macOS.
public enum SanttyDaemonTransportMode: Sendable {
    case unixSocket(
        socketPath: String = SanttyDaemonPaths.defaultSocketPath(),
        dataDirectoryPath: String? = nil,
        autoLaunch: Bool = true,
        daemonExecutableProvider: @Sendable () -> String? = SanttyDaemonClient.defaultDaemonExecutablePath
    )
    case sshStdio(
        target: String,
        remoteDisplayName: String,
        remoteCommand: String? = nil,
        sshExecutablePath: String = "/usr/bin/ssh"
    )
    case customStdio(
        executablePath: String,
        arguments: [String],
        environment: [String: String]? = nil,
        displayName: String = "santtyd"
    )
}

extension SanttyDaemonClient {
    /// POSIX `/bin/sh` snippet executed over `ssh -T` to locate and attach to `santtyd` on
    /// either Linux or macOS remote hosts (including `Santty.app` helper bundles).
    public static let defaultRemoteConnectCommand = """
        for p in \
        "$HOME/.santty/bin/santtyd" \
        "/Applications/Santty.app/Contents/Helpers/santtyd" \
        "$HOME/Applications/Santty.app/Contents/Helpers/santtyd" \
        "$HOME/.local/bin/santtyd" \
        "/opt/homebrew/bin/santtyd" \
        "/usr/local/bin/santtyd"; do \
        if [ -x "$p" ]; then exec "$p" --connect; fi; \
        done; \
        if command -v santtyd >/dev/null 2>&1; then exec santtyd --connect; fi; \
        echo 'SANTTY_DAEMON_NOT_INSTALLED' >&2; exit 127
        """

    public static func defaultDaemonExecutablePath() -> String? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/santtyd")
            .path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        let sibling = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("santtyd")
            .path
        if let sibling, FileManager.default.isExecutableFile(atPath: sibling) {
            return sibling
        }
        return nil
    }

    public init(
        socketPath: String = SanttyDaemonPaths.defaultSocketPath(),
        dataDirectoryPath: String? = nil,
        autoLaunch: Bool = true,
        autoDrainOnVersionMismatch: Bool = true,
        daemonExecutableProvider: @escaping @Sendable () -> String? = SanttyDaemonClient.defaultDaemonExecutablePath
    ) {
        self.init(
            connector: Self.makeConnector(
                for: .unixSocket(
                    socketPath: socketPath,
                    dataDirectoryPath: dataDirectoryPath,
                    autoLaunch: autoLaunch,
                    daemonExecutableProvider: daemonExecutableProvider
                ),
                autoDrainOnVersionMismatch: autoDrainOnVersionMismatch
            )
        )
    }

    public init(transport: SanttyDaemonTransportMode) {
        self.init(
            connector: Self.makeConnector(for: transport, autoDrainOnVersionMismatch: true)
        )
    }

    private static func makeConnector(
        for transport: SanttyDaemonTransportMode,
        autoDrainOnVersionMismatch: Bool
    ) -> SanttyDaemonConnector {
        switch transport {
        case let .unixSocket(targetSocket, dataDirectoryPath, autoLaunch, daemonExecutableProvider):
            let maxLineBytes = 256 * 1024 * 1024
            return SanttyDaemonConnector(
                socketPath: targetSocket,
                isRemoteTransport: false,
                autoDrainOnVersionMismatch: autoDrainOnVersionMismatch,
                helloTimeout: .seconds(5),
                remoteLabel: nil,
                sshTarget: nil
            ) {
                if let fd = try? await Task.detached(operation: { try UnixSocketSupport.connectSocket(to: targetSocket) }).value {
                    return UnixSocketLineConnection(
                        fd: fd,
                        labelPrefix: "Santty.daemon.client",
                        maxLineBytes: maxLineBytes
                    )
                }

                guard autoLaunch else {
                    throw AgentTransportError("santtyd is not running at \(targetSocket)", kind: .closed)
                }
                guard let executablePath = daemonExecutableProvider(),
                      FileManager.default.isExecutableFile(atPath: executablePath) else {
                    throw AgentTransportError("santtyd helper executable not found.", kind: .notInstalled)
                }

                var args = ["--socket", targetSocket]
                if let dataDirectoryPath, !dataDirectoryPath.isEmpty {
                    args.append(contentsOf: ["--data-dir", dataDirectoryPath])
                }
                _ = try await Task.detached {
                    try UnixSocketSupport.spawnDetached(executablePath: executablePath, arguments: args)
                }.value

                var lastError: Error = AgentTransportError("Timed out waiting for santtyd", kind: .timeout)
                for attempt in 0..<40 {
                    if attempt > 0 {
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    do {
                        let fd = try await Task.detached { try UnixSocketSupport.connectSocket(to: targetSocket) }.value
                        return UnixSocketLineConnection(
                            fd: fd,
                            labelPrefix: "Santty.daemon.client",
                            maxLineBytes: maxLineBytes
                        )
                    } catch {
                        lastError = error
                    }
                }
                throw AgentTransportError(
                    "Unable to connect to santtyd: \(lastError.localizedDescription)",
                    kind: .launchFailed
                )
            }

        case let .sshStdio(target, remoteDisplayName, remoteCommand, sshExecutablePath):
            let maxLineBytes = SanttyDaemonWireCodec.maxResponseBytes
            return SanttyDaemonConnector(
                socketPath: "ssh://\(target)/~/.santty/run/santtyd.sock",
                isRemoteTransport: true,
                autoDrainOnVersionMismatch: autoDrainOnVersionMismatch,
                helloTimeout: .seconds(15),
                remoteLabel: remoteDisplayName,
                sshTarget: target
            ) {
                let remoteShellCommand = remoteCommand ?? Self.defaultRemoteConnectCommand
                let sshArgs = [
                    "-T",
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=10",
                    "-o", "ServerAliveInterval=15",
                    "-o", "ServerAliveCountMax=3",
                    "--",
                    target,
                    remoteShellCommand,
                ]
                let config = StdioLineTransport.Configuration(
                    executableURL: URL(fileURLWithPath: sshExecutablePath),
                    arguments: sshArgs,
                    workingDirectoryURL: FileManager.default.homeDirectoryForCurrentUser,
                    environment: ProcessInfo.processInfo.environment,
                    maxLineBytes: maxLineBytes
                )
                return try ProcessStdioDaemonConnection(configuration: config)
            }

        case let .customStdio(executablePath, arguments, environment, displayName):
            let maxLineBytes = SanttyDaemonWireCodec.maxResponseBytes
            return SanttyDaemonConnector(
                socketPath: "stdio://\(displayName)",
                isRemoteTransport: true,
                autoDrainOnVersionMismatch: autoDrainOnVersionMismatch,
                helloTimeout: .seconds(10),
                remoteLabel: displayName,
                sshTarget: nil
            ) {
                let config = StdioLineTransport.Configuration(
                    executableURL: URL(fileURLWithPath: executablePath),
                    arguments: arguments,
                    workingDirectoryURL: FileManager.default.homeDirectoryForCurrentUser,
                    environment: environment ?? ProcessInfo.processInfo.environment,
                    maxLineBytes: maxLineBytes
                )
                return try ProcessStdioDaemonConnection(configuration: config)
            }
        }
    }
}
#endif
