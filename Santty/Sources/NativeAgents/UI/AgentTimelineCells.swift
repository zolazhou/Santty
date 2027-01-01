import AppKit

/// Per-pane typography scale and font configuration for Native Agent panes, matching
/// terminal zoom bounds (`8...32`, default `13`, ±1pt steps, `⌘0` reset).
struct AgentPaneTypography: Equatable, Sendable {
    static let defaultBaseFontSize: CGFloat = NativeAgentFontSettings.defaultBaseFontSize
    static let fontSizeRange: ClosedRange<CGFloat> = NativeAgentFontSettings.fontSizeRange
    static let `default` = AgentPaneTypography(baseFontSize: defaultBaseFontSize)

    let baseFontSize: CGFloat
    let resetBaseFontSize: CGFloat
    let bodyFontFamily: String?
    let codeFontFamily: String?

    init(
        baseFontSize: CGFloat = defaultBaseFontSize,
        resetBaseFontSize: CGFloat? = nil,
        bodyFontFamily: String? = nil,
        codeFontFamily: String? = nil
    ) {
        self.baseFontSize = Self.clamp(baseFontSize)
        self.resetBaseFontSize = Self.clamp(resetBaseFontSize ?? Self.defaultBaseFontSize)
        self.bodyFontFamily = NativeAgentFontSettings.normalizedFontFamily(bodyFontFamily)
        self.codeFontFamily = NativeAgentFontSettings.normalizedFontFamily(codeFontFamily)
    }

    static func clamp(_ value: CGFloat) -> CGFloat {
        NativeAgentFontSettings.clampedFontSize(value)
    }

    func zoomed(by delta: CGFloat?) -> AgentPaneTypography {
        let nextBase = delta.map { baseFontSize + $0 } ?? resetBaseFontSize
        return AgentPaneTypography(
            baseFontSize: nextBase,
            resetBaseFontSize: resetBaseFontSize,
            bodyFontFamily: bodyFontFamily,
            codeFontFamily: codeFontFamily
        )
    }

    static func from(
        zoomScale: CGFloat?,
        baseFontSize: CGFloat = defaultBaseFontSize,
        bodyFontFamily: String? = nil,
        codeFontFamily: String? = nil
    ) -> AgentPaneTypography {
        let clampedReset = clamp(baseFontSize)
        let effectiveBase: CGFloat
        if let zoomScale, zoomScale.isFinite, abs(zoomScale - 1) >= 0.0001 {
            effectiveBase = clamp(((clampedReset * zoomScale) * 2).rounded() / 2)
        } else {
            effectiveBase = clampedReset
        }
        return AgentPaneTypography(
            baseFontSize: effectiveBase,
            resetBaseFontSize: clampedReset,
            bodyFontFamily: bodyFontFamily,
            codeFontFamily: codeFontFamily
        )
    }

    /// Proportional scale factor relative to the 13pt default.
    var scale: CGFloat {
        baseFontSize / Self.defaultBaseFontSize
    }

    /// Per-pane zoom multiplier relative to the configured global base font size.
    var zoomScale: CGFloat {
        guard resetBaseFontSize > 0, abs(baseFontSize - resetBaseFontSize) >= 0.0001 else {
            return 1
        }
        return baseFontSize / resetBaseFontSize
    }

    func bodyFont(ofSize size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NativeAgentFontResolver.bodyFont(family: bodyFontFamily, size: size, weight: weight)
    }

    func codeFont(ofSize size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NativeAgentFontResolver.codeFont(family: codeFontFamily, size: size, weight: weight)
    }

    func monospacedDigitFont(ofSize size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NativeAgentFontResolver.monospacedDigitFont(family: bodyFontFamily, size: size, weight: weight)
    }

    /// Bounded scale for compact chrome bars (composer strip/footer, buttons)
    /// so large zoom levels keep the conversation timeline spacious.
    var chromeScale: CGFloat {
        min(1.45, max(0.85, scale))
    }

    func scaled(_ defaultPoints: CGFloat, minimum: CGFloat = 7) -> CGFloat {
        max(minimum, ((defaultPoints * scale) * 2).rounded() / 2)
    }

    func chromeScaled(_ defaultPoints: CGFloat, minimum: CGFloat = 9) -> CGFloat {
        max(minimum, ((defaultPoints * chromeScale) * 2).rounded() / 2)
    }

    var userMessageFontSize: CGFloat { scaled(13.5) }
    var composerInputFontSize: CGFloat { scaled(13.5) }
    var markdownBaseFontSize: CGFloat { baseFontSize }
    var codeFontSize: CGFloat { scaled(12) }
    var codeHeaderFontSize: CGFloat { chromeScaled(11) }
    var thinkingFontSize: CGFloat { scaled(12.5) }
    var toolHeaderFontSize: CGFloat { scaled(12.5) }
    var toolHeaderSuffixFontSize: CGFloat { scaled(12) }
    var toolDetailLabelFontSize: CGFloat { scaled(11) }
    var toolDetailMonoFontSize: CGFloat { scaled(11.5) }
    var approvalAuditFontSize: CGFloat { scaled(12) }
    var planFontSize: CGFloat { scaled(12) }
    var noticeFontSize: CGFloat { scaled(12.5) }
    var handoffFontSize: CGFloat { scaled(11) }
    var emptyTitleFontSize: CGFloat { scaled(15) }
    var emptySubtitleFontSize: CGFloat { scaled(12) }
    var jumpButtonFontSize: CGFloat { chromeScaled(11.5) }

    var approvalTitleFontSize: CGFloat { scaled(14) }
    var approvalSubtitleFontSize: CGFloat { scaled(12.5) }
    var approvalBadgeFontSize: CGFloat { chromeScaled(11) }
    var approvalDetailFontSize: CGFloat { scaled(12.5) }
    var approvalOptionFontSize: CGFloat { scaled(13.5) }
    var approvalKeycapFontSize: CGFloat { chromeScaled(11.5) }
    var approvalButtonFontSize: CGFloat { chromeScaled(13) }

    var composerCwdFontSize: CGFloat { chromeScaled(12) }
    var composerAgentBadgeFontSize: CGFloat { chromeScaled(11.5) }
    var composerModelPillFontSize: CGFloat { chromeScaled(12.5) }
    var composerContextUsageFontSize: CGFloat { chromeScaled(11.5) }
    var composerPermissionPillFontSize: CGFloat { chromeScaled(12) }

    var completionFontSize: CGFloat { chromeScaled(13) }
}

/// Shared horizontal layout metrics so Timeline, Docked Approval Card, and Composer
/// share one calm, aligned reading column on wide panes.
enum AgentColumnMetrics {
    static let maxWidth: CGFloat = 780
    static let sidePadding: CGFloat = 16
    static let timelineHorizontalInset: CGFloat = 12
    static let workIndentStep: CGFloat = 14

    /// Outer column frame used by docked cards (Composer, Approval, Completion).
    static func columnFrame(
        in containerWidth: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) -> (x: CGFloat, width: CGFloat) {
        let available = max(140, containerWidth - sidePadding * 2)
        let scaledMaxWidth = min(1200, max(maxWidth, ceil(maxWidth * typography.scale)))
        let width = min(scaledMaxWidth, available)
        let x = floor((containerWidth - width) / 2)
        let indent = max(0, CGFloat(indentLevel)) * workIndentStep
        return (x + indent, max(60, width - indent))
    }

    /// Slightly narrower inner reading column for Timeline rows so content aligns with
    /// Composer's inner chrome (`+12pt`) and stays cleanly inside Composer's rounded corners.
    static func timelineColumnFrame(
        in containerWidth: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) -> (x: CGFloat, width: CGFloat) {
        let outer = columnFrame(in: containerWidth, typography: typography)
        let inset = min(timelineHorizontalInset, max(0, (outer.width - 80) / 2))
        let indent = max(0, CGFloat(indentLevel)) * workIndentStep
        return (outer.x + inset + indent, max(60, outer.width - inset * 2 - indent))
    }
}

/// Read-only selectable `NSTextView` optimized for displaying styled Markdown, code,
/// and tool outputs inside reusable `NSTableCellView`s without stealing scroll events.
@MainActor
class SelectableDisplayTextView: NSTextView {
    override func clicked(onLink link: Any, at charIndex: Int) {
        var ancestor = superview
        while let view = ancestor {
            if let host = view as? AgentSessionHostView, let url = link as? URL,
               host.onOpenWebLink?(url) == true { return }
            ancestor = view.superview
        }
        super.clicked(onLink: link, at: charIndex)
    }

    var onFocusClick: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?
    var onOpenFileLink: ((MarkdownFileLink) -> Void)?
    var workingDirectory: String?

    private var hoverTrackingArea: NSTrackingArea?
    private(set) var hoveredFileLinkRange: NSRange?
    private(set) var hoveredFileLink: MarkdownFileLink?

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    convenience init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configure() {
        isEditable = false
        isSelectable = true
        drawsBackground = false
        backgroundColor = .clear
        isRichText = true
        importsGraphics = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        applyMarkdownColorScheme(.current)
    }

    func applyMarkdownColorScheme(_ scheme: MarkdownColorScheme) {
        linkTextAttributes = [
            .foregroundColor: scheme.link,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
    }

    func setAttributedContent(_ attributed: NSAttributedString) {
        clearFileLinkHover()
        textStorage?.setAttributedString(attributed)
        window?.invalidateCursorRects(for: self)
    }

    func clearFileLinkHover() {
        guard let oldRange = hoveredFileLinkRange else { return }
        let oldRects = chipHighlightRects(for: oldRange)
        hoveredFileLinkRange = nil
        hoveredFileLink = nil
        for rect in oldRects {
            setNeedsDisplay(rect.insetBy(dx: -2, dy: -2))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let storage = textStorage, storage.length > 0 else { return }
        let full = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.santtyFileLink, in: full, options: []) { value, range, _ in
            guard value is MarkdownFileLink else { return }
            for rect in chipHighlightRects(for: range) where rect.width > 0 && rect.height > 0 {
                addCursorRect(rect, cursor: .pointingHand)
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        updateFileLinkHover(at: point)
        if hoveredFileLinkRange != nil {
            NSCursor.pointingHand.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearFileLinkHover()
        super.mouseExited(with: event)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawThematicBreaks(in: rect)
        drawHoveredFileLinkChip(in: rect)
    }

    private func drawThematicBreaks(in rect: NSRect) {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else {
            return
        }
        layoutManager.ensureLayout(for: textContainer)
        let origin = textContainerOrigin
        let containerWidth = max(0, textContainer.size.width > 0 ? textContainer.size.width : bounds.width - origin.x)
        guard containerWidth > 0 else { return }

        let full = NSRange(location: 0, length: storage.length)
        var savedState = false
        storage.enumerateAttribute(.santtyThematicBreak, in: full, options: []) { value, range, _ in
            guard let color = value as? NSColor, range.length > 0 else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let leadingIndent = max(0, style?.firstLineHeadIndent ?? 0)
            let ruleWidth = max(0, containerWidth - leadingIndent)
            guard ruleWidth > 0 else { return }
            let ruleRect = NSRect(
                x: origin.x + leadingIndent,
                y: floor(origin.y + lineRect.midY),
                width: ruleWidth,
                height: 1
            )
            guard ruleRect.intersects(rect) else { return }
            if !savedState {
                NSGraphicsContext.saveGraphicsState()
                savedState = true
            }
            color.setFill()
            NSBezierPath.fill(ruleRect)
        }
        if savedState {
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawHoveredFileLinkChip(in rect: NSRect) {
        guard let hoveredRange = hoveredFileLinkRange,
              let storage = textStorage,
              NSMaxRange(hoveredRange) <= storage.length else {
            return
        }
        let chipRects = chipHighlightRects(for: hoveredRange)
        guard !chipRects.isEmpty else { return }

        NSGraphicsContext.saveGraphicsState()
        let fillColor = NSColor.white.withAlphaComponent(0.11)
        let strokeColor = NSColor.white.withAlphaComponent(0.14)
        for chipRect in chipRects where chipRect.intersects(rect) {
            let path = NSBezierPath(roundedRect: chipRect, xRadius: 5.5, yRadius: 5.5)
            fillColor.setFill()
            path.fill()
            path.lineWidth = 0.75
            strokeColor.setStroke()
            path.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    func updateFileLinkHover(at viewPoint: NSPoint) {
        let hit = fileLink(at: viewPoint)
        guard hoveredFileLinkRange != hit?.1 || hoveredFileLink != hit?.0 else { return }
        if let oldRange = hoveredFileLinkRange {
            for rect in chipHighlightRects(for: oldRange) {
                setNeedsDisplay(rect.insetBy(dx: -2, dy: -2))
            }
        }
        hoveredFileLink = hit?.0
        hoveredFileLinkRange = hit?.1
        if let newRange = hoveredFileLinkRange {
            for rect in chipHighlightRects(for: newRange) {
                setNeedsDisplay(rect.insetBy(dx: -2, dy: -2))
            }
        }
    }

    func fileLink(at viewPoint: NSPoint) -> (MarkdownFileLink, NSRange)? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else {
            return nil
        }
        layoutManager.ensureLayout(for: textContainer)
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)
        var fraction: CGFloat = 0
        let charIndex = layoutManager.characterIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        guard charIndex < storage.length else { return nil }
        var effectiveRange = NSRange(location: 0, length: 0)
        let fullRange = NSRange(location: 0, length: storage.length)
        guard let link = storage.attribute(
            .santtyFileLink,
            at: charIndex,
            longestEffectiveRange: &effectiveRange,
            in: fullRange
        ) as? MarkdownFileLink else {
            return nil
        }
        let chipRects = chipHighlightRects(for: effectiveRange)
        guard chipRects.contains(where: { $0.contains(viewPoint) }) else {
            return nil
        }
        return (link, effectiveRange)
    }

    func chipHighlightRects(for characterRange: NSRange) -> [NSRect] {
        guard let layoutManager, let textContainer, let storage = textStorage,
              characterRange.location != NSNotFound,
              characterRange.length > 0,
              NSMaxRange(characterRange) <= storage.length else {
            return []
        }
        layoutManager.ensureLayout(for: textContainer)
        let fullGlyphRange = layoutManager.glyphRange(forCharacterRange: characterRange, actualCharacterRange: nil)
        guard fullGlyphRange.length > 0 else { return [] }

        let chipFont = (storage.attribute(.font, at: characterRange.location, effectiveRange: nil) as? NSFont)
            ?? NSFont.systemFont(ofSize: 13, weight: .medium)
        let origin = textContainerOrigin
        var rects: [NSRect] = []

        layoutManager.enumerateLineFragments(forGlyphRange: fullGlyphRange) { lineRect, _, _, lineGlyphRange, _ in
            let intersection = NSIntersectionRange(lineGlyphRange, fullGlyphRange)
            guard intersection.length > 0 else { return }
            let glyphRect = layoutManager.boundingRect(forGlyphRange: intersection, in: textContainer)
            guard glyphRect.width > 0 else { return }

            // `location(forGlyphAt:)` on an `NSTextAttachment` glyph returns the bottom of the
            // attachment bounds (`textBaseline - attachment.bounds.origin.y`), not the text baseline.
            // Resolve the baseline from the first non-attachment glyph in this segment instead.
            let baselineOffsetInLine: CGFloat
            if let textGlyphIdx = (intersection.location..<NSMaxRange(intersection)).first(where: { glyphIdx in
                let charIdx = layoutManager.characterIndexForGlyph(at: glyphIdx)
                return charIdx < storage.length && storage.attribute(.attachment, at: charIdx, effectiveRange: nil) == nil
            }) {
                baselineOffsetInLine = layoutManager.location(forGlyphAt: textGlyphIdx).y
            } else {
                baselineOffsetInLine = lineRect.height - layoutManager.typesetter.baselineOffset(in: layoutManager, glyphIndex: intersection.location)
            }
            let baselineY = origin.y + lineRect.minY + baselineOffsetInLine
            let topAbove = MarkdownFileLinkChipMetrics.topAboveBaseline(for: chipFont)
            let bottomBelow = MarkdownFileLinkChipMetrics.bottomBelowBaseline(for: chipFont)
            let topY = max(0.5, baselineY - topAbove)
            let maxBottom = self.bounds.height > 0 ? self.bounds.height - 0.5 : .greatestFiniteMagnitude
            let bottomY = min(maxBottom, baselineY + bottomBelow)

            let startsAtChipStart = intersection.location == fullGlyphRange.location
            let endsAtChipEnd = NSMaxRange(intersection) == NSMaxRange(fullGlyphRange)
            let leftAdjust: CGFloat = startsAtChipStart ? MarkdownFileLinkChipMetrics.borderClearance : -3.0
            let rightAdjust: CGFloat = endsAtChipEnd ? -MarkdownFileLinkChipMetrics.borderClearance : 3.0

            let leftX = max(0.5, origin.x + glyphRect.minX + leftAdjust)
            let maxRight = self.bounds.width > 0 ? self.bounds.width - 0.5 : .greatestFiniteMagnitude
            let rightX = min(maxRight, origin.x + glyphRect.maxX + rightAdjust)
            let width = max(0, rightX - leftX)
            let height = max(0, bottomY - topY)
            if width > 0, height > 0 {
                rects.append(NSRect(x: leftX, y: topY, width: width, height: height))
            }
        }
        return rects
    }

    private func openFileLink(_ link: MarkdownFileLink) {
        if let onOpenFileLink {
            onOpenFileLink(link)
            return
        }
        if let url = link.resolvedFileURL(relativeTo: workingDirectory) {
            NSWorkspace.shared.open(url)
        }
    }

    override func mouseDown(with event: NSEvent) {
        onFocusClick?()
        // Reclaim first responder before tracking: click 1 of a double/triple-click
        // returned focus to the composer on mouseUp (and AppKit only assigns first
        // responder on clickCount == 1), and focusing an unfocused pane routes focus
        // to the composer before super.mouseDown tracks a drag.
        if let window, window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        let downPoint = convert(event.locationInWindow, from: nil)
        let clickedFileLink = fileLink(at: downPoint)?.0
        super.mouseDown(with: event)
        if selectedRange().length == 0 {
            if let clickedFileLink {
                let upPoint = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? downPoint
                if fileLink(at: upPoint)?.0 == clickedFileLink {
                    openFileLink(clickedFileLink)
                    return
                }
            }
            onReturnFocusToComposer?()
        } else if let window, window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
    }

    override func copy(_ sender: Any?) {
        super.copy(sender)
        setSelectedRange(NSRange(location: 0, length: 0))
        onReturnFocusToComposer?()
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])
        if mods.isEmpty, event.charactersIgnoringModifiers == "i" {
            setSelectedRange(NSRange(location: 0, length: 0))
            onReturnFocusToComposer?()
            return
        }
        super.keyDown(with: event)
    }

    static func measureSize(for attributed: NSAttributedString, maxWidth: CGFloat) -> NSSize {
        guard maxWidth > 4, attributed.length > 0 else { return NSSize(width: 40, height: 18) }
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: maxWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        // Indented paragraphs can start away from the text container's origin.
        return NSSize(width: ceil(min(maxWidth, used.maxX)), height: ceil(used.maxY))
    }

    static func measureHeight(for attributed: NSAttributedString, width: CGFloat) -> CGFloat {
        measureSize(for: attributed, maxWidth: width).height
    }
}

// MARK: - Timeline and Preview Image Thumbnails

@MainActor
final class AgentImageThumbnailTile: NSView {
    private let imageLayerView = NSView()
    private let fallbackIconView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var hasThumbnail = false
    private let captionLabel = NSTextField(labelWithString: "")
    private nonisolated static let captionHeight: CGFloat = 24
    var isSelected = false { didSet { updateAppearance() } }

    var onTap: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        imageLayerView.wantsLayer = true
        imageLayerView.layer?.contentsGravity = .resizeAspectFill
        imageLayerView.layer?.masksToBounds = true
        addSubview(imageLayerView)

        fallbackIconView.unregisterDraggedTypes()
        fallbackIconView.image = NSImage(systemSymbolName: "photo", accessibilityDescription: "Attached image")?
            .withSymbolConfiguration(.init(pointSize: 20, weight: .regular))
        fallbackIconView.contentTintColor = NSColor.white.withAlphaComponent(0.42)
        fallbackIconView.imageScaling = .scaleProportionallyDown
        fallbackIconView.isHidden = true
        addSubview(fallbackIconView)

        captionLabel.alignment = .center
        captionLabel.font = .systemFont(ofSize: 12, weight: .medium)
        captionLabel.lineBreakMode = .byTruncatingMiddle
        captionLabel.isHidden = true
        addSubview(captionLabel)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    nonisolated static func heightWithCaption(width: CGFloat) -> CGFloat {
        floor(width * 0.625) + captionHeight
    }

    func configure(imagePath: String, caption: String? = nil) {
        captionLabel.stringValue = caption ?? ""
        captionLabel.isHidden = caption == nil
        imageLayerView.layer?.contentsGravity = caption == nil ? .resizeAspectFill : .resizeAspect
        let filename = (imagePath as NSString).lastPathComponent
        toolTip = filename.isEmpty ? imagePath : filename
        setAccessibilityLabel(caption ?? toolTip)

        if let cgImage = AgentImageThumbnailCache.shared.thumbnail(for: imagePath, maxPixelSize: caption == nil ? 320 : 480) {
            hasThumbnail = true
            imageLayerView.isHidden = false
            imageLayerView.layer?.contents = cgImage
            fallbackIconView.isHidden = true
        } else {
            hasThumbnail = false
            imageLayerView.isHidden = true
            imageLayerView.layer?.contents = nil
            fallbackIconView.isHidden = false
        }
        updateAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let captionHeight = captionLabel.isHidden ? 0 : Self.captionHeight
        let height = max(0, bounds.height - captionHeight)
        imageLayerView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
        captionLabel.frame = NSRect(x: 6, y: height + 3, width: max(0, bounds.width - 12), height: 17)
        let iconSize: CGFloat = min(28, floor(min(bounds.width, bounds.height) * 0.42))
        fallbackIconView.frame = NSRect(
            x: floor((bounds.width - iconSize) / 2),
            y: floor((height - iconSize) / 2),
            width: iconSize,
            height: iconSize
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func accessibilityPerformPress() -> Bool {
        onTap?()
        return onTap != nil
    }

    override func mouseDown(with event: NSEvent) {
        onTap?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(hasThumbnail ? 0.04 : 0.07).cgColor
            layer?.borderWidth = isSelected ? 2 : 1
            layer?.borderColor = isSelected ? NSColor.controlAccentColor.cgColor
                : NSColor.white.withAlphaComponent(isHovered ? 0.34 : 0.14).cgColor
        }
    }
}

@MainActor
final class AgentOutputImagesCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentOutputImages")
    private var tiles: [AgentImageThumbnailTile] = []
    private var typography = AgentPaneTypography.default
    private var indentLevel = 0
    var onPreview: ((String) -> Void)?
    override var isFlipped: Bool { true }

    func configure(images: [AgentOutputImage], typography: AgentPaneTypography, indentLevel: Int) {
        self.typography = typography
        self.indentLevel = indentLevel
        while tiles.count > images.count { tiles.removeLast().removeFromSuperview() }
        for (index, image) in images.enumerated() {
            if tiles.count == index {
                let tile = AgentImageThumbnailTile()
                addSubview(tile)
                tiles.append(tile)
            }
            tiles[index].configure(imagePath: image.path, caption: image.caption)
            tiles[index].onTap = { [weak self] in self?.onPreview?(image.path) }
        }
        needsLayout = true
    }

    private struct Grid {
        let x: CGFloat
        let columns: Int
        let width: CGFloat
        let height: CGFloat
        let gap: CGFloat = 8

        init(count: Int, width: CGFloat, typography: AgentPaneTypography, indentLevel: Int) {
            let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
            x = col.x
            columns = max(1, min(count, Int((col.width + gap) / (144 + gap))))
            self.width = min(240, floor((col.width + gap) / CGFloat(columns)) - gap)
            height = AgentImageThumbnailTile.heightWithCaption(width: self.width)
        }
    }

    static func requiredHeight(count: Int, width: CGFloat, typography: AgentPaneTypography, indentLevel: Int) -> CGFloat {
        let grid = Grid(count: count, width: width, typography: typography, indentLevel: indentLevel)
        let rows = (count + grid.columns - 1) / grid.columns
        return CGFloat(rows) * (grid.height + grid.gap) + grid.gap
    }

    override func layout() {
        super.layout()
        let grid = Grid(count: tiles.count, width: bounds.width, typography: typography, indentLevel: indentLevel)
        for (index, tile) in tiles.enumerated() {
            tile.frame = NSRect(
                x: grid.x + CGFloat(index % grid.columns) * (grid.width + grid.gap),
                y: grid.gap + CGFloat(index / grid.columns) * (grid.height + grid.gap),
                width: grid.width, height: grid.height
            )
        }
    }
}

// MARK: - User Message Cell (Optional Image Thumbnails Above Right-Aligned Dark Pill + Hover Footer)

@MainActor
private final class TimelineActionButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isPointerHovered = false
    var isFork = false
    private var isShowingCopied = false
    private var iconPointSize: CGFloat = 12

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        isBordered = false
        refusesFirstResponder = true
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        title = ""
        toolTip = "Copy"
        setAccessibilityLabel("Copy message")
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyTypography(_ typography: AgentPaneTypography) {
        let nextSize = max(11, floor(typography.chromeScaled(12)))
        if abs(iconPointSize - nextSize) > 0.1 {
            iconPointSize = nextSize
        }
        refreshAppearance()
    }

    func setCopied(_ copied: Bool) {
        guard isShowingCopied != copied else { return }
        isShowingCopied = copied
        toolTip = copied ? "Copied" : "Copy"
        setAccessibilityLabel(copied ? "Copied message" : "Copy message")
        refreshAppearance()
    }

    func resetHoverState() {
        isPointerHovered = false
        refreshAppearance()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        if let area = event.trackingArea, area !== trackingArea { return }
        isPointerHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        if let area = event.trackingArea, area !== trackingArea { return }
        isPointerHovered = false
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        let symbolName = isFork ? "arrow.triangle.branch" : (isShowingCopied ? "checkmark" : "square.on.square")
        let weight: NSFont.Weight = isShowingCopied ? .medium : .regular
        let config = NSImage.SymbolConfiguration(pointSize: iconPointSize, weight: weight)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(config)

        if isShowingCopied {
            contentTintColor = NSColor.systemGreen.withAlphaComponent(0.92)
        } else if isPointerHovered {
            contentTintColor = SanttyColors.textPrimary
        } else {
            contentTintColor = SanttyColors.textSecondary
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isPointerHovered
                ? NSColor.white.withAlphaComponent(0.10)
                : NSColor.clear).cgColor
        }
    }
}

@MainActor
final class AgentUserMessageCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentUserMessageCell")

    private var thumbnailTiles: [AgentImageThumbnailTile] = []
    private let bubbleView = FlippedContainerView()
    private let textView = SelectableDisplayTextView()
    private let footerView = FlippedContainerView()
    private let timestampLabel = NSTextField(labelWithString: "")
    private let copyButton = TimelineActionButton()
    private var currentText = ""
    private var currentImagePaths: [String] = []
    private var currentTimestamp: Date?
    private var typography: AgentPaneTypography = .default
    private var hoverTrackingArea: NSTrackingArea?
    private var lastHoverTrackingRect: NSRect = .zero
    private var isHovered = false
    private var isShowingCopiedFeedback = false
    private var copiedResetWorkItem: DispatchWorkItem?

    var onFocusClick: (() -> Void)? { didSet { textView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { textView.onReturnFocusToComposer = onReturnFocusToComposer } }
    var onOpenFileLink: ((MarkdownFileLink) -> Void)? { didSet { textView.onOpenFileLink = onOpenFileLink } }
    var onPreviewImage: (([String], Int) -> Void)?

    var footerAlphaValue: CGFloat { footerView.alphaValue }
    var isFooterHovered: Bool { isHovered }
    var isShowingCopiedFeedbackForTesting: Bool { isShowingCopiedFeedback }
    var timestampDisplayText: String { timestampLabel.stringValue }
    var footerFrame: NSRect { footerView.frame }
    var copyButtonFrameInCell: NSRect { convert(copyButton.bounds, from: copyButton) }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        bubbleView.wantsLayer = true
        bubbleView.layer?.cornerRadius = 16
        addSubview(bubbleView)
        bubbleView.addSubview(textView)

        footerView.wantsLayer = true
        footerView.alphaValue = 0
        addSubview(footerView)

        timestampLabel.font = typography.monospacedDigitFont(ofSize: typography.chromeScaled(11), weight: .regular)
        timestampLabel.textColor = SanttyColors.textSecondary
        timestampLabel.lineBreakMode = .byClipping
        timestampLabel.isSelectable = false
        footerView.addSubview(timestampLabel)

        copyButton.target = self
        copyButton.action = #selector(copyMessage)
        footerView.addSubview(copyButton)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        copiedResetWorkItem?.cancel()
        copiedResetWorkItem = nil
        isShowingCopiedFeedback = false
        isHovered = false
        currentTimestamp = nil
        lastHoverTrackingRect = .zero
        copyButton.setCopied(false)
        copyButton.resetHoverState()
        updateFooterVisibility(animated: false)
    }

    func configure(
        text: String,
        imagePaths: [String] = [],
        timestamp: Date? = nil,
        typography: AgentPaneTypography = .default,
        workingDirectory: String? = nil
    ) {
        let contentChanged = currentText != text
            || currentImagePaths != imagePaths
            || currentTimestamp != timestamp
        currentText = text
        currentImagePaths = imagePaths
        currentTimestamp = timestamp
        self.typography = typography

        syncThumbnailTiles()

        let hasText = !text.isEmpty
        bubbleView.isHidden = !hasText
        textView.workingDirectory = workingDirectory
        if hasText {
            textView.applyMarkdownColorScheme(.current)
            textView.setAttributedContent(Self.attributedText(text, typography: typography))
        }

        timestampLabel.font = typography.monospacedDigitFont(ofSize: typography.chromeScaled(11), weight: .regular)
        if let timestamp {
            timestampLabel.stringValue = Self.formattedTimestamp(for: timestamp)
            timestampLabel.toolTip = Self.fullTimestampFormatter.string(from: timestamp)
            timestampLabel.isHidden = false
        } else {
            timestampLabel.stringValue = ""
            timestampLabel.toolTip = nil
            timestampLabel.isHidden = true
        }
        copyButton.applyTypography(typography)

        if contentChanged {
            copiedResetWorkItem?.cancel()
            copiedResetWorkItem = nil
            isShowingCopiedFeedback = false
            copyButton.setCopied(false)
            updateFooterVisibility(animated: false)
        }

        updateColors()
        needsLayout = true
    }

    static func copyablePayload(text: String, imagePaths: [String]) -> String {
        let imageMentions = imagePaths
            .filter { !$0.isEmpty }
            .map { path -> String in
                path.contains(where: \.isWhitespace) ? "@\"\(path)\"" : "@\(path)"
            }
            .joined(separator: " ")
        if imageMentions.isEmpty {
            return text
        }
        if text.isEmpty {
            return imageMentions
        }
        return "\(imageMentions)\n\(text)"
    }

    @objc func copyMessage() {
        onFocusClick?()
        let payload = Self.copyablePayload(text: currentText, imagePaths: currentImagePaths)
        guard !payload.isEmpty else {
            onReturnFocusToComposer?()
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)

        isShowingCopiedFeedback = true
        copyButton.setCopied(true)
        updateFooterVisibility(animated: true)
        onReturnFocusToComposer?()

        copiedResetWorkItem?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isShowingCopiedFeedback = false
            self.copyButton.setCopied(false)
            self.updateFooterVisibility(animated: true)
        }
        copiedResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: reset)
    }

    func setHoveredForTesting(_ hovered: Bool, animated: Bool = false) {
        setHovered(hovered, animated: animated)
    }

    func triggerCopyForTesting() {
        copyMessage()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installHoverTrackingArea(force: true)
    }

    override func mouseEntered(with event: NSEvent) {
        if let area = event.trackingArea, area !== hoverTrackingArea {
            super.mouseEntered(with: event)
            return
        }
        setHovered(true, animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        if let area = event.trackingArea, area !== hoverTrackingArea {
            super.mouseExited(with: event)
            return
        }
        setHovered(false, animated: true)
    }

    private func setHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateFooterVisibility(animated: animated)
    }

    private func updateFooterVisibility(animated: Bool) {
        let targetAlpha: CGFloat = (isHovered || isShowingCopiedFeedback) ? 1 : 0
        let shouldAnimate = animated
            && window != nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = targetAlpha > 0.5 ? 0.15 : 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                footerView.animator().alphaValue = targetAlpha
            }
        } else {
            footerView.alphaValue = targetAlpha
        }
    }

    private func installHoverTrackingArea(force: Bool) {
        var hoverRect = footerView.frame
        if !bubbleView.isHidden, bubbleView.frame.width > 0, bubbleView.frame.height > 0 {
            hoverRect = hoverRect.isEmpty ? bubbleView.frame : hoverRect.union(bubbleView.frame)
        }
        for tile in thumbnailTiles where !tile.isHidden && tile.frame.width > 0 && tile.frame.height > 0 {
            hoverRect = hoverRect.isEmpty ? tile.frame : hoverRect.union(tile.frame)
        }
        if hoverRect.isEmpty {
            hoverRect = bounds
        }

        if !force, hoverTrackingArea != nil, hoverRect == lastHoverTrackingRect {
            return
        }

        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        lastHoverTrackingRect = hoverRect

        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInActiveApp]
        if let window, window.isVisible {
            let localPoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if hoverRect.contains(localPoint), visibleRect.contains(localPoint) {
                options.insert(.assumeInside)
            }
        }
        let area = NSTrackingArea(
            rect: hoverRect,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func syncThumbnailTiles() {
        while thumbnailTiles.count < currentImagePaths.count {
            let tile = AgentImageThumbnailTile()
            addSubview(tile)
            thumbnailTiles.append(tile)
        }
        while thumbnailTiles.count > currentImagePaths.count {
            let removed = thumbnailTiles.removeLast()
            removed.removeFromSuperview()
        }

        let paths = currentImagePaths
        for (idx, path) in paths.enumerated() {
            thumbnailTiles[idx].configure(imagePath: path)
            thumbnailTiles[idx].onTap = { [weak self] in
                self?.onFocusClick?()
                self?.onPreviewImage?(paths, idx)
            }
        }
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography)
        let maxBubbleW = max(80, floor(col.width * 0.78))
        let rightEdge = col.x + col.width
        var cursorY: CGFloat = Self.topPadding

        if !currentImagePaths.isEmpty {
            let thumbSize = Self.thumbnailSize(for: typography)
            let gap = Self.thumbnailGap
            let perRow = max(1, Int(floor((maxBubbleW + gap) / (thumbSize + gap))))
            let totalCount = currentImagePaths.count
            var index = 0
            while index < totalCount {
                let rowCount = min(perRow, totalCount - index)
                let rowWidth = CGFloat(rowCount) * thumbSize + CGFloat(rowCount - 1) * gap
                var x = rightEdge - rowWidth
                for offset in 0..<rowCount {
                    thumbnailTiles[index + offset].frame = NSRect(x: x, y: cursorY, width: thumbSize, height: thumbSize)
                    x += thumbSize + gap
                }
                index += rowCount
                cursorY += thumbSize
                if index < totalCount {
                    cursorY += gap
                }
            }
            if !currentText.isEmpty {
                cursorY += Self.thumbnailsToBubbleSpacing
            }
        }

        if !currentText.isEmpty {
            let hPad: CGFloat = 15
            let vPad: CGFloat = 9
            let measured = SelectableDisplayTextView.measureSize(
                for: textView.attributedString(),
                maxWidth: max(40, maxBubbleW - hPad * 2)
            )
            let bubbleW = min(maxBubbleW, max(44, measured.width + hPad * 2))
            let bubbleH = max(ceil(typography.userMessageFontSize + 18), measured.height + vPad * 2)
            let bubbleX = rightEdge - bubbleW

            bubbleView.frame = NSRect(x: bubbleX, y: cursorY, width: bubbleW, height: bubbleH)
            textView.frame = NSRect(x: hPad, y: vPad, width: max(12, bubbleW - hPad * 2), height: max(12, bubbleH - vPad * 2))
            textView.textContainer?.containerSize = NSSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
            cursorY += bubbleH
        }

        cursorY += Self.footerTopSpacing
        let footerH = Self.footerHeight(for: typography)
        let buttonSize = footerH
        let itemGap: CGFloat = 6
        let hasTimestamp = !timestampLabel.isHidden && !timestampLabel.stringValue.isEmpty
        let timeSize = hasTimestamp ? timestampLabel.attributedStringValue.size() : .zero
        let timeW = hasTimestamp ? ceil(timeSize.width) : 0
        let timeH = hasTimestamp ? ceil(timeSize.height) : 0
        let footerW = (hasTimestamp ? (timeW + itemGap) : 0) + buttonSize
        let footerX = max(col.x, rightEdge - footerW - 4)

        footerView.frame = NSRect(x: footerX, y: cursorY, width: footerW, height: footerH)
        if hasTimestamp {
            timestampLabel.frame = NSRect(
                x: 0,
                y: floor((footerH - timeH) / 2),
                width: timeW,
                height: timeH
            )
            copyButton.frame = NSRect(x: timeW + itemGap, y: 0, width: buttonSize, height: footerH)
        } else {
            timestampLabel.frame = .zero
            copyButton.frame = NSRect(x: 0, y: 0, width: buttonSize, height: footerH)
        }

        installHoverTrackingArea(force: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        timestampLabel.textColor = SanttyColors.textSecondary
        copyButton.refreshAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bubbleView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            bubbleView.layer?.borderWidth = 1
            bubbleView.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        }
    }

    private static let topPadding: CGFloat = 8
    private static let footerTopSpacing: CGFloat = 4
    private static let bottomPadding: CGFloat = 2
    private static let thumbnailGap: CGFloat = 8
    private static let thumbnailsToBubbleSpacing: CGFloat = 8

    private static let todayTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private static let sameYearFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMdjm")
        return formatter
    }()

    private static let otherYearFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let fullTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()

    static func fullTimestampString(for date: Date) -> String {
        fullTimestampFormatter.string(from: date)
    }

    static func formattedTimestamp(
        for date: Date,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        if calendar.isDate(date, inSameDayAs: referenceDate) {
            return todayTimeFormatter.string(from: date)
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: referenceDate) {
            return sameYearFormatter.string(from: date)
        }
        return otherYearFormatter.string(from: date)
    }

    static func footerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(20, ceil(20 * typography.chromeScale))
    }

    static func thumbnailSize(for typography: AgentPaneTypography) -> CGFloat {
        ceil(76 * max(0.85, min(1.35, typography.scale)))
    }

    static func attributedText(_ text: String, typography: AgentPaneTypography = .default) -> NSAttributedString {
        MarkdownAttributedRenderer.shared.renderProse(
            text,
            baseFontSize: typography.userMessageFontSize,
            bodyFontFamily: typography.bodyFontFamily,
            codeFontFamily: typography.codeFontFamily,
            isUserMessage: true
        )
    }

    static func requiredHeight(
        text: String,
        imagePaths: [String] = [],
        width: CGFloat,
        typography: AgentPaneTypography = .default
    ) -> CGFloat {
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography)
        let maxBubbleW = max(80, floor(col.width * 0.78))
        let footerH = footerHeight(for: typography)

        var total: CGFloat = topPadding + footerTopSpacing + footerH + bottomPadding

        if !imagePaths.isEmpty {
            let thumbSize = thumbnailSize(for: typography)
            let perRow = max(1, Int(floor((maxBubbleW + thumbnailGap) / (thumbSize + thumbnailGap))))
            let rowCount = (imagePaths.count + perRow - 1) / perRow
            total += CGFloat(rowCount) * thumbSize + CGFloat(max(0, rowCount - 1)) * thumbnailGap
            if !text.isEmpty {
                total += thumbnailsToBubbleSpacing
            }
        }

        if !text.isEmpty {
            let textHeight = SelectableDisplayTextView.measureHeight(
                for: attributedText(text, typography: typography),
                width: max(40, maxBubbleW - 30)
            )
            let bubbleH = max(ceil(typography.userMessageFontSize + 18), textHeight + 18)
            total += bubbleH
        }

        return max(ceil(typography.userMessageFontSize + 24) + footerTopSpacing + footerH, total)
    }
}

// MARK: - Assistant Turn Footer Cell (Hover-Revealed Left-Aligned Copy + Timestamp)

@MainActor
final class AgentTurnFooterCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentTurnFooterCell")

    private let footerView = FlippedContainerView()
    private let copyButton = TimelineActionButton()
    private let forkButton = TimelineActionButton()
    var onFork: ((String) -> Void)?
    var isForking = false {
        didSet { forkButton.isEnabled = !isForking }
    }

    private let timestampLabel = NSTextField(labelWithString: "")
    private var currentTurnID = ""
    private var currentCopyText = ""
    private var currentTimestamp: Date?
    private var typography: AgentPaneTypography = .default
    private var isHovered = false
    private var isShowingCopiedFeedback = false
    private var copiedResetWorkItem: DispatchWorkItem?

    var onFocusClick: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?

    var footerAlphaValue: CGFloat { footerView.alphaValue }
    var isTurnHovered: Bool { isHovered }
    var isShowingCopiedFeedbackForTesting: Bool { isShowingCopiedFeedback }
    var timestampDisplayText: String { timestampLabel.stringValue }
    var copyTextForTesting: String { currentCopyText }
    var footerFrame: NSRect { footerView.frame }
    var copyButtonFrameInCell: NSRect { convert(copyButton.bounds, from: copyButton) }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        footerView.wantsLayer = true
        footerView.alphaValue = 0
        addSubview(footerView)

        copyButton.target = self
        copyButton.action = #selector(copyReply)
        footerView.addSubview(copyButton)

        forkButton.isFork = true
        forkButton.toolTip = "Fork from this response"
        forkButton.setAccessibilityLabel("Fork from this response")
        forkButton.target = self
        forkButton.action = #selector(forkReply)
        footerView.addSubview(forkButton)

        timestampLabel.font = typography.monospacedDigitFont(ofSize: typography.chromeScaled(11), weight: .regular)
        timestampLabel.textColor = SanttyColors.textSecondary
        timestampLabel.lineBreakMode = .byClipping
        timestampLabel.isSelectable = false
        footerView.addSubview(timestampLabel)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        copiedResetWorkItem?.cancel()
        copiedResetWorkItem = nil
        isShowingCopiedFeedback = false
        isHovered = false
        currentTurnID = ""
        currentCopyText = ""
        currentTimestamp = nil
        copyButton.setCopied(false)
        copyButton.resetHoverState()
        forkButton.resetHoverState()
        onFork = nil
        updateFooterVisibility(animated: false)
    }

    func configure(
        turnID: String,
        copyText: String,
        timestamp: Date,
        isHovered: Bool,
        typography: AgentPaneTypography = .default
    ) {
        let contentChanged = currentTurnID != turnID || currentCopyText != copyText
        currentTurnID = turnID
        currentCopyText = copyText
        currentTimestamp = timestamp
        self.typography = typography
        self.isHovered = isHovered

        timestampLabel.font = typography.monospacedDigitFont(ofSize: typography.chromeScaled(11), weight: .regular)
        timestampLabel.stringValue = AgentUserMessageCellView.formattedTimestamp(for: timestamp)
        timestampLabel.toolTip = AgentUserMessageCellView.fullTimestampString(for: timestamp)
        copyButton.applyTypography(typography)
        copyButton.isHidden = copyText.isEmpty
        forkButton.applyTypography(typography)
        forkButton.isHidden = onFork == nil

        if contentChanged {
            copiedResetWorkItem?.cancel()
            copiedResetWorkItem = nil
            isShowingCopiedFeedback = false
            copyButton.setCopied(false)
        }

        updateColors()
        updateFooterVisibility(animated: false)
        needsLayout = true
    }

    func setTurnHovered(_ hovered: Bool, animated: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateFooterVisibility(animated: animated)
    }

    @objc func forkReply() {
        guard !isForking, !currentTurnID.isEmpty else { return }
        onFocusClick?()
        onFork?(currentTurnID)
    }

    @objc func copyReply() {
        onFocusClick?()
        guard !currentCopyText.isEmpty else {
            onReturnFocusToComposer?()
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(currentCopyText, forType: .string)

        isShowingCopiedFeedback = true
        copyButton.setCopied(true)
        updateFooterVisibility(animated: true)
        onReturnFocusToComposer?()

        copiedResetWorkItem?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isShowingCopiedFeedback = false
            self.copyButton.setCopied(false)
            self.updateFooterVisibility(animated: true)
        }
        copiedResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: reset)
    }

    func triggerCopyForTesting() {
        copyReply()
    }

    private func updateFooterVisibility(animated: Bool) {
        let targetAlpha: CGFloat = (isHovered || isShowingCopiedFeedback) ? 1 : 0
        let shouldAnimate = animated
            && window != nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = targetAlpha > 0.5 ? 0.15 : 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                footerView.animator().alphaValue = targetAlpha
            }
        } else {
            footerView.alphaValue = targetAlpha
        }
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography)
        let footerH = Self.footerHeight(for: typography)
        let buttonSize = footerH
        let itemGap: CGFloat = 8
        var x: CGFloat = 0
        for button in [copyButton, forkButton] where !button.isHidden {
            button.frame = NSRect(x: x, y: 0, width: buttonSize, height: footerH)
            x += buttonSize + itemGap
        }
        let timeSize = timestampLabel.attributedStringValue.size()
        let timeH = ceil(timeSize.height)
        timestampLabel.frame = NSRect(x: x, y: floor((footerH - timeH) / 2), width: ceil(timeSize.width), height: timeH)
        footerView.frame = NSRect(x: col.x, y: Self.topPadding, width: timestampLabel.frame.maxX, height: footerH)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        timestampLabel.textColor = SanttyColors.textSecondary
        copyButton.refreshAppearance()
    }

    private static let topPadding: CGFloat = 2
    private static let bottomPadding: CGFloat = 6

    static func footerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(20, ceil(20 * typography.chromeScale))
    }

    static func requiredHeight(typography: AgentPaneTypography = .default) -> CGFloat {
        topPadding + footerHeight(for: typography) + bottomPadding
    }
}

// MARK: - Markdown Prose Cell

@MainActor
final class AgentMarkdownCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentMarkdownCell")

    private let textView = SelectableDisplayTextView()
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0
    var onFocusClick: (() -> Void)? { didSet { textView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { textView.onReturnFocusToComposer = onReturnFocusToComposer } }
    var onOpenFileLink: ((MarkdownFileLink) -> Void)? { didSet { textView.onOpenFileLink = onOpenFileLink } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        textView.clearFileLinkHover()
    }

    func configure(
        source: String,
        isFinal: Bool,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0,
        workingDirectory: String? = nil
    ) {
        self.typography = typography
        self.indentLevel = indentLevel
        textView.workingDirectory = workingDirectory
        let scheme = MarkdownColorScheme.current
        textView.applyMarkdownColorScheme(scheme)
        let attributed = MarkdownAttributedRenderer.shared.renderProse(
            source,
            baseFontSize: typography.markdownBaseFontSize,
            bodyFontFamily: typography.bodyFontFamily,
            codeFontFamily: typography.codeFontFamily,
            scheme: scheme,
            cacheable: isFinal
        )
        textView.setAttributedContent(attributed)
        needsLayout = true
    }

    private static func verticalPadding(for typography: AgentPaneTypography) -> (top: CGFloat, bottom: CGFloat) {
        let top = max(5, (7 * typography.scale).rounded())
        let bottom = max(6, (8 * typography.scale).rounded())
        return (top, bottom)
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let pad = Self.verticalPadding(for: typography)
        textView.frame = NSRect(
            x: col.x,
            y: pad.top,
            width: col.width,
            height: max(12, bounds.height - pad.top - pad.bottom + 1)
        )
        textView.textContainer?.containerSize = NSSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
    }

    static func requiredHeight(
        source: String,
        isFinal: Bool,
        width: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) -> CGFloat {
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
        let attributed = MarkdownAttributedRenderer.shared.renderProse(
            source,
            baseFontSize: typography.markdownBaseFontSize,
            bodyFontFamily: typography.bodyFontFamily,
            codeFontFamily: typography.codeFontFamily,
            cacheable: isFinal
        )
        let textHeight = SelectableDisplayTextView.measureHeight(for: attributed, width: col.width)
        let pad = verticalPadding(for: typography)
        return max(24, textHeight + pad.top + pad.bottom + 1)
    }
}

// MARK: - Markdown Thematic Break (Horizontal Rule) Cell

@MainActor
final class AgentMarkdownDividerCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentMarkdownDividerCell")

    let separatorBox: NSBox = {
        let box = NSBox()
        box.boxType = .custom
        box.borderWidth = 0
        box.cornerRadius = 0
        box.titlePosition = .noTitle
        box.isTransparent = false
        box.setAccessibilityElement(false)
        return box
    }()
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(separatorBox)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) {
        self.typography = typography
        self.indentLevel = indentLevel
        updateColors()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let lineHeight: CGFloat = 1
        let y = floor((bounds.height - lineHeight) / 2)
        separatorBox.frame = NSRect(x: col.x, y: y, width: col.width, height: lineHeight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let scheme = MarkdownColorScheme.current
        effectiveAppearance.performAsCurrentDrawingAppearance {
            separatorBox.fillColor = scheme.thematicBreak
        }
    }

    static func requiredHeight(typography: AgentPaneTypography = .default) -> CGFloat {
        max(15, ceil(17 * typography.scale))
    }
}

// MARK: - Horizontal Scroll View with Vertical Passthrough

@MainActor
private final class HorizontalPassthroughScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let documentWidth = documentView?.frame.width ?? 0
        let visibleWidth = contentView.bounds.width
        let canScrollHorizontally = documentWidth > visibleWidth + 0.5
        if !canScrollHorizontally || abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
            nextResponder?.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}

// MARK: - Markdown Table Cell (NSTextTable Card + Horizontal Scroll)

@MainActor
final class AgentMarkdownTableCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentMarkdownTableCell")

    private struct RenderSignature: Equatable {
        let source: String
        let baseFontSize: CGFloat
        let bodyFontFamily: String?
        let codeFontFamily: String?
        let widthBucket: Int
        let schemeID: MarkdownColorSchemeID
    }

    private let cardView = FlippedContainerView()
    private let tableScrollView = HorizontalPassthroughScrollView()
    private let tableTextView = SelectableDisplayTextView()
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)

    private var rawSource = ""
    private var isFinal = false
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0
    private var lastSignature: RenderSignature?
    private var lastRendered: RenderedMarkdownTable?
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isShowingCopiedFeedback = false
    private var copiedResetWorkItem: DispatchWorkItem?

    var onFocusClick: (() -> Void)? { didSet { tableTextView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { tableTextView.onReturnFocusToComposer = onReturnFocusToComposer } }
    var onOpenFileLink: ((MarkdownFileLink) -> Void)? { didSet { tableTextView.onOpenFileLink = onOpenFileLink } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        cardView.layer?.masksToBounds = true
        addSubview(cardView)

        tableScrollView.drawsBackground = false
        tableScrollView.contentView.drawsBackground = false
        tableScrollView.borderType = .noBorder
        tableScrollView.hasHorizontalScroller = true
        tableScrollView.hasVerticalScroller = false
        tableScrollView.autohidesScrollers = true
        tableTextView.isHorizontallyResizable = false
        tableTextView.isVerticallyResizable = false
        tableTextView.textContainer?.widthTracksTextView = false
        tableTextView.textContainer?.lineFragmentPadding = 0
        tableScrollView.documentView = tableTextView
        cardView.addSubview(tableScrollView)

        copyButton.isBordered = false
        copyButton.refusesFirstResponder = true
        copyButton.wantsLayer = true
        copyButton.layer?.cornerRadius = 6
        copyButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        copyButton.contentTintColor = SanttyColors.textPrimary
        copyButton.target = self
        copyButton.action = #selector(copyTable)
        copyButton.isHidden = true
        cardView.addSubview(copyButton)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
        tableTextView.clearFileLinkHover()
        copiedResetWorkItem?.cancel()
        copiedResetWorkItem = nil
        isShowingCopiedFeedback = false
        copyButton.title = "Copy"
        updateCopyButtonVisibility()
        tableScrollView.contentView.scroll(to: .zero)
        tableScrollView.reflectScrolledClipView(tableScrollView.contentView)
    }

    func configure(
        source: String,
        isFinal: Bool,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0,
        workingDirectory: String? = nil
    ) {
        let sourceChanged = rawSource != source
        rawSource = source
        self.isFinal = isFinal
        self.typography = typography
        self.indentLevel = indentLevel
        tableTextView.workingDirectory = workingDirectory
        tableTextView.applyMarkdownColorScheme(.current)
        copyButton.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        if sourceChanged {
            copiedResetWorkItem?.cancel()
            copiedResetWorkItem = nil
            isShowingCopiedFeedback = false
            copyButton.title = "Copy"
            updateCopyButtonVisibility()
        }
        updateColors()
        needsLayout = true
    }

    @objc func copyTable() {
        onFocusClick?()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawSource, forType: .string)
        isShowingCopiedFeedback = true
        copyButton.title = "Copied"
        updateCopyButtonVisibility()
        needsLayout = true
        onReturnFocusToComposer?()

        copiedResetWorkItem?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isShowingCopiedFeedback = false
            self.copyButton.title = "Copy"
            self.updateCopyButtonVisibility()
            self.needsLayout = true
        }
        copiedResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: reset)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateCopyButtonVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateCopyButtonVisibility()
    }

    private func updateCopyButtonVisibility() {
        copyButton.isHidden = !(isHovered || isShowingCopiedFeedback)
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let cardHeight = max(24, bounds.height - 10)
        cardView.frame = NSRect(x: col.x, y: 5, width: col.width, height: cardHeight)

        let availableWidth = max(120, col.width - 2)
        let scrollFrame = NSRect(x: 1, y: 1, width: max(20, col.width - 2), height: max(20, cardHeight - 2))
        tableScrollView.frame = scrollFrame

        let scheme = MarkdownColorScheme.current
        let signature = RenderSignature(
            source: rawSource,
            baseFontSize: typography.markdownBaseFontSize,
            bodyFontFamily: typography.bodyFontFamily,
            codeFontFamily: typography.codeFontFamily,
            widthBucket: Int(availableWidth.rounded()),
            schemeID: scheme.id
        )
        let rendered: RenderedMarkdownTable
        if lastSignature == signature, let cached = lastRendered {
            rendered = cached
        } else {
            rendered = MarkdownAttributedRenderer.shared.renderTable(
                rawSource,
                baseFontSize: typography.markdownBaseFontSize,
                bodyFontFamily: typography.bodyFontFamily,
                codeFontFamily: typography.codeFontFamily,
                availableWidth: availableWidth,
                scheme: scheme,
                cacheable: isFinal
            )
            tableTextView.setAttributedContent(rendered.attributedString)
            lastSignature = signature
            lastRendered = rendered
        }

        let docWidth = max(scrollFrame.width, ceil(rendered.contentWidth))
        let docHeight = max(scrollFrame.height, ceil(rendered.contentHeight))
        tableTextView.frame = NSRect(x: 0, y: 0, width: docWidth, height: docHeight)
        tableTextView.textContainer?.containerSize = NSSize(width: docWidth, height: .greatestFiniteMagnitude)

        let buttonTextWidth = ceil(copyButton.attributedTitle.size().width)
        let copyW = max(ceil(48 * typography.chromeScale), buttonTextWidth + 16)
        let copyH = max(20, ceil(22 * typography.chromeScale))
        copyButton.frame = NSRect(
            x: max(6, col.width - copyW - 6),
            y: 6,
            width: copyW,
            height: copyH
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let scheme = MarkdownColorScheme.current
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = scheme.tableCardBackground.cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = scheme.tableCardBorder.cgColor
            copyButton.layer?.backgroundColor = scheme.tableCopyButtonBackground.cgColor
            copyButton.layer?.borderWidth = 1
            copyButton.layer?.borderColor = scheme.tableCopyButtonBorder.cgColor
        }
    }

    static func requiredHeight(
        source: String,
        isFinal: Bool,
        width: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) -> CGFloat {
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
        let availableWidth = max(120, col.width - 2)
        let rendered = MarkdownAttributedRenderer.shared.renderTable(
            source,
            baseFontSize: typography.markdownBaseFontSize,
            bodyFontFamily: typography.bodyFontFamily,
            codeFontFamily: typography.codeFontFamily,
            availableWidth: availableWidth,
            cacheable: isFinal
        )
        return max(34, ceil(rendered.contentHeight) + 2 + 10)
    }
}

// MARK: - Code Block Cell

@MainActor
final class AgentCodeBlockCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentCodeBlockCell")

    private let cardView = FlippedContainerView()
    private let headerBar = FlippedContainerView()
    private let languageLabel = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let codeScrollView = AgentPassthroughScrollView()
    private let codeTextView = SelectableDisplayTextView()
    private var rawCode = ""
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0

    var onFocusClick: (() -> Void)? { didSet { codeTextView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { codeTextView.onReturnFocusToComposer = onReturnFocusToComposer } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        cardView.layer?.masksToBounds = true
        addSubview(cardView)

        headerBar.wantsLayer = true
        cardView.addSubview(headerBar)

        languageLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        languageLabel.textColor = SanttyColors.textSecondary
        headerBar.addSubview(languageLabel)

        copyButton.isBordered = false
        copyButton.refusesFirstResponder = true
        copyButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        copyButton.contentTintColor = SanttyColors.textSecondary
        copyButton.target = self
        copyButton.action = #selector(copyCode)
        headerBar.addSubview(copyButton)

        codeScrollView.drawsBackground = false
        codeScrollView.contentView.drawsBackground = false
        codeScrollView.borderType = .noBorder
        codeScrollView.hasHorizontalScroller = true
        codeScrollView.hasVerticalScroller = false
        codeScrollView.autohidesScrollers = true
        codeTextView.isHorizontallyResizable = true
        codeTextView.isVerticallyResizable = true
        codeTextView.textContainer?.widthTracksTextView = false
        codeTextView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        codeScrollView.documentView = codeTextView
        cardView.addSubview(codeScrollView)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        language: String?,
        code: String,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) {
        rawCode = code
        self.typography = typography
        self.indentLevel = indentLevel
        let scheme = MarkdownColorScheme.current
        codeTextView.applyMarkdownColorScheme(scheme)
        languageLabel.font = typography.codeFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        languageLabel.stringValue = (language?.isEmpty == false ? language! : "code").lowercased()
        copyButton.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        copyButton.title = "Copy"
        let highlighted = LightweightCodeHighlighter.highlight(
            code,
            language: language,
            fontSize: typography.codeFontSize,
            fontFamily: typography.codeFontFamily,
            scheme: scheme
        )
        codeTextView.textStorage?.setAttributedString(highlighted)
        updateColors()
        needsLayout = true
    }

    @objc private func copyCode() {
        onFocusClick?()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawCode, forType: .string)
        copyButton.title = "Copied"
        onReturnFocusToComposer?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.title = "Copy"
        }
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let headerH = Self.headerHeight(for: typography)
        let cardHeight = max(headerH + 22, bounds.height - 10)
        cardView.frame = NSRect(x: col.x, y: 5, width: col.width, height: cardHeight)
        headerBar.frame = NSRect(x: 0, y: 0, width: col.width, height: headerH)
        let labelH = max(16, ceil(typography.codeHeaderFontSize + 5))
        let copyW = ceil(54 * typography.chromeScale)
        let copyH = max(20, ceil(headerH - 6))
        languageLabel.frame = NSRect(x: 12, y: floor((headerH - labelH) / 2), width: max(20, col.width - copyW - 26), height: labelH)
        copyButton.frame = NSRect(x: col.width - copyW - 8, y: floor((headerH - copyH) / 2), width: copyW, height: copyH)

        let scrollFrame = NSRect(x: 12, y: headerH + 6, width: max(20, col.width - 24), height: max(12, cardHeight - headerH - 14))
        codeScrollView.frame = scrollFrame
        if let layoutManager = codeTextView.layoutManager, let container = codeTextView.textContainer {
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            codeTextView.frame = NSRect(
                x: 0,
                y: 0,
                width: max(scrollFrame.width, ceil(used.width) + 8),
                height: max(scrollFrame.height, ceil(used.height))
            )
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let scheme = MarkdownColorScheme.current
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = scheme.codeCardBackground.cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = scheme.codeCardBorder.cgColor
            headerBar.layer?.backgroundColor = scheme.codeCardHeaderBackground.cgColor
        }
    }

    private static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        ceil(26 * typography.chromeScale)
    }

    static func requiredHeight(code: String, typography: AgentPaneTypography = .default) -> CGFloat {
        let lineCount = max(1, code.split(separator: "\n", omittingEmptySubsequences: false).count)
        let font = typography.codeFont(ofSize: typography.codeFontSize, weight: .regular)
        let lineSpacing = max(2, (3 * (typography.codeFontSize / 12.0)).rounded())
        let lineHeight = max(12, ceil(font.ascender - font.descender + font.leading + lineSpacing))
        let codeHeight = CGFloat(lineCount) * lineHeight
        let headerH = headerHeight(for: typography)
        let maxHeight = ceil(520 * max(1, typography.scale))
        return min(maxHeight, codeHeight + headerH + 18 + 10)
    }
}

// MARK: - Turn Work Outer Collapsible Header Cell ("Worked for 9m")

@MainActor
final class AgentTurnWorkHeaderCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentTurnWorkHeaderCell")

    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private var typography: AgentPaneTypography = .default
    var onToggle: (() -> Void)?
    var onFocusClick: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        headerButton.isBordered = false
        headerButton.refusesFirstResponder = true
        headerButton.alignment = .left
        headerButton.lineBreakMode = .byTruncatingTail
        headerButton.target = self
        headerButton.action = #selector(toggleTapped)
        addSubview(headerButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        title: String,
        isExpanded: Bool,
        typography: AgentPaneTypography = .default
    ) {
        self.typography = typography
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let headerFont = typography.bodyFont(ofSize: typography.toolHeaderFontSize, weight: .regular)
        let out = NSMutableAttributedString(string: title, attributes: [
            .font: headerFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.60),
            .paragraphStyle: paragraph,
        ])
        out.append(AgentFileIconRenderer.disclosureChevronAttributedString(
            isExpanded: isExpanded,
            font: headerFont,
            color: NSColor.white.withAlphaComponent(0.42),
            paragraphStyle: paragraph
        ))
        headerButton.attributedTitle = out
        needsLayout = true
    }

    @objc private func toggleTapped() {
        onFocusClick?()
        onToggle?()
        onReturnFocusToComposer?()
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography)
        let headerH = Self.headerHeight(for: typography)
        headerButton.frame = NSRect(x: col.x, y: 2, width: col.width, height: headerH)
    }

    static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(22, ceil(typography.toolHeaderFontSize + 10.5))
    }

    static func requiredHeight(typography: AgentPaneTypography = .default) -> CGFloat {
        headerHeight(for: typography) + 6
    }
}

// MARK: - Thinking Collapsible Cell (Whisper-Quiet Minimal Row)

@MainActor
final class AgentThinkingCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentThinkingCell")

    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private lazy var headerShimmer = AgentTextShimmer(targetView: headerButton)
    private let textView = SelectableDisplayTextView()
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0
    var isShimmerActive: Bool { headerShimmer.isActive }
    var isShimmerAnimating: Bool { headerShimmer.isAnimating }
    var onToggle: (() -> Void)?
    var onFocusClick: (() -> Void)? { didSet { textView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { textView.onReturnFocusToComposer = onReturnFocusToComposer } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        headerButton.isBordered = false
        headerButton.refusesFirstResponder = true
        headerButton.alignment = .left
        headerButton.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        headerButton.contentTintColor = SanttyColors.textSecondary
        headerButton.target = self
        headerButton.action = #selector(toggleExpanded)
        addSubview(headerButton)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        text: String,
        isStreaming: Bool,
        durationSeconds: TimeInterval? = nil,
        isExpanded: Bool,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) {
        self.typography = typography
        self.indentLevel = indentLevel
        let title = AgentDurationFormatter.thinkingTitle(isStreaming: isStreaming, durationSeconds: durationSeconds)
        let font = typography.bodyFont(ofSize: typography.thinkingFontSize, weight: .regular)
        let titleColor = isStreaming
            ? NSColor.white.withAlphaComponent(0.92)
            : SanttyColors.textSecondary
        let chevronColor = isStreaming
            ? NSColor.white.withAlphaComponent(0.56)
            : NSColor.white.withAlphaComponent(0.38)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let out = NSMutableAttributedString(string: title, attributes: [
            .font: font,
            .foregroundColor: titleColor,
            .paragraphStyle: paragraph,
        ])
        out.append(AgentFileIconRenderer.disclosureChevronAttributedString(
            isExpanded: isExpanded,
            font: font,
            color: chevronColor,
            paragraphStyle: paragraph
        ))
        headerButton.attributedTitle = out
        headerShimmer.setActive(isStreaming, textWidth: ceil(headerButton.attributedTitle.size().width))
        textView.isHidden = !isExpanded
        if isExpanded {
            textView.textStorage?.setAttributedString(Self.attributedThinking(text, typography: typography))
        }
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        headerShimmer.updateWindowAttachment(isAttached: window != nil)
    }

    @objc private func toggleExpanded() {
        onFocusClick?()
        onToggle?()
        onReturnFocusToComposer?()
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let headerH = Self.headerHeight(for: typography)
        headerButton.frame = NSRect(x: col.x, y: 2, width: col.width, height: headerH)
        headerShimmer.updateLayout(textWidth: ceil(headerButton.attributedTitle.size().width))
        if !textView.isHidden {
            textView.frame = NSRect(x: col.x + 14, y: headerH + 4, width: max(20, col.width - 14), height: max(12, bounds.height - headerH - 8))
            textView.textContainer?.containerSize = NSSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
        }
    }

    private static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(18, ceil(typography.thinkingFontSize + 9.5))
    }

    private static func attributedThinking(_ text: String, typography: AgentPaneTypography) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(2, (3 * typography.scale).rounded())
        return NSAttributedString(string: text, attributes: [
            .font: typography.bodyFont(ofSize: typography.thinkingFontSize, weight: .regular),
            .foregroundColor: SanttyColors.textSecondary,
            .paragraphStyle: style,
        ])
    }

    static func requiredHeight(
        text: String,
        isExpanded: Bool,
        width: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) -> CGFloat {
        let headerH = headerHeight(for: typography)
        guard isExpanded else { return headerH + 4 }
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
        let body = SelectableDisplayTextView.measureHeight(
            for: attributedThinking(text, typography: typography),
            width: max(40, col.width - 14)
        )
        return headerH + 8 + min(ceil(360 * max(1, typography.scale)), body + 6)
    }
}

// MARK: - Minimal Activity / Tool Call Row (Matches Calm Indented Reference UI)

@MainActor
final class AgentToolCallCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentToolCallCell")

    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private lazy var headerShimmer = AgentTextShimmer(targetView: headerButton)
    private let detailCard = FlippedContainerView()
    private let detailScrollView = AgentPassthroughScrollView()
    private let detailView = SelectableDisplayTextView()
    private let diffViewer = AgentDiffViewerView(presentationStyle: .timelineCard)
    private var typography: AgentPaneTypography = .default
    private var showsDiffViewer = false

    var onToggle: (() -> Void)?
    var onToggleRawMode: ((Bool) -> Void)?
    var onFocusClick: (() -> Void)? {
        didSet {
            detailView.onFocusClick = onFocusClick
            diffViewer.onFocusClick = onFocusClick
        }
    }
    var onReturnFocusToComposer: (() -> Void)? {
        didSet {
            detailView.onReturnFocusToComposer = onReturnFocusToComposer
            diffViewer.onReturnFocusToComposer = onReturnFocusToComposer
        }
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        headerButton.isBordered = false
        headerButton.refusesFirstResponder = true
        headerButton.alignment = .left
        headerButton.lineBreakMode = .byTruncatingTail
        headerButton.target = self
        headerButton.action = #selector(toggleExpanded)
        addSubview(headerButton)

        detailCard.wantsLayer = true
        detailCard.layer?.cornerRadius = 8
        detailCard.layer?.masksToBounds = true
        detailCard.isHidden = true
        addSubview(detailCard)

        detailView.isVerticallyResizable = true
        detailView.isHorizontallyResizable = false
        detailView.textContainer?.widthTracksTextView = true

        detailScrollView.drawsBackground = false
        detailScrollView.contentView.drawsBackground = false
        detailScrollView.borderType = .noBorder
        detailScrollView.hasVerticalScroller = true
        detailScrollView.hasHorizontalScroller = false
        detailScrollView.autohidesScrollers = true
        detailScrollView.scrollerStyle = .overlay
        detailScrollView.documentView = detailView
        detailCard.addSubview(detailScrollView)

        diffViewer.isHidden = true
        diffViewer.onToggleRawMode = { [weak self] showingRaw in
            self?.onToggleRawMode?(showingRaw)
        }
        addSubview(diffViewer)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        call: AgentToolCallSnapshot,
        isExpanded: Bool,
        isShowingRaw: Bool = false,
        typography: AgentPaneTypography = .default
    ) {
        self.typography = typography
        let presentation = AgentToolCallPresentation.format(call: call)
        let attributed = AgentActivityStepCellView.attributedHeaderTitle(
            for: presentation,
            isExpanded: isExpanded,
            typography: typography
        )
        headerButton.attributedTitle = attributed
        headerButton.toolTip = presentation.toolTip
        headerShimmer.setActive(presentation.isRunning, textWidth: ceil(attributed.size().width))

        let hasDiffs = !call.diffs.isEmpty
        showsDiffViewer = isExpanded && hasDiffs
        diffViewer.isHidden = !showsDiffViewer
        detailCard.isHidden = !isExpanded || showsDiffViewer

        if showsDiffViewer {
            let hasRawDetails = Self.hasRawDetails(for: call)
            diffViewer.configure(
                diffs: call.diffs,
                typography: typography,
                isShowingRaw: isShowingRaw,
                rawDetailProvider: hasRawDetails ? {
                    Self.rawDetailAttributedString(for: call, typography: typography)
                } : nil
            )
        } else if isExpanded {
            detailView.textStorage?.setAttributedString(Self.detailAttributedString(for: call, typography: typography))
            detailScrollView.contentView.scroll(to: .zero)
            detailScrollView.reflectScrolledClipView(detailScrollView.contentView)
        }
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        headerShimmer.updateWindowAttachment(isAttached: window != nil)
    }

    @objc private func toggleExpanded() {
        onFocusClick?()
        onToggle?()
        onReturnFocusToComposer?()
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography)
        let headerH = Self.headerHeight(for: typography)
        let indent: CGFloat = 12
        headerButton.frame = NSRect(x: col.x + indent, y: 2, width: max(40, col.width - indent), height: headerH)
        headerShimmer.updateLayout(textWidth: ceil(headerButton.attributedTitle.size().width))

        let cardX = col.x + indent
        let cardW = max(40, col.width - indent)
        let cardH = max(24, bounds.height - headerH - 10)
        if !diffViewer.isHidden {
            diffViewer.frame = NSRect(x: cardX, y: headerH + 6, width: cardW, height: cardH)
        } else if !detailCard.isHidden {
            detailCard.frame = NSRect(x: cardX, y: headerH + 6, width: cardW, height: cardH)
            let scrollFrame = NSRect(x: 10, y: 8, width: max(20, cardW - 20), height: max(12, cardH - 16))
            detailScrollView.frame = scrollFrame
            let measuredH: CGFloat
            if let storage = detailView.textStorage, storage.length > 0 {
                measuredH = SelectableDisplayTextView.measureHeight(for: storage, width: scrollFrame.width)
            } else {
                measuredH = scrollFrame.height
            }
            detailView.frame = NSRect(x: 0, y: 0, width: scrollFrame.width, height: max(scrollFrame.height, measuredH))
            detailView.textContainer?.containerSize = NSSize(width: scrollFrame.width, height: .greatestFiniteMagnitude)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            detailCard.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
            detailCard.layer?.borderWidth = 1
            detailCard.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
    }

    private static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(18, ceil(typography.toolHeaderFontSize + 9.5))
    }

    static func hasRawDetails(for call: AgentToolCallSnapshot) -> Bool {
        !call.locations.isEmpty
            || call.rawInput != nil
            || (call.outputText?.isEmpty == false)
    }

    static func rawDetailAttributedString(
        for call: AgentToolCallSnapshot,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.bodyFont(ofSize: typography.toolDetailLabelFontSize, weight: .semibold),
            .foregroundColor: SanttyColors.textSecondary,
        ]
        let monoAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.codeFont(ofSize: typography.toolDetailMonoFontSize, weight: .regular),
            .foregroundColor: SanttyColors.textPrimary,
        ]

        if !call.locations.isEmpty {
            output.append(NSAttributedString(string: "Locations: ", attributes: labelAttrs))
            output.append(NSAttributedString(string: call.locations.joined(separator: ", ") + "\n", attributes: monoAttrs))
        }
        if let rawInput = call.rawInput {
            let formatted = rawInput.prettyPrintedString()
            if !formatted.isEmpty {
                output.append(NSAttributedString(string: "Input:\n", attributes: labelAttrs))
                output.append(NSAttributedString(string: String(formatted.prefix(4000)) + "\n", attributes: monoAttrs))
            }
        }
        if let text = call.outputText, !text.isEmpty {
            output.append(NSAttributedString(string: "Output:\n", attributes: labelAttrs))
            output.append(NSAttributedString(string: String(text.prefix(4000)), attributes: monoAttrs))
        }
        if output.length == 0 {
            output.append(NSAttributedString(string: "No additional details.", attributes: labelAttrs))
        }
        return output
    }

    static func detailAttributedString(
        for call: AgentToolCallSnapshot,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.bodyFont(ofSize: typography.toolDetailLabelFontSize, weight: .semibold),
            .foregroundColor: SanttyColors.textSecondary,
        ]
        let monoAttrs: [NSAttributedString.Key: Any] = [
            .font: typography.codeFont(ofSize: typography.toolDetailMonoFontSize, weight: .regular),
            .foregroundColor: SanttyColors.textPrimary,
        ]

        if !call.locations.isEmpty {
            output.append(NSAttributedString(string: "Locations: ", attributes: labelAttrs))
            output.append(NSAttributedString(string: call.locations.joined(separator: ", ") + "\n", attributes: monoAttrs))
        }
        if let rawInput = call.rawInput {
            let formatted = rawInput.prettyPrintedString()
            if !formatted.isEmpty {
                output.append(NSAttributedString(string: "Input:\n", attributes: labelAttrs))
                output.append(NSAttributedString(string: String(formatted.prefix(2000)) + "\n", attributes: monoAttrs))
            }
        }
        for diff in call.diffs {
            let doc = AgentDiffEngine.buildDocument(from: [diff])
            output.append(NSAttributedString(string: "Diff \(diff.path):\n", attributes: labelAttrs))
            output.append(LightweightCodeHighlighter.highlight(
                doc.copyablePatch,
                language: "diff",
                fontSize: typography.toolDetailMonoFontSize,
                fontFamily: typography.codeFontFamily,
                scheme: .current
            ))
            output.append(NSAttributedString(string: "\n"))
        }
        if let text = call.outputText, !text.isEmpty {
            output.append(NSAttributedString(string: "Output:\n", attributes: labelAttrs))
            output.append(NSAttributedString(string: String(text.prefix(4000)), attributes: monoAttrs))
        }
        if output.length == 0 {
            output.append(NSAttributedString(string: "No additional details.", attributes: labelAttrs))
        }
        return output
    }

    static func requiredHeight(
        call: AgentToolCallSnapshot,
        isExpanded: Bool,
        isShowingRaw: Bool = false,
        width: CGFloat,
        typography: AgentPaneTypography = .default
    ) -> CGFloat {
        let headerH = headerHeight(for: typography)
        guard isExpanded else { return headerH + 4 }
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography)
        let cardWidth = max(40, col.width - 12)
        if !call.diffs.isEmpty {
            let rawAttr = isShowingRaw ? rawDetailAttributedString(for: call, typography: typography) : nil
            let cardH = AgentDiffViewerView.requiredHeight(
                diffs: call.diffs,
                style: .timelineCard,
                isShowingRaw: isShowingRaw,
                rawAttributedText: rawAttr,
                width: cardWidth,
                typography: typography
            )
            return headerH + 12 + cardH
        }
        let detailWidth = max(40, cardWidth - 20)
        let bodyHeight = SelectableDisplayTextView.measureHeight(
            for: detailAttributedString(for: call, typography: typography),
            width: detailWidth
        )
        return headerH + 12 + min(ceil(420 * max(1, typography.scale)), bodyHeight + 18)
    }
}

// MARK: - Resolved Approval Audit Line

@MainActor
final class AgentApprovalCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentApprovalCell")

    private let label = NSTextField(labelWithString: "")
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0
    var onDecision: ((String, AgentApprovalDecision) -> Void)?
    var onFocusClick: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        label.textColor = SanttyColors.textTertiary
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        request: AgentApprovalRequest,
        resolution: AgentApprovalDecision?,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) {
        self.typography = typography
        self.indentLevel = indentLevel
        label.font = typography.bodyFont(ofSize: typography.approvalAuditFontSize, weight: .regular)
        switch resolution {
        case let .selected(optionID):
            let name = request.options.first(where: { $0.id == optionID })?.label ?? optionID
            label.stringValue = "\(name) · \(request.title)"
        case .cancelled:
            label.stringValue = "Skipped · \(request.title)"
        case nil:
            label.stringValue = "Waiting for approval · \(request.title)"
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        label.frame = NSRect(x: col.x + 12, y: 3, width: max(20, col.width - 12), height: max(14, bounds.height - 6))
    }

    static func requiredHeight(
        request: AgentApprovalRequest,
        width: CGFloat,
        typography: AgentPaneTypography = .default
    ) -> CGFloat {
        max(18, ceil(typography.approvalAuditFontSize + 12))
    }
}

// MARK: - Question Feedback Card Cell

/// Displays resolved interactive Q&A results in the timeline as a structured dark bordered card:
/// a `[?] N questions` header row followed by divider-separated bold questions and muted answers.
@MainActor
final class AgentQuestionFeedbackCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentQuestionFeedbackCell")

    private struct SectionViews {
        let dividerView: NSView
        let textView: SelectableDisplayTextView
    }

    private let cardView = FlippedContainerView()
    private let headerIconView = NSImageView()
    private let headerTitleLabel = NSTextField(labelWithString: "")
    private var sectionViews: [SectionViews] = []
    private var renderedEntries: [(question: String, answer: String, isSkipped: Bool)] = []
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0

    var onFocusClick: (() -> Void)? {
        didSet {
            for section in sectionViews {
                section.textView.onFocusClick = onFocusClick
            }
        }
    }
    var onReturnFocusToComposer: (() -> Void)? {
        didSet {
            for section in sectionViews {
                section.textView.onReturnFocusToComposer = onReturnFocusToComposer
            }
        }
    }

    var headerTitleText: String { headerTitleLabel.stringValue }
    var sectionCount: Int { sectionViews.count }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        cardView.layer?.masksToBounds = true
        addSubview(cardView)

        headerIconView.unregisterDraggedTypes()
        headerIconView.imageScaling = .scaleProportionallyDown
        headerIconView.contentTintColor = SanttyColors.textSecondary
        cardView.addSubview(headerIconView)

        headerTitleLabel.textColor = SanttyColors.textSecondary
        headerTitleLabel.lineBreakMode = .byTruncatingTail
        headerTitleLabel.maximumNumberOfLines = 1
        cardView.addSubview(headerTitleLabel)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        request: AgentQuestionRequest,
        resolution: AgentQuestionResolution,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) {
        self.typography = typography
        self.indentLevel = indentLevel
        self.renderedEntries = Self.resolvedEntries(request: request, resolution: resolution)

        let iconSize = max(12, ceil(13.5 * typography.chromeScale))
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .regular)
        headerIconView.image = NSImage(systemSymbolName: "questionmark.square", accessibilityDescription: "Questions")?
            .withSymbolConfiguration(symbolConfig)
        headerTitleLabel.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        headerTitleLabel.stringValue = Self.headerTitle(for: request, resolution: resolution)

        ensureSectionViewCount(renderedEntries.count)
        for (idx, entry) in renderedEntries.enumerated() {
            let attr = Self.attributedSection(
                question: entry.question,
                answer: entry.answer,
                isSkipped: entry.isSkipped,
                typography: typography
            )
            sectionViews[idx].textView.textStorage?.setAttributedString(attr)
        }
        updateColors()
        needsLayout = true
    }

    private func ensureSectionViewCount(_ count: Int) {
        while sectionViews.count > count {
            let removed = sectionViews.removeLast()
            removed.dividerView.removeFromSuperview()
            removed.textView.removeFromSuperview()
        }
        while sectionViews.count < count {
            let divider = NSView()
            divider.wantsLayer = true
            cardView.addSubview(divider)

            let textView = SelectableDisplayTextView()
            textView.onFocusClick = onFocusClick
            textView.onReturnFocusToComposer = onReturnFocusToComposer
            cardView.addSubview(textView)

            sectionViews.append(SectionViews(dividerView: divider, textView: textView))
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.025).cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor
            for (idx, section) in sectionViews.enumerated() {
                let alpha: CGFloat = idx == 0 ? 0.09 : 0.075
                section.dividerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
            }
        }
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let cardY: CGFloat = 6
        let cardH = max(44, bounds.height - cardY * 2)
        cardView.frame = NSRect(x: col.x, y: cardY, width: col.width, height: cardH)

        let padX: CGFloat = 14
        let headerH = Self.headerHeight(for: typography)
        let iconSize = ceil(14 * typography.chromeScale)
        let iconY = floor((headerH - iconSize) / 2)
        headerIconView.frame = NSRect(x: padX, y: iconY, width: iconSize, height: iconSize)

        let titleX = padX + iconSize + 7
        let titleFont = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        let titleH = ceil(titleFont.ascender - titleFont.descender + titleFont.leading + 2)
        headerTitleLabel.frame = NSRect(
            x: titleX,
            y: floor((headerH - titleH) / 2),
            width: max(20, cardView.bounds.width - titleX - padX),
            height: titleH
        )

        var y = headerH
        let textW = max(40, cardView.bounds.width - padX * 2)
        let sectionPadY: CGFloat = 12
        for (idx, section) in sectionViews.enumerated() {
            section.dividerView.frame = NSRect(x: 0, y: y, width: cardView.bounds.width, height: 1)
            y += 1

            let attr: NSAttributedString
            if renderedEntries.indices.contains(idx) {
                let entry = renderedEntries[idx]
                attr = Self.attributedSection(
                    question: entry.question,
                    answer: entry.answer,
                    isSkipped: entry.isSkipped,
                    typography: typography
                )
            } else {
                attr = section.textView.attributedString()
            }
            let textH = max(18, SelectableDisplayTextView.measureHeight(for: attr, width: textW))
            section.textView.frame = NSRect(x: padX, y: y + sectionPadY, width: textW, height: textH)
            section.textView.textContainer?.containerSize = NSSize(width: textW, height: .greatestFiniteMagnitude)
            y += sectionPadY + textH + sectionPadY
        }
    }

    static func headerTitle(
        for request: AgentQuestionRequest,
        resolution: AgentQuestionResolution
    ) -> String {
        let count = max(1, request.questions.count)
        let base = count == 1 ? "1 question" : "\(count) questions"
        switch resolution {
        case .cancelled:
            return "\(base) · Skipped"
        case let .answered(answers):
            let hasAnyAnswer = answers.contains { !$0.isEmpty }
            return hasAnyAnswer ? base : "\(base) · Skipped"
        }
    }

    static func resolvedEntries(
        request: AgentQuestionRequest,
        resolution: AgentQuestionResolution
    ) -> [(question: String, answer: String, isSkipped: Bool)] {
        let answersByID: [String: AgentQuestionAnswer]
        switch resolution {
        case let .answered(answers):
            answersByID = Dictionary(uniqueKeysWithValues: answers.map { ($0.questionID, $0) })
        case .cancelled:
            answersByID = [:]
        }

        return request.questions.map { question in
            if let answer = answersByID[question.id], !answer.isEmpty {
                let text = question.isSecret ? "••••••••" : answer.formattedDisplayText
                return (question: question.prompt, answer: text, isSkipped: false)
            }
            return (question: question.prompt, answer: "Skipped", isSkipped: true)
        }
    }

    private static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(34, ceil(typography.codeHeaderFontSize + 22))
    }

    private static func attributedSection(
        question: String,
        answer: String,
        isSkipped: Bool,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let qStyle = NSMutableParagraphStyle()
        qStyle.lineSpacing = max(2.5, (3.5 * typography.scale).rounded())
        qStyle.paragraphSpacing = max(6, (7 * typography.scale).rounded())

        let aStyle = NSMutableParagraphStyle()
        aStyle.lineSpacing = max(2.5, (3.5 * typography.scale).rounded())

        let out = NSMutableAttributedString(
            string: question + "\n",
            attributes: [
                .font: typography.bodyFont(ofSize: typography.baseFontSize, weight: .semibold),
                .foregroundColor: SanttyColors.textPrimary,
                .paragraphStyle: qStyle,
            ]
        )
        out.append(NSAttributedString(
            string: answer,
            attributes: [
                .font: typography.bodyFont(ofSize: typography.baseFontSize, weight: .regular),
                .foregroundColor: isSkipped ? SanttyColors.textTertiary : SanttyColors.textSecondary,
                .paragraphStyle: aStyle,
            ]
        ))
        return out
    }

    static func requiredHeight(
        request: AgentQuestionRequest,
        resolution: AgentQuestionResolution,
        width: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) -> CGFloat {
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
        let padX: CGFloat = 14
        let textW = max(40, col.width - padX * 2)
        let entries = resolvedEntries(request: request, resolution: resolution)
        var cardH = headerHeight(for: typography)
        let sectionPadY: CGFloat = 12
        for entry in entries {
            let attr = attributedSection(
                question: entry.question,
                answer: entry.answer,
                isSkipped: entry.isSkipped,
                typography: typography
            )
            let textH = max(18, SelectableDisplayTextView.measureHeight(for: attr, width: textW))
            cardH += 1 + sectionPadY + textH + sectionPadY
        }
        return max(48, ceil(cardH + 12))
    }
}

// MARK: - Plan Cell & Quiet Status / Notice Cell

@MainActor
final class AgentPlanCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentPlanCell")

    private let cardView = FlippedContainerView()
    private let textView = SelectableDisplayTextView()
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0
    var onFocusClick: (() -> Void)? { didSet { textView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { textView.onReturnFocusToComposer = onReturnFocusToComposer } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        addSubview(cardView)
        cardView.addSubview(textView)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        entries: [AgentPlanEntry],
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) {
        self.typography = typography
        self.indentLevel = indentLevel
        textView.textStorage?.setAttributedString(Self.attributedPlan(entries, typography: typography))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        cardView.frame = NSRect(x: col.x, y: 4, width: col.width, height: max(30, bounds.height - 8))
        textView.frame = NSRect(x: 12, y: 8, width: max(20, cardView.bounds.width - 24), height: max(12, cardView.bounds.height - 16))
        textView.textContainer?.containerSize = NSSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
    }

    private static func attributedPlan(_ entries: [AgentPlanEntry], typography: AgentPaneTypography) -> NSAttributedString {
        let out = NSMutableAttributedString(string: "Plan\n", attributes: [
            .font: typography.bodyFont(ofSize: typography.planFontSize, weight: .semibold),
            .foregroundColor: SanttyColors.textSecondary,
        ])
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(2, (3 * typography.scale).rounded())
        for entry in entries {
            let bullet: String
            let color: NSColor
            switch entry.status {
            case .pending: bullet = "○ "; color = SanttyColors.textSecondary
            case .inProgress: bullet = "◐ "; color = NSColor.systemYellow
            case .completed: bullet = "● "; color = NSColor(srgbRed: 0.45, green: 0.85, blue: 0.56, alpha: 1.0)
            }
            out.append(NSAttributedString(string: bullet, attributes: [
                .font: typography.bodyFont(ofSize: typography.planFontSize, weight: .medium),
                .foregroundColor: color,
                .paragraphStyle: style,
            ]))
            out.append(NSAttributedString(string: "\(entry.content)\n", attributes: [
                .font: typography.bodyFont(ofSize: typography.planFontSize, weight: .regular),
                .foregroundColor: SanttyColors.textPrimary,
                .paragraphStyle: style,
            ]))
        }
        return out
    }

    static func requiredHeight(
        entries: [AgentPlanEntry],
        width: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) -> CGFloat {
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
        let h = SelectableDisplayTextView.measureHeight(
            for: attributedPlan(entries, typography: typography),
            width: max(40, col.width - 24)
        )
        return max(36, h + 24)
    }
}

@MainActor
final class AgentNoticeCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentNoticeCell")

    private let label = NSTextField(wrappingLabelWithString: "")
    private lazy var shimmer = AgentTextShimmer(targetView: label)
    private var typography: AgentPaneTypography = .default
    private var indentLevel: Int = 0

    var isShimmerActive: Bool { shimmer.isActive }
    var isShimmerAnimating: Bool { shimmer.isAnimating }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        text: String,
        isError: Bool,
        isShimmering: Bool = false,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) {
        self.typography = typography
        self.indentLevel = indentLevel
        label.font = typography.bodyFont(ofSize: typography.noticeFontSize, weight: .regular)
        label.stringValue = text
        if isError {
            label.textColor = NSColor.systemRed
        } else if isShimmering {
            label.textColor = NSColor.white.withAlphaComponent(0.92)
        } else {
            label.textColor = SanttyColors.textSecondary
        }
        let textW = ceil(label.attributedStringValue.size().width)
        shimmer.setActive(isShimmering && !isError && !text.isEmpty, textWidth: textW)
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        shimmer.updateWindowAttachment(isAttached: window != nil)
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        label.frame = NSRect(x: col.x + 12, y: 4, width: max(20, col.width - 12), height: max(14, bounds.height - 8))
        shimmer.updateLayout(textWidth: ceil(label.attributedStringValue.size().width))
    }

    static func requiredHeight(
        text: String,
        width: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) -> CGFloat {
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
        let attrs: [NSAttributedString.Key: Any] = [.font: typography.bodyFont(ofSize: typography.noticeFontSize, weight: .regular)]
        let h = SelectableDisplayTextView.measureHeight(for: NSAttributedString(string: text, attributes: attrs), width: max(40, col.width - 12))
        return max(ceil(typography.noticeFontSize + 13.5), h + 8)
    }
}

// MARK: - Cross-Agent Handoff Divider Cell

@MainActor
final class AgentHandoffCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentHandoffCell")

    private let leftLine = NSView()
    private let rightLine = NSView()
    private let pillView = FlippedContainerView()
    private let label = NSTextField(labelWithString: "")
    private let originButton = NSButton()
    private var onOpenOrigin: (() -> Void)?
    private var typography: AgentPaneTypography = .default

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        leftLine.wantsLayer = true
        addSubview(leftLine)

        rightLine.wantsLayer = true
        addSubview(rightLine)

        pillView.wantsLayer = true
        pillView.layer?.cornerRadius = 10
        addSubview(pillView)

        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.textColor = SanttyColors.textSecondary
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        pillView.addSubview(label)
        originButton.isBordered = false
        originButton.title = ""
        originButton.target = self
        originButton.action = #selector(openOrigin)
        pillView.addSubview(originButton)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        fromProvider: NativeAgentProviderID,
        toProvider: NativeAgentProviderID,
        typography: AgentPaneTypography = .default
    ) {
        self.typography = typography
        label.font = typography.bodyFont(ofSize: typography.handoffFontSize, weight: .medium)
        originButton.isHidden = true
        onOpenOrigin = nil
        let fromName = NativeAgentSettingsStore.shared.descriptor(for: fromProvider)?.displayName ?? fromProvider.rawValue
        let toName = NativeAgentSettingsStore.shared.descriptor(for: toProvider)?.displayName ?? toProvider.rawValue
        label.stringValue = "Switched from \(fromName) to \(toName) · Context carried over"
        needsLayout = true
    }

    func configure(origin: AgentThreadForkOrigin, typography: AgentPaneTypography, onOpen: (() -> Void)?) {
        self.typography = typography
        onOpenOrigin = onOpen
        label.font = typography.bodyFont(ofSize: typography.handoffFontSize, weight: .medium)
        label.stringValue = "Forked from \(origin.title) · Turn \(origin.turnNumber)"
        originButton.isHidden = false
        originButton.isEnabled = onOpen != nil
        originButton.toolTip = onOpen == nil ? "Original thread unavailable" : "Open \(origin.title)"
        originButton.setAccessibilityLabel(label.stringValue)
        needsLayout = true
    }

    @objc private func openOrigin() {
        onOpenOrigin?()
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography)
        let midY = floor(bounds.height / 2)
        let textSize = label.attributedStringValue.size()
        let textW = ceil(textSize.width)
        let labelH = max(15, ceil(textSize.height) + 2)
        let pillW = min(col.width, max(120, textW + 22))
        let pillH = Self.pillHeight(for: typography)
        let pillX = col.x + floor((col.width - pillW) / 2)

        pillView.layer?.cornerRadius = pillH / 2
        pillView.frame = NSRect(x: pillX, y: floor((bounds.height - pillH) / 2), width: pillW, height: pillH)
        label.frame = NSRect(x: 10, y: floor((pillH - labelH) / 2), width: max(20, pillW - 20), height: labelH)

        originButton.frame = pillView.bounds

        let lineGap: CGFloat = 10
        let leftW = max(0, pillX - lineGap - col.x)
        leftLine.frame = NSRect(x: col.x, y: midY, width: leftW, height: 1)

        let rightX = pillView.frame.maxX + lineGap
        let rightW = max(0, col.x + col.width - rightX)
        rightLine.frame = NSRect(x: rightX, y: midY, width: rightW, height: 1)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let hairline = NSColor.white.withAlphaComponent(0.10).cgColor
            leftLine.layer?.backgroundColor = hairline
            rightLine.layer?.backgroundColor = hairline
            pillView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            pillView.layer?.borderWidth = 1
            pillView.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        }
    }

    private static func pillHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(18, ceil(typography.handoffFontSize + 9))
    }

    static func requiredHeight(typography: AgentPaneTypography = .default) -> CGFloat {
        pillHeight(for: typography) + 16
    }
}
