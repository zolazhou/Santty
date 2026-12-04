import AppKit
import Foundation

/// Zero-dependency fast syntax highlighter for dark-mode code blocks and diffs.
enum LightweightCodeHighlighter {
    struct Palette: Sendable {
        let base = NSColor.white.withAlphaComponent(0.90)
        let keyword = NSColor(srgbRed: 0.78, green: 0.57, blue: 0.96, alpha: 1.0)
        let string = NSColor(srgbRed: 0.62, green: 0.85, blue: 0.56, alpha: 1.0)
        let comment = NSColor.white.withAlphaComponent(0.42)
        let number = NSColor(srgbRed: 0.94, green: 0.73, blue: 0.45, alpha: 1.0)
        let typeOrKey = NSColor(srgbRed: 0.47, green: 0.78, blue: 0.97, alpha: 1.0)
        let diffAddedText = NSColor(srgbRed: 0.58, green: 0.92, blue: 0.64, alpha: 1.0)
        let diffAddedBG = NSColor(srgbRed: 0.15, green: 0.42, blue: 0.22, alpha: 0.30)
        let diffRemovedText = NSColor(srgbRed: 0.98, green: 0.56, blue: 0.56, alpha: 1.0)
        let diffRemovedBG = NSColor(srgbRed: 0.52, green: 0.16, blue: 0.16, alpha: 0.30)
        let diffHunkText = NSColor(srgbRed: 0.54, green: 0.82, blue: 0.98, alpha: 1.0)
    }

    private static let palette = Palette()

    private static let swiftKeywords: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "continue",
        "default", "defer", "deinit", "do", "else", "enum", "extension", "false", "fileprivate",
        "final", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal",
        "is", "let", "mutating", "nil", "nonisolated", "open", "operator", "override",
        "private", "protocol", "public", "repeat", "required", "rethrows", "return", "self",
        "Self", "static", "struct", "subscript", "super", "switch", "throw", "throws", "true",
        "try", "typealias", "var", "weak", "where", "while",
    ]

    private static let jsKeywords: Set<String> = [
        "as", "async", "await", "break", "case", "catch", "class", "const", "continue",
        "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally",
        "for", "from", "function", "if", "implements", "import", "in", "instanceof", "interface",
        "let", "new", "null", "of", "private", "protected", "public", "readonly", "return",
        "static", "super", "switch", "this", "throw", "true", "try", "type", "typeof",
        "undefined", "var", "void", "while", "yield",
    ]

    private static let pythonKeywords: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del",
        "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import",
        "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return",
        "True", "try", "while", "with", "yield",
    ]

    private static let rustKeywords: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
        "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod",
        "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super",
        "trait", "true", "type", "unsafe", "use", "where", "while",
    ]

    private static let goKeywords: Set<String> = [
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
        "false", "for", "func", "go", "goto", "if", "import", "interface", "map", "nil",
        "package", "range", "return", "select", "struct", "switch", "true", "type", "var",
    ]

    private static let shellKeywords: Set<String> = [
        "case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function",
        "if", "in", "local", "return", "then", "until", "while",
    ]

    static func highlight(_ code: String, language: String?, fontSize: CGFloat = 12) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: palette.base,
            .paragraphStyle: paragraph,
        ]
        let attributed = NSMutableAttributedString(string: code, attributes: baseAttributes)
        let normalizedLang = language?.lowercased() ?? ""

        if normalizedLang == "diff" || normalizedLang == "patch" {
            highlightDiff(in: attributed, source: code)
            return attributed
        }

        let keywords = keywordSet(for: normalizedLang)
        let usesHashComment = ["py", "python", "sh", "bash", "zsh", "shell", "yaml", "yml", "toml", "rb", "ruby"].contains(normalizedLang)
        let usesSlashComment = !usesHashComment

        let nsText = code as NSString
        let length = nsText.length
        var i = 0

        func charAt(_ index: Int) -> unichar {
            nsText.character(at: index)
        }

        while i < length {
            let ch = charAt(i)

            // Line comment `//`
            if usesSlashComment, ch == 47, i + 1 < length, charAt(i + 1) == 47 {
                let start = i
                while i < length, charAt(i) != 10 { i += 1 }
                attributed.addAttribute(.foregroundColor, value: palette.comment, range: NSRange(location: start, length: i - start))
                continue
            }

            // Block comment `/* ... */`
            if usesSlashComment, ch == 47, i + 1 < length, charAt(i + 1) == 42 {
                let start = i
                i += 2
                while i + 1 < length, !(charAt(i) == 42 && charAt(i + 1) == 47) { i += 1 }
                i = min(length, i + 2)
                attributed.addAttribute(.foregroundColor, value: palette.comment, range: NSRange(location: start, length: i - start))
                continue
            }

            // Hash comment `#`
            if usesHashComment, ch == 35 {
                let start = i
                while i < length, charAt(i) != 10 { i += 1 }
                attributed.addAttribute(.foregroundColor, value: palette.comment, range: NSRange(location: start, length: i - start))
                continue
            }

            // String literal `"`, `'`, `` ` ``
            if ch == 34 || ch == 39 || ch == 96 {
                let quote = ch
                let start = i
                i += 1
                while i < length {
                    let cur = charAt(i)
                    if cur == 92 { // backslash escape
                        i += 2
                        continue
                    }
                    if cur == quote {
                        i += 1
                        break
                    }
                    if cur == 10 && quote != 96 { break }
                    i += 1
                }
                let range = NSRange(location: start, length: min(i, length) - start)
                let color: NSColor
                if normalizedLang == "json" {
                    var look = min(i, length)
                    while look < length, charAt(look) == 32 || charAt(look) == 9 { look += 1 }
                    color = (look < length && charAt(look) == 58) ? palette.typeOrKey : palette.string
                } else {
                    color = palette.string
                }
                attributed.addAttribute(.foregroundColor, value: color, range: range)
                continue
            }

            // Number literal
            if ch >= 48 && ch <= 57 {
                let start = i
                while i < length {
                    let c = charAt(i)
                    let isHexOrNum = (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102)
                        || c == 46 || c == 95 || c == 120 || c == 88
                    if !isHexOrNum { break }
                    i += 1
                }
                attributed.addAttribute(.foregroundColor, value: palette.number, range: NSRange(location: start, length: i - start))
                continue
            }

            // Identifier / keyword / PascalCase type
            if isIdentifierStart(ch) {
                let start = i
                i += 1
                while i < length, isIdentifierContinue(charAt(i)) { i += 1 }
                let range = NSRange(location: start, length: i - start)
                let word = nsText.substring(with: range)
                if keywords.contains(word) {
                    attributed.addAttribute(.foregroundColor, value: palette.keyword, range: range)
                } else if normalizedLang == "json", word == "true" || word == "false" || word == "null" {
                    attributed.addAttribute(.foregroundColor, value: palette.keyword, range: range)
                } else if let first = word.first, first.isUppercase, word.count > 1 {
                    attributed.addAttribute(.foregroundColor, value: palette.typeOrKey, range: range)
                }
                continue
            }

            i += 1
        }

        return attributed
    }

    private static func highlightDiff(in attributed: NSMutableAttributedString, source: String) {
        let nsText = source as NSString
        var location = 0
        nsText.enumerateSubstrings(in: NSRange(location: 0, length: nsText.length), options: [.byLines, .substringNotRequired]) { _, lineRange, enclosingRange, _ in
            location = lineRange.location
            guard lineRange.length > 0 else { return }
            let prefix = nsText.substring(with: NSRange(location: location, length: min(3, lineRange.length)))
            if prefix.hasPrefix("@@") {
                attributed.addAttribute(.foregroundColor, value: palette.diffHunkText, range: enclosingRange)
            } else if prefix.hasPrefix("+") && !prefix.hasPrefix("+++") {
                attributed.addAttributes([
                    .foregroundColor: palette.diffAddedText,
                    .backgroundColor: palette.diffAddedBG,
                ], range: enclosingRange)
            } else if prefix.hasPrefix("-") && !prefix.hasPrefix("---") {
                attributed.addAttributes([
                    .foregroundColor: palette.diffRemovedText,
                    .backgroundColor: palette.diffRemovedBG,
                ], range: enclosingRange)
            }
        }
    }

    private static func keywordSet(for language: String) -> Set<String> {
        switch language {
        case "swift": swiftKeywords
        case "ts", "tsx", "typescript", "js", "jsx", "javascript": jsKeywords
        case "py", "python": pythonKeywords
        case "rs", "rust": rustKeywords
        case "go", "golang": goKeywords
        case "sh", "bash", "zsh", "shell": shellKeywords
        default: swiftKeywords.union(jsKeywords)
        }
    }

    private static func isIdentifierStart(_ ch: unichar) -> Bool {
        (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || ch == 95 || ch == 64
    }

    private static func isIdentifierContinue(_ ch: unichar) -> Bool {
        isIdentifierStart(ch) || (ch >= 48 && ch <= 57)
    }
}
