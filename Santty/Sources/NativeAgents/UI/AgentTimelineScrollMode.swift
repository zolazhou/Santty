import AppKit

/// Keep positions in the rendered text, never in reusable table cells.
@MainActor
final class AgentTimelineScrollMode {
    private struct Mark {
        let row: Int
        let part: Int
        let line: NSRange
        let character: NSRange
    }

    @MainActor
    private struct Line {
        let row: Int
        let part: Int
        let view: SelectableDisplayTextView
        let range: NSRange
        let rect: NSRect

        func contains(_ mark: Mark) -> Bool {
            row == mark.row && part == mark.part && NSLocationInRange(mark.character.location, range)
        }

        func mark(at index: Int) -> Mark {
            let offset = min(max(index, range.location), NSMaxRange(range) - 1)
            return Mark(row: row, part: part, line: range,
                        character: (view.string as NSString).rangeOfComposedCharacterSequence(at: offset))
        }

        func rect(for characters: NSRange, in overlay: NSView) -> NSRect {
            guard characters.length > 0, let manager = view.layoutManager, let container = view.textContainer else { return .zero }
            let glyphs = manager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
            var box = manager.boundingRect(forGlyphRange: glyphs, in: container)
            box.origin.x += view.textContainerOrigin.x
            box.origin.y += view.textContainerOrigin.y
            box.size.width = max(2, box.width)
            let visible = box.intersection(view.visibleRect)
            guard !visible.isEmpty else { return .zero }
            return overlay.convert(visible, from: view).intersection(overlay.bounds)
        }
    }

    private unowned let timeline: AgentTimelineTableView
    private unowned let table: NSTableView
    let overlay = NativeScrollModeOverlay()
    private var cursor: Mark?
    private var anchor: Mark?
    private var linewise = false
    private var awaitingG = false
    private var moving = false
    private var scrollingY: CGFloat?

    init(timeline: AgentTimelineTableView, table: NSTableView) {
        self.timeline = timeline
        self.table = table
    }

    var trackedRows: [Int] { [cursor?.row, anchor?.row].compactMap { $0 } }

    func reset() {
        cursor = nil
        scrollingY = nil
        anchor = nil
        awaitingG = false
    }

    private var viewport: NSRect {
        NSRect(x: 0, y: timeline.topDockInset, width: timeline.bounds.width,
               height: max(0, timeline.bounds.height - timeline.topDockInset - timeline.bottomDockInset))
    }

    private func textViews(in row: Int, create: Bool = false) -> [SelectableDisplayTextView] {
        func collect(_ view: NSView) -> [SelectableDisplayTextView] {
            if view.isHidden { return [] }
            if let text = view as? SelectableDisplayTextView { return text.string.isEmpty ? [] : [text] }
            return view.subviews.flatMap(collect)
        }
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: create) else { return [] }
        return collect(cell)
    }

    private func visibleLines(forMovement: Bool = false) -> [Line] {
        let area = viewport
        let rows = table.rows(in: table.convert(area, from: timeline))
        guard rows.length > 0 else { return [] }
        var lines: [Line] = []
        for row in rows.location..<NSMaxRange(rows) {
            for (part, view) in textViews(in: row).enumerated() {
                guard let manager = view.layoutManager, let container = view.textContainer else { continue }
                let origin = view.textContainerOrigin
                var visible = view.convert(area, from: timeline).intersection(view.visibleRect)
                guard !visible.isEmpty else { continue }
                // Include adjacent lines inside independently scrolling code blocks.
                if forMovement, view.enclosingScrollView?.documentView === view {
                    visible = visible.insetBy(dx: 0, dy: -2 * timeline.typography.codeFontSize).intersection(view.bounds)
                }
                let glyphs = manager.glyphRange(forBoundingRect: visible.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
                manager.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, range, _ in
                    let frame = self.timeline.convert(rect.offsetBy(dx: origin.x, dy: origin.y), from: view)
                    guard frame.midY >= area.minY, frame.midY <= area.maxY else { return }
                    var chars = manager.characterRange(forGlyphRange: range, actualGlyphRange: nil)
                    guard chars.length > 0 else { return }
                    if chars.length > 1, (view.string as NSString).character(at: NSMaxRange(chars) - 1) == 10 {
                        chars.length -= 1
                    }
                    lines.append(Line(row: row, part: part, view: view, range: chars, rect: frame))
                }
            }
        }
        return lines
    }

    private func selection(row: Int, part: Int, range: NSRange) -> NSRange {
        guard let anchor, let cursor else { return .init() }
        let forward = (anchor.row, anchor.part, anchor.character.location) <= (cursor.row, cursor.part, cursor.character.location)
        let (start, end) = forward ? (anchor, cursor) : (cursor, anchor)
        let block = (row, part)
        guard block >= (start.row, start.part), block <= (end.row, end.part) else { return .init() }
        let lower = block == (start.row, start.part) ? (linewise ? start.line : start.character).location : range.location
        let upper = block == (end.row, end.part) ? NSMaxRange(linewise ? end.line : end.character) : NSMaxRange(range)
        guard lower < upper else { return .init() }
        return NSIntersectionRange(range, NSRange(location: lower, length: upper - lower))
    }

    func copy(to board: NSPasteboard) {
        timeline.finishKeyboardScroll()
        guard let anchor, let cursor else { return }
        var pieces: [String] = []
        for row in min(anchor.row, cursor.row)...max(anchor.row, cursor.row) {
            guard row < table.numberOfRows else { return }
            for (part, view) in textViews(in: row, create: true).enumerated() {
                let text = view.string as NSString
                let range = selection(row: row, part: part, range: NSRange(location: 0, length: text.length))
                if range.length > 0 { pieces.append(text.substring(with: range)) }
            }
        }
        guard !pieces.isEmpty else { return }
        board.clearContents()
        board.setString(pieces.joined(separator: "\n"), forType: .string)
    }

    func refresh() {
        guard !moving else { return }
        overlay.frame = viewport
        let lines = visibleLines()
        if let y = scrollingY {
            let line = lines.min { abs($0.rect.midY - y) < abs($1.rect.midY - y) }
            if let line, cursor.map({ line.contains($0) }) != true {
                cursor = line.mark(at: line.range.location)
            }
            if !timeline.isScrollingByKeyboard { scrollingY = nil }
        } else if let last = lines.last, anchor == nil {
            let visible = cursor.map { mark in lines.contains { $0.contains(mark) } } ?? false
            if !visible { cursor = last.mark(at: last.range.location) }
        }
        var box = NSRect.zero
        var highlights: [NSRect] = []
        for line in lines {
            if let cursor, line.contains(cursor) {
                box = line.rect(for: line.mark(at: cursor.character.location).character, in: overlay)
            }
            let chars = selection(row: line.row, part: line.part, range: line.range)
            if chars.length > 0 { highlights.append(line.rect(for: chars, in: overlay)) }
        }
        overlay.update(cursor: box, selection: anchor == nil ? nil : linewise ? .line : .character,
                       clip: overlay.bounds, awaitingG: awaitingG, highlights: highlights)
    }

    func point(at location: NSPoint, dragging: Bool) {
        awaitingG = false
        scrollingY = nil
        let y = timeline.convert(location, from: nil).y
        guard let line = nearestLine(to: y) else { return }
        if !dragging { anchor = nil }
        else if anchor == nil { anchor = cursor }
        linewise = false
        cursor = line.mark(at: line.view.characterIndexForInsertion(at: line.view.convert(location, from: nil)))
        refresh()
    }

    private func nearestLine(to y: CGFloat) -> Line? {
        visibleLines().min { abs($0.rect.midY - y) < abs($1.rect.midY - y) }
    }

    func handle(_ event: NSEvent) -> Bool {
        let action = NativeScrollModeKeyAction(event: event, awaitingSecondG: awaitingG)
        if event.modifierFlags.contains(.command), action != .copy { return false }
        awaitingG = false
        switch action {
        case .exit, .cancel:
            if action == .cancel, anchor != nil {
                anchor = nil
                break
            }
            timeline.exitScrollMode()
            timeline.onReturnFocusToComposer?()
            return true
        case .awaitSecondG:
            awaitingG = true
        case .select(let wholeLine):
            timeline.finishKeyboardScroll()
            anchor = anchor != nil && wholeLine == linewise ? nil : cursor
            linewise = wholeLine
        case .copy:
            copy(to: .general)
        case .move(let movement):
            move(movement)
        case .consume:
            break
        }
        refresh()
        return true
    }

    private func move(_ movement: NativeScrollMovement) {
        switch movement {
        case .up, .down, .halfUp, .halfDown, .pageUp, .pageDown, .top, .bottom: break
        default: timeline.finishKeyboardScroll()
        }
        moving = true
        defer { moving = false }
        let lines = visibleLines(forMovement: true)
        let index = cursor.flatMap { mark in lines.firstIndex { $0.contains(mark) } }
        var targetY = scrollingY ?? index.map { lines[$0].rect.midY } ?? viewport.midY
        switch movement {
        case .top:
            cursor = nil
            timeline.scrollTimeline(by: -.infinity)
            targetY = viewport.minY
        case .bottom:
            timeline.scrollTimeline(by: .infinity)
            targetY = viewport.maxY
        case .halfUp: timeline.scrollByPageFraction(-0.5)
        case .halfDown: timeline.scrollByPageFraction(0.5)
        case .pageUp: timeline.scrollByPageFraction(-1)
        case .pageDown: timeline.scrollByPageFraction(1)
        default:
            if !timeline.isScrollingByKeyboard, let index, let cursor,
               let next = moveInText(movement, lines: lines, index: index, cursor: cursor) {
                self.cursor = next
                return
            }
            let step = index.map { lines[$0].rect.height } ?? timeline.typography.baseFontSize * 1.5
            switch movement {
            case .up, .wordBackward:
                timeline.scrollTimeline(by: -step)
                targetY = viewport.minY
            case .down, .wordForward, .wordEnd:
                timeline.scrollTimeline(by: step)
                targetY = viewport.maxY
            default: break
            }
        }
        scrollingY = targetY
        if !timeline.isScrollingByKeyboard { table.layoutSubtreeIfNeeded() }
    }

    private func moveInText(_ movement: NativeScrollMovement, lines: [Line], index: Int, cursor: Mark) -> Mark? {
        let lower = max(0, index - 1)
        let upper = min(lines.count - 1, index + 1)
        let strings = lines[lower...upper].map { line in
            Array((line.view.string as NSString).substring(with: line.range))
        }
        let columns = strings.map(\.count).max() ?? 1
        let line = lines[index]
        let prefix = NSRange(location: line.range.location, length: cursor.character.location - line.range.location)
        let column = (line.view.string as NSString).substring(with: prefix).count
        var navigation = NativeScrollNavigation(cell: .init(column: column, row: index - lower),
            viewport: 0, columns: columns, rows: strings.count, total: strings.count)
        navigation.move(movement) { cell in
            let chars = strings[cell.row]
            return cell.column < chars.count ? String(chars[cell.column]) : ""
        }
        let result = navigation.cell
        if result.row == index - lower {
            switch movement {
            case .up, .down: return nil
            case .wordForward, .wordEnd:
                if result.column >= strings[result.row].count { return nil }
            case .wordBackward where result.column == column: return nil
            default: break
            }
        }
        let dest = lines[lower + result.row]
        let offset = String(strings[result.row].prefix(result.column)).utf16.count
        let next = dest.mark(at: dest.range.location + offset)
        if dest.view.enclosingScrollView?.documentView === dest.view {
            dest.view.scrollRangeToVisible(next.character)
        }
        return next
    }
}
