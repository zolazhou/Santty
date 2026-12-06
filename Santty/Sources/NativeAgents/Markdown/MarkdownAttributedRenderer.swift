import AppKit
import Foundation
import Markdown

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
        let baseFontSize: CGFloat
        let schemeID: MarkdownColorSchemeID
    }

    private struct TableCacheKey: Hashable {
        let source: String
        let baseFontSize: CGFloat
        let widthBucket: Int
        let schemeID: MarkdownColorSchemeID
    }

    private var cache: [CacheKey: NSAttributedString] = [:]
    private var tableCache: [TableCacheKey: RenderedMarkdownTable] = [:]
    private let maxCacheEntries = 512

    func renderProse(
        _ source: String,
        baseFontSize: CGFloat = 13,
        scheme: MarkdownColorScheme? = nil,
        cacheable: Bool = true
    ) -> NSAttributedString {
        let activeScheme = scheme ?? MarkdownColorScheme.current
        let key = CacheKey(source: source, baseFontSize: baseFontSize, schemeID: activeScheme.id)
        if cacheable, let hit = cache[key] {
            return hit
        }

        let document = Document(parsing: source)
        var visitor = AttributedMarkdownVisitor(
            baseFontSize: baseFontSize,
            scheme: activeScheme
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

    func renderTable(
        _ source: String,
        baseFontSize: CGFloat = 13,
        availableWidth: CGFloat,
        scheme: MarkdownColorScheme? = nil,
        cacheable: Bool = true
    ) -> RenderedMarkdownTable {
        let activeScheme = scheme ?? MarkdownColorScheme.current
        let clampedWidth = max(120, floor(availableWidth))
        let key = TableCacheKey(
            source: source,
            baseFontSize: baseFontSize,
            widthBucket: Int(clampedWidth.rounded()),
            schemeID: activeScheme.id
        )
        if cacheable, let hit = tableCache[key] {
            return hit
        }

        let document = Document(parsing: source)
        var visitor = AttributedMarkdownVisitor(
            baseFontSize: baseFontSize,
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

    nonisolated fileprivate static func measureAttributedSize(_ attributed: NSAttributedString, width: CGFloat) -> NSSize {
        guard width > 4, attributed.length > 0 else { return NSSize(width: max(40, width), height: 20) }
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        return NSSize(width: ceil(used.width), height: ceil(used.height))
    }
}

private struct AttributedMarkdownVisitor: MarkupVisitor {
    typealias Result = NSMutableAttributedString

    let baseFontSize: CGFloat
    let scheme: MarkdownColorScheme
    var listDepth: Int = 0
    var inTableCell: Bool = false

    private var primaryTextColor: NSColor { scheme.primaryText }
    private var headerTextColor: NSColor { scheme.tableHeaderText }
    private var secondaryTextColor: NSColor { scheme.secondaryText }
    private var inlineCodeBG: NSColor { scheme.inlineCodeBackground }
    private var inlineCodeColor: NSColor { scheme.inlineCodeText }
    private var linkColor: NSColor { scheme.link }

    private var activeFontSize: CGFloat {
        inTableCell ? max(8, baseFontSize - 0.5) : baseFontSize
    }
    private var bodyFont: NSFont { NSFont.systemFont(ofSize: activeFontSize, weight: .regular) }
    private var monoFont: NSFont { NSFont.monospacedSystemFont(ofSize: max(7, activeFontSize - 1), weight: .regular) }
    private var scale: CGFloat { baseFontSize / 13.0 }

    private func bodyParagraphStyle(spacingAfter: CGFloat = 6, indent: CGFloat = 0) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(2, (4 * scale).rounded())
        style.paragraphSpacing = max(3, (spacingAfter * scale).rounded())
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
        let font = NSFont.systemFont(ofSize: baseFontSize + sizeDelta * scale, weight: .semibold)
        let output = NSMutableAttributedString()
        for child in heading.children {
            output.append(visit(child))
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(2, (3 * scale).rounded())
        style.paragraphSpacingBefore = max(3, (6 * scale).rounded())
        style.paragraphSpacing = max(3, (5 * scale).rounded())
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
            .foregroundColor: scheme.thematicBreak,
            .paragraphStyle: bodyParagraphStyle(spacingAfter: 6),
        ])
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) -> NSMutableAttributedString {
        let highlighted = LightweightCodeHighlighter.highlight(
            codeBlock.code.trimmingCharacters(in: .newlines),
            language: codeBlock.language,
            fontSize: max(7, baseFontSize - 1),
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
        textTable.setContentWidth(totalTableWidth, type: .absoluteValueType)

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
                block.setContentWidth(contentW, type: .absoluteValueType)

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
                    .font: isHeaderRow ? NSFont.systemFont(ofSize: activeFontSize, weight: .semibold) : bodyFont,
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

        let measured = MarkdownAttributedRenderer.measureAttributedSize(output, width: totalTableWidth)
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
        let headerBodyFont = NSFont.systemFont(ofSize: activeFontSize, weight: .semibold)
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
        style.lineSpacing = max(2, (3 * scale).rounded())
        style.paragraphSpacing = max(2, (4 * scale).rounded())
        style.firstLineHeadIndent = indent
        style.headIndent = indent + max(10, (14 * scale).rounded())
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
