import Foundation

/// A stable top-level render block produced by `StreamingBlockSplitter`.
/// Completed blocks (`isFinal == true`) have immutable content and hit the renderer cache in O(1),
/// while only the single trailing block (`isFinal == false`) is re-rendered during streaming.
enum MarkdownRenderBlock: Sendable, Equatable {
    case prose(index: Int, source: String, isFinal: Bool)
    case thematicBreak(index: Int, isFinal: Bool)
    case codeBlock(index: Int, language: String?, code: String, isFinal: Bool)
    case table(index: Int, source: String, isFinal: Bool)

    var blockIndex: Int {
        switch self {
        case let .prose(index, _, _): index
        case let .thematicBreak(index, _): index
        case let .codeBlock(index, _, _, _): index
        case let .table(index, _, _): index
        }
    }

    var isFinal: Bool {
        switch self {
        case let .prose(_, _, isFinal): isFinal
        case let .thematicBreak(_, isFinal): isFinal
        case let .codeBlock(_, _, _, isFinal): isFinal
        case let .table(_, _, isFinal): isFinal
        }
    }
}

/// Splits streaming Markdown text into top-level prose, GFM table, and fenced-code blocks without quadratic reparsing.
enum StreamingBlockSplitter {
    static func split(_ markdown: String, isStreaming: Bool) -> [MarkdownRenderBlock] {
        guard !markdown.isEmpty else { return [] }

        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownRenderBlock] = []
        var nextIndex = 0

        var proseBuffer: [String] = []
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLength = 3
        var fenceLanguage: String?
        var codeLines: [String] = []

        func flushProse(isFinal: Bool) {
            let trimmed = proseBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            proseBuffer.removeAll(keepingCapacity: true)
            guard !trimmed.isEmpty else { return }
            blocks.append(.prose(index: nextIndex, source: trimmed, isFinal: isFinal))
            nextIndex += 1
        }

        func flushCode(isFinal: Bool) {
            let code = codeLines.joined(separator: "\n")
            let language = fenceLanguage
            codeLines.removeAll(keepingCapacity: true)
            fenceLanguage = nil
            blocks.append(.codeBlock(index: nextIndex, language: language, code: code, isFinal: isFinal))
            nextIndex += 1
        }

        func flushTable(_ tableLines: [String], isFinal: Bool) {
            let trimmed = tableLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            blocks.append(.table(index: nextIndex, source: trimmed, isFinal: isFinal))
            nextIndex += 1
        }

        var lineIndex = 0
        while lineIndex < lines.count {
            let line = lines[lineIndex]

            if inFence {
                if isClosingFence(line, char: fenceChar, minLength: fenceLength) {
                    inFence = false
                    flushCode(isFinal: true)
                } else {
                    codeLines.append(line)
                }
                lineIndex += 1
                continue
            }

            if let opening = parseOpeningFence(line) {
                flushProse(isFinal: true)
                inFence = true
                fenceChar = opening.char
                fenceLength = opening.length
                fenceLanguage = opening.language
                lineIndex += 1
                continue
            }

            if lineIndex + 1 < lines.count,
               isTableStart(headerLine: line, delimiterLine: lines[lineIndex + 1]) {
                flushProse(isFinal: true)
                var tableLines = [line, lines[lineIndex + 1]]
                var cursor = lineIndex + 2
                while cursor < lines.count, isTableBodyRow(lines[cursor]) {
                    tableLines.append(lines[cursor])
                    cursor += 1
                }
                let reachedEnd = cursor >= lines.count
                flushTable(tableLines, isFinal: reachedEnd ? !isStreaming : true)
                lineIndex = cursor
                continue
            }

            if isThematicBreak(line), !canBeSetextUnderline(line, proseBuffer: proseBuffer) {
                flushProse(isFinal: true)
                let isLastLine = lineIndex + 1 >= lines.count
                blocks.append(.thematicBreak(index: nextIndex, isFinal: isLastLine ? !isStreaming : true))
                nextIndex += 1
                lineIndex += 1
                continue
            }

            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !proseBuffer.isEmpty {
                    if shouldKeepBlankLineInsideList(proseBuffer: proseBuffer, lines: lines, blankLineIndex: lineIndex) {
                        proseBuffer.append("")
                    } else {
                        flushProse(isFinal: true)
                    }
                }
            } else {
                proseBuffer.append(line)
            }
            lineIndex += 1
        }

        if inFence {
            flushCode(isFinal: !isStreaming)
        } else if !proseBuffer.isEmpty {
            flushProse(isFinal: !isStreaming)
        }

        return blocks
    }

    private struct OpeningFence {
        let char: Character
        let length: Int
        let language: String?
    }

    private static func shouldKeepBlankLineInsideList(
        proseBuffer: [String],
        lines: [String],
        blankLineIndex: Int
    ) -> Bool {
        guard proseBuffer.contains(where: { isListItemStart($0.trimmingCharacters(in: .whitespaces)) }) else {
            return false
        }
        var cursor = blankLineIndex + 1
        while cursor < lines.count, lines[cursor].trimmingCharacters(in: .whitespaces).isEmpty {
            cursor += 1
        }
        guard cursor < lines.count else { return false }
        let nextLine = lines[cursor]
        guard leadingSpaceCount(nextLine) >= 2 else { return false }
        if parseOpeningFence(nextLine) != nil { return false }
        if isThematicBreak(nextLine) { return false }
        if cursor + 1 < lines.count, isTableStart(headerLine: nextLine, delimiterLine: lines[cursor + 1]) {
            return false
        }
        return true
    }

    /// CommonMark §4.1 thematic break: 0-3 leading spaces followed by 3+ matching `-`, `_`, or `*`
    /// characters, optionally separated by spaces or tabs, and nothing else on the line.
    private static func isThematicBreak(_ line: String) -> Bool {
        guard leadingSpaceCount(line) <= 3 else { return false }
        var marker: Character?
        var markerCount = 0
        for ch in line {
            if ch == " " || ch == "\t" || ch == "\r" {
                continue
            }
            if ch == "-" || ch == "_" || ch == "*" {
                if let marker {
                    guard marker == ch else { return false }
                } else {
                    marker = ch
                }
                markerCount += 1
            } else {
                return false
            }
        }
        return markerCount >= 3
    }

    /// CommonMark §4.3 setext H2 underline (`---` with no internal whitespace) immediately following
    /// a paragraph line in `proseBuffer` must stay attached to prose rather than becoming a divider.
    private static func canBeSetextUnderline(_ line: String, proseBuffer: [String]) -> Bool {
        guard !proseBuffer.isEmpty, isContiguousDashLine(line) else { return false }
        guard let lastLine = proseBuffer.last else { return false }
        let trimmedLast = lastLine.trimmingCharacters(in: .whitespaces)
        guard !trimmedLast.isEmpty else { return false }
        if isATXHeading(trimmedLast) || trimmedLast.hasPrefix(">") || isListItemStart(trimmedLast) {
            return false
        }
        if proseBuffer.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }) {
            return false
        }
        let lastIndent = leadingSpaceCount(lastLine)
        let lineIndent = leadingSpaceCount(line)
        if proseBuffer.contains(where: { isListItemStart($0.trimmingCharacters(in: .whitespaces)) }),
           lineIndent < lastIndent {
            return false
        }
        return true
    }

    private static func isContiguousDashLine(_ line: String) -> Bool {
        guard leadingSpaceCount(line) <= 3 else { return false }
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == " " {
            idx = line.index(after: idx)
        }
        var dashCount = 0
        while idx < line.endIndex, line[idx] == "-" {
            dashCount += 1
            idx = line.index(after: idx)
        }
        guard dashCount >= 3 else { return false }
        return line[idx...].allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
    }

    private static func isTableStart(headerLine: String, delimiterLine: String) -> Bool {
        guard let headerCols = pipeRowCellCount(headerLine),
              let delimiterCols = delimiterRowCellCount(delimiterLine) else {
            return false
        }
        return headerCols > 0 && headerCols == delimiterCols
    }

    private static func isTableBodyRow(_ line: String) -> Bool {
        guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard leadingSpaceCount(line) <= 3 else { return false }
        if parseOpeningFence(line) != nil { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(">") { return false }
        if isATXHeading(trimmed) || isListItemStart(trimmed) { return false }
        return containsUnescapedPipe(trimmed)
    }

    private static func leadingSpaceCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 4
            } else {
                break
            }
        }
        return count
    }

    private static func isATXHeading(_ trimmed: String) -> Bool {
        var hashes = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx] == "#", hashes < 7 {
            hashes += 1
            idx = trimmed.index(after: idx)
        }
        guard (1...6).contains(hashes) else { return false }
        return idx == trimmed.endIndex || trimmed[idx] == " " || trimmed[idx] == "\t"
    }

    private static func isListItemStart(_ trimmed: String) -> Bool {
        guard let first = trimmed.first else { return false }
        if first == "-" || first == "*" || first == "+" {
            let next = trimmed.index(after: trimmed.startIndex)
            return next < trimmed.endIndex && (trimmed[next] == " " || trimmed[next] == "\t")
        }
        if first.isNumber {
            var idx = trimmed.startIndex
            var digits = 0
            while idx < trimmed.endIndex, trimmed[idx].isNumber, digits < 10 {
                digits += 1
                idx = trimmed.index(after: idx)
            }
            guard digits > 0, idx < trimmed.endIndex, trimmed[idx] == "." || trimmed[idx] == ")" else {
                return false
            }
            let afterMarker = trimmed.index(after: idx)
            return afterMarker < trimmed.endIndex && (trimmed[afterMarker] == " " || trimmed[afterMarker] == "\t")
        }
        return false
    }

    private static func containsUnescapedPipe(_ line: String) -> Bool {
        var escaped = false
        for ch in line {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "|" {
                return true
            }
        }
        return false
    }

    private static func splitPipeCells(_ line: String) -> [String]? {
        guard leadingSpaceCount(line) <= 3 else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix(">"), containsUnescapedPipe(trimmed) else {
            return nil
        }

        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in trimmed {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "|" {
                cells.append(current)
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(ch)
            }
        }
        cells.append(current)

        if cells.first?.isEmpty == true {
            cells.removeFirst()
        }
        if cells.last?.isEmpty == true {
            cells.removeLast()
        }
        return cells.isEmpty ? nil : cells
    }

    private static func pipeRowCellCount(_ line: String) -> Int? {
        splitPipeCells(line)?.count
    }

    private static func delimiterRowCellCount(_ line: String) -> Int? {
        guard let cells = splitPipeCells(line) else { return nil }
        for rawCell in cells {
            let cell = rawCell.trimmingCharacters(in: .whitespaces)
            guard !cell.isEmpty else { return nil }
            var start = cell.startIndex
            var end = cell.endIndex
            if cell[start] == ":" {
                start = cell.index(after: start)
            }
            if start < end {
                let beforeEnd = cell.index(before: end)
                if cell[beforeEnd] == ":" {
                    end = beforeEnd
                }
            }
            guard start < end else { return nil }
            for ch in cell[start..<end] where ch != "-" {
                return nil
            }
        }
        return cells.count
    }

    private static func parseOpeningFence(_ line: String) -> OpeningFence? {
        var idx = line.startIndex
        var leadingSpaces = 0
        while idx < line.endIndex, line[idx] == " ", leadingSpaces < 4 {
            leadingSpaces += 1
            idx = line.index(after: idx)
        }
        guard leadingSpaces <= 3, idx < line.endIndex else { return nil }
        let ch = line[idx]
        guard ch == "`" || ch == "~" else { return nil }
        var count = 0
        while idx < line.endIndex, line[idx] == ch {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }
        let rest = String(line[idx...]).trimmingCharacters(in: .whitespaces)
        // Per CommonMark, backtick info strings cannot contain backticks.
        if ch == "`", rest.contains("`") { return nil }
        let language = rest.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return OpeningFence(char: ch, length: count, language: language?.isEmpty == true ? nil : language)
    }

    private static func isClosingFence(_ line: String, char: Character, minLength: Int) -> Bool {
        var idx = line.startIndex
        var leadingSpaces = 0
        while idx < line.endIndex, line[idx] == " ", leadingSpaces < 4 {
            leadingSpaces += 1
            idx = line.index(after: idx)
        }
        guard leadingSpaces <= 3, idx < line.endIndex else { return false }
        var count = 0
        while idx < line.endIndex, line[idx] == char {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= minLength else { return false }
        return line[idx...].allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
    }
}
