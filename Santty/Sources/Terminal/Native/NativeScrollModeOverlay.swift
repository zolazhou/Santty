import AppKit

/// Decoration only, above both CG content and SwiftTerm's Metal child. Never
/// a first responder, hit-test destination, AX text source or terminal surface.
@MainActor
final class NativeScrollModeOverlay: NSView {
    private(set) var cursorRect = CGRect.zero
    private(set) var badgeRect = CGRect.zero
    private(set) var title = "SCROLL"
    private var highlights: [CGRect] = []
    private(set) var flashRect: CGRect?
    override var acceptsFirstResponder: Bool { false }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame:.zero)
        setAccessibilityElement(false)
        wantsLayer = true // its own backing must sit above the Metal child layer
        layer?.masksToBounds = true
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    func update(state: NativeScrollModeState, frame: NativeTerminalFrame, topRow: Int,
                cell: CGSize, bounds: CGRect, clip: CGRect, awaitingG: Bool, limited: Bool) {
        self.frame = bounds
        let width = frame.rows[state.cell.row]?.cells.indices.contains(state.cell.column) == true
            ? max(1, frame.rows[state.cell.row]!.cells[state.cell.column].width) : 1
        let cursor = CGRect(x: CGFloat(state.cell.column) * cell.width,
            y: bounds.height - CGFloat(state.cell.row - topRow + 1) * cell.height,
            width: CGFloat(width) * cell.width, height: cell.height).intersection(clip)
        update(cursor: cursor, selection: state.selection, clip: clip, awaitingG: awaitingG, limited: limited)
    }

    func update(cursor: CGRect, selection: NativeScrollModeState.Selection?, clip: CGRect,
                awaitingG: Bool, limited: Bool = false, highlights: [CGRect] = []) {
        cursorRect = cursor
        self.highlights = highlights
        title = selection == .line ? "SELECT LINE" : selection == .character ? "SELECT" : "SCROLL"
        if awaitingG { title += " · g" }
        if limited { title += " · limit" }
        let inset = SanttyMetrics.badgeInset
        badgeRect = CGRect(x: clip.minX + inset, y: clip.minY + inset,
                           width: min(max(0, clip.width - inset * 2), 150), height: 24).intersection(clip)
        isHidden = false; needsDisplay = true
    }

    func clear() {
        isHidden = true; cursorRect = .zero; badgeRect = .zero; flashRect = nil
        needsDisplay = true
    }
    func clearPendingPrefix() {
        if title.contains(" · g") { title = title.replacingOccurrences(of:" · g",with:""); needsDisplay = true }
    }
    func flash() { flashRect = cursorRect; needsDisplay = true }
    func clearFlash() { flashRect = nil; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard !isHidden else { return }
        if !highlights.isEmpty {
            NSColor.selectedTextBackgroundColor.withAlphaComponent(0.45).setFill()
            for rect in highlights { rect.fill() }
        }
        if let flashRect, !flashRect.isEmpty {
            NSColor.systemYellow.withAlphaComponent(0.35).setFill(); flashRect.fill()
        }
        if !cursorRect.isEmpty {
            NSColor.systemYellow.setStroke()
            let path = NSBezierPath(rect: cursorRect.insetBy(dx:0.5,dy:0.5))
            path.lineWidth = 1; path.stroke()
        }
        if !badgeRect.isEmpty {
            NSColor.black.withAlphaComponent(0.85).setFill()
            let radius = SanttyMetrics.badgeCornerRadius
            NSBezierPath(roundedRect: badgeRect, xRadius: radius, yRadius: radius).fill()
            title.draw(at:CGPoint(x:badgeRect.minX+7,y:badgeRect.minY+5), withAttributes:[
                .font:NSFont.monospacedSystemFont(ofSize:11,weight:.semibold), .foregroundColor:NSColor.systemYellow])
        }
    }
}
