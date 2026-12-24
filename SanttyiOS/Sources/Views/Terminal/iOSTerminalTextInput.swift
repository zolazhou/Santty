import GhosttyVt
import UIKit

/// UTF-16 offset position inside `iOSTerminalInputRenderView`'s transient IME composition buffer.
final class TerminalTextPosition: UITextPosition {
    let offset: Int

    init(offset: Int) {
        self.offset = offset
        super.init()
    }
}

/// UTF-16 offset range inside `iOSTerminalInputRenderView`'s transient IME composition buffer.
final class TerminalTextRange: UITextRange {
    let startPos: TerminalTextPosition
    let endPos: TerminalTextPosition

    init(start: Int, end: Int) {
        let lo = min(start, end)
        let hi = max(start, end)
        self.startPos = TerminalTextPosition(offset: lo)
        self.endPos = TerminalTextPosition(offset: hi)
        super.init()
    }

    override var start: UITextPosition { startPos }
    override var end: UITextPosition { endPos }
    override var isEmpty: Bool { startPos.offset == endPos.offset }
    var length: Int { endPos.offset - startPos.offset }
}

/// Pure UTF-16 composition buffer backing `UITextInput` so iOS Chinese (Pinyin / Wubi / Shuangpin /
/// Zhuyin / Handwriting), Japanese, Korean, and Dictation keyboards work reliably without crashing
/// on surrogate pairs (Emoji / CJK Extension B).
struct TerminalIMEBuffer {
    static let maxUnmarkedUTF16Length = 256

    private(set) var storage: String = ""
    private(set) var markedRange: NSRange?
    private(set) var selectedRange: NSRange = NSRange(location: 0, length: 0)

    var utf16Count: Int { storage.utf16.count }
    var hasMarkedText: Bool { markedRange != nil }

    var markedText: String? {
        guard let markedRange else { return nil }
        return substring(utf16Range: markedRange)
    }

    func clampedOffset(_ raw: Int) -> Int {
        let clamped = max(0, min(raw, utf16Count))
        return alignUTF16Offset(clamped, roundingDown: false)
    }

    func alignUTF16Offset(_ raw: Int, roundingDown: Bool) -> Int {
        let count = utf16Count
        let clamped = max(0, min(raw, count))
        let utf16 = storage.utf16
        let utf16Idx = utf16.index(utf16.startIndex, offsetBy: clamped)
        if let scalarIdx = utf16Idx.samePosition(in: storage) {
            return utf16.distance(from: utf16.startIndex, to: scalarIdx)
        }
        // Inside a UTF-16 surrogate pair; snap cleanly to character boundary.
        let adjusted = roundingDown ? max(0, clamped - 1) : min(count, clamped + 1)
        let nextIdx = utf16.index(utf16.startIndex, offsetBy: adjusted)
        if let scalarIdx = nextIdx.samePosition(in: storage) {
            return utf16.distance(from: utf16.startIndex, to: scalarIdx)
        }
        return roundingDown ? 0 : count
    }

    func normalizedRange(_ range: NSRange) -> NSRange {
        let start = alignUTF16Offset(range.location, roundingDown: true)
        let end = alignUTF16Offset(range.location + max(0, range.length), roundingDown: false)
        return NSRange(location: start, length: max(0, end - start))
    }

    func substring(utf16Range rawRange: NSRange) -> String {
        let r = normalizedRange(rawRange)
        guard r.length > 0 else { return "" }
        let utf16 = storage.utf16
        let lower = utf16.index(utf16.startIndex, offsetBy: r.location)
        let upper = utf16.index(lower, offsetBy: r.length)
        return String(storage[lower..<upper])
    }

    mutating func setMarkedText(_ text: String?, selectedRange localSelection: NSRange) {
        let replaceRange = normalizedRange(markedRange ?? selectedRange)
        let insertionLocation = replaceRange.location
        let newText = text ?? ""

        replaceUTF16Range(replaceRange, with: newText)

        let newLen = newText.utf16.count
        if newLen > 0 {
            markedRange = NSRange(location: insertionLocation, length: newLen)
            let selStart = max(0, min(localSelection.location, newLen))
            let selLen = max(0, min(localSelection.length, newLen - selStart))
            let absStart = alignUTF16Offset(insertionLocation + selStart, roundingDown: true)
            let absEnd = alignUTF16Offset(insertionLocation + selStart + selLen, roundingDown: false)
            selectedRange = NSRange(location: absStart, length: max(0, absEnd - absStart))
        } else {
            markedRange = nil
            selectedRange = NSRange(location: insertionLocation, length: 0)
        }
    }

    /// Commits any active marked text and returns the string to send to the terminal (if non-empty).
    mutating func unmarkText() -> String? {
        guard let marked = markedRange else { return nil }
        let committed = substring(utf16Range: marked)
        let end = alignUTF16Offset(marked.location + marked.length, roundingDown: false)
        markedRange = nil
        selectedRange = NSRange(location: end, length: 0)
        trimIfOversized()
        return committed.isEmpty ? nil : committed
    }

    /// Applies an `insertText` commit (replacing active marked text or selection).
    mutating func commitInsertedText(_ text: String) {
        let replaceRange = normalizedRange(markedRange ?? selectedRange)
        let insertionLocation = replaceRange.location
        replaceUTF16Range(replaceRange, with: text)
        markedRange = nil
        let newEnd = alignUTF16Offset(insertionLocation + text.utf16.count, roundingDown: false)
        selectedRange = NSRange(location: newEnd, length: 0)
        trimIfOversized()
    }

    /// Handles `deleteBackward`. Returns `true` if handled purely inside active marked composition
    /// (caller must NOT send Backspace to the terminal), or `false` if caller should send Backspace.
    mutating func deleteBackward() -> Bool {
        if let marked = markedRange {
            // Delete inside marked composition without transmitting Backspace to PTY.
            let delStart: Int
            let delEnd: Int
            if selectedRange.length > 0 {
                delStart = selectedRange.location
                delEnd = selectedRange.location + selectedRange.length
            } else if selectedRange.location > marked.location {
                delEnd = selectedRange.location
                let utf16 = storage.utf16
                let endIdx = utf16.index(utf16.startIndex, offsetBy: delEnd)
                let prevCharIdx = storage.index(before: endIdx)
                delStart = utf16.distance(from: utf16.startIndex, to: prevCharIdx)
            } else {
                return true
            }
            let delLen = max(0, delEnd - delStart)
            replaceUTF16Range(NSRange(location: delStart, length: delLen), with: "")
            let remainingMarkedLen = max(0, marked.length - delLen)
            if remainingMarkedLen > 0 {
                markedRange = NSRange(location: marked.location, length: remainingMarkedLen)
                selectedRange = NSRange(location: delStart, length: 0)
            } else {
                markedRange = nil
                selectedRange = NSRange(location: marked.location, length: 0)
            }
            return true
        }

        // Not composing: keep local context mirror in sync, and let caller send Backspace to PTY.
        if selectedRange.length > 0 {
            let r = normalizedRange(selectedRange)
            replaceUTF16Range(r, with: "")
            selectedRange = NSRange(location: r.location, length: 0)
        } else if selectedRange.location > 0 {
            let utf16 = storage.utf16
            let endIdx = utf16.index(utf16.startIndex, offsetBy: selectedRange.location)
            let prevCharIdx = storage.index(before: endIdx)
            let startOffset = utf16.distance(from: utf16.startIndex, to: prevCharIdx)
            replaceUTF16Range(NSRange(location: startOffset, length: selectedRange.location - startOffset), with: "")
            selectedRange = NSRange(location: startOffset, length: 0)
        }
        return false
    }

    /// Replaces a range in the buffer and returns `(backspacesToSend, textToSend)` for the terminal
    /// when no marked text is active; returns `nil` if replacement occurred inside active marked composition.
    mutating func replace(utf16Range rawRange: NSRange, withText text: String) -> (backspaces: Int, text: String)? {
        let r = normalizedRange(rawRange)
        let oldText = substring(utf16Range: r)
        replaceUTF16Range(r, with: text)

        let delta = text.utf16.count - r.length
        let newCaret = alignUTF16Offset(r.location + text.utf16.count, roundingDown: false)
        selectedRange = NSRange(location: newCaret, length: 0)

        if let marked = markedRange {
            let newMarkedLen = max(0, marked.length + delta)
            markedRange = newMarkedLen > 0 ? NSRange(location: marked.location, length: newMarkedLen) : nil
            return nil
        }

        trimIfOversized()
        return (oldText.count, text)
    }

    mutating func setSelectedRange(_ rawRange: NSRange) {
        selectedRange = normalizedRange(rawRange)
    }

    mutating func reset() {
        storage = ""
        markedRange = nil
        selectedRange = NSRange(location: 0, length: 0)
    }

    private mutating func replaceUTF16Range(_ range: NSRange, with replacement: String) {
        let utf16 = storage.utf16
        let lower = utf16.index(utf16.startIndex, offsetBy: range.location)
        let upper = utf16.index(lower, offsetBy: range.length)
        storage.replaceSubrange(lower..<upper, with: replacement)
    }

    private mutating func trimIfOversized() {
        guard markedRange == nil, utf16Count > Self.maxUnmarkedUTF16Length else { return }
        let keep = Self.maxUnmarkedUTF16Length / 2
        let cutRaw = utf16Count - keep
        let cut = alignUTF16Offset(cutRaw, roundingDown: false)
        replaceUTF16Range(NSRange(location: 0, length: cut), with: "")
        let nextSel = max(0, selectedRange.location - cut)
        selectedRange = NSRange(location: alignUTF16Offset(nextSel, roundingDown: false), length: 0)
    }
}

/// Inline floating pill rendered at the terminal cursor while composing Chinese / CJK marked text.
@MainActor
final class TerminalMarkedTextOverlayView: UIView {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = 5
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor.tintColor.withAlphaComponent(0.65).cgColor
        backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.95)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.28
        layer.shadowRadius = 6
        layer.shadowOffset = CGSize(width: 0, height: 2)

        label.numberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(text: String, font: UIFont, cursorRect: CGRect, containerBounds: CGRect) {
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: UIColor.label,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: UIColor.tintColor,
            ]
        )
        label.attributedText = attributed
        let fit = label.sizeThatFits(CGSize(width: max(80, containerBounds.width - 16), height: 40))
        let width = min(max(fit.width + 12, cursorRect.width), max(60, containerBounds.width - 8))
        let height = max(fit.height + 4, cursorRect.height + 2)
        let x = min(max(4, cursorRect.minX), max(4, containerBounds.width - width - 4))
        let y = min(max(2, cursorRect.minY - 1), max(2, containerBounds.height - height - 2))
        frame = CGRect(x: x, y: y, width: width, height: height)
    }
}

// MARK: - UITextInput Conformance on iOSTerminalInputRenderView

extension iOSTerminalInputRenderView: UITextInput {
    var selectedTextRange: UITextRange? {
        get {
            let r = imeBuffer.selectedRange
            return TerminalTextRange(start: r.location, end: r.location + r.length)
        }
        set {
            guard let range = coerceTerminalRange(newValue) else { return }
            let next = NSRange(location: range.startPos.offset, length: range.length)
            guard next != imeBuffer.selectedRange else { return }
            inputDelegate?.selectionWillChange(self)
            imeBuffer.setSelectedRange(next)
            inputDelegate?.selectionDidChange(self)
        }
    }

    var markedTextRange: UITextRange? {
        guard let r = imeBuffer.markedRange else { return nil }
        return TerminalTextRange(start: r.location, end: r.location + r.length)
    }

    var beginningOfDocument: UITextPosition {
        TerminalTextPosition(offset: 0)
    }

    var endOfDocument: UITextPosition {
        TerminalTextPosition(offset: imeBuffer.utf16Count)
    }

    func text(in range: UITextRange) -> String? {
        guard let r = coerceTerminalRange(range) else { return nil }
        return imeBuffer.substring(utf16Range: NSRange(location: r.startPos.offset, length: r.length))
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard let r = coerceTerminalRange(range) else { return }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        let edit = imeBuffer.replace(
            utf16Range: NSRange(location: r.startPos.offset, length: r.length),
            withText: text
        )
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
        refreshMarkedTextOverlay()

        if let edit {
            for _ in 0..<edit.backspaces {
                sendSpecialKey(GHOSTTY_KEY_BACKSPACE, clearModifiers: false)
            }
            if !edit.text.isEmpty {
                _ = try? terminalOutput?.send(.committedText(edit.text))
                onUserInputActivity?()
            }
        }
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        imeBuffer.setMarkedText(markedText, selectedRange: selectedRange)
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
        refreshMarkedTextOverlay()
    }

    func unmarkText() {
        guard imeBuffer.hasMarkedText else { return }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        let committed = imeBuffer.unmarkText()
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
        refreshMarkedTextOverlay()

        if let committed, !committed.isEmpty {
            _ = try? terminalOutput?.send(.committedText(committed))
            onUserInputActivity?()
        }
    }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = coerceTerminalPosition(fromPosition),
              let to = coerceTerminalPosition(toPosition) else { return nil }
        return TerminalTextRange(start: from.offset, end: to.offset)
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let pos = coerceTerminalPosition(position) else { return nil }
        let target = pos.offset + offset
        guard target >= 0 && target <= imeBuffer.utf16Count else { return nil }
        return TerminalTextPosition(offset: imeBuffer.clampedOffset(target))
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .left, .up:
            return self.position(from: position, offset: -offset)
        case .right, .down:
            return self.position(from: position, offset: offset)
        @unknown default:
            return self.position(from: position, offset: offset)
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let lhs = coerceTerminalPosition(position),
              let rhs = coerceTerminalPosition(other) else { return .orderedSame }
        if lhs.offset < rhs.offset { return .orderedAscending }
        if lhs.offset > rhs.offset { return .orderedDescending }
        return .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let lhs = coerceTerminalPosition(from),
              let rhs = coerceTerminalPosition(toPosition) else { return 0 }
        return rhs.offset - lhs.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard let r = coerceTerminalRange(range) else { return nil }
        switch direction {
        case .left, .up: return r.startPos
        case .right, .down: return r.endPos
        @unknown default: return r.endPos
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let pos = coerceTerminalPosition(position) else { return nil }
        switch direction {
        case .left, .up:
            return TerminalTextRange(start: 0, end: pos.offset)
        case .right, .down:
            return TerminalTextRange(start: pos.offset, end: imeBuffer.utf16Count)
        @unknown default:
            return TerminalTextRange(start: pos.offset, end: pos.offset)
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    func firstRect(for range: UITextRange) -> CGRect {
        currentCursorRect
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        currentCursorRect
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        []
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        TerminalTextPosition(offset: imeBuffer.selectedRange.location)
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        coerceTerminalRange(range)?.endPos ?? TerminalTextPosition(offset: imeBuffer.selectedRange.location)
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        let loc = imeBuffer.selectedRange.location
        return TerminalTextRange(start: loc, end: loc)
    }

    // MARK: - Private Coercion Helpers

    private func coerceTerminalPosition(_ position: UITextPosition) -> TerminalTextPosition? {
        guard let tp = position as? TerminalTextPosition else { return nil }
        let clamped = imeBuffer.clampedOffset(tp.offset)
        return clamped == tp.offset ? tp : TerminalTextPosition(offset: clamped)
    }

    private func coerceTerminalRange(_ range: UITextRange?) -> TerminalTextRange? {
        guard let range else { return nil }
        if let tr = range as? TerminalTextRange {
            let lo = imeBuffer.alignUTF16Offset(tr.startPos.offset, roundingDown: true)
            let hi = imeBuffer.alignUTF16Offset(tr.endPos.offset, roundingDown: false)
            return TerminalTextRange(start: lo, end: hi)
        }
        guard let start = coerceTerminalPosition(range.start),
              let end = coerceTerminalPosition(range.end) else { return nil }
        return TerminalTextRange(start: start.offset, end: end.offset)
    }
}
