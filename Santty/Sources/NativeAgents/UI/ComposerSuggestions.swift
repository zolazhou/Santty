import AppKit
import Combine

struct ComposerSuggestion {
    struct Correction: Decodable, Equatable {
        let original: String
        let replacement: String
    }

    static func suffix(_ answer: String, after draft: String, short: Bool) -> String? {
        var text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let partial = String(draft.reversed().prefix { $0.isASCII && $0.isLetter }.reversed())
        let finishesWord = partial.count >= 3 && text.lowercased().hasPrefix(partial.lowercased())
            && text.dropFirst(partial.count).first?.isLetter == true
        if finishesWord {
            text.removeFirst(partial.count)
        } else if let echo = text.range(of: draft, options: [.anchored, .caseInsensitive]) {
            text.removeSubrange(echo)
            text = text.trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty, text != "NONE", !text.contains(where: \.isNewline),
              !text.hasPrefix("{"), !text.contains("§"), !text.contains("```"),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        if text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
            text = String(text.prefix(short ? 12 : 25))
        } else {
            text = text.split(separator: " ").prefix(short ? 6 : 12).joined(separator: " ")
            guard text.count <= 120 else { return nil }
        }
        if !finishesWord, let last = draft.last, last.isASCII, last.isLetter || last.isNumber || ",.:;!?".contains(last),
           let first = text.first, first.isASCII, first.isLetter || first.isNumber {
            text = " " + text
        }
        if !finishesWord, draft.range(of: text, options: [.anchored, .backwards, .caseInsensitive]) != nil {
            return nil
        }
        return text
    }

    static func correction(_ answer: String, in draft: String) -> Correction? {
        guard let fix = try? JSONDecoder().decode(Correction.self, from: Data(answer.utf8)),
              !fix.original.isEmpty, !fix.replacement.isEmpty, fix.original != fix.replacement,
              fix.original.count <= 80, fix.replacement.count <= 80,
              !fix.original.contains("§"), !fix.replacement.contains("§"),
              !fix.replacement.contains(where: \.isNewline),
              let range = draft.range(of: fix.original, options: .literal),
              draft[range.upperBound...].range(of: fix.original, options: .literal) == nil
        else { return nil }
        return fix
    }

    // Keep UTF-16 offsets intact so fixes can be checked against the original source.
    private static let technical = try! NSRegularExpression(pattern:
        #"https?://\S+|[a-zA-Z0-9_.-]*[/@$][^\s，。！？]*|[A-Za-z0-9_.-]+\.[a-zA-Z]{1,8}\b|[A-Za-z_]*[a-z][A-Z][a-zA-Z0-9_]*|\w+_\w+|\x60[^\x60]*\x60?|(?m:^\s*(?:git|sudo|cd|ls|curl|npm|bun|swift|mise|flowdeck|echo|export)\s+.*$)"#)

    static func masked(_ draft: String, code: [NSRange]) -> String {
        let string = NSMutableString(string: draft)
        let whole = NSRange(location: 0, length: string.length)
        let tokens = technical.matches(in: draft, range: whole).map(\.range)
        for range in code + tokens {
            let part = NSIntersectionRange(whole, range)
            if part.length > 0 {
                string.replaceCharacters(in: part, with: String(repeating: "§", count: part.length))
            }
        }
        return string as String
    }

    static func conversation(_ turns: [AgentTurn]) -> String {
        turns.lazy.reversed().filter(\.canFork).prefix(3).reversed().map {
            let reply = AgentTimelineRow.copyableAssistantText(for: $0)
            return "User: \($0.userText.prefix(320))\nAgent: \(reply.suffix(480))"
        }.joined(separator: "\n")
    }
}

@MainActor
final class ComposerSuggestions: NSObject {
    typealias Action = ComposerWritingService.Action
    typealias Input = ComposerWritingService.Input
    private weak var editor: AgentComposerTextView?
    weak var state: AgentThreadState? {
        didSet {
            if thread != state?.threadID { dismiss() }
            thread = state?.threadID
        }
    }
    private var thread: UUID?
    var preferences: () -> ComposerPreferences = { ComposerSettings.shared.value }
    var generate: @Sendable (Action, Input, ComposerPreferences) async throws -> String = ComposerWritingService.generate
    private var observation: AnyCancellable?
    private var task: Task<Void, Never>?
    private var anchor: NSRange?
    private var remainder: String?
    private var completion: String?
    private(set) var correction: (range: NSRange, text: String)?
    private var inlineFix: Bool { correction.map { NSMaxRange($0.range) == anchor?.location } ?? false }
    var visibleText: String? {
        guard anchor?.location == editor?.string.utf16.count else { return nil }
        if inlineFix, let correction { return " → " + correction.text }
        return completion
    }

    init(editor: AgentComposerTextView) {
        self.editor = editor
        super.init()
        observation = ComposerSettings.shared.$value.sink { [weak self] settings in
            self?.dismiss()
            self?.editor?.inlinePredictionType = settings.completions && settings.enabled ? .no : .default
        }
        NotificationCenter.default.addObserver(self, selector: #selector(windowResigned),
                                               name: NSWindow.didResignKeyNotification, object: nil)
    }

    @objc private func windowResigned(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === editor?.window { dismiss() }
    }

    @discardableResult func dismiss() -> Bool {
        task?.cancel()
        task = nil
        anchor = nil
        remainder = nil
        let visible = completion != nil || correction != nil
        completion = nil
        correction = nil
        if visible { refresh() }
        return visible
    }

    func edited(_ storage: NSTextStorage) {
        let edit = storage.editedRange
        var rest: String?
        if let completion, edit.location == anchor?.location, edit.length == storage.changeInLength,
           edit.length > 0, NSMaxRange(edit) == storage.length {
            let typed = (storage.string as NSString).substring(with: edit)
            if completion.hasPrefix(typed), typed != completion { rest = String(completion.dropFirst(typed.count)) }
        }
        dismiss()
        remainder = rest
    }

    func selectionChanged() {
        if let anchor, editor?.selectedRange() != anchor { dismiss() }
    }

    private var canSuggest: Bool {
        guard let editor, let window = editor.window, window.firstResponder === editor,
              editor.isEditable, !editor.hasMarkedText(), editor.selectedRange().length == 0,
              editor.hasVisibleCommandPalette?() != true, editor.hasActiveCompletion?() != true,
              editor.hasPendingApproval?() != true, state?.threadID == thread else { return false }
        if #available(macOS 15, *), editor.isWritingToolsActive { return false }
        return true
    }

    func schedule(code: [NSRange], checkGrammar: Bool = true) {
        let rest = remainder
        dismiss()
        guard let editor, canSuggest, !editor.string.isEmpty else { return }
        let prefs = preferences()
        guard prefs.enabled else { return }
        let selection = editor.selectedRange()
        let source = editor.string
        guard let caret = Range(selection, in: source)?.lowerBound else { return }
        let slice = source[..<caret].suffix(800)
        let offset = selection.location - slice.utf16.count
        let bounds = NSRange(location: offset, length: slice.utf16.count)
        let masked = ComposerSuggestion.masked(String(slice), code: code.compactMap {
            let overlap = NSIntersectionRange(bounds, $0)
            return overlap.length > 0 ? NSRange(location: overlap.location - offset, length: overlap.length) : nil
        })
        guard !masked.hasSuffix("§"), masked.contains(where: \.isLetter) else { return }
        anchor = selection
        let complete = prefs.completions && caret == source.endIndex && slice.last?.isNewline != true
        if complete, let rest { completion = rest; refresh() }
        let generate = generate
        let start = ContinuousClock.now
        task = Task { [weak self] in
            for action in [Action.complete, .correct] {
                if action == .complete && (!complete || rest != nil) { continue }
                if action == .correct && (!checkGrammar || !prefs.corrections) { continue }
                let delay = action == .complete ? prefs.delay : 800
                try? await Task.sleep(until: start.advanced(by: .milliseconds(delay)), clock: .continuous)
                guard !Task.isCancelled, self?.canSuggest == true else { return }
                let context = prefs.context && action == .complete ? ComposerSuggestion.conversation(self?.state?.turns ?? []) : ""
                let input = Input(conversation: context, draft: masked)
                let answer = try? await withThrowingTaskGroup(of: String.self) { group in
                    group.addTask { try await generate(action, input, prefs) }
                    group.addTask {
                        try await Task.sleep(for: .milliseconds(action == .complete ? 1500 : 3000))
                        throw WritingError.timeout
                    }
                    defer { group.cancelAll() }
                    return try await group.next()
                }
                guard !Task.isCancelled, let self, self.canSuggest, self.editor?.selectedRange() == selection,
                      self.editor?.string == source else { return }
                guard let answer else { continue }
                switch action {
                case .complete:
                    self.completion = ComposerSuggestion.suffix(answer, after: masked, short: prefs.short)
                case .correct:
                    guard let fix = ComposerSuggestion.correction(answer, in: masked),
                          let match = masked.range(of: fix.original, options: .literal) else { continue }
                    var range = NSRange(match, in: masked)
                    range.location += offset
                    guard let original = Range(range, in: source), source[original] == fix.original else { continue }
                    self.correction = (range, fix.replacement)
                }
                self.refresh()
            }
        }
    }

    private func refresh() {
        guard let editor else { return }
        editor.needsDisplay = true
        editor.onTextHeightChange?()
        editor.setAccessibilityHelp(visibleText.map { "Tab to accept: " + $0 })
    }

    func accept() -> Bool {
        guard visibleText != nil else { return false }
        if inlineFix { applyCorrection() }
        else if let completion, let anchor { insert(completion, range: anchor) }
        return true
    }

    @objc private func applyCorrection() {
        if let correction { insert(correction.text, range: correction.range) }
    }

    private func insert(_ text: String, range: NSRange) {
        guard let editor, canSuggest, editor.selectedRange() == anchor else { dismiss(); return }
        dismiss()
        editor.acceptWritingSuggestion(text, replacing: range)
    }

    func click(_ event: NSEvent) -> Bool {
        guard let editor, let correction else { return false }
        let point = editor.convert(event.locationInWindow, from: nil)
        guard NSLocationInRange(editor.characterIndexForInsertion(at: point), correction.range) else { return false }
        let menu = NSMenu()
        menu.addItem(withTitle: correction.text, action: #selector(applyCorrection), keyEquivalent: "").target = self
        NSMenu.popUpContextMenu(menu, with: event, for: editor)
        return true
    }

    func draw() {
        guard let editor, let manager = editor.layoutManager, let container = editor.textContainer else { return }
        if let correction {
            let glyphs = manager.glyphRange(forCharacterRange: correction.range, actualCharacterRange: nil)
            let origin = editor.textContainerOrigin
            manager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                let line = NSBezierPath()
                line.move(to: NSPoint(x: rect.minX + origin.x, y: rect.maxY + origin.y - 1))
                for _ in stride(from: rect.minX, to: rect.maxX, by: 4) {
                    line.relativeLine(to: NSPoint(x: 2, y: -1.5))
                    line.relativeLine(to: NSPoint(x: 2, y: 1.5))
                }
                NSColor.systemOrange.setStroke()
                line.stroke()
            }
        }
        if let ghost = ghost() {
            ghost.text.draw(with: ghost.rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }

    func ghost() -> (text: NSAttributedString, rect: NSRect)? {
        guard let text = visibleText, let editor, let manager = editor.layoutManager,
              let container = editor.textContainer, manager.numberOfGlyphs > 0 else { return nil }
        let last = manager.lineFragmentUsedRect(forGlyphAt: manager.numberOfGlyphs - 1, effectiveRange: nil)
        let font = editor.typingAttributes[.font] as? NSFont ?? .systemFont(ofSize: 14)
        let padding = container.lineFragmentPadding
        let width = max(1, container.containerSize.width - padding * 2)
        let paragraph = NSMutableParagraphStyle()
        let nextLine = last.maxX + font.pointSize * 2 > width
        paragraph.firstLineHeadIndent = nextLine ? 0 : max(0, last.maxX - padding + 1)
        let string = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: SanttyColors.textTertiary, .paragraphStyle: paragraph
        ])
        let height = string.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return (string, NSRect(x: editor.textContainerOrigin.x + padding,
                               y: editor.textContainerOrigin.y + (nextLine ? last.maxY : last.minY),
                               width: width, height: ceil(height)))
    }
}
