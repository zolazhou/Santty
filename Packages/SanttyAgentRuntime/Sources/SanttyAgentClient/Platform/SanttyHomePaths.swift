import Foundation

/// Unified user-state directory layout for Santty (`~/.santty/` or `$SANTTY_HOME`).
///
/// Layout:
/// ```text
/// ~/.santty/
/// ├── workspace/          # workspace.json, workspace.json.backup, workspace.json.lock, HerdrBackups/
/// ├── threads/            # threads.sqlite, threads.sqlite-wal/-shm, attachments/
/// ├── adapters/           # managed ACP adapters
/// └── run/                # santtyd.sock, santtyd.lock
/// ```
public enum SanttyHomePaths {
    public static let homeEnvVar = "SANTTY_HOME"

    private static var currentUserHomeDirectoryURL: URL {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #else
        FileManager.default.homeDirectoryForCurrentUser
        #endif
    }

    public static func homeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let rawOverride = environment[homeEnvVar]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOverride.isEmpty
        {
            let expanded = expandTilde(in: rawOverride)
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return currentUserHomeDirectoryURL
            .appendingPathComponent(".santty", isDirectory: true)
            .standardizedFileURL
    }

    public static func workspaceDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        homeDirectory(environment: environment).appendingPathComponent("workspace", isDirectory: true)
    }

    public static func workspaceFileURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        workspaceDirectory(environment: environment).appendingPathComponent("workspace.json")
    }

    public static func threadsDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        homeDirectory(environment: environment).appendingPathComponent("threads", isDirectory: true)
    }

    public static func adaptersDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        homeDirectory(environment: environment).appendingPathComponent("adapters", isDirectory: true)
    }

    public static func runDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        homeDirectory(environment: environment).appendingPathComponent("run", isDirectory: true)
    }

    private static func expandTilde(in path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        let home = currentUserHomeDirectoryURL.path
        if path == "~" {
            return home
        }
        return (home as NSString).appendingPathComponent(String(path.dropFirst(2)))
    }
}
