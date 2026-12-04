import Foundation

/// Installs and manages ACP adapters inside Santty's isolated Application Support directory:
/// - `binary` targets: HTTPS download -> unpack -> locate executable -> `chmod 0755` -> manifest.
/// - `npx` targets: isolated `npm install --prefix <dir> --no-audit --no-fund <pkg>` so runtime
///   execution invokes `<dir>/node_modules/.bin/<bin>` offline with clean stdout.
actor ManagedAdapterInstaller {
    static let defaultRegistryURL = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!

    let baseDirectory: URL
    private let urlSession: URLSession

    init(
        baseDirectory: URL = ManagedAdapterInstaller.defaultBaseDirectory,
        urlSession: URLSession = .shared
    ) {
        self.baseDirectory = baseDirectory
        self.urlSession = urlSession
    }

    static var defaultBaseDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("Santty", isDirectory: true)
            .appendingPathComponent("agent-adapters", isDirectory: true)
    }

    static func isValidAdapterID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64
            && id.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
            && id != "." && id != ".."
    }

    func fetchRegistry(from url: URL = ManagedAdapterInstaller.defaultRegistryURL) async throws -> ACPRegistryCatalog {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Santty/1.3.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await urlSession.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AgentTransportError("ACP Registry returned HTTP \(http.statusCode)", kind: .remoteError)
        }
        return try JSONDecoder().decode(ACPRegistryCatalog.self, from: data)
    }

    func listInstalled() -> [InstalledManagedAdapter] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let decoder = JSONDecoder()
        var results: [InstalledManagedAdapter] = []
        for dir in children {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? decoder.decode(InstalledManagedAdapter.self, from: data),
                  fm.isExecutableFile(atPath: manifest.executablePath)
            else { continue }
            results.append(manifest)
        }
        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func install(_ entry: ACPRegistryEntry) async throws -> InstalledManagedAdapter {
        guard Self.isValidAdapterID(entry.id) else {
            throw AgentTransportError("Invalid ACP adapter identifier: \(entry.id)", kind: .protocolError)
        }
        guard let channel = entry.distribution.preferredChannel() else {
            throw AgentTransportError(
                "\(entry.name) does not offer a compatible macOS binary or npm distribution.",
                kind: .unsupported
            )
        }

        switch channel {
        case let .binary(_, target):
            return try await installBinary(entry: entry, target: target)
        case let .npx(target):
            return try await installNPMPrefix(entry: entry, target: target)
        case let .uvx(target):
            throw AgentTransportError(
                "Python uvx package '\(target.package)' is not auto-installed yet. Install it with `uv tool install \(target.package)` and add it as a Custom ACP Agent.",
                kind: .unsupported
            )
        }
    }

    func uninstall(id: String) throws {
        guard Self.isValidAdapterID(id) else {
            throw AgentTransportError("Invalid adapter id: \(id)", kind: .protocolError)
        }
        let targetDir = baseDirectory.appendingPathComponent(id, isDirectory: true)
        if FileManager.default.fileExists(atPath: targetDir.path) {
            try FileManager.default.removeItem(at: targetDir)
        }
    }

    // MARK: - Binary Archive Installation

    private func installBinary(entry: ACPRegistryEntry, target: ACPBinaryTarget) async throws -> InstalledManagedAdapter {
        guard let archiveURL = URL(string: target.archive),
              archiveURL.scheme?.lowercased() == "https"
        else {
            throw AgentTransportError("Adapter archive URL must use HTTPS.", kind: .protocolError)
        }

        let (downloadedFile, response) = try await urlSession.download(from: archiveURL)
        defer { try? FileManager.default.removeItem(at: downloadedFile) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AgentTransportError("Failed downloading \(entry.name) (HTTP \(http.statusCode)).", kind: .remoteError)
        }

        return try await installBinaryFromLocalArchive(
            entry: entry,
            target: target,
            archiveFile: downloadedFile,
            originalFilename: archiveURL.lastPathComponent
        )
    }

    /// Extracted helper also usable directly by offline unit tests with local archives.
    func installBinaryFromLocalArchive(
        entry: ACPRegistryEntry,
        target: ACPBinaryTarget,
        archiveFile: URL,
        originalFilename: String
    ) async throws -> InstalledManagedAdapter {
        guard Self.isValidAdapterID(entry.id) else {
            throw AgentTransportError("Invalid ACP adapter identifier: \(entry.id)", kind: .protocolError)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)

        let stagingDir = baseDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let lowerName = originalFilename.lowercased()
        if lowerName.hasSuffix(".zip") {
            try await runTool(executable: "/usr/bin/ditto", arguments: ["-xk", archiveFile.path, stagingDir.path])
        } else if lowerName.hasSuffix(".tar.gz") || lowerName.hasSuffix(".tgz") || lowerName.hasSuffix(".tar.xz") {
            try await runTool(executable: "/usr/bin/tar", arguments: ["-xf", archiveFile.path, "-C", stagingDir.path])
        } else {
            // Bare executable file
            let dest = stagingDir.appendingPathComponent(URL(fileURLWithPath: target.cmd).lastPathComponent)
            try fm.copyItem(at: archiveFile, to: dest)
        }

        let relativeCmd = Self.sanitizedRelativeCommand(target.cmd)
        guard let located = Self.locateExecutable(named: relativeCmd, inside: stagingDir) else {
            throw AgentTransportError("Extracted archive did not contain executable '\(target.cmd)'.", kind: .invalidExecutable)
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: located.path)

        let finalDir = baseDirectory.appendingPathComponent(entry.id, isDirectory: true)
        if fm.fileExists(atPath: finalDir.path) {
            try fm.removeItem(at: finalDir)
        }
        try fm.moveItem(at: stagingDir, to: finalDir)

        let relativeFromStaging = located.path.replacingOccurrences(of: stagingDir.path, with: "")
        let finalExecutablePath = finalDir.path + relativeFromStaging

        let manifest = InstalledManagedAdapter(
            id: entry.id,
            name: entry.name,
            version: entry.version,
            executablePath: finalExecutablePath,
            arguments: target.args ?? [],
            environment: target.env ?? [:],
            installKind: .binary,
            installedAt: Date()
        )
        try writeManifest(manifest, in: finalDir)
        return manifest
    }

    // MARK: - Isolated `npm --prefix` Installation

    private func installNPMPrefix(entry: ACPRegistryEntry, target: ACPPackageTarget) async throws -> InstalledManagedAdapter {
        let resolvedNPM: (url: URL, environment: [String: String])
        do {
            resolvedNPM = try await Task.detached {
                try LoginShellEnvironment.resolveExecutable(named: "npm")
            }.value
        } catch {
            throw AgentTransportError(
                "Node.js (`npm`) is required to install \(entry.name). Install Node.js (e.g. `brew install node`) and retry.",
                kind: .notInstalled
            )
        }

        let fm = FileManager.default
        try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)

        let stagingDir = baseDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        try await runTool(
            executable: resolvedNPM.url.path,
            arguments: ["install", "--prefix", stagingDir.path, "--no-audit", "--no-fund", target.package],
            environment: resolvedNPM.environment
        )

        let binDir = stagingDir.appendingPathComponent("node_modules/.bin", isDirectory: true)
        let bins = (try? fm.contentsOfDirectory(at: binDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let preferredName = Self.inferredBinName(fromPackage: target.package)
        guard let binURL = bins.first(where: { $0.lastPathComponent == preferredName })
            ?? bins.first(where: { $0.lastPathComponent.contains(entry.id) })
            ?? bins.first
        else {
            throw AgentTransportError("npm installed '\(target.package)' but no executable binary was found in node_modules/.bin.", kind: .invalidExecutable)
        }

        let finalDir = baseDirectory.appendingPathComponent(entry.id, isDirectory: true)
        if fm.fileExists(atPath: finalDir.path) {
            try fm.removeItem(at: finalDir)
        }
        try fm.moveItem(at: stagingDir, to: finalDir)

        let finalBinPath = finalDir
            .appendingPathComponent("node_modules/.bin", isDirectory: true)
            .appendingPathComponent(binURL.lastPathComponent)
            .path

        let manifest = InstalledManagedAdapter(
            id: entry.id,
            name: entry.name,
            version: entry.version,
            executablePath: finalBinPath,
            arguments: target.args ?? [],
            environment: target.env ?? [:],
            installKind: .npmPrefix,
            installedAt: Date()
        )
        try writeManifest(manifest, in: finalDir)
        return manifest
    }

    private func writeManifest(_ manifest: InstalledManagedAdapter, in directory: URL) throws {
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
    }

    private func runTool(
        executable: String,
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            let stderrPipe = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderrPipe
            try process.run()
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw AgentTransportError(
                    errText.isEmpty ? "Command failed with exit code \(process.terminationStatus)" : String(errText.prefix(400)),
                    kind: .launchFailed
                )
            }
        }.value
    }

    static func sanitizedRelativeCommand(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("./") {
            cleaned = String(cleaned.dropFirst(2))
        }
        return cleaned
    }

    static func locateExecutable(named relativeCmd: String, inside root: URL) -> URL? {
        guard !relativeCmd.isEmpty, !relativeCmd.contains(".."), !relativeCmd.hasPrefix("/") else {
            return nil
        }
        let fm = FileManager.default
        let direct = root.appendingPathComponent(relativeCmd)
        if fm.fileExists(atPath: direct.path) {
            return direct
        }
        let targetName = URL(fileURLWithPath: relativeCmd).lastPathComponent
        if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                if fileURL.lastPathComponent == targetName,
                   (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    return fileURL
                }
            }
        }
        return nil
    }

    static func inferredBinName(fromPackage pkg: String) -> String {
        // Strip scope (`@org/name@1.2.3` -> `name`)
        let withoutScope: String
        if pkg.hasPrefix("@"), let slash = pkg.firstIndex(of: "/") {
            withoutScope = String(pkg[pkg.index(after: slash)...])
        } else {
            withoutScope = pkg
        }
        if let at = withoutScope.firstIndex(of: "@") {
            return String(withoutScope[..<at])
        }
        return withoutScope
    }
}
