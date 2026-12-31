import Darwin
import Foundation
import UniformTypeIdentifiers

/// A validated local file or directory target with optional 1-based line and column coordinates.
struct WorkspaceFileLink: Sendable, Equatable, Hashable {
    let fileURL: URL
    let line: Int?
    let column: Int?

    enum Kind {
        case html, text, other, unknown
    }

    static func isMarkdown(_ path: String) -> Bool {
        ["md", "markdown"].contains((path as NSString).pathExtension.lowercased())
    }

    func readMarkdownPreview() -> String? {
        let limit = 256 * 1024
        guard fileURL.isFileURL, !fileURL.hasDirectoryPath,
              (try? fileURL.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        do {
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit, !data.contains(0) else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    static func kind(forPath path: String) -> Kind {
        let ext = (path as NSString).pathExtension.lowercased()
        if ["html", "htm", "xhtml"].contains(ext) { return .html }
        // macOS can associate TypeScript's extension with MPEG transport streams.
        if ["ts", "tsx", "jsx", "md", "toml", "yaml", "yml"].contains(ext) { return .text }
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic else { return .unknown }
        if type.conforms(to: .html) { return .html }
        if type.conforms(to: .image) { return .other }
        if type.conforms(to: .text) || type.conforms(to: .json) || type.conforms(to: .xml) { return .text }
        return .other
    }

    var localKind: Kind {
        guard fileURL.isFileURL, !fileURL.hasDirectoryPath else { return .other }
        let kind = Self.kind(forPath: fileURL.path)
        guard kind != .other else { return .other }
        let url = fileURL.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]) else {
            return kind == .text ? .text : .other
        }
        guard values.isRegularFile == true else { return .other }
        if kind == .html { return .html }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .other }
        defer { try? handle.close() }
        do {
            let sample = try handle.read(upToCount: 8192) ?? Data()
            guard !sample.contains(0) else { return .other }
            if kind == .text { return .text }
            // A bounded read can end partway through a UTF-8 character.
            let text = String(decoding: sample, as: UTF8.self)
            let complete = text.dropLast(sample.count == 8192 ? 1 : 0)
            return complete.contains("\u{FFFD}") || sample.contains(where: { $0 < 9 }) ? .other : .text
        } catch {
            return .other
        }
    }

    var tooltipText: String {
        let base = (fileURL.path as NSString).abbreviatingWithTildeInPath
        switch (line, column) {
        case let (line?, column?):
            return "\(base):\(line):\(column)"
        case let (line?, nil):
            return "\(base):\(line)"
        case (nil, _):
            return base
        }
    }

    static var currentLocalHostNames: Set<String> {
        var names: Set<String> = ["localhost"]
        let processHost = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !processHost.isEmpty {
            names.insert(processHost)
            if let short = processHost.split(separator: ".").first {
                names.insert(String(short))
            }
        }
        var buffer = [CChar](repeating: 0, count: 256)
        if gethostname(&buffer, buffer.count) == 0 {
            let raw = buffer.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "" }
                return String(cString: base)
            }.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !raw.isEmpty {
                names.insert(raw)
                if let short = raw.split(separator: ".").first {
                    names.insert(String(short))
                }
            }
        }
        return names
    }

    /// Parses 1-based `(line, column)` from a destination string and/or `#fragment`.
    /// Supports `:42`, `:42:8`, `:42-50`, `:42:8-50:12`, `(42)`, `(42,8)`, `#L42`, `#L42-L50`, `#L42C8`, `#L42:8`, `#42`.
    static func parseLocation(fromDestination destination: String, fragment: String? = nil) -> (line: Int?, column: Int?) {
        let beforeHash: String
        let extractedFragment: String?
        if let hashIndex = destination.firstIndex(of: "#") {
            beforeHash = String(destination[..<hashIndex])
            let frag = String(destination[destination.index(after: hashIndex)...])
            extractedFragment = frag.isEmpty ? fragment : frag
        } else {
            beforeHash = destination
            extractedFragment = fragment
        }

        let decodedPath = beforeHash.removingPercentEncoding ?? beforeHash
        let (_, pathLine, pathCol) = splitPathAndLocation(decodedPath)
        if let pathLine {
            return (pathLine, pathCol)
        }
        if let effectiveFragment = extractedFragment {
            return parseFragmentLocation(effectiveFragment)
        }
        return (nil, nil)
    }

    /// Resolves a raw terminal hyperlink/token into an existing local `WorkspaceFileLink`.
    /// Strictly enforces local-only host rules and safe scalar validation; never resolves remote hosts.
    static func resolveLocal(
        rawText: String,
        baseWorkingDirectory: String?,
        fileManager: FileManager = .default,
        localHostNames: Set<String> = currentLocalHostNames
    ) -> WorkspaceFileLink? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= NativeTerminalLink.maximumBytes,
              !NativeTerminalLink.hasUnsafeScalars(trimmed) else {
            return nil
        }
        if let decoded = trimmed.removingPercentEncoding, NativeTerminalLink.hasUnsafeScalars(decoded) {
            return nil
        }

        // 1. Explicit file:// URL
        if trimmed.lowercased().hasPrefix("file://") {
            let encoded = encodeNonASCII(trimmed)
            guard let url = URL(string: encoded),
                  url.scheme?.lowercased() == "file",
                  url.user == nil,
                  url.password == nil else {
                return nil
            }
            let host = (url.host ?? "").lowercased()
            guard host.isEmpty || localHostNames.contains(host) else {
                return nil
            }
            let rawPath = url.path
            guard !rawPath.isEmpty, rawPath.hasPrefix("/"), !NativeTerminalLink.hasUnsafeScalars(rawPath) else {
                return nil
            }
            let fragmentLocation: (line: Int?, column: Int?) = url.fragment.map(parseFragmentLocation) ?? (line: nil, column: nil)
            if fileManager.fileExists(atPath: rawPath) {
                return WorkspaceFileLink(
                    fileURL: URL(fileURLWithPath: rawPath).standardizedFileURL,
                    line: fragmentLocation.line,
                    column: fragmentLocation.column
                )
            }
            let (stripped, pathLine, pathCol) = splitPathAndLocation(rawPath)
            guard !stripped.isEmpty, stripped != rawPath, fileManager.fileExists(atPath: stripped) else {
                return nil
            }
            return WorkspaceFileLink(
                fileURL: URL(fileURLWithPath: stripped).standardizedFileURL,
                line: pathLine ?? fragmentLocation.line,
                column: pathCol ?? fragmentLocation.column
            )
        }

        // Reject other URI schemes (e.g. http:, https:, mailto:, javascript:, ssh://)
        if trimmed.contains("://") || trimmed.hasPrefix("//") {
            return nil
        }
        if let colon = trimmed.firstIndex(of: ":") {
            let prefix = String(trimmed[..<colon])
            let suffix = String(trimmed[trimmed.index(after: colon)...])
            let isPureScheme = !prefix.isEmpty
                && prefix.first?.isLetter == true
                && prefix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-") }
            if isPureScheme, !looksLikeLineSuffix(suffix) {
                return nil
            }
        }

        // 2. Local absolute, home-relative, or relative file path
        let pathPart: String
        let fragment: String?
        if let hashIndex = trimmed.firstIndex(of: "#") {
            pathPart = String(trimmed[..<hashIndex])
            let frag = String(trimmed[trimmed.index(after: hashIndex)...])
            fragment = frag.isEmpty ? nil : frag
        } else {
            pathPart = trimmed
            fragment = nil
        }
        guard !pathPart.isEmpty else { return nil }

        let fragmentLocation: (line: Int?, column: Int?) = fragment.map(parseFragmentLocation) ?? (line: nil, column: nil)

        // Try verbatim path first (in case a filename literally contains ":" or "(...)"),
        // then retry with trailing location suffix stripped.
        if let exactURL = resolveExistingPath(pathPart, baseWorkingDirectory: baseWorkingDirectory, fileManager: fileManager) {
            return WorkspaceFileLink(
                fileURL: exactURL,
                line: fragmentLocation.line,
                column: fragmentLocation.column
            )
        }

        let (strippedPath, pathLine, pathCol) = splitPathAndLocation(pathPart)
        guard !strippedPath.isEmpty, strippedPath != pathPart,
              let resolvedURL = resolveExistingPath(strippedPath, baseWorkingDirectory: baseWorkingDirectory, fileManager: fileManager) else {
            return nil
        }
        return WorkspaceFileLink(
            fileURL: resolvedURL,
            line: pathLine ?? fragmentLocation.line,
            column: pathCol ?? fragmentLocation.column
        )
    }

    /// Splits a path from trailing `:line`, `:line:col`, `:line-end`, `:line:col-end:col`,
    /// `(line)`, or `(line,col)` coordinates.
    static func splitPathAndLocation(_ path: String) -> (path: String, line: Int?, column: Int?) {
        // Parenthesized compiler suffix: foo.ts(42,8) or foo.ts(42)
        if path.hasSuffix(")"), let openParen = path.lastIndex(of: "("), openParen > path.startIndex {
            let inside = String(path[path.index(after: openParen)..<path.index(before: path.endIndex)])
            let parts = inside.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if (1...2).contains(parts.count),
               let line = positiveInt(parts[0]) {
                let col: Int?
                if parts.count == 2 {
                    guard let parsedCol = positiveInt(parts[1]) else {
                        return (path, nil, nil)
                    }
                    col = parsedCol
                } else {
                    col = nil
                }
                let prefix = String(path[..<openParen])
                if !prefix.isEmpty {
                    return (prefix, line, col)
                }
            }
        }

        // Colon-delimited suffixes: :line, :line:col, :line-end, :line:col-end:col, trailing :
        var current = path
        if current.hasSuffix(":"), current.count > 1 {
            current.removeLast()
        }

        var numericSegments: [String] = []
        while let colon = current.lastIndex(of: ":") {
            let tail = String(current[current.index(after: colon)...])
            guard isNumericRangeSegment(tail) else { break }
            let prefix = String(current[..<colon])
            guard !prefix.isEmpty else { break }
            numericSegments.append(tail)
            current = prefix
            if numericSegments.count == 3 { break }
        }

        guard !numericSegments.isEmpty else {
            return (path, nil, nil)
        }

        // Reverse because we popped from the right.
        let ordered = Array(numericSegments.reversed())
        // Handle `:42:8-50:12` (3 segments: "42", "8-50", "12") or `:42:8` (2 segments) or `:42` / `:42-50` (1 segment)
        let line = parseLeadingPositiveInt(ordered[0])
        let column: Int? = ordered.count >= 2 ? parseLeadingPositiveInt(ordered[1]) : nil
        guard let line else {
            return (path, nil, nil)
        }
        return (current, line, column)
    }

    static func parseFragmentLocation(_ fragment: String) -> (line: Int?, column: Int?) {
        let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil) }
        let normalized = trimmed.uppercased()

        // Match L42, L42-L50, L42C8, L42C8-L50C12, L42:8
        if normalized.hasPrefix("L") {
            let rest = String(normalized.dropFirst())
            let primary = rest.split(separator: "-", maxSplits: 1).first.map(String.init) ?? rest
            if let cIndex = primary.firstIndex(of: "C") {
                let linePart = String(primary[..<cIndex])
                let colPart = String(primary[primary.index(after: cIndex)...])
                if let line = positiveInt(linePart) {
                    return (line, positiveInt(colPart))
                }
            } else if let colonIndex = primary.firstIndex(of: ":") {
                let linePart = String(primary[..<colonIndex])
                let colPart = String(primary[primary.index(after: colonIndex)...])
                if let line = positiveInt(linePart) {
                    return (line, positiveInt(colPart))
                }
            } else if let line = positiveInt(primary) {
                return (line, nil)
            }
        }

        // Match bare #42 or #42:8
        let primary = trimmed.split(separator: "-", maxSplits: 1).first.map(String.init) ?? trimmed
        let parts = primary.split(separator: ":", maxSplits: 1).map(String.init)
        if let line = positiveInt(parts[0]) {
            let col = parts.count > 1 ? positiveInt(parts[1]) : nil
            return (line, col)
        }
        return (nil, nil)
    }

    private static func resolveExistingPath(
        _ rawPath: String,
        baseWorkingDirectory: String?,
        fileManager: FileManager
    ) -> URL? {
        if rawPath.hasPrefix("/") {
            guard fileManager.fileExists(atPath: rawPath) else { return nil }
            return URL(fileURLWithPath: rawPath).standardizedFileURL
        }
        if rawPath == "~" || rawPath.hasPrefix("~/") {
            let expanded = (rawPath as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"), fileManager.fileExists(atPath: expanded) else { return nil }
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        guard let base = baseWorkingDirectory, base.hasPrefix("/") else {
            return nil
        }

        let baseURL = URL(fileURLWithPath: base, isDirectory: true)
        let candidates = relativePathCandidates(rawPath)

        for candidate in candidates {
            let url = baseURL.appendingPathComponent(candidate).standardizedFileURL
            if fileManager.fileExists(atPath: url.path) {
                return url
            }
        }

        if let gitRoot = findEnclosingGitRoot(from: baseURL, fileManager: fileManager),
           gitRoot.standardizedFileURL.path != baseURL.standardizedFileURL.path {
            for candidate in candidates {
                let url = gitRoot.appendingPathComponent(candidate).standardizedFileURL
                if fileManager.fileExists(atPath: url.path) {
                    return url
                }
            }
        }
        return nil
    }

    private static func relativePathCandidates(_ rawPath: String) -> [String] {
        var result = [rawPath]
        if (rawPath.hasPrefix("a/") || rawPath.hasPrefix("b/")), rawPath.count > 2 {
            result.append(String(rawPath.dropFirst(2)))
        }
        return result
    }

    private static func findEnclosingGitRoot(from directory: URL, fileManager: FileManager) -> URL? {
        var current = directory.standardizedFileURL
        for _ in 0..<16 {
            let gitEntry = current.appendingPathComponent(".git").path
            if fileManager.fileExists(atPath: gitEntry) {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return nil
    }

    private static func looksLikeLineSuffix(_ suffix: String) -> Bool {
        let base = suffix.split(separator: "#", maxSplits: 1).first.map(String.init) ?? suffix
        guard !base.isEmpty else { return false }
        let parts = base.split(separator: ":")
        guard !parts.isEmpty, parts.count <= 3 else { return false }
        return parts.allSatisfy { isNumericRangeSegment(String($0)) }
    }

    private static func isNumericRangeSegment(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        return (1...2).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    private static func parseLeadingPositiveInt(_ value: String) -> Int? {
        let first = value.split(separator: "-", maxSplits: 1).first.map(String.init) ?? value
        return positiveInt(first)
    }

    private static func positiveInt(_ value: String) -> Int? {
        guard !value.isEmpty, value.allSatisfy(\.isNumber), let number = Int(value), number > 0 else {
            return nil
        }
        return number
    }

    private static func encodeNonASCII(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            scalar.value < 128 ? String(scalar) : String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }
}
