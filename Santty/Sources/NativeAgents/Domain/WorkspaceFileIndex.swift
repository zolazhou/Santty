import CoreServices
import Foundation

struct WorkspaceFileEntry: Equatable, Sendable {
    let path: String
    let isDirectory: Bool
}

/// Fast off-MainActor workspace file/directory indexer and boundary-aware fuzzy matcher for `@` mentions.
///
/// Uses `git ls-files` in Git repositories (respecting `.gitignore`, `.git/info/exclude`, and global
/// excludes with no shallow depth cap) and falls back to a deep `FileManager` scan with nested Git
/// repository detection for non-Git workspaces. Keeps the index fresh via `FSEvents`.
actor WorkspaceFileIndex {
    private struct IndexedEntry: Sendable {
        let path: String
        let isDirectory: Bool
        let lowerPathBytes: [UInt8]
        let originalPathBytes: [UInt8]
        let fileNameStart: Int

        init(path: String, isDirectory: Bool) {
            self.path = path
            self.isDirectory = isDirectory
            let lower = path.lowercased()
            let lowerBytes = Array(lower.utf8)
            let origBytes = Array(path.utf8)
            self.lowerPathBytes = lowerBytes
            // Keep original bytes aligned with lowerPathBytes only when UTF-8 lengths match;
            // otherwise CamelCase detection safely falls back to lowerBytes.
            self.originalPathBytes = origBytes.count == lowerBytes.count ? origBytes : lowerBytes
            if let slashIdx = lowerBytes.lastIndex(of: 0x2F) { // '/'
                self.fileNameStart = slashIdx + 1
            } else {
                self.fileNameStart = 0
            }
        }
    }

    private struct Snapshot: Sendable {
        let files: [IndexedEntry]
        let directories: [IndexedEntry]
    }

    private static let fallbackCacheTTL: TimeInterval = 30
    private static let staleRefreshWaitNanoseconds: UInt64 = 120_000_000 // 120ms

    private var cachedDirectory: String?
    private var cachedSnapshot: Snapshot?
    private var cachedAt: Date?
    private var isStale = false
    private var watchGeneration: UInt64 = 0
    private var watcher: DirectoryEventWatcher?
    private var inFlightScanTask: Task<(directory: String, generation: UInt64, snapshot: Snapshot), Never>?
    private var inFlightScanDirectory: String?

    deinit {
        watcher?.stop()
        inFlightScanTask?.cancel()
    }

    /// Searches indexed workspace files (preserving the original file-only contract).
    func search(in directory: String, query: String, limit: Int = 20) async -> [String] {
        let entries = await searchEntries(
            in: directory,
            query: query,
            limit: limit,
            includeDirectories: false
        )
        return entries.map(\.path)
    }

    /// Searches indexed workspace files (and optionally ancestor directories) with boundary-aware fuzzy ranking.
    func searchEntries(
        in directory: String,
        query: String,
        limit: Int = 25,
        includeDirectories: Bool = true
    ) async -> [WorkspaceFileEntry] {
        guard limit > 0 else { return [] }
        let normalizedDir = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.path
        let snapshot = await loadSnapshot(in: normalizedDir)
        let parsed = WorkspaceFileMatcher.normalizeQuery(query)

        if parsed.lowerQuery.isEmpty {
            if parsed.prefersDirectories, includeDirectories {
                return snapshot.directories.prefix(limit).map {
                    WorkspaceFileEntry(path: $0.path, isDirectory: true)
                }
            }
            return snapshot.files.prefix(limit).map {
                WorkspaceFileEntry(path: $0.path, isDirectory: false)
            }
        }

        let matcher = WorkspaceFileMatcher(parsedQuery: parsed)
        var scored: [(score: Int, entry: WorkspaceFileEntry)] = []
        scored.reserveCapacity(min(snapshot.files.count, 256))

        for item in snapshot.files {
            if let score = matcher.score(
                lowerPathBytes: item.lowerPathBytes,
                originalPathBytes: item.originalPathBytes,
                fileNameStart: item.fileNameStart,
                isDirectory: false
            ) {
                scored.append((score, WorkspaceFileEntry(path: item.path, isDirectory: false)))
            }
        }

        if includeDirectories {
            for item in snapshot.directories {
                if let score = matcher.score(
                    lowerPathBytes: item.lowerPathBytes,
                    originalPathBytes: item.originalPathBytes,
                    fileNameStart: item.fileNameStart,
                    isDirectory: true
                ) {
                    scored.append((score, WorkspaceFileEntry(path: item.path, isDirectory: true)))
                }
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.entry.isDirectory != rhs.entry.isDirectory {
                return parsed.prefersDirectories ? lhs.entry.isDirectory : !lhs.entry.isDirectory
            }
            if lhs.entry.path.count != rhs.entry.path.count {
                return lhs.entry.path.count < rhs.entry.path.count
            }
            return lhs.entry.path < rhs.entry.path
        }

        return Array(scored.prefix(limit).map(\.entry))
    }

    func invalidate() {
        watcher?.stop()
        watcher = nil
        inFlightScanTask?.cancel()
        inFlightScanTask = nil
        inFlightScanDirectory = nil
        cachedDirectory = nil
        cachedSnapshot = nil
        cachedAt = nil
        isStale = false
        watchGeneration &+= 1
    }

    private func markStale(for directory: String) {
        guard cachedDirectory == directory || inFlightScanDirectory == directory else { return }
        watchGeneration &+= 1
        isStale = true
    }

    private func loadSnapshot(in directory: String) async -> Snapshot {
        if cachedDirectory != directory {
            watcher?.stop()
            watcher = nil
            inFlightScanTask?.cancel()
            inFlightScanTask = nil
            inFlightScanDirectory = nil
            cachedDirectory = directory
            cachedSnapshot = nil
            cachedAt = nil
            isStale = true
            watchGeneration &+= 1
            startWatcher(for: directory)
        }

        let hasLiveWatcher = watcher != nil
        if let snapshot = cachedSnapshot {
            let expiredWithoutWatcher: Bool = {
                guard !hasLiveWatcher, let cachedAt else { return false }
                return Date().timeIntervalSince(cachedAt) >= Self.fallbackCacheTTL
            }()

            if !isStale && !expiredWithoutWatcher {
                return snapshot
            }

            // Stale-while-revalidate: refresh in background and wait briefly so fast scans
            // return fresh results immediately while huge repos never stall typing.
            let scanTask = startOrReuseScan(for: directory)
            if let fresh = await awaitBriefly(scanTask, nanoseconds: Self.staleRefreshWaitNanoseconds) {
                applyScanResult(fresh)
                if let updated = cachedSnapshot {
                    return updated
                }
            }
            return snapshot
        }

        let scanTask = startOrReuseScan(for: directory)
        let result = await scanTask.value
        applyScanResult(result)
        return cachedSnapshot ?? result.snapshot
    }

    private func startWatcher(for directory: String) {
        let dir = directory
        let newWatcher = DirectoryEventWatcher(directory: dir) { [weak self] in
            Task { [weak self] in
                await self?.markStale(for: dir)
            }
        }
        if newWatcher.start() {
            watcher = newWatcher
        }
    }

    private func startOrReuseScan(
        for directory: String
    ) -> Task<(directory: String, generation: UInt64, snapshot: Snapshot), Never> {
        if let existing = inFlightScanTask, inFlightScanDirectory == directory, !existing.isCancelled {
            return existing
        }
        inFlightScanTask?.cancel()
        let generation = watchGeneration
        let task = Task.detached(priority: .utility) { () -> (directory: String, generation: UInt64, snapshot: Snapshot) in
            let files = WorkspaceFileScanner.scan(directory: directory)
            let snapshot = Self.buildSnapshot(from: files)
            return (directory, generation, snapshot)
        }
        inFlightScanTask = task
        inFlightScanDirectory = directory
        return task
    }

    private func applyScanResult(_ result: (directory: String, generation: UInt64, snapshot: Snapshot)) {
        guard cachedDirectory == result.directory else { return }
        cachedSnapshot = result.snapshot
        cachedAt = Date()
        if watchGeneration == result.generation {
            isStale = false
        }
        if inFlightScanDirectory == result.directory {
            inFlightScanTask = nil
            inFlightScanDirectory = nil
        }
    }

    private func awaitBriefly<T: Sendable>(
        _ task: Task<T, Never>,
        nanoseconds: UInt64
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                await task.value
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: nanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func buildSnapshot(from sortedFilePaths: [String]) -> Snapshot {
        var fileEntries: [IndexedEntry] = []
        fileEntries.reserveCapacity(sortedFilePaths.count)

        var directorySet: Set<String> = []
        directorySet.reserveCapacity(min(sortedFilePaths.count / 2, 8_192))

        for path in sortedFilePaths {
            fileEntries.append(IndexedEntry(path: path, isDirectory: false))

            var parent = parentDirectory(of: path)
            while let current = parent {
                if !directorySet.insert(current).inserted {
                    break
                }
                parent = parentDirectory(of: current)
            }
        }

        let directoryEntries = directorySet.sorted().map {
            IndexedEntry(path: $0, isDirectory: true)
        }
        return Snapshot(files: fileEntries, directories: directoryEntries)
    }

    private static func parentDirectory(of path: String) -> String? {
        guard let slashIndex = path.lastIndex(of: "/") else { return nil }
        let parent = path[..<slashIndex]
        return parent.isEmpty ? nil : String(parent)
    }
}

// MARK: - WorkspaceFileScanner

enum WorkspaceFileScanner {
    static let maxGitIndexedFiles = 100_000
    static let maxFallbackFiles = 50_000
    static let maxFallbackDepth = 32
    static let maxNestedRepoDepth = 4

    private static let gitCommandTimeoutSeconds: TimeInterval = 8.0
    private static let gitMaxOutputBytes = 32 * 1024 * 1024

    private static let skippedDirectoryNames: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "Derived", "DerivedData",
        "Pods", "target", ".venv", "venv", "__pycache__", ".swiftpm", "dist", ".next",
        ".nuxt", ".turbo", ".cache", ".parcel-cache", ".svelte-kit",
        ".Trash", ".Spotlight-V100", ".fseventsd", ".TemporaryItems",
    ]

    private static let skippedFileNames: Set<String> = [
        ".DS_Store", ".localized",
    ]

    static func scan(directory: String) -> [String] {
        let rootURL = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        if let gitFiles = listFilesWithGit(in: rootURL.path, maxFiles: maxGitIndexedFiles, nestedDepth: 0) {
            return deduplicateAndSort(gitFiles)
        }

        let fallbackFiles = scanWithFileManager(
            rootURL: rootURL,
            maxFiles: maxFallbackFiles,
            maxDepth: maxFallbackDepth,
            nestedDepth: 0
        )
        return deduplicateAndSort(fallbackFiles)
    }

    private static func deduplicateAndSort(_ paths: [String]) -> [String] {
        guard !paths.isEmpty else { return [] }
        var seen: Set<String> = []
        seen.reserveCapacity(paths.count)
        var unique: [String] = []
        unique.reserveCapacity(paths.count)
        for path in paths where !path.isEmpty {
            if seen.insert(path).inserted {
                unique.append(path)
            }
        }
        unique.sort()
        return unique
    }

    /// Lists tracked and non-ignored untracked files via `git ls-files`, excluding unstaged deletions
    /// and descending into untracked nested Git repositories reported with a trailing `/`.
    static func listFilesWithGit(
        in directory: String,
        maxFiles: Int,
        nestedDepth: Int
    ) -> [String]? {
        guard maxFiles > 0 else { return [] }
        guard let output = runGit(
            ["ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            in: directory
        ) else {
            return nil
        }

        let deletedSet: Set<String> = {
            guard let deletedData = runGit(["ls-files", "--deleted", "-z"], in: directory),
                  !deletedData.isEmpty else {
                return []
            }
            return Set(parseNullSeparatedPaths(deletedData, limit: maxFiles))
        }()

        let rawEntries = parseNullSeparatedPaths(output, limit: maxFiles)
        var results: [String] = []
        results.reserveCapacity(rawEntries.count)
        var nestedDirectories: [String] = []

        for entry in rawEntries {
            if results.count >= maxFiles { break }
            if entry.hasSuffix("/") {
                let trimmed = String(entry.dropLast())
                if !trimmed.isEmpty {
                    nestedDirectories.append(trimmed)
                }
                continue
            }
            if deletedSet.contains(entry) {
                continue
            }
            results.append(entry)
        }

        if nestedDepth < maxNestedRepoDepth, !nestedDirectories.isEmpty, results.count < maxFiles {
            let rootURL = URL(fileURLWithPath: directory, isDirectory: true)
            for relDir in nestedDirectories {
                let remaining = maxFiles - results.count
                if remaining <= 0 { break }
                let childURL = rootURL.appendingPathComponent(relDir, isDirectory: true)
                let childFiles: [String]
                if let nestedGit = listFilesWithGit(
                    in: childURL.path,
                    maxFiles: remaining,
                    nestedDepth: nestedDepth + 1
                ) {
                    childFiles = nestedGit
                } else {
                    childFiles = scanWithFileManager(
                        rootURL: childURL,
                        maxFiles: remaining,
                        maxDepth: maxFallbackDepth,
                        nestedDepth: nestedDepth + 1
                    )
                }
                let prefix = relDir + "/"
                for child in childFiles {
                    if results.count >= maxFiles { break }
                    results.append(prefix + child)
                }
            }
        }

        return results
    }

    private static func scanWithFileManager(
        rootURL: URL,
        maxFiles: Int,
        maxDepth: Int,
        nestedDepth: Int
    ) -> [String] {
        guard maxFiles > 0 else { return [] }
        let standardizedRoot = rootURL.standardizedFileURL
        let rootPrefix = standardizedRoot.path.hasSuffix("/")
            ? standardizedRoot.path
            : standardizedRoot.path + "/"
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]

        guard let enumerator = fm.enumerator(
            at: standardizedRoot,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return []
        }

        var results: [String] = []
        results.reserveCapacity(512)

        for case let fileURL as URL in enumerator {
            if results.count >= maxFiles { break }
            let name = fileURL.lastPathComponent
            let values = try? fileURL.resourceValues(forKeys: Set(keys))

            // Do not descend into symlinked directories to prevent cycles or escaping the workspace.
            if values?.isSymbolicLink == true {
                if values?.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            if values?.isDirectory == true {
                if skippedDirectoryNames.contains(name) || enumerator.level >= maxDepth {
                    enumerator.skipDescendants()
                    continue
                }

                // Multi-repo workspace acceleration: if a child folder is itself a Git repo,
                // index it with `git ls-files` so its `.gitignore` is honored accurately.
                if nestedDepth < maxNestedRepoDepth,
                   fm.fileExists(atPath: fileURL.appendingPathComponent(".git").path) {
                    let fullDirPath = fileURL.standardizedFileURL.path
                    if fullDirPath.hasPrefix(rootPrefix) {
                        let relDir = String(fullDirPath.dropFirst(rootPrefix.count))
                        let remaining = maxFiles - results.count
                        if let nestedGitFiles = listFilesWithGit(
                            in: fullDirPath,
                            maxFiles: remaining,
                            nestedDepth: nestedDepth + 1
                        ) {
                            let prefix = relDir.isEmpty ? "" : relDir + "/"
                            for nestedPath in nestedGitFiles {
                                if results.count >= maxFiles { break }
                                results.append(prefix + nestedPath)
                            }
                            enumerator.skipDescendants()
                            continue
                        }
                    }
                }
                continue
            }

            guard values?.isRegularFile == true, !skippedFileNames.contains(name) else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            if fullPath.hasPrefix(rootPrefix) {
                results.append(String(fullPath.dropFirst(rootPrefix.count)))
            }
        }

        return results
    }

    private static func parseNullSeparatedPaths(_ data: Data, limit: Int) -> [String] {
        guard !data.isEmpty, limit > 0 else { return [] }
        var paths: [String] = []
        paths.reserveCapacity(min(limit, 1024))
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = rawBuffer.count
            var start = 0
            for idx in 0..<count {
                if base[idx] == 0 {
                    if idx > start {
                        let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: idx - start)
                        paths.append(String(decoding: slice, as: UTF8.self))
                        if paths.count >= limit { return }
                    }
                    start = idx + 1
                }
            }
            if start < count, paths.count < limit {
                let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: count - start)
                paths.append(String(decoding: slice, as: UTF8.self))
            }
        }
        return paths
    }

    private static func runGit(_ arguments: [String], in directory: String) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = [
            "--no-pager",
            "-c", "core.fsmonitor=false",
            "-c", "core.quotepath=false",
            "-C", directory,
        ] + arguments

        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        process.environment = env

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let timeout = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + gitCommandTimeoutSeconds,
            execute: timeout
        )
        defer { timeout.cancel() }

        do {
            try process.run()
            try? stdoutPipe.fileHandleForWriting.close()

            let readHandle = stdoutPipe.fileHandleForReading
            var output = Data()
            var exceededCap = false
            while true {
                let chunk = readHandle.availableData
                if chunk.isEmpty { break }
                if !exceededCap {
                    let remaining = gitMaxOutputBytes - output.count
                    if chunk.count <= remaining {
                        output.append(chunk)
                    } else {
                        if remaining > 0 {
                            output.append(chunk.prefix(remaining))
                        }
                        exceededCap = true
                        if process.isRunning {
                            process.terminate()
                        }
                    }
                }
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 || exceededCap else {
                return nil
            }
            return output
        } catch {
            return nil
        }
    }
}

// MARK: - WorkspaceFileMatcher

struct ParsedFileQuery: Equatable, Sendable {
    let lowerQuery: String
    let prefersDirectories: Bool
    let containsSlash: Bool
}

/// Boundary-aware tiered fuzzy matcher modeled after T3 Code / fzy ranking:
/// Exact > Prefix > Word-Boundary Substring > Substring > Path Segment/Substring > Fuzzy Filename > Fuzzy Path.
struct WorkspaceFileMatcher: Sendable {
    let parsedQuery: ParsedFileQuery
    private let queryBytes: [UInt8]
    private let isASCII: Bool
    private let queryScalars: [UnicodeScalar]

    private static let exactTier = 0
    private static let prefixTier = 10_000
    private static let wordBoundaryTier = 20_000
    private static let substringTier = 30_000
    private static let pathSegmentTier = 40_000
    private static let pathSubstringTier = 50_000
    private static let filenameFuzzyTier = 70_000
    private static let pathFuzzyTier = 90_000

    init(parsedQuery: ParsedFileQuery) {
        self.parsedQuery = parsedQuery
        let bytes = Array(parsedQuery.lowerQuery.utf8)
        self.queryBytes = bytes
        self.isASCII = bytes.allSatisfy { $0 < 0x80 }
        self.queryScalars = self.isASCII ? [] : Array(parsedQuery.lowerQuery.unicodeScalars)
    }

    /// Normalizes a raw `@` mention query: trims whitespace, converts `\` to `/`,
    /// strips leading `@`, `/`, `./`, `../` (preserving dotfiles like `.env` and `.github`),
    /// and records trailing `/` directory preference.
    static func normalizeQuery(_ raw: String) -> ParsedFileQuery {
        var value = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")

        let prefersDirectories = value.hasSuffix("/")

        // Strip leading `@`, `/`, `./`, `../` prefixes repeatedly while preserving dotfiles.
        while !value.isEmpty {
            if value.hasPrefix("@") || value.hasPrefix("/") {
                value.removeFirst()
            } else if value.hasPrefix("./") {
                value.removeFirst(2)
            } else if value.hasPrefix("../") {
                value.removeFirst(3)
            } else if value == "." || value == ".." {
                value = ""
            } else {
                break
            }
        }

        while value.hasSuffix("/") {
            value.removeLast()
        }

        let lower = value.lowercased()
        return ParsedFileQuery(
            lowerQuery: lower,
            prefersDirectories: prefersDirectories,
            containsSlash: lower.contains("/")
        )
    }

    func score(
        lowerPathBytes: [UInt8],
        originalPathBytes: [UInt8],
        fileNameStart: Int,
        isDirectory: Bool
    ) -> Int? {
        guard !queryBytes.isEmpty else { return 0 }
        guard lowerPathBytes.count >= queryBytes.count else { return nil }

        let baseScore: Int?
        if parsedQuery.containsSlash {
            baseScore = scorePathQuery(
                lowerPathBytes: lowerPathBytes,
                originalPathBytes: originalPathBytes
            )
        } else {
            baseScore = scoreFileNameFirstQuery(
                lowerPathBytes: lowerPathBytes,
                originalPathBytes: originalPathBytes,
                fileNameStart: fileNameStart
            )
        }

        guard let score = baseScore else { return nil }
        let kindAdjustment: Int
        if isDirectory {
            kindAdjustment = parsedQuery.prefersDirectories ? -500 : 150
        } else {
            kindAdjustment = 0
        }
        return score + kindAdjustment
    }

    private func scoreFileNameFirstQuery(
        lowerPathBytes: [UInt8],
        originalPathBytes: [UInt8],
        fileNameStart: Int
    ) -> Int? {
        let qLen = queryBytes.count
        let fileNameLen = lowerPathBytes.count - fileNameStart
        let pathDepthPenalty = min(60, lowerPathBytes.count / 6)

        if fileNameLen >= qLen {
            // Tier 0: exact filename match
            if fileNameLen == qLen,
               bytesEqual(lowerPathBytes, at: fileNameStart, to: queryBytes) {
                return Self.exactTier + pathDepthPenalty
            }

            // Tier 1: filename prefix match
            if bytesEqual(lowerPathBytes, at: fileNameStart, to: queryBytes) {
                let lenPenalty = min(200, fileNameLen - qLen) * 2
                return Self.prefixTier + lenPenalty + pathDepthPenalty
            }

            // Tier 2 / Tier 3: contiguous substring inside filename (boundary-aligned first)
            if let match = findBestSubstring(
                in: lowerPathBytes,
                originalBytes: originalPathBytes,
                rangeStart: fileNameStart,
                rangeEnd: lowerPathBytes.count
            ) {
                let relOffset = match.index - fileNameStart
                let lenPenalty = min(200, fileNameLen - qLen) * 2
                if match.atBoundary {
                    return Self.wordBoundaryTier + relOffset * 4 + lenPenalty + pathDepthPenalty
                }
                return Self.substringTier + relOffset * 4 + lenPenalty + pathDepthPenalty
            }
        }

        // Tier 4 / Tier 5: contiguous substring in full path (segment/word boundary first)
        if let pathMatch = findBestSubstring(
            in: lowerPathBytes,
            originalBytes: originalPathBytes,
            rangeStart: 0,
            rangeEnd: lowerPathBytes.count
        ) {
            let lenPenalty = min(200, lowerPathBytes.count - qLen) * 2
            if pathMatch.atSegmentBoundary {
                return Self.pathSegmentTier + pathMatch.index * 2 + lenPenalty
            }
            if pathMatch.atBoundary {
                return Self.pathSegmentTier + 500 + pathMatch.index * 2 + lenPenalty
            }
            return Self.pathSubstringTier + pathMatch.index * 2 + lenPenalty
        }

        // Tier 6: fuzzy subsequence strictly within filename
        if fileNameLen >= qLen,
           let bonus = fuzzyBonus(
               in: lowerPathBytes,
               originalBytes: originalPathBytes,
               rangeStart: fileNameStart,
               rangeEnd: lowerPathBytes.count
           ) {
            let fuzzyPenalty = max(0, 5_000 - bonus)
            let lenPenalty = min(200, fileNameLen - qLen)
            return Self.filenameFuzzyTier + fuzzyPenalty + lenPenalty + pathDepthPenalty
        }

        // Tier 7: fuzzy subsequence across full path
        if let bonus = fuzzyBonus(
            in: lowerPathBytes,
            originalBytes: originalPathBytes,
            rangeStart: 0,
            rangeEnd: lowerPathBytes.count
        ) {
            let fuzzyPenalty = max(0, 5_000 - bonus)
            let lenPenalty = min(200, lowerPathBytes.count - qLen)
            return Self.pathFuzzyTier + fuzzyPenalty + lenPenalty
        }

        return nil
    }

    private func scorePathQuery(
        lowerPathBytes: [UInt8],
        originalPathBytes: [UInt8]
    ) -> Int? {
        let qLen = queryBytes.count
        let pLen = lowerPathBytes.count
        let lenPenalty = min(200, pLen - qLen) * 2

        // Tier 0: exact path match
        if pLen == qLen, bytesEqual(lowerPathBytes, at: 0, to: queryBytes) {
            return Self.exactTier
        }

        // Tier 1: path prefix or exact trailing path suffix after `/`
        if bytesEqual(lowerPathBytes, at: 0, to: queryBytes) {
            return Self.prefixTier + lenPenalty
        }
        if pLen > qLen,
           lowerPathBytes[pLen - qLen - 1] == 0x2F,
           bytesEqual(lowerPathBytes, at: pLen - qLen, to: queryBytes) {
            return Self.prefixTier + 100 + lenPenalty
        }

        // Tier 2 / Tier 3: contiguous substring in path
        if let match = findBestSubstring(
            in: lowerPathBytes,
            originalBytes: originalPathBytes,
            rangeStart: 0,
            rangeEnd: pLen
        ) {
            if match.atSegmentBoundary {
                return Self.wordBoundaryTier + match.index * 2 + lenPenalty
            }
            if match.atBoundary {
                return Self.wordBoundaryTier + 500 + match.index * 2 + lenPenalty
            }
            return Self.substringTier + match.index * 2 + lenPenalty
        }

        // Tier 4: fuzzy subsequence across full path
        if let bonus = fuzzyBonus(
            in: lowerPathBytes,
            originalBytes: originalPathBytes,
            rangeStart: 0,
            rangeEnd: pLen
        ) {
            let fuzzyPenalty = max(0, 5_000 - bonus)
            return Self.pathSubstringTier + fuzzyPenalty + min(200, pLen - qLen)
        }

        return nil
    }

    private func bytesEqual(_ haystack: [UInt8], at offset: Int, to needle: [UInt8]) -> Bool {
        for i in 0..<needle.count {
            if haystack[offset + i] != needle[i] { return false }
        }
        return true
    }

    private struct SubstringMatch {
        let index: Int
        let atSegmentBoundary: Bool
        let atBoundary: Bool
    }

    private func findBestSubstring(
        in lowerBytes: [UInt8],
        originalBytes: [UInt8],
        rangeStart: Int,
        rangeEnd: Int
    ) -> SubstringMatch? {
        let qLen = queryBytes.count
        guard rangeEnd - rangeStart >= qLen else { return nil }
        let firstByte = queryBytes[0]
        let lastPossibleStart = rangeEnd - qLen

        var best: SubstringMatch?
        var pos = rangeStart
        while pos <= lastPossibleStart {
            if lowerBytes[pos] == firstByte, bytesEqual(lowerBytes, at: pos, to: queryBytes) {
                let atSegment = pos == rangeStart || (pos > 0 && lowerBytes[pos - 1] == 0x2F)
                let atBoundary = atSegment || isWordBoundary(at: pos, lowerBytes: lowerBytes, originalBytes: originalBytes)
                let candidate = SubstringMatch(index: pos, atSegmentBoundary: atSegment, atBoundary: atBoundary)
                if atSegment {
                    return candidate
                }
                if let current = best {
                    if candidate.atBoundary && !current.atBoundary {
                        best = candidate
                    }
                } else {
                    best = candidate
                }
            }
            pos += 1
        }
        return best
    }

    private func isWordBoundary(at index: Int, lowerBytes: [UInt8], originalBytes: [UInt8]) -> Bool {
        guard index > 0 else { return true }
        let prev = lowerBytes[index - 1]
        if prev == 0x2F || prev == 0x2D || prev == 0x5F || prev == 0x2E || prev == 0x20 { // / - _ . space
            return true
        }
        // CamelCase transition: lowercase -> uppercase
        let curOrig = originalBytes[index]
        let prevOrig = originalBytes[index - 1]
        if curOrig >= 0x41 && curOrig <= 0x5A && prevOrig >= 0x61 && prevOrig <= 0x7A {
            return true
        }
        return false
    }

    /// Optimal boundary-aware subsequence score (higher is better).
    /// Returns `nil` if `query` is not a subsequence of the target slice.
    private func fuzzyBonus(
        in lowerBytes: [UInt8],
        originalBytes: [UInt8],
        rangeStart: Int,
        rangeEnd: Int
    ) -> Int? {
        if !isASCII {
            return unicodeFuzzyBonus(
                lowerBytes: lowerBytes,
                rangeStart: rangeStart,
                rangeEnd: rangeEnd
            )
        }

        let m = queryBytes.count
        let n = rangeEnd - rangeStart
        guard n >= m else { return nil }

        // Fast O(n) subsequence pre-check rejects non-matches immediately.
        var qi = 0
        var ti = rangeStart
        while ti < rangeEnd && qi < m {
            if lowerBytes[ti] == queryBytes[qi] {
                qi += 1
            }
            ti += 1
        }
        guard qi == m else { return nil }

        // Cap DP table size on unusually long paths/queries with a greedy fallback.
        if m > 64 || n > 512 {
            return greedyFuzzyBonus(in: lowerBytes, rangeStart: rangeStart, rangeEnd: rangeEnd)
        }

        // Precompute per-character boundary bonus.
        var boundaryBonuses = [Int](repeating: 0, count: n)
        for j in 0..<n {
            let absIdx = rangeStart + j
            if j == 0 {
                boundaryBonuses[j] = 16
            } else {
                let prev = lowerBytes[absIdx - 1]
                if prev == 0x2F { // '/'
                    boundaryBonuses[j] = 18
                } else if prev == 0x2D || prev == 0x5F || prev == 0x20 { // '-' '_' ' '
                    boundaryBonuses[j] = 14
                } else if prev == 0x2E { // '.'
                    boundaryBonuses[j] = 8
                } else {
                    let curOrig = originalBytes[absIdx]
                    let prevOrig = originalBytes[absIdx - 1]
                    if curOrig >= 0x41 && curOrig <= 0x5A && prevOrig >= 0x61 && prevOrig <= 0x7A {
                        boundaryBonuses[j] = 12
                    }
                }
            }
        }

        // Extra penalty when jumping across a '.' into a file extension on a non-consecutive match.
        let negInf = -1_000_000
        var prevD = [Int](repeating: negInf, count: n)
        var prevM = [Int](repeating: negInf, count: n)
        var currD = [Int](repeating: negInf, count: n)
        var currM = [Int](repeating: negInf, count: n)

        let consecutiveBonus = 15
        let baseMatchScore = 10
        let gapPenaltyPerChar = 3

        // Row 0
        let q0 = queryBytes[0]
        var bestSoFar = negInf
        for j in 0..<n {
            let decayed = bestSoFar == negInf ? negInf : bestSoFar - gapPenaltyPerChar
            if lowerBytes[rangeStart + j] == q0 {
                // Slightly prefer earlier matches; strong boundary bonus still overrides depth.
                let startPenalty = min(20, j)
                let score = baseMatchScore + boundaryBonuses[j] - startPenalty
                prevD[j] = score
                bestSoFar = max(score, decayed)
            } else {
                bestSoFar = decayed
            }
            prevM[j] = bestSoFar
        }

        // Rows 1..<m
        for i in 1..<m {
            let qiByte = queryBytes[i]
            var rowBest = negInf
            for j in 0..<n {
                currD[j] = negInf
                let decayed = rowBest == negInf ? negInf : rowBest - gapPenaltyPerChar
                if j >= i, lowerBytes[rangeStart + j] == qiByte {
                    let fromConsecutive = prevD[j - 1] == negInf
                        ? negInf
                        : prevD[j - 1] + consecutiveBonus
                    let fromGap = prevM[j - 1] == negInf
                        ? negInf
                        : prevM[j - 1] - gapPenaltyPerChar
                    let prevBest = max(fromConsecutive, fromGap)
                    if prevBest != negInf {
                        let score = prevBest + baseMatchScore + boundaryBonuses[j]
                        currD[j] = score
                        rowBest = max(score, decayed)
                    } else {
                        rowBest = decayed
                    }
                } else {
                    rowBest = decayed
                }
                currM[j] = rowBest
            }
            swap(&prevD, &currD)
            swap(&prevM, &currM)
        }

        var bestEnd = negInf
        for j in (m - 1)..<n {
            if prevD[j] != negInf {
                let trailingPenalty = min(32, (n - 1 - j) / 2)
                bestEnd = max(bestEnd, prevD[j] - trailingPenalty)
            }
        }
        return bestEnd == negInf ? nil : bestEnd
    }

    private func greedyFuzzyBonus(in lowerBytes: [UInt8], rangeStart: Int, rangeEnd: Int) -> Int? {
        var qi = 0
        var firstIdx = -1
        var prevIdx = -1
        var gapPenalty = 0
        for idx in rangeStart..<rangeEnd {
            if lowerBytes[idx] == queryBytes[qi] {
                if firstIdx == -1 { firstIdx = idx - rangeStart }
                if prevIdx != -1 { gapPenalty += idx - prevIdx - 1 }
                prevIdx = idx
                qi += 1
                if qi == queryBytes.count {
                    let spanPenalty = (prevIdx - rangeStart) - firstIdx + 1 - queryBytes.count
                    return 500 - (firstIdx * 2 + gapPenalty * 3 + spanPenalty)
                }
            }
        }
        return nil
    }

    private func unicodeFuzzyBonus(
        lowerBytes: [UInt8],
        rangeStart: Int,
        rangeEnd: Int
    ) -> Int? {
        let slice = String(decoding: lowerBytes[rangeStart..<rangeEnd], as: UTF8.self)
        let scalars = Array(slice.unicodeScalars)
        guard scalars.count >= queryScalars.count else { return nil }
        var qi = 0
        var firstIdx = -1
        var prevIdx = -1
        var gapPenalty = 0
        for (idx, scalar) in scalars.enumerated() {
            if scalar == queryScalars[qi] {
                if firstIdx == -1 { firstIdx = idx }
                if prevIdx != -1 { gapPenalty += idx - prevIdx - 1 }
                prevIdx = idx
                qi += 1
                if qi == queryScalars.count {
                    let spanPenalty = prevIdx - firstIdx + 1 - queryScalars.count
                    return 500 - (firstIdx * 2 + gapPenalty * 3 + spanPenalty)
                }
            }
        }
        return nil
    }
}

// MARK: - DirectoryEventWatcher (FSEvents)

/// Lightweight FSEvents watcher that invalidates the file index on structural changes
/// (create/delete/rename/ignore-file edits) while ignoring ordinary file content edits.
private final class DirectoryEventWatcher: @unchecked Sendable {
    private final class CallbackBox: @unchecked Sendable {
        let onInvalidate: @Sendable () -> Void
        init(onInvalidate: @escaping @Sendable () -> Void) {
            self.onInvalidate = onInvalidate
        }
    }

    private let directory: String
    private let onInvalidate: @Sendable () -> Void
    private let queue = DispatchQueue(label: "dev.santty.workspace-file-index.fsevents", qos: .utility)
    private let lock = NSLock()
    private var stream: FSEventStreamRef?

    init(directory: String, onInvalidate: @escaping @Sendable () -> Void) {
        self.directory = directory
        self.onInvalidate = onInvalidate
    }

    deinit {
        stop()
    }

    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard stream == nil else { return true }

        let box = CallbackBox(onInvalidate: onInvalidate)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<CallbackBox>.fromOpaque(ptr).retain()
                return ptr
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )

        let pathsToWatch = [directory] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )

        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            Self.eventCallback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.3,
            flags
        ) else {
            return false
        }

        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return false
        }

        stream = created
        return true
    }

    func stop() {
        lock.lock()
        let activeStream = stream
        stream = nil
        lock.unlock()

        guard let activeStream else { return }
        FSEventStreamStop(activeStream)
        FSEventStreamInvalidate(activeStream)
        FSEventStreamRelease(activeStream)
    }

    private static let eventCallback: FSEventStreamCallback = {
        _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
        guard let info = clientCallBackInfo else { return }
        let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()

        let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
        let count = min(numEvents, paths.count)

        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagRootChanged
                | kFSEventStreamEventFlagMount
                | kFSEventStreamEventFlagUnmount
        )
        let structuralMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed
                | kFSEventStreamEventFlagItemIsSymlink
        )

        var shouldInvalidate = false
        for idx in 0..<count {
            let flags = eventFlags[idx]
            if (flags & rescanMask) != 0 {
                shouldInvalidate = true
                break
            }

            let path = paths[idx]
            // Ignore noisy internal git object/log churn that doesn't change the working tree path list.
            if path.contains("/.git/objects/") || path.contains("/.git/logs/") {
                continue
            }

            if (flags & structuralMask) != 0 || DirectoryEventWatcher.isIgnoreOrIndexMetadataPath(path) {
                shouldInvalidate = true
                break
            }
        }

        if shouldInvalidate {
            box.onInvalidate()
        }
    }

    private static func isIgnoreOrIndexMetadataPath(_ path: String) -> Bool {
        path.hasSuffix("/.gitignore")
            || path.hasSuffix("/.ignore")
            || path.hasSuffix("/.git/info/exclude")
            || path.hasSuffix("/.git/index")
            || path.hasSuffix("/.git/HEAD")
    }
}
