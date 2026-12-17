import AppKit
import Markdown

// swift-markdown reports UTF-8 columns; AppKit edits and selections use UTF-16.
struct MarkdownSourceMap {
    let source: NSString
    private let lineStarts: [Int]
    private let offsets: [Int]

    init(_ text: String) {
        source = text as NSString
        var starts = [0]
        var mapping = [Int]()
        mapping.reserveCapacity(text.utf8.count + 1)
        var utf16 = 0
        var byteOffset = 0
        var previousCR = false
        for scalar in text.unicodeScalars {
            if scalar.value == 10 {
                if previousCR { starts.removeLast() }
                starts.append(byteOffset + 1)
            } else if scalar.value == 13 {
                starts.append(byteOffset + 1)
            }
            let bytes = scalar.utf8.count
            for _ in 0..<bytes { mapping.append(utf16) }
            byteOffset += bytes
            utf16 += scalar.utf16.count
            previousCR = scalar.value == 13
        }
        mapping.append(utf16)
        lineStarts = starts
        offsets = mapping
    }

    func offset(_ location: SourceLocation) -> Int? {
        guard location.line > 0, location.line <= lineStarts.count, location.column > 0 else {
            return nil
        }
        let byte = lineStarts[location.line - 1] + location.column - 1
        let end = location.line < lineStarts.count ? lineStarts[location.line] : offsets.count - 1
        guard byte <= end, byte < offsets.count else { return nil }
        return offsets[byte]
    }

    func range(_ sourceRange: SourceRange?) -> NSRange? {
        guard let sourceRange, let start = offset(sourceRange.lowerBound),
            let end = offset(sourceRange.upperBound), end >= start
        else { return nil }
        return NSRange(location: start, length: end - start)
    }
}

/// Keep source offsets stable for AppKit editing, completions and submission.
/// As in Notes, reveal the Markdown delimiters only while editing their span.
@MainActor
final class AgentComposerMarkdown: NSObject, NSTextViewDelegate {
    private struct Marker {
        let span: NSRange
        let syntax: NSRange
        var visible: Bool?
    }

    private weak var editor: AgentComposerTextView?
    private var markers: [Marker] = []
    private(set) var protectedRanges: [NSRange] = []
    private var needsStyling = true
    private var pending = false
    private var typography = AgentPaneTypography.default
    var selectingWithMouse = false

    init(editor: AgentComposerTextView) {
        self.editor = editor
        super.init()
        editor.delegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(storageChanged), name: NSTextStorage.didProcessEditingNotification,
            object: editor.textStorage
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(themeChanged), name: MarkdownColorScheme.didChangeNotification, object: nil
        )
    }

    @objc private func storageChanged(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        needsStyling = true
        scheduleUpdate()
    }

    @objc private func themeChanged() {
        needsStyling = true
        render()
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        needsStyling = true
        render()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        editor?.suggestions.selectionChanged()
        scheduleUpdate()
    }

    @available(macOS 15.0, *)
    func textViewWritingToolsDidEnd(_ textView: NSTextView) {
        scheduleUpdate()
    }

    func scheduleUpdate() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            self.render()
        }
    }

    func render() {
        guard needsStyling || !markers.isEmpty else { return }
        guard let editor, let storage = editor.textStorage, !selectingWithMouse, !editor.hasMarkedText() else { return }
        if #available(macOS 15.0, *), editor.isWritingToolsActive { return }
        let selection = editor.window?.firstResponder === editor ? editor.selectedRange() : nil
        let body = typography.bodyFont(ofSize: typography.composerInputFontSize)
        let base: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: SanttyColors.textPrimary]
        let scheme = MarkdownColorScheme.current
        var changed = needsStyling
        storage.beginEditing()
        if needsStyling {
            needsStyling = false
            markers.removeAll(keepingCapacity: true)
            protectedRanges.removeAll(keepingCapacity: true)
            storage.setAttributes(base, range: NSRange(location: 0, length: storage.length))
            let source = editor.string
            if !source.isEmpty {
                let document = Document(parsing: source, options: .disableSmartOpts)
                style(document, map: MarkdownSourceMap(source), storage: storage, scheme: scheme)
            }
        }
        for index in markers.indices {
            let marker = markers[index]
            let visible = selection.map {
                $0.length == 0
                    ? (marker.span.location...NSMaxRange(marker.span)).contains($0.location)
                    : NSIntersectionRange(marker.span, $0).length > 0
            } ?? false
            guard visible != marker.visible else { continue }
            markers[index].visible = visible
            changed = true
            storage.setAttributes([
                .font: visible ? body : NSFont.systemFont(ofSize: 0.01),
                .foregroundColor: visible ? scheme.secondaryText : NSColor.clear,
            ], range: marker.syntax)
        }
        storage.endEditing()
        if changed {
            editor.typingAttributes = base
            editor.onTextHeightChange?()
        }
    }

    private func style(
        _ node: any Markup, map: MarkdownSourceMap, storage: NSTextStorage, scheme: MarkdownColorScheme
    ) {
        defer {
            for child in node.children { style(child, map: map, storage: storage, scheme: scheme) }
        }
        guard let range = map.range(node.range), range.length > 0, NSMaxRange(range) <= storage.length else { return }
        let size = typography.composerInputFontSize
        switch node {
        case let heading as Heading:
            let delta = max(0, 7 - CGFloat(heading.level) * 2) * typography.scale
            storage.addAttributes([
                .font: typography.bodyFont(ofSize: size + delta, weight: .semibold),
                .foregroundColor: scheme.headingText,
            ], range: range)
        case is Strong, is Emphasis:
            let trait: NSFontTraitMask = node is Strong ? .boldFontMask : .italicFontMask
            storage.enumerateAttribute(.font, in: range) { value, run, _ in
                guard let font = value as? NSFont else { return }
                storage.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: trait), range: run)
            }
        case is Strikethrough:
            storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        case is Link:
            protectedRanges.append(range)
            storage.addAttributes([
                .foregroundColor: scheme.link, .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: range)
        case is InlineCode, is CodeBlock:
            protectedRanges.append(range)
            storage.addAttributes([
                .font: typography.codeFont(ofSize: typography.codeFontSize),
                .foregroundColor: node is InlineCode ? scheme.inlineCodeText : scheme.codeBase,
                .backgroundColor: scheme.inlineCodeBackground,
            ], range: range)
            if node is InlineCode {
                let raw = map.source.substring(with: range)
                let count = raw.prefix { $0 == "`" }.count
                guard count > 0, range.length > count * 2 else { return }
                markers.append(Marker(span: range, syntax: NSRange(location: range.location, length: count)))
                markers.append(Marker(span: range, syntax: NSRange(location: NSMaxRange(range) - count, length: count)))
            } else {
                let raw = map.source.substring(with: range)
                guard let fence = raw.first, fence == "`" || fence == "~" else { return }
                let opening = raw.prefix { !$0.isNewline }
                let closing = raw.suffix(from: raw.lastIndex(where: \.isNewline) ?? raw.startIndex)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let count = opening.prefix { $0 == fence }.count
                guard count >= 3, closing.count >= count, closing.allSatisfy({ $0 == fence }),
                      opening.utf16.count + closing.utf16.count < range.length else { return }
                let end = map.source.range(of: closing, options: .backwards, range: range)
                markers.append(Marker(span: range, syntax: NSRange(location: range.location, length: opening.utf16.count)))
                markers.append(Marker(span: range, syntax: end))
            }
            return
        case is BlockQuote:
            storage.addAttribute(.foregroundColor, value: scheme.secondaryText, range: range)
            return
        case let item as ListItem:
            guard let first = map.range(item.child(at: 0)?.range), first.location > range.location else { return }
            let prefix = NSRange(location: range.location, length: first.location - range.location)
            storage.addAttribute(.foregroundColor, value: scheme.link, range: prefix)
            if item.checkbox == .checked {
                storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: first)
            }
            return
        default:
            return
        }

        guard let first = map.range(node.child(at: 0)?.range),
              let last = map.range(node.child(at: node.childCount - 1)?.range),
              first.location >= range.location, NSMaxRange(last) <= NSMaxRange(range) else { return }
        if first.location > range.location {
            markers.append(Marker(span: range, syntax: NSRange(location: range.location, length: first.location - range.location)))
        }
        if NSMaxRange(last) < NSMaxRange(range) {
            markers.append(Marker(span: range, syntax: NSRange(location: NSMaxRange(last), length: NSMaxRange(range) - NSMaxRange(last))))
        }
    }
}
