import AppKit
import CoreText
import Foundation
import Markdown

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

    static func topAboveBaseline(for font: NSFont) -> CGFloat {
        font.capHeight + max(2.6, font.pointSize * 0.22)
    }

    static func bottomBelowBaseline(for font: NSFont) -> CGFloat {
        abs(font.descender) + max(1.0, font.pointSize * 0.08)
    }

    static func iconBaselineOffset(for font: NSFont, iconSize: CGFloat) -> CGFloat {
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
                iconKind: AgentFileIconKind.resolve(for: iconInput)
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
            iconKind: iconKind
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
        if isAbsolutePath {
            let expanded = (filePath as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        guard let workingDirectory, !workingDirectory.isEmpty else { return nil }
        return URL(fileURLWithPath: workingDirectory, isDirectory: true)
            .appendingPathComponent(filePath)
            .standardizedFileURL
    }

    func resolvedFileLink(relativeTo workingDirectory: String?) -> WorkspaceFileLink? {
        guard let url = resolvedFileURL(relativeTo: workingDirectory) else { return nil }
        let location = WorkspaceFileLink.parseLocation(fromDestination: destination, fragment: fragment)
        return WorkspaceFileLink(fileURL: url, line: location.line, column: location.column)
    }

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

    private struct TableCacheKey: Hashable {
        let source: String
        let baseFontSize: CGFloat
        let bodyFontFamily: String?
        let codeFontFamily: String?
        let widthBucket: Int
        let schemeID: MarkdownColorSchemeID
    }

    private var cache: [CacheKey: NSAttributedString] = [:]
    private var tableCache: [TableCacheKey: RenderedMarkdownTable] = [:]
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
        let normalizedBodyFamily = NativeAgentFontSettings.normalizedFontFamily(bodyFontFamily)
        let normalizedCodeFamily = NativeAgentFontSettings.normalizedFontFamily(codeFontFamily)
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
        let normalizedBodyFamily = NativeAgentFontSettings.normalizedFontFamily(bodyFontFamily)
        let normalizedCodeFamily = NativeAgentFontSettings.normalizedFontFamily(codeFontFamily)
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

    func invalidateCache() {
        cache.removeAll(keepingCapacity: false)
        tableCache.removeAll(keepingCapacity: false)
    }

    private func trimTrailingNewlines(_ input: NSAttributedString) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: input)
        while mutable.string.hasSuffix("\n") {
            let lastIndex = mutable.length - 1
            if let style = mutable.attribute(.paragraphStyle, at: lastIndex, effectiveRange: nil) as? NSParagraphStyle,
               !style.textBlocks.isEmpty {
                break
            }
            mutable.deleteCharacters(in: NSRange(location: lastIndex, length: 1))
        }
        return mutable
    }

    nonisolated fileprivate static func measureAttributedSize(
        _ attributed: NSAttributedString,
        width: CGFloat,
        ignoringTrailingEmptyLine: Bool = false
    ) -> NSSize {
        guard width > 4, attributed.length > 0 else { return NSSize(width: max(40, width), height: 20) }
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        var height = used.height
        if ignoringTrailingEmptyLine, layoutManager.extraLineFragmentTextContainer === container {
            height = min(used.maxY, layoutManager.extraLineFragmentRect.minY)
        }
        return NSSize(width: ceil(used.width), height: ceil(height))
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
    var inTableCell: Bool = false

    private var primaryTextColor: NSColor { scheme.primaryText }
    private var headerTextColor: NSColor { scheme.tableHeaderText }
    private var secondaryTextColor: NSColor { scheme.secondaryText }
    private var inlineCodeColor: NSColor { scheme.inlineCodeText }
    private var linkColor: NSColor { scheme.link }

    private var activeFontSize: CGFloat {
        inTableCell ? max(8, baseFontSize - 0.5) : baseFontSize
    }
    private func resolvedBodyFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NativeAgentFontResolver.bodyFont(family: bodyFontFamily, size: size, weight: weight)
    }
    private func resolvedCodeFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NativeAgentFontResolver.codeFont(family: codeFontFamily, size: size, weight: weight)
    }
    private var bodyFont: NSFont { resolvedBodyFont(size: activeFontSize, weight: .regular) }
    private var monoFont: NSFont { resolvedCodeFont(size: max(7, activeFontSize - 1), weight: .regular) }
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
            .foregroundColor: scheme.headingText,
            .paragraphStyle: style,
        ], range: full)
        output.append(NSAttributedString(string: "\n"))
        return output
    }

    mutating func visitText(_ text: Text) -> NSMutableAttributedString {
        NSMutableAttributedString(string: text.string, attributes: [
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
        isUserMessage ? visitText(Text(inlineHTML.rawHTML)) : defaultVisit(inlineHTML)
    }

    mutating func visitHTMLBlock(_ html: HTMLBlock) -> NSMutableAttributedString {
        isUserMessage ? visitText(Text(html.rawHTML + "\n")) : defaultVisit(html)
    }

    mutating func visitLineBreak(_ lineBreak: LineBreak) -> NSMutableAttributedString {
        NSMutableAttributedString(string: "\n", attributes: [.font: bodyFont, .foregroundColor: primaryTextColor])
    }

    mutating func visitStrong(_ strong: Strong) -> NSMutableAttributedString {
        let output = defaultVisit(strong)
        applyTrait(.boldFontMask, to: output)
        return output
    }

    mutating func visitEmphasis(_ emphasis: Emphasis) -> NSMutableAttributedString {
        let output = defaultVisit(emphasis)
        applyTrait(.italicFontMask, to: output)
        return output
    }

    mutating func visitStrikethrough(_ strikethrough: Strikethrough) -> NSMutableAttributedString {
        let output = defaultVisit(strikethrough)
        output.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: output.length))
        output.addAttribute(.foregroundColor, value: secondaryTextColor, range: NSRange(location: 0, length: output.length))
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
        let output = defaultVisit(link)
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
            let rawIcon = AgentFileIconRenderer.image(for: fileLink.iconKind, pointSize: iconSize)
            let padded = NSImage(size: NSSize(width: leadingPad + iconSize, height: iconSize), flipped: false) { _ in
                rawIcon.draw(in: NSRect(x: leadingPad, y: 0, width: iconSize, height: iconSize))
                return true
            }
            padded.isTemplate = false
            return padded
        }
        let attachment = NSTextAttachment()
        attachment.image = iconImage
        let yOffset = MarkdownFileLinkChipMetrics.iconBaselineOffset(for: chipFont, iconSize: iconSize)
        attachment.bounds = NSRect(x: 0, y: yOffset, width: leadingPad + iconSize, height: iconSize)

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
        let full = NSRange(location: 0, length: output.length)
        output.addAttribute(.foregroundColor, value: secondaryTextColor, range: full)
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
            .font: NSFont.systemFont(ofSize: 1),
            .foregroundColor: NSColor.clear,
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
        let fallbackWidth = max(240, floor(620 * scale))
        let built = buildTextTable(table, availableWidth: fallbackWidth, includeOuterBorders: true)
        return NSMutableAttributedString(attributedString: built.attributedString)
    }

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
            guard let current = value as? NSFont else {
                attributed.addAttribute(.font, value: headerBodyFont, range: range)
                return
            }
            let traits = current.fontDescriptor.symbolicTraits
            if traits.contains(.monoSpace) {
                var boldTraits = traits
                boldTraits.insert(.bold)
                if let converted = NSFont(descriptor: current.fontDescriptor.withSymbolicTraits(boldTraits), size: current.pointSize) {
                    attributed.addAttribute(.font, value: converted, range: range)
                }
            } else if traits.contains(.italic) {
                var boldItalic = traits
                boldItalic.insert(.bold)
                if let converted = NSFont(descriptor: current.fontDescriptor.withSymbolicTraits(boldItalic), size: current.pointSize) {
                    attributed.addAttribute(.font, value: converted, range: range)
                }
            } else {
                attributed.addAttribute(.font, value: headerBodyFont, range: range)
            }
        }
        attributed.enumerateAttribute(.foregroundColor, in: full, options: []) { value, range, _ in
            if let color = value as? NSColor, color == primaryTextColor {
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

    private func applyTrait(_ trait: NSFontTraitMask, to attributed: NSMutableAttributedString) {
        let full = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.font, in: full, options: []) { value, range, _ in
            let current = (value as? NSFont) ?? bodyFont
            var traits = current.fontDescriptor.symbolicTraits
            if trait == .boldFontMask { traits.insert(.bold) }
            if trait == .italicFontMask { traits.insert(.italic) }
            let descriptor = current.fontDescriptor.withSymbolicTraits(traits)
            if let converted = NSFont(descriptor: descriptor, size: current.pointSize),
               converted.fontDescriptor.symbolicTraits.contains(trait == .boldFontMask ? .bold : .italic) {
                attributed.addAttribute(.font, value: converted, range: range)
            } else {
                let ctTrait: CTFontSymbolicTraits = (trait == .boldFontMask) ? .traitBold : .traitItalic
                if let copy = CTFontCreateCopyWithSymbolicTraits(current as CTFont, current.pointSize, nil, ctTrait, ctTrait) {
                    attributed.addAttribute(.font, value: copy as NSFont, range: range)
                }
            }
        }
    }
}
