import Foundation

/// Controls when typing `/` inside the Agent Composer opens the Commands palette.
enum ComposerSlashPaletteTrigger: String, Codable, CaseIterable, Sendable {
    case atStart
    case anywhere
    case manual

    var title: String {
        switch self {
        case .atStart: "Typing / at start"
        case .anywhere: "Typing / anywhere"
        case .manual: "Shortcut or button only"
        }
    }
}

/// Active inline trigger parsed from the Composer's text and caret position.
enum AgentComposerTrigger: Equatable, Sendable {
    case fileMention(tokenRange: NSRange, query: String)
    case slashCommand(tokenRange: NSRange, query: String)
    case skillCommand(tokenRange: NSRange, query: String)

    var tokenRange: NSRange {
        switch self {
        case let .fileMention(range, _): range
        case let .slashCommand(range, _): range
        case let .skillCommand(range, _): range
        }
    }

    var query: String {
        switch self {
        case let .fileMention(_, query): query
        case let .slashCommand(_, query): query
        case let .skillCommand(_, query): query
        }
    }

    static func detect(
        in text: String,
        cursorUTF16Location: Int,
        editedRange: NSRange? = nil,
        slashTrigger: ComposerSlashPaletteTrigger = .atStart
    ) -> AgentComposerTrigger? {
        let ns = text as NSString
        // Only scan the current insertion. Continuing a literal after Escape must not reopen the palette.
        let edit = editedRange ?? NSRange(location: 0, length: ns.length)
        let caret = min(cursorUTF16Location, NSMaxRange(edit), ns.length)
        guard edit.location >= 0, caret > edit.location else { return nil }
        let inserted = NSRange(location: edit.location, length: caret - edit.location)
        let separator = ns.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards, range: inserted)
        let start = separator.location == NSNotFound ? edit.location : NSMaxRange(separator)
        guard start < caret else { return nil }

        // A newly typed trigger wins over any earlier one, including the @ in a file path.
        let allowsSlashAtLast = switch slashTrigger {
        case .anywhere: true
        case .atStart: caret == 1
        case .manual: false
        }
        let lastTriggers = allowsSlashAtLast ? CharacterSet(charactersIn: "/@$") : CharacterSet(charactersIn: "@$")
        let wordTriggers = slashTrigger == .anywhere ? CharacterSet(charactersIn: "/@$") : CharacterSet(charactersIn: "@$")
        let last = NSRange(location: caret - 1, length: 1)
        let word = NSRange(location: start, length: caret - start)
        let marker: NSRange
        if ns.rangeOfCharacter(from: lastTriggers, range: last).location != NSNotFound {
            marker = last
        } else if slashTrigger == .atStart, start == 0, ns.character(at: 0) == 0x2F {
            marker = NSRange(location: 0, length: 1)
        } else {
            marker = ns.rangeOfCharacter(from: wordTriggers, range: word)
        }
        guard marker.location != NSNotFound else { return nil }
        let range = NSRange(location: marker.location, length: caret - marker.location)
        let query = ns.substring(with: NSRange(location: NSMaxRange(marker), length: range.length - 1))
        switch ns.substring(with: marker) {
        case "@":
            if marker.location != start, query.contains(".") { return nil }
            return .fileMention(tokenRange: range, query: query)
        case "$": return .skillCommand(tokenRange: range, query: query)
        default:
            guard !query.contains("/") else { return nil }
            return .slashCommand(tokenRange: range, query: query)
        }
    }

    /// Checks whether this trigger token is still intact at `tokenRange` in `text`.
    func isValid(in text: String) -> Bool {
        let range = tokenRange
        let length = (text as NSString).length
        guard range.location >= 0, NSMaxRange(range) <= length else { return false }
        return Self.detect(
            in: text,
            cursorUTF16Location: NSMaxRange(range),
            editedRange: range,
            slashTrigger: .anywhere
        ) == self
    }

    /// Replaces `tokenRange` with `replacement` if the trigger is still intact in `text`.
    func applying(replacement: String, to text: String) -> (text: String, cursorUTF16Location: Int)? {
        guard isValid(in: text) else { return nil }
        let ns = text as NSString
        let updated = ns.replacingCharacters(in: tokenRange, with: replacement)
        return (updated, tokenRange.location + (replacement as NSString).length)
    }
}
