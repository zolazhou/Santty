#if os(macOS)
import Dispatch
import Foundation

/// Resolves PATH and CLI executables for macOS GUI launches where the inherited
/// launchd environment often omits Homebrew, mise, nvm, bun, and user-local bins.
public enum LoginShellEnvironment {
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedLoginPath: String?
        private var resolvedOnce = false

        public func loginPath(loader: () -> String?) -> String? {
            let existing: (Bool, String?) = lock.withLock { (resolvedOnce, cachedLoginPath) }
            if existing.0 { return existing.1 }
            let discovered = loader()
            return lock.withLock {
                if !resolvedOnce {
                    cachedLoginPath = discovered
                    resolvedOnce = true
                }
                return cachedLoginPath
            }
        }
    }

    private static let cache = Cache()

    public static var fallbackSearchDirectories: [String] {
        fallbackSearchDirectories(forHome: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    public static func fallbackSearchDirectories(forHome home: String) -> [String] {
        var directories = [
            "\(home)/.santty/bin",
            "\(home)/.local/bin",
            "\(home)/.local/share/mise/shims",
            "\(home)/.bun/bin",
            "\(home)/.cargo/bin",
            "\(home)/.npm-global/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "/snap/bin",
            "/usr/bin",
            "/bin",
        ]
        // Include latest nvm Node bin directory if present (common on Linux dev hosts).
        let nvmRoot = URL(fileURLWithPath: "\(home)/.nvm/versions/node", isDirectory: true)
        if let versions = try? FileManager.default.contentsOfDirectory(
            at: nvmRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            if let latest = versions.map(\.lastPathComponent).sorted().last {
                directories.insert("\(home)/.nvm/versions/node/\(latest)/bin", at: 2)
            }
        }
        let helpersDir = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers").path
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: helpersDir, isDirectory: &isDir), isDir.boolValue {
            directories.append(helpersDir)
        }
        return directories
    }

    private final class CLIContextBox: @unchecked Sendable {
        private let lock = NSLock()
        private var provider: (@Sendable () -> (enabled: Bool, socketPath: String?))?

        public func set(_ provider: (@Sendable () -> (enabled: Bool, socketPath: String?))?) {
            lock.withLock { self.provider = provider }
        }

        public func current() -> (enabled: Bool, socketPath: String?) {
            let fn = lock.withLock { self.provider }
            return fn?() ?? (false, nil)
        }
    }

    private static let cliContextBox = CLIContextBox()

    public static func configureLocalCLIContextProvider(
        _ provider: (@Sendable () -> (enabled: Bool, socketPath: String?))?
    ) {
        cliContextBox.set(provider)
    }

    /// Exposes the local Santty CLI control socket to local native-agent child processes when
    /// GUI CLI access is enabled. Thread reads use the daemon socket independently.
    public static func applyingLocalCLIContext(
        to environment: [String: String],
        cliEnabled: Bool? = nil,
        socketPath: String? = nil
    ) -> [String: String] {
        let defaultContext = cliContextBox.current()
        let enabled = cliEnabled ?? defaultContext.enabled
        let resolvedSocket = socketPath ?? defaultContext.socketPath
        guard enabled, let resolvedSocket, !resolvedSocket.isEmpty else { return environment }
        var env = environment
        if env["SANTTY_CONTROL_SOCKET"]?.isEmpty != false {
            env["SANTTY_CONTROL_SOCKET"] = resolvedSocket
        }
        return env
    }

    /// Validates an explicitly configured absolute executable path.
    public static func validateExplicitExecutable(_ path: String?) throws -> URL? {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        guard raw.hasPrefix("/"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              FileManager.default.isExecutableFile(atPath: raw),
              (try? URL(fileURLWithPath: raw)
                .resolvingSymlinksInPath()
                .resourceValues(forKeys: [.isRegularFileKey])
                .isRegularFile) == true
        else {
            throw AgentTransportError(
                "Choose a valid executable using its absolute path: \(raw)",
                kind: .invalidExecutable
            )
        }
        return URL(fileURLWithPath: raw)
    }

    /// Merges inherited environment PATH with login shell PATH and standard fallback directories.
    /// Call off the main actor when `allowShellProbe` is true.
    public static func enrichedEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        extra: [String: String] = [:],
        allowShellProbe: Bool = true,
        includeFallbackDirectories: Bool = true
    ) -> [String: String] {
        var env = base
        for (key, value) in extra {
            env[key] = value
        }

        var ordered: [String] = []
        var seen = Set<String>()
        func appendPathString(_ pathString: String?) {
            guard let pathString else { return }
            for entry in pathString.split(separator: ":").map(String.init) where !entry.isEmpty {
                if seen.insert(entry).inserted {
                    ordered.append(entry)
                }
            }
        }

        appendPathString(env["PATH"])
        if allowShellProbe {
            appendPathString(cache.loginPath { probeLoginShellPath(base: env) })
        }
        if includeFallbackDirectories {
            let home = env["HOME"].flatMap { $0.isEmpty ? nil : $0 }
                ?? FileManager.default.homeDirectoryForCurrentUser.path
            for directory in fallbackSearchDirectories(forHome: home) {
                if seen.insert(directory).inserted {
                    ordered.append(directory)
                }
            }
        }

        env["PATH"] = ordered.joined(separator: ":")
        return env
    }

    public static func resolveExecutable(
        named command: String,
        overridePath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowShellProbe: Bool = true,
        includeFallbackDirectories: Bool = true
    ) throws -> (url: URL, environment: [String: String]) {
        let env = enrichedEnvironment(
            base: environment,
            allowShellProbe: allowShellProbe,
            includeFallbackDirectories: includeFallbackDirectories
        )
        if let explicit = try validateExplicitExecutable(overridePath) {
            return (explicit, env)
        }
        if command.hasPrefix("/") {
            guard let explicit = try validateExplicitExecutable(command) else {
                throw AgentTransportError("Executable not found: \(command)", kind: .notInstalled)
            }
            return (explicit, env)
        }
        let searchPaths = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in searchPaths where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent(command)
            if FileManager.default.isExecutableFile(atPath: candidate.path),
               (try? candidate.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                return (candidate, env)
            }
        }
        throw AgentTransportError(
            "Cannot find '\(command)'. Install it and ensure it is available on PATH.",
            kind: .notInstalled
        )
    }

    private static func probeLoginShellPath(base: [String: String]) -> String? {
        let candidates = [
            base["SHELL"],
            "/bin/bash",
            "/bin/zsh",
            "/bin/sh",
        ].compactMap { $0 }.filter { !$0.isEmpty && FileManager.default.isExecutableFile(atPath: $0) }
        guard let shellPath = candidates.first else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = ["-lc", "printf '%s' \"$PATH\""]
        process.environment = base
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: timeout)
        defer { timeout.cancel() }

        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty
            else { return nil }
            return text
        } catch {
            return nil
        }
    }
}
#endif
