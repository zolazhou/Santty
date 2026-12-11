import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Standalone `santtyd` daemon entry point (used on both macOS and Linux).
public enum SanttyDaemonCLI {
    public static func run(arguments: [String] = CommandLine.arguments) async -> Int32 {
        var socketPath = SanttyDaemonPaths.defaultSocketPath()
        var dataDir = SanttyDaemonPaths.defaultThreadStoreDirectory()
        var idleTimeoutSeconds: Int = 30 * 60

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--socket" where index + 1 < arguments.count:
                socketPath = arguments[index + 1]
                index += 2
            case "--data-dir" where index + 1 < arguments.count:
                dataDir = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
                index += 2
            case "--idle-timeout" where index + 1 < arguments.count:
                if let parsed = Int(arguments[index + 1]), parsed > 0 {
                    idleTimeoutSeconds = parsed
                }
                index += 2
            case "--version":
                print("santtyd \(AgentRuntimeManager.binaryVersion) (protocol \(AgentRuntimeManager.protocolVersion))")
                return 0
            default:
                index += 1
            }
        }

        // Ignore SIGPIPE process-wide so broken client sockets return EPIPE instead of killing the daemon.
        signal(SIGPIPE, SIG_IGN)

        let lockPath = SanttyDaemonPaths.lockPath(forSocketPath: socketPath)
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

        let threadStore = AgentThreadStore(baseDirectory: dataDir)
        let manager = AgentRuntimeManager(
            threadStore: threadStore,
            isInProcess: false,
            socketPath: socketPath,
            idleTimeout: .seconds(idleTimeoutSeconds)
        )

        let (shutdownStream, shutdownCont) = AsyncStream<Void>.makeStream()
        let server = SanttyDaemonServer(
            socketPath: socketPath,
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
}
