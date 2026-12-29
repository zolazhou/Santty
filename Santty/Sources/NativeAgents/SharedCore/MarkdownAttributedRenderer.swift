import CoreGraphics
import CoreText
import Foundation
import Markdown
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

extension NSAttributedString.Key {
    /// Marks a Markdown file-link Chip (`MarkdownFileLink`) so `SelectableDisplayTextView`
    /// renders it without underline, draws a rounded Chip background on hover, shows a
    /// pointing-hand cursor, and opens the target file on click.
    static let santtyFileLink = NSAttributedString.Key("santty.markdown.fileLink")

    /// Marks an inline/nested Markdown thematic break paragraph (e.g. inside a blockquote
    /// or list item) so `SelectableDisplayTextView` draws a full-width hairline rule
    /// instead of Unicode dash text.
    static let santtyThematicBreak = NSAttributedString.Key("santty.markdown.thematicBreak")
}

/// Shared vertical and horizontal metrics so Markdown file-link Chips keep their icon,
/// text, and hover pill optically centered without colliding with adjacent punctuation.
enum MarkdownFileLinkChipMetrics {
    static let leadingPadding: CGFloat = 4.0
    static let trailingPadding: CGFloat = 5.5
    static let borderClearance: CGFloat = 0.5

    static func iconSize(for fontSize: CGFloat) -> CGFloat {
        max(12, ceil(fontSize * 1.0))
    }

    static func topAboveBaseline(for font: PlatformFont) -> CGFloat {
        font.capHeight + max(2.6, font.pointSize * 0.22)
    }

    static func bottomBelowBaseline(for font: PlatformFont) -> CGFloat {
        abs(font.descender) + max(1.0, font.pointSize * 0.08)
    }

    static func iconBaselineOffset(for font: PlatformFont, iconSize: CGFloat) -> CGFloat {
        let chipMidAboveBaseline = (topAboveBaseline(for: font) - bottomBelowBaseline(for: font)) * 0.5
        return ((chipMidAboveBaseline - iconSize * 0.5) * 2).rounded() / 2
    }
}

/// Parsed file-link target attached to inline Markdown file Chips.
struct MarkdownFileLink: Sendable, Equatable, Hashable {
    let destination: String
    let filePath: String
    let isAbsolutePath: Bool
    let fragment: String?
    let iconKind: AgentFileIconKind
    let sandboxRoot: String?

    private static let nonFileSchemes: Set<String> = [
        "http", "https", "mailto", "tel", "sms", "facetime", "ftp", "ftps",
        "ssh", "data", "javascript", "about", "urn", "conversation", "santty",
    ]

    private static let webTLDs: Set<String> = [
        "com", "org", "net", "edu", "gov", "io", "co", "app", "dev", "ai",
        "xyz", "me", "tv", "uk", "cn", "jp", "de", "fr", "ca", "au",
    ]

    static func parse(destination: String?) -> MarkdownFileLink? {
        guard let rawDestination = destination?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawDestination.isEmpty,
              !rawDestination.hasPrefix("#") else {
            return nil
        }

        if rawDestination.lowercased().hasPrefix("sandbox:") {
            let root = "/mnt/data"
            guard let url = URLComponents(string: rawDestination),
                  url.host == nil || url.host == "", url.user == nil, url.password == nil,
                  url.port == nil, url.query == nil else { return nil }
            let path = stripLineColumnSuffix(url.path)
            guard path.hasPrefix(root + "/"), !path.hasSuffix("/"),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return MarkdownFileLink(
                destination: rawDestination, filePath: path, isAbsolutePath: true,
                fragment: url.fragment, iconKind: AgentFileIconKind.resolve(for: path), sandboxRoot: root
            )
        }

        // Handle explicit scheme:// URLs first.
        if let schemeRange = rawDestination.range(of: "://") {
            let scheme = rawDestination[..<schemeRange.lowerBound].lowercased()
            guard scheme == "file" else { return nil }
            guard let url = URL(string: rawDestination), url.isFileURL else { return nil }
            let rawPath = url.path
            guard !rawPath.isEmpty else { return nil }
            let isDir = rawDestination.components(separatedBy: "#").first?.hasSuffix("/") == true
            let strippedPath = stripLineColumnSuffix(rawPath)
            let iconInput = isDir && !strippedPath.hasSuffix("/") ? strippedPath + "/" : strippedPath
            return MarkdownFileLink(
                destination: rawDestination,
                filePath: strippedPath,
                isAbsolutePath: true,
                fragment: url.fragment,
                iconKind: AgentFileIconKind.resolve(for: iconInput),
                sandboxRoot: nil
            )
        }

        // Reject protocol-relative web URLs (//example.com/...).
        if rawDestination.hasPrefix("//") {
            return nil
        }

        // Reject non-file URI schemes without "://" (e.g. mailto:, tel:, data:, javascript:).
        if let colon = rawDestination.firstIndex(of: ":") {
            let prefix = String(rawDestination[..<colon])
            let suffix = String(rawDestination[rawDestination.index(after: colon)...])
            if nonFileSchemes.contains(prefix.lowercased()) {
                return nil
            }
            // If prefix looks like a pure URI scheme (letters/digits/+/- without dot or slash)
            // and suffix is NOT a line number like ":42" or ":42:10", treat as non-file URI.
            let isPureScheme = !prefix.isEmpty
                && prefix.first?.isLetter == true
                && prefix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-") }
            if isPureScheme, !isLineSuffix(suffix) {
                return nil
            }
        }

        // Split off #fragment (e.g. #L10-L20).
        let pathPart: String
        let fragment: String?
        if let hashIndex = rawDestination.firstIndex(of: "#") {
            pathPart = String(rawDestination[..<hashIndex])
            let frag = String(rawDestination[rawDestination.index(after: hashIndex)...])
            fragment = frag.isEmpty ? nil : frag
        } else {
            pathPart = rawDestination
            fragment = nil
        }

        let decodedPath = pathPart.removingPercentEncoding ?? pathPart
        let strippedPath = stripLineColumnSuffix(decodedPath)
        guard !strippedPath.isEmpty else { return nil }

        let isAbsolute = strippedPath.hasPrefix("/") || strippedPath.hasPrefix("~/")
        let isExplicitRelative = strippedPath.hasPrefix("./") || strippedPath.hasPrefix("../")
        let iconKind = AgentFileIconKind.resolve(for: strippedPath)

        if !isAbsolute && !isExplicitRelative && !strippedPath.contains("/") {
            if iconKind == .generic {
                let ext = (strippedPath as NSString).pathExtension.lowercased()
                guard !ext.isEmpty, !webTLDs.contains(ext) else { return nil }
            }
        }

        return MarkdownFileLink(
            destination: rawDestination,
            filePath: strippedPath,
            isAbsolutePath: isAbsolute,
            fragment: fragment,
            iconKind: iconKind,
            sandboxRoot: nil
        )
    }

    /// Strict detector for bare file paths written inside inline code spans (e.g. Pi writing
    /// `` `README.md` ``, `` `src/chunker.rs:42` ``, or `` `/home/zola/app/Makefile` ``).
    /// Avoids false positives on identifiers (`state.count`), slash pairs (`true/false`),
    /// CLI flags (`--from`), URLs, versions (`v1.3.0`), and directories (`keys/`).
    static func parseInlineCode(_ rawCode: String) -> MarkdownFileLink? {
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return nil }
        guard !trimmed.hasPrefix("-"), !trimmed.contains("://") else { return nil }
        if trimmed == "/" || trimmed == "." || trimmed == ".." || trimmed == "~" || trimmed == "~/" {
            return nil
        }

        let forbiddenChars = CharacterSet.whitespacesAndNewlines
            .union(.controlCharacters)
            .union(CharacterSet(charactersIn: "\"'`()[]{}<>;|&=*?$!,"))
        guard trimmed.rangeOfCharacter(from: forbiddenChars) == nil else { return nil }

        guard let parsed = parse(destination: trimmed) else { return nil }
        guard !parsed.filePath.hasSuffix("/"), parsed.iconKind != .folder else { return nil }

        // Require either a curated file type / special filename (`README.md`, `Cargo.toml`, `src/a.rs:10`)
        // or an explicit path prefix (`/etc/hosts`, `./gradlew`, `~/notes/file`).
        if parsed.iconKind != .generic {
            // Avoid matching bare `.md` / `.swift` extension tokens with no filename stem,
            // except known dotfiles like `.gitignore`, `.env`, `.npmrc`, `.dockerignore`.
            let lastName = (parsed.filePath as NSString).lastPathComponent
            if lastName.hasPrefix("."),
               parsed.iconKind != .env,
               parsed.iconKind != .git,
               parsed.iconKind != .docker
            {
                return nil
            }
            return parsed
        }

        let hasExplicitPathPrefix = parsed.isAbsolutePath
            || parsed.filePath.hasPrefix("./")
            || parsed.filePath.hasPrefix("../")
        if hasExplicitPathPrefix {
            let lastName = (parsed.filePath as NSString).lastPathComponent
            guard !lastName.isEmpty, lastName != ".", lastName != ".." else { return nil }
            return parsed
        }

        return nil
    }

    func resolvedFileURL(relativeTo workingDirectory: String?) -> URL? {
        guard sandboxRoot == nil else { return nil }
        if isAbsolutePath {
            let expanded = (filePath as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        guard let workingDirectory, !workingDirectory.isEmpty else { return nil }
        return URL(fileURLWithPath: workingDirectory, isDirectory: true)
            .appendingPathComponent(filePath)
            .standardizedFileURL
    }

    #if os(macOS)
    func resolvedFileLink(relativeTo workingDirectory: String?) -> WorkspaceFileLink? {
        guard let url = resolvedFileURL(relativeTo: workingDirectory) else { return nil }
        let location = WorkspaceFileLink.parseLocation(fromDestination: destination, fragment: fragment)
        return WorkspaceFileLink(fileURL: url, line: location.line, column: location.column)
    }
    #endif

    private static func isLineSuffix(_ suffix: String) -> Bool {
        let base = suffix.split(separator: "#", maxSplits: 1).first.map(String.init) ?? suffix
        guard !base.isEmpty else { return false }
        let parts = base.split(separator: ":")
        guard !parts.isEmpty, parts.count <= 2 else { return false }
        return parts.allSatisfy { part in
            let segments = part.split(separator: "-")
            return !segments.isEmpty && segments.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        }
    }

    private static func stripLineColumnSuffix(_ path: String) -> String {
        // Strip trailing :line or :line:col or :line-line suffixes.
        var current = path
        while let colon = current.lastIndex(of: ":") {
            let tail = String(current[current.index(after: colon)...])
            let rangeParts = tail.split(separator: "-")
            let isNumeric = !tail.isEmpty
                && !rangeParts.isEmpty
                && rangeParts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
            guard isNumeric else { break }
            let prefix = String(current[..<colon])
            guard !prefix.isEmpty else { break }
            current = prefix
        }
        return current
    }
}

/// Detected bare (non-Markdown) web URL inside a Markdown `Text` node.
struct MarkdownAutoLinkMatch: Equatable, Sendable {
    let range: NSRange
    let url: URL
}

/// Fast, GFM-style detector for bare `http://`, `https://`, and `www.` URLs in prose text.
/// Intentionally avoids matching bare `host.tld` tokens so filenames like `README.md`, `main.rs`,
/// or `build.sh` are never misclassified as web links.
enum MarkdownAutoLinkDetector {
    private static let disallowedPathCharacters = CharacterSet.whitespacesAndNewlines
        .union(.controlCharacters)
        .union(CharacterSet(charactersIn: "<>\"`\\，。、；：！？（）【】「」『』《》〈〉“”‘’…—～·〔〕〖〗｛｝"))

    static func detect(in text: String) -> [MarkdownAutoLinkMatch] {
        guard text.utf8.count >= 7, mayContainBareURL(text) else { return [] }

        var matches: [MarkdownAutoLinkMatch] = []
        var index = text.startIndex

        while index < text.endIndex {
            let prefixInfo: (isWWW: Bool, afterPrefix: String.Index)?
            if let after = matchPrefix("https://", in: text, at: index) {
                prefixInfo = (false, after)
            } else if let after = matchPrefix("http://", in: text, at: index) {
                prefixInfo = (false, after)
            } else if let after = matchPrefix("www.", in: text, at: index) {
                prefixInfo = (true, after)
            } else {
                prefixInfo = nil
            }

            guard let (isWWW, afterPrefix) = prefixInfo else {
                index = text.index(after: index)
                continue
            }

            guard isValidLeftBoundary(in: text, before: index, isWWW: isWWW) else {
                index = text.index(after: index)
                continue
            }

            let authorityStart = isWWW ? index : afterPrefix
            var cursor = authorityStart
            while cursor < text.endIndex, isAuthorityCharacter(text[cursor]) {
                cursor = text.index(after: cursor)
            }

            if cursor < text.endIndex,
               let firstPathChar = text[cursor].asciiValue,
               firstPathChar == UInt8(ascii: "/")
                || firstPathChar == UInt8(ascii: "?")
                || firstPathChar == UInt8(ascii: "#")
            {
                while cursor < text.endIndex, isAllowedPathCharacter(text[cursor]) {
                    cursor = text.index(after: cursor)
                }
            }

            var candidate = text[index..<cursor]
            candidate = trimTrailingPunctuation(candidate)

            guard !candidate.isEmpty,
                  validateCandidate(candidate, isWWW: isWWW),
                  let url = makeURL(from: candidate, isWWW: isWWW) else {
                index = text.index(after: index)
                continue
            }

            let nsRange = NSRange(candidate.startIndex..<candidate.endIndex, in: text)
            matches.append(MarkdownAutoLinkMatch(range: nsRange, url: url))
            index = candidate.endIndex
        }

        return matches
    }

    private static func mayContainBareURL(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        let count = bytes.count
        var i = 0
        while i < count {
            let b = bytes[i]
            if b == UInt8(ascii: ":"),
               i + 2 < count,
               bytes[i + 1] == UInt8(ascii: "/"),
               bytes[i + 2] == UInt8(ascii: "/")
            {
                return true
            }
            if (b == UInt8(ascii: "w") || b == UInt8(ascii: "W")),
               i + 3 < count,
               (bytes[i + 1] == UInt8(ascii: "w") || bytes[i + 1] == UInt8(ascii: "W")),
               (bytes[i + 2] == UInt8(ascii: "w") || bytes[i + 2] == UInt8(ascii: "W")),
               bytes[i + 3] == UInt8(ascii: ".")
            {
                return true
            }
            i += 1
        }
        return false
    }

    private static func matchPrefix(
        _ prefix: StaticString,
        in text: String,
        at start: String.Index
    ) -> String.Index? {
        var cursor = start
        let prefixBytes = prefix.withUTF8Buffer { Array($0) }
        for expected in prefixBytes {
            guard cursor < text.endIndex, let actual = text[cursor].asciiValue else {
                return nil
            }
            let lowered = (actual >= 65 && actual <= 90) ? actual + 32 : actual
            guard lowered == expected else { return nil }
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    private static func isValidLeftBoundary(in text: String, before index: String.Index, isWWW: Bool) -> Bool {
        guard index > text.startIndex else { return true }
        let prev = text[text.index(before: index)]
        guard let ascii = prev.asciiValue else {
            // Non-ASCII characters (e.g. CJK prose or fullwidth punctuation) are valid boundaries.
            return true
        }
        let isAlphaNum = (ascii >= 48 && ascii <= 57)
            || (ascii >= 65 && ascii <= 90)
            || (ascii >= 97 && ascii <= 122)
        if isAlphaNum || ascii == UInt8(ascii: "_") || ascii == UInt8(ascii: "-") || ascii == UInt8(ascii: ".") {
            return false
        }
        if isWWW {
            return ascii != UInt8(ascii: "/") && ascii != UInt8(ascii: "@")
        } else {
            return ascii != UInt8(ascii: "+")
        }
    }

    private static func isAuthorityCharacter(_ char: Character) -> Bool {
        guard let ascii = char.asciiValue else { return false }
        if (ascii >= 48 && ascii <= 57)
            || (ascii >= 65 && ascii <= 90)
            || (ascii >= 97 && ascii <= 122)
        {
            return true
        }
        switch ascii {
        case UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"),
             UInt8(ascii: ":"), UInt8(ascii: "["), UInt8(ascii: "]"),
             UInt8(ascii: "@"), UInt8(ascii: "%"):
            return true
        default:
            return false
        }
    }

    private static func isAllowedPathCharacter(_ char: Character) -> Bool {
        char.unicodeScalars.allSatisfy { !disallowedPathCharacters.contains($0) }
    }

    private static func trimTrailingPunctuation(_ input: Substring) -> Substring {
        var slice = input
        while let last = slice.last {
            switch last {
            case ".", ",", ";", ":", "!", "?", "'", "\"", "*", "_", "~":
                slice = slice.dropLast()
            case ")":
                if countOccurrences(of: ")", in: slice) > countOccurrences(of: "(", in: slice) {
                    slice = slice.dropLast()
                } else {
                    return slice
                }
            case "]":
                if countOccurrences(of: "]", in: slice) > countOccurrences(of: "[", in: slice) {
                    slice = slice.dropLast()
                } else {
                    return slice
                }
            case "}":
                if countOccurrences(of: "}", in: slice) > countOccurrences(of: "{", in: slice) {
                    slice = slice.dropLast()
                } else {
                    return slice
                }
            default:
                return slice
            }
        }
        return slice
    }

    private static func countOccurrences(of target: Character, in slice: Substring) -> Int {
        var count = 0
        for ch in slice where ch == target {
            count += 1
        }
        return count
    }

    private static func validateCandidate(_ candidate: Substring, isWWW: Bool) -> Bool {
        let afterScheme: Substring
        if isWWW {
            afterScheme = candidate
        } else {
            guard let range = candidate.range(of: "://") else { return false }
            afterScheme = candidate[range.upperBound...]
        }
        guard !afterScheme.isEmpty else { return false }

        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        let remainder = afterScheme[authorityEnd...]
        guard !authority.isEmpty else { return false }

        let hasNonEmptyPath = remainder.hasPrefix("/") && remainder.count > 1

        let hostPort: Substring
        if let atIndex = authority.lastIndex(of: "@") {
            guard !isWWW else { return false }
            let userInfo = authority[..<atIndex]
            guard !userInfo.isEmpty else { return false }
            hostPort = authority[authority.index(after: atIndex)...]
        } else {
            hostPort = authority
        }
        guard !hostPort.isEmpty else { return false }

        if hostPort.hasPrefix("[") {
            guard !isWWW, let closeBracket = hostPort.firstIndex(of: "]") else { return false }
            let ipv6 = hostPort[hostPort.index(after: hostPort.startIndex)..<closeBracket]
            guard !ipv6.isEmpty, ipv6.contains(":"),
                  ipv6.allSatisfy({ ch in
                      guard let a = ch.asciiValue else { return false }
                      return (a >= 48 && a <= 57)
                          || (a >= 65 && a <= 70)
                          || (a >= 97 && a <= 102)
                          || a == UInt8(ascii: ":")
                          || a == UInt8(ascii: ".")
                  }) else {
                return false
            }
            let afterBracket = hostPort[hostPort.index(after: closeBracket)...]
            if afterBracket.isEmpty { return true }
            guard afterBracket.hasPrefix(":") else { return false }
            return isValidPort(afterBracket.dropFirst())
        }

        let host: Substring
        let hasPort: Bool
        if let colonIndex = hostPort.firstIndex(of: ":") {
            host = hostPort[..<colonIndex]
            let portPart = hostPort[hostPort.index(after: colonIndex)...]
            guard !portPart.contains(":"), isValidPort(portPart) else { return false }
            hasPort = true
        } else {
            host = hostPort
            hasPort = false
        }
        guard !host.isEmpty else { return false }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty, labels.allSatisfy(isValidHostLabel) else { return false }

        if isWWW {
            guard labels.count >= 3, let tld = labels.last else { return false }
            return isValidTLD(tld)
        }

        if labels.count == 1 {
            return host.lowercased() == "localhost" || hasPort || hasNonEmptyPath
        }

        if isValidIPv4(labels) {
            return true
        }
        guard let tld = labels.last else { return false }
        return isValidTLD(tld)
    }

    private static func isValidPort(_ port: Substring) -> Bool {
        guard !port.isEmpty, port.count <= 5,
              port.allSatisfy({ $0.asciiValue.map { $0 >= 48 && $0 <= 57 } ?? false }),
              let value = Int(port), value >= 1, value <= 65535 else {
            return false
        }
        return true
    }

    private static func isValidHostLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty,
              let first = label.first?.asciiValue,
              let last = label.last?.asciiValue,
              isASCIIAlphaNum(first),
              isASCIIAlphaNum(last) else {
            return false
        }
        return label.allSatisfy { ch in
            guard let a = ch.asciiValue else { return false }
            return isASCIIAlphaNum(a) || a == UInt8(ascii: "-")
        }
    }

    private static func isValidTLD(_ tld: Substring) -> Bool {
        guard tld.count >= 2, let first = tld.first?.asciiValue, isASCIILetter(first) else {
            return false
        }
        if tld.lowercased().hasPrefix("xn--") {
            return tld.count > 4
        }
        return tld.allSatisfy { ch in
            guard let a = ch.asciiValue else { return false }
            return isASCIILetter(a)
        }
    }

    private static func isValidIPv4(_ labels: [Substring]) -> Bool {
        guard labels.count == 4 else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty
                && label.count <= 3
                && label.allSatisfy { $0.asciiValue.map { $0 >= 48 && $0 <= 57 } ?? false }
                && (Int(label).map { $0 >= 0 && $0 <= 255 } ?? false)
        }
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        isASCIILetter(byte) || (byte >= 48 && byte <= 57)
    }

    private static func makeURL(from candidate: Substring, isWWW: Bool) -> URL? {
        let raw = isWWW ? "https://\(candidate)" : String(candidate)
        if let url = URL(string: raw) {
            return url
        }
        var encoded = ""
        encoded.reserveCapacity(raw.utf8.count)
        for scalar in raw.unicodeScalars {
            if scalar.isASCII {
                encoded.unicodeScalars.append(scalar)
            } else {
                for byte in String(scalar).utf8 {
                    encoded.append(String(format: "%%%02X", byte))
                }
            }
        }
        return URL(string: encoded)
    }
}

/// Cross-platform rendered GFM table cell matrix sharing the exact same
/// `AttributedMarkdownVisitor` inline styling (bold, file-link chips, inline code, links).
struct RenderedMarkdownTableCells {
    let headers: [NSAttributedString]
    let rows: [[NSAttributedString]]
    let alignments: [NSTextAlignment]
    let columnCount: Int
}

#if canImport(AppKit)
/// Rendered GFM table backed by TextKit 1 `NSTextTable` / `NSTextTableBlock`,
/// pre-measured for exact `AgentMarkdownTableCellView` card sizing and horizontal scrolling.
struct RenderedMarkdownTable {
    let attributedString: NSAttributedString
    let contentWidth: CGFloat
    let contentHeight: CGFloat
    let rowCount: Int
    let columnCount: Int
    let isTable: Bool
}
#endif

/// Renders Markdown prose blocks and GFM tables into styled `NSAttributedString`s using Apple's `swift-markdown`,
/// with an O(1) cache for finalized blocks so long streaming turns stay locked at 60/120fps.
@MainActor
final class MarkdownAttributedRenderer {
    static let shared = MarkdownAttributedRenderer()

    private struct CacheKey: Hashable {
        let source: String
        let isUserMessage: Bool
        let baseFontSize: CGFloat
        let bodyFontFamily: String?
        let codeFontFamily: String?
        let schemeID: MarkdownColorSchemeID
    }

    #if canImport(AppKit)
    private struct TableCacheKey: Hashable {
        let source: String
        let baseFontSize: CGFloat
        let bodyFontFamily: String?
        let codeFontFamily: String?
        let widthBucket: Int
        let schemeID: MarkdownColorSchemeID
    }
    #endif

    private var cache: [CacheKey: NSAttributedString] = [:]
    #if canImport(AppKit)
    private var tableCache: [TableCacheKey: RenderedMarkdownTable] = [:]
    #endif
    private let maxCacheEntries = 512

    func renderProse(
        _ source: String,
        baseFontSize: CGFloat = 13,
        bodyFontFamily: String? = nil,
        codeFontFamily: String? = nil,
        scheme: MarkdownColorScheme? = nil,
        isUserMessage: Bool = false,
        cacheable: Bool = true
    ) -> NSAttributedString {
        let activeScheme = scheme ?? MarkdownColorScheme.current
        let normalizedBodyFamily = NativeAgentSharedFontResolver.normalizedFontFamily(bodyFontFamily)
        let normalizedCodeFamily = NativeAgentSharedFontResolver.normalizedFontFamily(codeFontFamily)
        let key = CacheKey(
            source: source,
            isUserMessage: isUserMessage,
            baseFontSize: baseFontSize,
            bodyFontFamily: normalizedBodyFamily,
            codeFontFamily: normalizedCodeFamily,
            schemeID: activeScheme.id
        )
        if cacheable, let hit = cache[key] {
            return hit
        }

        let document = Document(parsing: source, options: isUserMessage ? .disableSmartOpts : [])
        var visitor = AttributedMarkdownVisitor(
            baseFontSize: baseFontSize,
            bodyFontFamily: normalizedBodyFamily,
            codeFontFamily: normalizedCodeFamily,
            scheme: activeScheme,
            isUserMessage: isUserMessage
        )
        var trimmed = trimTrailingNewlines(visitor.visit(document))
        if isUserMessage && trimmed.length == 0 {
            trimmed = visitor.visitText(Text(source))
        }

        if cacheable {
            if cache.count >= maxCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = trimmed
        }
        return trimmed
    }

    func renderTableCells(
        _ source: String,
        baseFontSize: CGFloat = 13,
        bodyFontFamily: String? = nil,
        codeFontFamily: String? = nil,
        scheme: MarkdownColorScheme? = nil
    ) -> RenderedMarkdownTableCells? {
        let activeScheme = scheme ?? MarkdownColorScheme.current
        let document = Document(parsing: source)
        guard let table = document.children.compactMap({ $0 as? Markdown.Table }).first else {
            return nil
        }
        var visitor = AttributedMarkdownVisitor(
            baseFontSize: baseFontSize,
            bodyFontFamily: NativeAgentSharedFontResolver.normalizedFontFamily(bodyFontFamily),
            codeFontFamily: NativeAgentSharedFontResolver.normalizedFontFamily(codeFontFamily),
            scheme: activeScheme
        )
        return visitor.renderTableCellMatrix(table)
    }

    #if canImport(AppKit)
    func renderTable(
        _ source: String,
        baseFontSize: CGFloat = 13,
        bodyFontFamily: String? = nil,
        codeFontFamily: String? = nil,
        availableWidth: CGFloat,
        scheme: MarkdownColorScheme? = nil,
        cacheable: Bool = true
    ) -> RenderedMarkdownTable {
        let activeScheme = scheme ?? MarkdownColorScheme.current
        let normalizedBodyFamily = NativeAgentSharedFontResolver.normalizedFontFamily(bodyFontFamily)
        let normalizedCodeFamily = NativeAgentSharedFontResolver.normalizedFontFamily(codeFontFamily)
        let clampedWidth = max(120, floor(availableWidth))
        let key = TableCacheKey(
            source: source,
            baseFontSize: baseFontSize,
            bodyFontFamily: normalizedBodyFamily,
            codeFontFamily: normalizedCodeFamily,
            widthBucket: Int(clampedWidth.rounded()),
            schemeID: activeScheme.id
        )
        if cacheable, let hit = tableCache[key] {
            return hit
        }

        let document = Document(parsing: source)
        var visitor = AttributedMarkdownVisitor(
            baseFontSize: baseFontSize,
            bodyFontFamily: normalizedBodyFamily,
            codeFontFamily: normalizedCodeFamily,
            scheme: activeScheme
        )

        let rendered: RenderedMarkdownTable
        if let table = document.children.compactMap({ $0 as? Markdown.Table }).first {
            rendered = visitor.renderStandaloneTable(table, availableWidth: clampedWidth)
        } else {
            let fallback = trimTrailingNewlines(visitor.visit(document))
            let measured = Self.measureAttributedSize(fallback, width: clampedWidth)
            rendered = RenderedMarkdownTable(
                attributedString: fallback,
                contentWidth: clampedWidth,
                contentHeight: max(20, measured.height),
                rowCount: 0,
                columnCount: 0,
                isTable: false
            )
        }

        if cacheable {
            if tableCache.count >= maxCacheEntries {
                tableCache.removeAll(keepingCapacity: true)
            }
            tableCache[key] = rendered
        }
        return rendered
    }
    #endif

    func invalidateCache() {
        cache.removeAll(keepingCapacity: false)
        #if canImport(AppKit)
        tableCache.removeAll(keepingCapacity: false)
        #endif
    }

    private func trimTrailingNewlines(_ input: NSAttributedString) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: input)
        while mutable.string.hasSuffix("\n") {
            let lastIndex = mutable.length - 1
            #if canImport(AppKit)
            if let style = mutable.attribute(.paragraphStyle, at: lastIndex, effectiveRange: nil) as? NSParagraphStyle,
               !style.textBlocks.isEmpty {
                break
            }
            #endif
            mutable.deleteCharacters(in: NSRange(location: lastIndex, length: 1))
        }
        return mutable
    }

    nonisolated fileprivate static func measureAttributedSize(
        _ attributed: NSAttributedString,
        width: CGFloat,
        ignoringTrailingEmptyLine: Bool = false
    ) -> CGSize {
        guard width > 4, attributed.length > 0 else { return CGSize(width: max(40, width), height: 20) }
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        var height = used.height
        if ignoringTrailingEmptyLine, layoutManager.extraLineFragmentTextContainer === container {
            height = min(used.maxY, layoutManager.extraLineFragmentRect.minY)
        }
        return CGSize(width: ceil(used.width), height: ceil(height))
    }
}

private struct AttributedMarkdownVisitor: MarkupVisitor {
    typealias Result = NSMutableAttributedString

    let baseFontSize: CGFloat
    let bodyFontFamily: String?
    let codeFontFamily: String?
    let scheme: MarkdownColorScheme
    var isUserMessage = false
    var listDepth: Int = 0
    var linkDepth: Int = 0
    var inTableCell: Bool = false

    private var primaryTextColor: PlatformColor { scheme.primaryText }
    private var headerTextColor: PlatformColor { scheme.tableHeaderText }
    private var secondaryTextColor: PlatformColor { scheme.secondaryText }
    private var inlineCodeColor: PlatformColor { scheme.inlineCodeText }
    private var linkColor: PlatformColor { scheme.link }

    private var activeFontSize: CGFloat {
        inTableCell ? max(8, baseFontSize - 0.5) : baseFontSize
    }
    private func resolvedBodyFont(size: CGFloat, weight: PlatformFontWeight = .regular) -> PlatformFont {
        NativeAgentSharedFontResolver.bodyFont(family: bodyFontFamily, size: size, weight: weight)
    }
    private func resolvedCodeFont(size: CGFloat, weight: PlatformFontWeight = .regular) -> PlatformFont {
        NativeAgentSharedFontResolver.codeFont(family: codeFontFamily, size: size, weight: weight)
    }
    private var bodyFont: PlatformFont { resolvedBodyFont(size: activeFontSize, weight: .regular) }
    private var monoFont: PlatformFont { resolvedCodeFont(size: max(7, activeFontSize - 1), weight: .regular) }
    private var scale: CGFloat { baseFontSize / 13.0 }

    private var bodyLineSpacing: CGFloat {
        isUserMessage ? max(2, (3 * scale).rounded()) : max(3, (5.5 * scale).rounded())
    }

    private func bodyParagraphStyle(
        spacingBefore: CGFloat = 0,
        spacingAfter: CGFloat = 12,
        indent: CGFloat = 0
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = bodyLineSpacing
        style.paragraphSpacingBefore = spacingBefore > 0 ? max(2, (spacingBefore * scale).rounded()) : 0
        style.paragraphSpacing = spacingAfter > 0 ? max(4, (spacingAfter * scale).rounded()) : 0
        style.headIndent = indent
        style.firstLineHeadIndent = indent
        return style
    }

    mutating func defaultVisit(_ markup: any Markup) -> NSMutableAttributedString {
        let output = NSMutableAttributedString()
        for child in markup.children {
            output.append(visit(child))
        }
        return output
    }

    mutating func visitDocument(_ document: Document) -> NSMutableAttributedString {
        let output = NSMutableAttributedString()
        for child in document.children {
            output.append(visit(child))
        }
        return output
    }

    mutating func visitParagraph(_ paragraph: Paragraph) -> NSMutableAttributedString {
        let output = NSMutableAttributedString()
        for child in paragraph.children {
            output.append(visit(child))
        }
        output.addAttribute(.paragraphStyle, value: bodyParagraphStyle(spacingAfter: 12), range: NSRange(location: 0, length: output.length))
        output.append(NSAttributedString(string: "\n"))
        return output
    }

    mutating func visitHeading(_ heading: Heading) -> NSMutableAttributedString {
        let sizeDelta: CGFloat
        switch heading.level {
        case 1: sizeDelta = 5
        case 2: sizeDelta = 3
        case 3: sizeDelta = 1.5
        default: sizeDelta = 0
        }
        let font = resolvedBodyFont(size: baseFontSize + sizeDelta * scale, weight: .semibold)
        let output = NSMutableAttributedString()
        for child in heading.children {
            output.append(visit(child))
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(3, (4 * scale).rounded())
        style.paragraphSpacingBefore = max(6, (12 * scale).rounded())
        style.paragraphSpacing = max(4, (8 * scale).rounded())
        let full = NSRange(location: 0, length: output.length)
        output.addAttributes([
            .font: font,
            .paragraphStyle: style,
        ], range: full)
        applyForegroundColorPreservingLinks(scheme.headingText, to: output)
        output.append(NSAttributedString(string: "\n"))
        return output
    }

    mutating func visitText(_ text: Text) -> NSMutableAttributedString {
        let output = plainText(text.string)
        guard linkDepth == 0 else { return output }
        for match in MarkdownAutoLinkDetector.detect(in: text.string) {
            output.addAttributes([
                .foregroundColor: linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .link: match.url,
            ], range: match.range)
        }
        return output
    }

    private func plainText(_ string: String) -> NSMutableAttributedString {
        NSMutableAttributedString(string: string, attributes: [
            .font: bodyFont,
            .foregroundColor: primaryTextColor,
        ])
    }

    mutating func visitSoftBreak(_ softBreak: SoftBreak) -> NSMutableAttributedString {
        // Keep prompt line breaks without adding paragraph spacing.
        let separator = isUserMessage ? "\u{2028}" : " "
        return NSMutableAttributedString(string: separator, attributes: [.font: bodyFont, .foregroundColor: primaryTextColor])
    }

    mutating func visitInlineHTML(_ inlineHTML: InlineHTML) -> NSMutableAttributedString {
        plainText(inlineHTML.rawHTML)
    }

    mutating func visitHTMLBlock(_ html: HTMLBlock) -> NSMutableAttributedString {
        isUserMessage ? visitText(Text(html.rawHTML + "\n")) : defaultVisit(html)
    }

    mutating func visitLineBreak(_ lineBreak: LineBreak) -> NSMutableAttributedString {
        NSMutableAttributedString(string: "\n", attributes: [.font: bodyFont, .foregroundColor: primaryTextColor])
    }

    mutating func visitStrong(_ strong: Strong) -> NSMutableAttributedString {
        let output = defaultVisit(strong)
        applyFontStyle(bold: true, italic: false, to: output)
        return output
    }

    mutating func visitEmphasis(_ emphasis: Emphasis) -> NSMutableAttributedString {
        let output = defaultVisit(emphasis)
        applyFontStyle(bold: false, italic: true, to: output)
        return output
    }

    mutating func visitStrikethrough(_ strikethrough: Strikethrough) -> NSMutableAttributedString {
        let output = defaultVisit(strikethrough)
        output.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: output.length))
        applyForegroundColorPreservingLinks(secondaryTextColor, to: output)
        return output
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) -> NSMutableAttributedString {
        if let fileLink = MarkdownFileLink.parseInlineCode(inlineCode.code) {
            let trimmed = inlineCode.code.trimmingCharacters(in: .whitespacesAndNewlines)
            return renderFileLinkChip(displayLabel: trimmed, fileLink: fileLink)
        }
        return NSMutableAttributedString(string: inlineCode.code, attributes: [
            .font: monoFont,
            .foregroundColor: inlineCodeColor,
        ])
    }

    mutating func visitLink(_ link: Link) -> NSMutableAttributedString {
        if let fileLink = MarkdownFileLink.parse(destination: link.destination) {
            let extractedLabel = extractPlainText(from: link).trimmingCharacters(in: .whitespacesAndNewlines)
            let displayLabel = extractedLabel.isEmpty
                ? (fileLink.filePath as NSString).lastPathComponent
                : extractedLabel
            return renderFileLinkChip(displayLabel: displayLabel, fileLink: fileLink)
        }
        linkDepth += 1
        let output = defaultVisit(link)
        linkDepth -= 1
        // Never hand an unsupported sandbox URL to the system URL handler.
        if link.destination?.lowercased().hasPrefix("sandbox:") == true { return output }
        let full = NSRange(location: 0, length: output.length)
        output.addAttribute(.foregroundColor, value: linkColor, range: full)
        output.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: full)
        if let destination = link.destination, let url = URL(string: destination) {
            output.addAttribute(.link, value: url, range: full)
        }
        return output
    }

    private func renderFileLinkChip(displayLabel: String, fileLink: MarkdownFileLink) -> NSMutableAttributedString {
        let chipFont = resolvedBodyFont(size: activeFontSize, weight: .medium)
        let chipAttrs: [NSAttributedString.Key: Any] = [
            .font: chipFont,
            .foregroundColor: primaryTextColor,
            .santtyFileLink: fileLink,
        ]

        let iconSize = MarkdownFileLinkChipMetrics.iconSize(for: activeFontSize)
        let leadingPad = MarkdownFileLinkChipMetrics.leadingPadding
        let trailingPad = MarkdownFileLinkChipMetrics.trailingPadding
        let iconImage = MainActor.assumeIsolated {
            PlatformFileIconBridge.paddedFileChipImage(
                for: fileLink.iconKind,
                pointSize: iconSize,
                leadingPadding: leadingPad
            )
        }
        let attachment = NSTextAttachment()
        attachment.image = iconImage
        let yOffset = MarkdownFileLinkChipMetrics.iconBaselineOffset(for: chipFont, iconSize: iconSize)
        attachment.bounds = CGRect(x: 0, y: yOffset, width: leadingPad + iconSize, height: iconSize)

        let output = NSMutableAttributedString(attachment: attachment)
        output.addAttributes(chipAttrs, range: NSRange(location: 0, length: output.length))

        let resolvedLabel = displayLabel.isEmpty
            ? (fileLink.filePath as NSString).lastPathComponent
            : displayLabel

        output.append(NSAttributedString(string: "\u{00A0}" + resolvedLabel, attributes: chipAttrs))
        if output.length > 0 {
            output.addAttribute(.kern, value: trailingPad, range: NSRange(location: output.length - 1, length: 1))
        }
        return output
    }

    private func extractPlainText(from markup: any Markup) -> String {
        if let text = markup as? Text {
            return text.string
        }
        if let inlineCode = markup as? InlineCode {
            return inlineCode.code
        }
        var result = ""
        for child in markup.children {
            result.append(extractPlainText(from: child))
        }
        return result
    }

    mutating func visitBlockQuote(_ blockQuote: BlockQuote) -> NSMutableAttributedString {
        let output = defaultVisit(blockQuote)
        applyForegroundColorPreservingLinks(secondaryTextColor, to: output)
        shiftParagraphIndent(in: output, by: max(10, (14 * scale).rounded()))
        return output
    }

    mutating func visitUnorderedList(_ unorderedList: UnorderedList) -> NSMutableAttributedString {
        listDepth += 1
        defer { listDepth -= 1 }
        let bullet: String
        switch listDepth {
        case 1: bullet = "•"
        case 2: bullet = "◦"
        default: bullet = "▪"
        }
        let output = NSMutableAttributedString()
        for (offset, item) in unorderedList.listItems.enumerated() {
            output.append(renderListItem(item, marker: bullet, isFirstInList: offset == 0))
        }
        return output
    }

    mutating func visitOrderedList(_ orderedList: OrderedList) -> NSMutableAttributedString {
        listDepth += 1
        defer { listDepth -= 1 }
        let output = NSMutableAttributedString()
        for (offset, item) in orderedList.listItems.enumerated() {
            let number = Int(orderedList.startIndex) + offset
            output.append(renderListItem(item, marker: "\(number).", isFirstInList: offset == 0))
        }
        return output
    }

    mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) -> NSMutableAttributedString {
        let ruleHeight = max(12, (15 * scale).rounded())
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = ruleHeight
        style.maximumLineHeight = ruleHeight
        style.paragraphSpacingBefore = max(2, (4 * scale).rounded())
        style.paragraphSpacing = max(4, (8 * scale).rounded())
        return NSMutableAttributedString(string: "\u{00A0}\n", attributes: [
            .font: PlatformFont.systemFont(ofSize: 1),
            .foregroundColor: PlatformColor.clear,
            .paragraphStyle: style,
            .santtyThematicBreak: scheme.thematicBreak,
        ])
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) -> NSMutableAttributedString {
        let highlighted = LightweightCodeHighlighter.highlight(
            codeBlock.code.trimmingCharacters(in: .newlines),
            language: codeBlock.language,
            fontSize: max(7, baseFontSize - 1),
            fontFamily: codeFontFamily,
            scheme: scheme
        )
        let mutable = NSMutableAttributedString(attributedString: highlighted)
        mutable.append(NSAttributedString(string: "\n"))
        return mutable
    }

    mutating func visitTable(_ table: Markdown.Table) -> NSMutableAttributedString {
        #if canImport(AppKit)
        let fallbackWidth = max(240, floor(620 * scale))
        let built = buildTextTable(table, availableWidth: fallbackWidth, includeOuterBorders: true)
        return NSMutableAttributedString(attributedString: built.attributedString)
        #else
        let matrix = renderTableCellMatrix(table)
        let out = NSMutableAttributedString()
        for row in ([matrix.headers] + matrix.rows) where !row.isEmpty {
            for (idx, cell) in row.enumerated() {
                if idx > 0 {
                    out.append(NSAttributedString(string: " · ", attributes: [.font: bodyFont, .foregroundColor: secondaryTextColor]))
                }
                out.append(cell)
            }
            out.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont]))
        }
        return out
        #endif
    }

    mutating func renderTableCellMatrix(_ table: Markdown.Table) -> RenderedMarkdownTableCells {
        let previousInTableCell = inTableCell
        inTableCell = true
        defer { inTableCell = previousInTableCell }

        let headers = Array(table.head.cells).map { NSAttributedString(attributedString: renderTableCell($0, isHeader: true)) }
        let bodyRows = Array(table.body.rows).map { row in
            Array(row.cells).map { NSAttributedString(attributedString: renderTableCell($0, isHeader: false)) }
        }
        let colCount = max(table.columnAlignments.count, max(headers.count, bodyRows.map(\.count).max() ?? 0))
        let alignments = (0..<colCount).map { idx in
            Self.textAlignment(for: idx < table.columnAlignments.count ? table.columnAlignments[idx] : nil)
        }
        return RenderedMarkdownTableCells(
            headers: headers,
            rows: bodyRows,
            alignments: alignments,
            columnCount: colCount
        )
    }

    #if canImport(AppKit)
    mutating func renderStandaloneTable(_ table: Markdown.Table, availableWidth: CGFloat) -> RenderedMarkdownTable {
        buildTextTable(table, availableWidth: availableWidth, includeOuterBorders: false)
    }

    private mutating func buildTextTable(
        _ table: Markdown.Table,
        availableWidth: CGFloat,
        includeOuterBorders: Bool
    ) -> RenderedMarkdownTable {
        let previousInTableCell = inTableCell
        inTableCell = true
        defer { inTableCell = previousInTableCell }

        var rows: [[NSMutableAttributedString]] = []
        let headerCells = Array(table.head.cells).map { renderTableCell($0, isHeader: true) }
        let hasHeader = !headerCells.isEmpty
        if hasHeader {
            rows.append(headerCells)
        }
        for row in table.body.rows {
            rows.append(Array(row.cells).map { renderTableCell($0, isHeader: false) })
        }

        let colCount = max(table.columnAlignments.count, rows.map(\.count).max() ?? 0)
        guard !rows.isEmpty, colCount > 0 else {
            return RenderedMarkdownTable(
                attributedString: NSAttributedString(),
                contentWidth: max(120, floor(availableWidth)),
                contentHeight: 20,
                rowCount: 0,
                columnCount: 0,
                isTable: false
            )
        }

        let hPad = max(6, (10 * scale).rounded())
        let bodyVPad = max(4, (7 * scale).rounded())
        let headerVPad = max(5, (8 * scale).rounded())
        let minColWidth = max(44, (56 * scale).rounded())

        var naturalWidths = Array(repeating: minColWidth, count: colCount)
        for row in rows {
            for col in 0..<colCount {
                guard col < row.count, row[col].length > 0 else { continue }
                let rect = row[col].boundingRect(
                    with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
                let needed = ceil(rect.width) + hPad * 2 + 6
                naturalWidths[col] = max(naturalWidths[col], needed)
            }
        }

        let colWidths = Self.computeColumnWidths(
            naturalWidths: naturalWidths,
            availableWidth: max(120, floor(availableWidth)),
            minColWidth: minColWidth,
            scale: scale
        )
        let totalTableWidth = max(120, colWidths.reduce(0, +))

        let textTable = NSTextTable()
        textTable.numberOfColumns = colCount
        textTable.collapsesBorders = true
        textTable.hidesEmptyCells = false
        textTable.layoutAlgorithm = .fixedLayoutAlgorithm
        if isUserMessage {
            textTable.setContentWidth(100, type: .percentageValueType)
        } else {
            textTable.setContentWidth(totalTableWidth, type: .absoluteValueType)
        }

        let interiorBorderColor = scheme.tableGridBorder
        let headerDividerColor = scheme.tableHeaderDivider
        let headerBackground = scheme.tableHeaderBackground
        let zebraBackground = scheme.tableZebraBackground
        let alignments = table.columnAlignments
        let rowCount = rows.count

        let output = NSMutableAttributedString()
        for (rowIndex, row) in rows.enumerated() {
            let isHeaderRow = hasHeader && rowIndex == 0
            let isFirstBodyRow = hasHeader && rowIndex == 1
            let rowVPad = isHeaderRow ? headerVPad : bodyVPad

            for colIndex in 0..<colCount {
                let block = NSTextTableBlock(
                    table: textTable,
                    startingRow: rowIndex,
                    rowSpan: 1,
                    startingColumn: colIndex,
                    columnSpan: 1
                )

                let leftBorder: CGFloat = (includeOuterBorders || colIndex > 0) ? 1 : 0
                let rightBorder: CGFloat = (includeOuterBorders || colIndex < colCount - 1) ? 1 : 0
                let topBorder: CGFloat = (includeOuterBorders || rowIndex > 0) ? 1 : 0
                let bottomBorder: CGFloat = (includeOuterBorders || rowIndex < rowCount - 1) ? 1 : 0

                let contentW = max(16, colWidths[colIndex] - hPad * 2 - (leftBorder + rightBorder) * 0.5)
                if isUserMessage {
                    block.setContentWidth(100 * colWidths[colIndex] / totalTableWidth, type: .percentageValueType)
                } else {
                    block.setContentWidth(contentW, type: .absoluteValueType)
                }

                block.setWidth(hPad, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(hPad, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(rowVPad, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(rowVPad, type: .absoluteValueType, for: .padding, edge: .maxY)

                block.setWidth(leftBorder, type: .absoluteValueType, for: .border, edge: .minX)
                block.setWidth(rightBorder, type: .absoluteValueType, for: .border, edge: .maxX)
                block.setWidth(topBorder, type: .absoluteValueType, for: .border, edge: .minY)
                block.setWidth(bottomBorder, type: .absoluteValueType, for: .border, edge: .maxY)

                block.setBorderColor(interiorBorderColor, for: .minX)
                block.setBorderColor(interiorBorderColor, for: .maxX)
                block.setBorderColor(isFirstBodyRow ? headerDividerColor : interiorBorderColor, for: .minY)
                block.setBorderColor(isHeaderRow && rowCount > 1 ? headerDividerColor : interiorBorderColor, for: .maxY)

                if isHeaderRow {
                    block.backgroundColor = headerBackground
                } else if (rowIndex - (hasHeader ? 1 : 0)) % 2 == 1 {
                    block.backgroundColor = zebraBackground
                }
                block.verticalAlignment = .topAlignment

                let style = NSMutableParagraphStyle()
                style.textBlocks = [block]
                style.lineSpacing = max(2, (3 * scale).rounded())
                style.paragraphSpacing = 0
                style.paragraphSpacingBefore = 0
                style.lineBreakMode = .byWordWrapping
                style.alignment = Self.textAlignment(for: colIndex < alignments.count ? alignments[colIndex] : nil)

                let cellContent: NSMutableAttributedString
                if colIndex < row.count, row[colIndex].length > 0 {
                    cellContent = NSMutableAttributedString(attributedString: row[colIndex])
                } else {
                    cellContent = NSMutableAttributedString()
                }
                cellContent.append(NSAttributedString(string: "\n", attributes: [
                    .font: isHeaderRow ? resolvedBodyFont(size: activeFontSize, weight: .semibold) : bodyFont,
                    .foregroundColor: isHeaderRow ? headerTextColor : primaryTextColor,
                ]))
                cellContent.addAttribute(
                    .paragraphStyle,
                    value: style,
                    range: NSRange(location: 0, length: cellContent.length)
                )
                output.append(cellContent)
            }
        }

        let measured = MarkdownAttributedRenderer.measureAttributedSize(
            output,
            width: totalTableWidth,
            ignoringTrailingEmptyLine: true
        )
        return RenderedMarkdownTable(
            attributedString: output,
            contentWidth: max(totalTableWidth, measured.width),
            contentHeight: max(24, measured.height),
            rowCount: rowCount,
            columnCount: colCount,
            isTable: true
        )
    }
    #endif

    private mutating func renderTableCell(_ cell: Markdown.Table.Cell, isHeader: Bool) -> NSMutableAttributedString {
        let output = NSMutableAttributedString()
        for child in cell.children {
            output.append(visit(child))
        }
        Self.trimEdgeWhitespace(output)
        if isHeader, output.length > 0 {
            applyHeaderStyling(to: output)
        }
        return output
    }

    private func applyHeaderStyling(to attributed: NSMutableAttributedString) {
        let full = NSRange(location: 0, length: attributed.length)
        let headerBodyFont = resolvedBodyFont(size: activeFontSize, weight: .semibold)
        attributed.enumerateAttribute(.font, in: full, options: []) { value, range, _ in
            guard let current = value as? PlatformFont else {
                attributed.addAttribute(.font, value: headerBodyFont, range: range)
                return
            }
            if NativeAgentSharedFontResolver.isMonospaced(current) || NativeAgentSharedFontResolver.isItalic(current) {
                let converted = NativeAgentSharedFontResolver.applyBoldOrItalic(bold: true, italic: false, to: current)
                attributed.addAttribute(.font, value: converted, range: range)
            } else {
                attributed.addAttribute(.font, value: headerBodyFont, range: range)
            }
        }
        attributed.enumerateAttribute(.foregroundColor, in: full, options: []) { value, range, _ in
            if let color = value as? PlatformColor, color == primaryTextColor {
                attributed.addAttribute(.foregroundColor, value: headerTextColor, range: range)
            }
        }
    }

    private static func trimEdgeWhitespace(_ attributed: NSMutableAttributedString) {
        let whitespace = CharacterSet.whitespacesAndNewlines
        while attributed.length > 0 {
            if attributed.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil {
                break
            }
            let ns = attributed.string as NSString
            let range = ns.rangeOfComposedCharacterSequence(at: 0)
            let scalarStr = ns.substring(with: range)
            if scalarStr.unicodeScalars.allSatisfy({ whitespace.contains($0) }) {
                attributed.deleteCharacters(in: range)
            } else {
                break
            }
        }
        while attributed.length > 0 {
            let lastIndex = attributed.length - 1
            if attributed.attribute(.backgroundColor, at: lastIndex, effectiveRange: nil) != nil {
                break
            }
            let ns = attributed.string as NSString
            let range = ns.rangeOfComposedCharacterSequence(at: lastIndex)
            let scalarStr = ns.substring(with: range)
            if scalarStr.unicodeScalars.allSatisfy({ whitespace.contains($0) }) {
                attributed.deleteCharacters(in: range)
            } else {
                break
            }
        }
    }

    private static func textAlignment(for alignment: Markdown.Table.ColumnAlignment?) -> NSTextAlignment {
        switch alignment {
        case .center: .center
        case .right: .right
        case .left, .none: .left
        }
    }

    private static func computeColumnWidths(
        naturalWidths: [CGFloat],
        availableWidth: CGFloat,
        minColWidth: CGFloat,
        scale: CGFloat
    ) -> [CGFloat] {
        guard !naturalWidths.isEmpty else { return [] }
        let targetWidth = max(minColWidth, floor(availableWidth))
        let totalNatural = naturalWidths.reduce(0, +)

        if totalNatural <= targetWidth {
            let extra = targetWidth - totalNatural
            var widths = naturalWidths.map { w -> CGFloat in
                let share = totalNatural > 0 ? (w / totalNatural) : (1.0 / CGFloat(naturalWidths.count))
                return floor(w + extra * share)
            }
            let diff = targetWidth - widths.reduce(0, +)
            widths[widths.count - 1] += diff
            return widths
        }

        let comfortableFloor = max(minColWidth, (112 * scale).rounded())
        let floorWidths = naturalWidths.map { min($0, comfortableFloor) }
        let floorSum = floorWidths.reduce(0, +)

        if floorSum <= targetWidth {
            var widths = floorWidths
            var remaining = targetWidth - floorSum
            while remaining > 0.5 {
                let deficits = widths.indices.map { max(0, naturalWidths[$0] - widths[$0]) }
                let totalDeficit = deficits.reduce(0, +)
                guard totalDeficit > 0.5 else { break }
                var distributed: CGFloat = 0
                for idx in widths.indices where deficits[idx] > 0 {
                    let grant = min(deficits[idx], remaining * (deficits[idx] / totalDeficit))
                    widths[idx] += grant
                    distributed += grant
                }
                if distributed <= 0.1 { break }
                remaining -= distributed
            }
            widths = widths.map { floor($0) }
            let diff = targetWidth - widths.reduce(0, +)
            widths[widths.count - 1] += diff
            return widths
        }

        let maxScrollColWidth = max(140, (240 * scale).rounded())
        return zip(floorWidths, naturalWidths).map { floorW, naturalW in
            floor(max(floorW, min(naturalW, maxScrollColWidth)))
        }
    }

    private mutating func renderListItem(_ item: ListItem, marker: String, isFirstInList: Bool) -> NSMutableAttributedString {
        let baseIndent = max(2, (4 * scale).rounded())
        let indentStep = max(16, (20 * scale).rounded())
        let markerIndent = baseIndent + CGFloat(max(0, listDepth - 1)) * indentStep

        let markerToken: String
        if let checkbox = item.checkbox {
            markerToken = checkbox == .checked ? "☑" : "☐"
        } else {
            markerToken = marker
        }
        let markerFont = resolvedBodyFont(size: activeFontSize, weight: .medium)
        let markerWidth = (markerToken as NSString).size(withAttributes: [.font: markerFont]).width
        let minColumnWidth = max(14, (markerToken.hasSuffix(".") ? 20 : 16) * scale).rounded()
        let markerColumnWidth = max(minColumnWidth, ceil(markerWidth + max(5, (7 * scale).rounded())))
        let contentIndent = markerIndent + markerColumnWidth

        let children = Array(item.children)
        let hasNestedList = children.contains { $0 is UnorderedList || $0 is OrderedList }
        let spacingBeforeTopLevel: CGFloat = !isUserMessage && listDepth == 1 && !isFirstInList
            ? max(5, (6 * scale).rounded()) : 0
        let followParaSpacingAfter: CGFloat = isUserMessage
            ? bodyLineSpacing
            : (listDepth == 1 ? max(6, (8 * scale).rounded()) : max(4, (6 * scale).rounded()))
        let firstParaSpacingAfter = hasNestedList && !isUserMessage
            ? max(4, (5 * scale).rounded()) : followParaSpacingAfter

        func makeMarkerParagraphStyle(spacingBefore: CGFloat, spacingAfter: CGFloat) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = bodyLineSpacing
            style.paragraphSpacingBefore = spacingBefore
            style.paragraphSpacing = spacingAfter
            style.firstLineHeadIndent = markerIndent
            style.headIndent = contentIndent
            style.tabStops = [NSTextTab(textAlignment: .left, location: contentIndent)]
            return style
        }

        func makeContinuationParagraphStyle(spacingAfter: CGFloat) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = bodyLineSpacing
            style.paragraphSpacing = spacingAfter
            style.firstLineHeadIndent = contentIndent
            style.headIndent = contentIndent
            return style
        }

        let prefixAttributed = NSAttributedString(string: "\(markerToken)\t", attributes: [
            .font: markerFont,
            .foregroundColor: secondaryTextColor,
        ])

        let result = NSMutableAttributedString()
        var emittedMarker = false

        for (childIdx, child) in children.enumerated() {
            if let paragraph = child as? Paragraph {
                let paraText = NSMutableAttributedString()
                if !emittedMarker {
                    paraText.append(prefixAttributed)
                    emittedMarker = true
                }
                for inlineChild in paragraph.children {
                    paraText.append(visit(inlineChild))
                }
                let isFirstParagraph = childIdx == 0
                let style = isFirstParagraph
                    ? makeMarkerParagraphStyle(spacingBefore: spacingBeforeTopLevel, spacingAfter: firstParaSpacingAfter)
                    : makeContinuationParagraphStyle(spacingAfter: followParaSpacingAfter)
                paraText.append(NSAttributedString(string: "\n", attributes: [
                    .font: bodyFont,
                    .foregroundColor: primaryTextColor,
                ]))
                paraText.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: paraText.length))
                result.append(paraText)
            } else if child is UnorderedList || child is OrderedList {
                if !emittedMarker {
                    let markerOnly = NSMutableAttributedString(attributedString: prefixAttributed)
                    markerOnly.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont]))
                    markerOnly.addAttribute(
                        .paragraphStyle,
                        value: makeMarkerParagraphStyle(spacingBefore: spacingBeforeTopLevel, spacingAfter: firstParaSpacingAfter),
                        range: NSRange(location: 0, length: markerOnly.length)
                    )
                    result.append(markerOnly)
                    emittedMarker = true
                }
                // Preserve nested list's own deeper indentation without overwriting its paragraph styles.
                result.append(visit(child))
            } else {
                if !emittedMarker {
                    let markerOnly = NSMutableAttributedString(attributedString: prefixAttributed)
                    markerOnly.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont]))
                    markerOnly.addAttribute(
                        .paragraphStyle,
                        value: makeMarkerParagraphStyle(spacingBefore: spacingBeforeTopLevel, spacingAfter: firstParaSpacingAfter),
                        range: NSRange(location: 0, length: markerOnly.length)
                    )
                    result.append(markerOnly)
                    emittedMarker = true
                }
                let nestedBlock = visit(child)
                shiftParagraphIndent(in: nestedBlock, by: contentIndent)
                result.append(nestedBlock)
            }
        }

        if !emittedMarker {
            let markerOnly = NSMutableAttributedString(attributedString: prefixAttributed)
            markerOnly.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont]))
            markerOnly.addAttribute(
                .paragraphStyle,
                value: makeMarkerParagraphStyle(spacingBefore: spacingBeforeTopLevel, spacingAfter: firstParaSpacingAfter),
                range: NSRange(location: 0, length: markerOnly.length)
            )
            result.append(markerOnly)
        }

        return result
    }

    private func shiftParagraphIndent(in attributed: NSMutableAttributedString, by delta: CGFloat) {
        guard delta > 0, attributed.length > 0 else { return }
        let full = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.paragraphStyle, in: full, options: []) { value, range, _ in
            let mutable = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                ?? (bodyParagraphStyle(spacingAfter: 10).mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle())
            mutable.firstLineHeadIndent += delta
            mutable.headIndent += delta
            if !mutable.tabStops.isEmpty {
                mutable.tabStops = mutable.tabStops.map {
                    NSTextTab(textAlignment: $0.alignment, location: $0.location + delta, options: $0.options)
                }
            }
            attributed.addAttribute(.paragraphStyle, value: mutable, range: range)
        }
    }

    private func applyFontStyle(bold: Bool, italic: Bool, to attributed: NSMutableAttributedString) {
        let full = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.font, in: full, options: []) { value, range, _ in
            let current = (value as? PlatformFont) ?? bodyFont
            let converted = NativeAgentSharedFontResolver.applyBoldOrItalic(bold: bold, italic: italic, to: current)
            attributed.addAttribute(.font, value: converted, range: range)
        }
    }

    private func applyForegroundColorPreservingLinks(_ color: PlatformColor, to attributed: NSMutableAttributedString) {
        guard attributed.length > 0 else { return }
        let full = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttributes(in: full, options: []) { attrs, range, _ in
            if attrs[.link] == nil && attrs[.santtyFileLink] == nil {
                attributed.addAttribute(.foregroundColor, value: color, range: range)
            }
        }
    }
}
