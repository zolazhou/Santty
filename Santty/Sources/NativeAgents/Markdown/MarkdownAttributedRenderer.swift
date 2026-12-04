import AppKit
import Foundation
import Markdown

/// Renders Markdown prose blocks into styled `NSAttributedString`s using Apple's `swift-markdown`,
/// with an O(1) cache for finalized blocks so long streaming turns stay locked at 60/120fps.
@MainActor
final class MarkdownAttributedRenderer {
    static let shared = MarkdownAttributedRenderer()

    private struct CacheKey: Hashable {
        let source: String
        let baseFontSize: CGFloat
    }

    private var cache: [CacheKey: NSAttributedString] = [:]
    private let maxCacheEntries = 512

    func renderProse(_ source: String, baseFontSize: CGFloat = 13, cacheable: Bool = true) -> NSAttributedString {
        let key = CacheKey(source: source, baseFontSize: baseFontSize)
        if cacheable, let hit = cache[key] {
            return hit
        }

        let document = Document(parsing: source)
        var visitor = AttributedMarkdownVisitor(
            baseFontSize: baseFontSize,
            linkColor: AppAppearanceSettings.accentColor
        )
        let result = visitor.visit(document)
        let trimmed = trimTrailingNewlines(result)

        if cacheable {
            if cache.count >= maxCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = trimmed
        }
        return trimmed
    }

    func invalidateCache() {
        cache.removeAll(keepingCapacity: false)
    }

    private func trimTrailingNewlines(_ input: NSAttributedString) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: input)
        while mutable.string.hasSuffix("\n") {
            mutable.deleteCharacters(in: NSRange(location: mutable.length - 1, length: 1))
        }
        return mutable
    }
}

private struct AttributedMarkdownVisitor: MarkupVisitor {
    typealias Result = NSMutableAttributedString

    let baseFontSize: CGFloat
    let linkColor: NSColor
    var listDepth: Int = 0

    private var primaryTextColor: NSColor { NSColor.white.withAlphaComponent(0.93) }
    private var secondaryTextColor: NSColor { NSColor.white.withAlphaComponent(0.68) }
    private var inlineCodeBG: NSColor { NSColor.white.withAlphaComponent(0.11) }
    private var inlineCodeColor: NSColor { NSColor(srgbRed: 0.94, green: 0.78, blue: 0.56, alpha: 1.0) }

    private var bodyFont: NSFont { NSFont.systemFont(ofSize: baseFontSize, weight: .regular) }
    private var monoFont: NSFont { NSFont.monospacedSystemFont(ofSize: max(11, baseFontSize - 1), weight: .regular) }

    private func bodyParagraphStyle(spacingAfter: CGFloat = 6, indent: CGFloat = 0) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        style.paragraphSpacing = spacingAfter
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
        output.addAttribute(.paragraphStyle, value: bodyParagraphStyle(spacingAfter: 6), range: NSRange(location: 0, length: output.length))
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
        let font = NSFont.systemFont(ofSize: baseFontSize + sizeDelta, weight: .semibold)
        let output = NSMutableAttributedString()
        for child in heading.children {
            output.append(visit(child))
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacingBefore = 6
        style.paragraphSpacing = 5
        let full = NSRange(location: 0, length: output.length)
        output.addAttributes([
            .font: font,
            .foregroundColor: NSColor.white.withAlphaComponent(0.97),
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
        NSMutableAttributedString(string: " ", attributes: [.font: bodyFont, .foregroundColor: primaryTextColor])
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
        NSMutableAttributedString(string: " \(inlineCode.code) ", attributes: [
            .font: monoFont,
            .foregroundColor: inlineCodeColor,
            .backgroundColor: inlineCodeBG,
        ])
    }

    mutating func visitLink(_ link: Link) -> NSMutableAttributedString {
        let output = defaultVisit(link)
        let full = NSRange(location: 0, length: output.length)
        output.addAttribute(.foregroundColor, value: linkColor, range: full)
        output.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: full)
        if let destination = link.destination, let url = URL(string: destination) {
            output.addAttribute(.link, value: url, range: full)
        }
        return output
    }

    mutating func visitBlockQuote(_ blockQuote: BlockQuote) -> NSMutableAttributedString {
        let output = defaultVisit(blockQuote)
        let full = NSRange(location: 0, length: output.length)
        output.addAttribute(.foregroundColor, value: secondaryTextColor, range: full)
        output.addAttribute(.paragraphStyle, value: bodyParagraphStyle(spacingAfter: 6, indent: 14), range: full)
        return output
    }

    mutating func visitUnorderedList(_ unorderedList: UnorderedList) -> NSMutableAttributedString {
        listDepth += 1
        defer { listDepth -= 1 }
        let output = NSMutableAttributedString()
        for item in unorderedList.listItems {
            output.append(renderListItem(item, marker: "•"))
        }
        return output
    }

    mutating func visitOrderedList(_ orderedList: OrderedList) -> NSMutableAttributedString {
        listDepth += 1
        defer { listDepth -= 1 }
        let output = NSMutableAttributedString()
        for (offset, item) in orderedList.listItems.enumerated() {
            let number = Int(orderedList.startIndex) + offset
            output.append(renderListItem(item, marker: "\(number)."))
        }
        return output
    }

    mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) -> NSMutableAttributedString {
        NSMutableAttributedString(string: "──────────\n", attributes: [
            .font: monoFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.24),
            .paragraphStyle: bodyParagraphStyle(spacingAfter: 6),
        ])
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) -> NSMutableAttributedString {
        let highlighted = LightweightCodeHighlighter.highlight(
            codeBlock.code.trimmingCharacters(in: .newlines),
            language: codeBlock.language,
            fontSize: max(11, baseFontSize - 1)
        )
        let mutable = NSMutableAttributedString(attributedString: highlighted)
        mutable.append(NSAttributedString(string: "\n"))
        return mutable
    }

    mutating func visitTable(_ table: Markdown.Table) -> NSMutableAttributedString {
        var rows: [[String]] = []
        let headerCells = Array(table.head.cells).map { $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !headerCells.isEmpty { rows.append(headerCells) }
        for row in table.body.rows {
            rows.append(Array(row.cells).map { $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines) })
        }
        guard !rows.isEmpty else { return NSMutableAttributedString() }
        let colCount = rows.map(\.count).max() ?? 0
        var widths = Array(repeating: 0, count: colCount)
        for row in rows {
            for (idx, cell) in row.enumerated() {
                widths[idx] = max(widths[idx], min(cell.count, 32))
            }
        }
        var lines: [String] = []
        for (rowIndex, row) in rows.enumerated() {
            let formatted = (0..<colCount).map { col -> String in
                let text = col < row.count ? row[col] : ""
                let pad = max(0, widths[col] - text.count)
                return text + String(repeating: " ", count: pad)
            }.joined(separator: " │ ")
            lines.append(formatted)
            if rowIndex == 0 {
                let divider = widths.map { String(repeating: "─", count: max(1, $0)) }.joined(separator: "─┼─")
                lines.append(divider)
            }
        }
        return NSMutableAttributedString(string: lines.joined(separator: "\n") + "\n", attributes: [
            .font: monoFont,
            .foregroundColor: primaryTextColor,
            .paragraphStyle: bodyParagraphStyle(spacingAfter: 6),
        ])
    }

    private mutating func renderListItem(_ item: ListItem, marker: String) -> NSMutableAttributedString {
        let indent = CGFloat(max(0, listDepth - 1)) * 16
        let prefix: String
        if let checkbox = item.checkbox {
            prefix = checkbox == .checked ? "☑ " : "☐ "
        } else {
            prefix = "\(marker) "
        }
        let result = NSMutableAttributedString(string: prefix, attributes: [
            .font: NSFont.systemFont(ofSize: baseFontSize, weight: .medium),
            .foregroundColor: secondaryTextColor,
        ])
        for child in item.children {
            result.append(visit(child))
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = 4
        style.firstLineHeadIndent = indent
        style.headIndent = indent + 14
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: result.length))
        return result
    }

    private func applyTrait(_ trait: NSFontTraitMask, to attributed: NSMutableAttributedString) {
        let full = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.font, in: full, options: []) { value, range, _ in
            let current = (value as? NSFont) ?? bodyFont
            var traits = current.fontDescriptor.symbolicTraits
            if trait == .boldFontMask { traits.insert(.bold) }
            if trait == .italicFontMask { traits.insert(.italic) }
            let descriptor = current.fontDescriptor.withSymbolicTraits(traits)
            if let converted = NSFont(descriptor: descriptor, size: current.pointSize) {
                attributed.addAttribute(.font, value: converted, range: range)
            }
        }
    }
}
