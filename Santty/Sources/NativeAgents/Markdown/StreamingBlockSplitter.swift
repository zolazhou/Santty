import Foundation

/// A stable top-level render block produced by `StreamingBlockSplitter`.
/// Completed blocks (`isFinal == true`) have immutable content and hit the renderer cache in O(1),
/// while only the single trailing block (`isFinal == false`) is re-rendered during streaming.
enum MarkdownRenderBlock: Sendable, Equatable {
    case prose(index: Int, source: String, isFinal: Bool)
    case codeBlock(index: Int, language: String?, code: String, isFinal: Bool)

    var blockIndex: Int {
        switch self {
        case let .prose(index, _, _): index
        case let .codeBlock(index, _, _, _): index
        }
    }

    var isFinal: Bool {
        switch self {
        case let .prose(_, _, isFinal): isFinal
        case let .codeBlock(_, _, _, isFinal): isFinal
        }
    }
}

/// Splits streaming Markdown text into top-level prose and fenced-code blocks without quadratic reparsing.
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

        for line in lines {
            if inFence {
                if isClosingFence(line, char: fenceChar, minLength: fenceLength) {
                    inFence = false
                    flushCode(isFinal: true)
                } else {
                    codeLines.append(line)
                }
                continue
            }

            if let opening = parseOpeningFence(line) {
                flushProse(isFinal: true)
                inFence = true
                fenceChar = opening.char
                fenceLength = opening.length
                fenceLanguage = opening.language
                continue
            }

            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !proseBuffer.isEmpty {
                    flushProse(isFinal: true)
                }
            } else {
                proseBuffer.append(line)
            }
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
