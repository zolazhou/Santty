import AppKit
import Foundation

// MARK: - Boundary-Passthrough Scroll View

/// `NSScrollView` subclass for embedded cards inside the outer Timeline `NSTableView`.
/// Forwards scroll-wheel events to the outer container when the card cannot scroll in the
/// gesture direction or has already reached its top/bottom boundary, preventing scroll traps.
@MainActor
final class AgentPassthroughScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func scrollWheel(with event: NSEvent) {
        let deltaX = event.scrollingDeltaX
        let deltaY = event.scrollingDeltaY
        let isVertical = abs(deltaY) >= abs(deltaX)

        guard let docView = documentView else {
            nextResponder?.scrollWheel(with: event)
            return
        }

        let visible = contentView.bounds
        let docBounds = docView.bounds

        if isVertical {
            let maxOffsetY = max(0, docBounds.height - visible.height)
            guard maxOffsetY > 0.5 else {
                nextResponder?.scrollWheel(with: event)
                return
            }
            let atTop = visible.origin.y <= 0.5
            let atBottom = visible.origin.y >= maxOffsetY - 0.5
            if (deltaY > 0 && atTop) || (deltaY < 0 && atBottom) {
                nextResponder?.scrollWheel(with: event)
                return
            }
            super.scrollWheel(with: event)
        } else {
            let maxOffsetX = max(0, docBounds.width - visible.width)
            guard maxOffsetX > 0.5 else {
                nextResponder?.scrollWheel(with: event)
                return
            }
            let atLeft = visible.origin.x <= 0.5
            let atRight = visible.origin.x >= maxOffsetX - 0.5
            if (deltaX > 0 && atLeft) || (deltaX < 0 && atRight) {
                nextResponder?.scrollWheel(with: event)
                return
            }
            super.scrollWheel(with: event)
        }
    }
}

// MARK: - Full-Bleed Diff Code Text View

@MainActor
private final class AgentDiffCodeTextView: NSTextView {
    var onFocusClick: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?

    private var diffLines: [AgentDiffLine] = []
    private var lineCharOffsets: [Int] = []
    private var fixedLineHeight: CGFloat = 18
    private var topPadding: CGFloat = 6
    private var codeHorizontalInset: CGFloat = 10
    private var colorScheme: MarkdownColorScheme = .santtyDark

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configureView()
    }

    convenience init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureView() {
        isEditable = false
        isSelectable = true
        drawsBackground = false
        backgroundColor = .clear
        isRichText = true
        importsGraphics = false
        isVerticallyResizable = true
        isHorizontallyResizable = true
        textContainer?.widthTracksTextView = false
    }

    override func mouseDown(with event: NSEvent) {
        onFocusClick?()
        if let window, window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
        if selectedRange().length == 0 {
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

    func configure(
        lines: [AgentDiffLine],
        lineCharOffsets: [Int],
        attributedText: NSAttributedString,
        lineHeight: CGFloat,
        topPadding: CGFloat,
        horizontalInset: CGFloat,
        scheme: MarkdownColorScheme
    ) {
        self.diffLines = lines
        self.lineCharOffsets = lineCharOffsets
        self.fixedLineHeight = max(12, lineHeight)
        self.topPadding = topPadding
        self.codeHorizontalInset = horizontalInset
        self.colorScheme = scheme
        self.textContainerInset = NSSize(width: horizontalInset, height: topPadding)
        textStorage?.setAttributedString(attributedText)
        needsDisplay = true
    }

    private func diffTintColor(from accent: NSColor, alpha: CGFloat) -> NSColor {
        let srgb = accent.usingColorSpace(.sRGB) ?? accent
        return NSColor(
            srgbRed: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            alpha: alpha
        )
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard !diffLines.isEmpty, fixedLineHeight > 0 else { return }

        let firstVisible = max(0, Int(floor((rect.minY - topPadding) / fixedLineHeight)))
        let lastVisible = min(diffLines.count - 1, Int(ceil((rect.maxY - topPadding) / fixedLineHeight)))
        guard firstVisible <= lastVisible else { return }

        let fullWidth = max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? bounds.width)
        let addedRowBg = diffTintColor(from: colorScheme.diffAddedText, alpha: 0.11)
        let removedRowBg = diffTintColor(from: colorScheme.diffRemovedText, alpha: 0.12)
        let addedWordBg = diffTintColor(from: colorScheme.diffAddedText, alpha: 0.28)
        let removedWordBg = diffTintColor(from: colorScheme.diffRemovedText, alpha: 0.30)
        let hunkBg = diffTintColor(from: colorScheme.diffHunkText, alpha: 0.07)
        let fileHeaderBg = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.035)
        let dividerColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)

        NSGraphicsContext.saveGraphicsState()
        for idx in firstVisible...lastVisible {
            let line = diffLines[idx]
            let rowY = topPadding + CGFloat(idx) * fixedLineHeight
            let rowRect = NSRect(x: 0, y: rowY, width: fullWidth, height: fixedLineHeight)
            guard rowRect.intersects(rect) else { continue }

            switch line.kind {
            case .added:
                addedRowBg.setFill()
                rowRect.fill(using: .sourceOver)
                drawWordHighlights(
                    line.wordHighlights,
                    lineIndex: idx,
                    rowY: rowY,
                    color: addedWordBg
                )

            case .removed:
                removedRowBg.setFill()
                rowRect.fill(using: .sourceOver)
                drawWordHighlights(
                    line.wordHighlights,
                    lineIndex: idx,
                    rowY: rowY,
                    color: removedWordBg
                )

            case .hunkSeparator:
                hunkBg.setFill()
                rowRect.fill(using: .sourceOver)
                dividerColor.setFill()
                NSRect(x: 0, y: rowY, width: fullWidth, height: 0.5).fill(using: .sourceOver)
                NSRect(x: 0, y: rowRect.maxY - 0.5, width: fullWidth, height: 0.5).fill(using: .sourceOver)

            case .fileHeader:
                fileHeaderBg.setFill()
                rowRect.fill(using: .sourceOver)
                dividerColor.setFill()
                if idx > 0 {
                    NSRect(x: 0, y: rowY, width: fullWidth, height: 1).fill(using: .sourceOver)
                }
                NSRect(x: 0, y: rowRect.maxY - 1, width: fullWidth, height: 1).fill(using: .sourceOver)

            case .truncated:
                fileHeaderBg.setFill()
                rowRect.fill(using: .sourceOver)

            case .context:
                break
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawWordHighlights(
        _ ranges: [NSRange],
        lineIndex: Int,
        rowY: CGFloat,
        color: NSColor
    ) {
        guard !ranges.isEmpty,
              lineCharOffsets.indices.contains(lineIndex),
              let layoutManager,
              let textContainer,
              let storage = textStorage else {
            return
        }

        let baseOffset = lineCharOffsets[lineIndex]
        let origin = textContainerOrigin
        color.setFill()

        for relRange in ranges {
            let absRange = NSRange(location: baseOffset + relRange.location, length: relRange.length)
            guard NSMaxRange(absRange) <= storage.length, absRange.length > 0 else { continue }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: absRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { continue }
            let bounding = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            guard bounding.width > 0.5 else { continue }

            let pillRect = NSRect(
                x: floor(origin.x + bounding.minX) - 1,
                y: rowY + 1.5,
                width: ceil(bounding.width) + 2,
                height: max(4, fixedLineHeight - 3)
            )
            NSBezierPath(roundedRect: pillRect, xRadius: 3, yRadius: 3).fill()
        }
    }
}

// MARK: - CoreGraphics Gutter View (Line Numbers + Semantic +/- Sign + 2pt Accent Bar)

@MainActor
private final class AgentDiffGutterView: NSView {
    weak var codeScrollView: NSScrollView?

    override func scrollWheel(with event: NSEvent) {
        codeScrollView?.scrollWheel(with: event)
    }

    private var document: AgentDiffDocument?
    private var lineHeight: CGFloat = 18
    private var topPadding: CGFloat = 6
    private var scrollOffsetY: CGFloat = 0
    private var fontSize: CGFloat = 11.5
    private var typography: AgentPaneTypography = .default
    private var colorScheme: MarkdownColorScheme = .santtyDark
    private var lineNumberDigits: Int = 2

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func configure(
        document: AgentDiffDocument,
        lineHeight: CGFloat,
        topPadding: CGFloat,
        fontSize: CGFloat,
        typography: AgentPaneTypography = .default,
        scheme: MarkdownColorScheme
    ) {
        self.document = document
        self.lineHeight = max(12, lineHeight)
        self.topPadding = topPadding
        self.fontSize = fontSize
        self.typography = typography
        self.colorScheme = scheme
        let maxNum = max(document.maxOldLineNumber, document.maxNewLineNumber)
        self.lineNumberDigits = max(2, String(max(1, maxNum)).count)
        needsDisplay = true
    }

    func updateScrollOffsetY(_ offsetY: CGFloat) {
        guard abs(scrollOffsetY - offsetY) > 0.25 else { return }
        scrollOffsetY = offsetY
        needsDisplay = true
    }

    static func requiredWidth(for document: AgentDiffDocument, fontSize: CGFloat) -> CGFloat {
        let signColWidth = ceil(fontSize * 1.45) + 6
        guard document.hasLineNumbers else {
            return max(22, signColWidth)
        }
        let maxNum = max(document.maxOldLineNumber, document.maxNewLineNumber)
        let digits = max(2, String(max(1, maxNum)).count)
        let charWidth = ceil(fontSize * 0.62)
        let numColWidth = CGFloat(digits) * charWidth + 6
        return ceil(numColWidth * 2 + signColWidth + 8)
    }

    private func diffTintColor(from accent: NSColor, alpha: CGFloat) -> NSColor {
        let srgb = accent.usingColorSpace(.sRGB) ?? accent
        return NSColor(
            srgbRed: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            alpha: alpha
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let document, !document.lines.isEmpty else { return }
        let clipRect = dirtyRect.intersection(bounds)
        guard !clipRect.isEmpty else { return }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath.clip(bounds)

        let width = bounds.width
        let gutterBg = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14)
        gutterBg.setFill()
        clipRect.fill(using: .sourceOver)

        let firstVisible = max(0, Int(floor((clipRect.minY + scrollOffsetY - topPadding) / lineHeight)))
        let lastVisible = min(document.lines.count - 1, Int(ceil((clipRect.maxY + scrollOffsetY - topPadding) / lineHeight)))

        let numFont = typography.monospacedDigitFont(ofSize: max(9.5, fontSize - 1), weight: .regular)
        let signFont = typography.codeFont(ofSize: fontSize, weight: .semibold)
        let numParagraph = NSMutableParagraphStyle()
        numParagraph.alignment = .right
        let signParagraph = NSMutableParagraphStyle()
        signParagraph.alignment = .center

        let mutedNumColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.34)
        let addedNumColor = diffTintColor(from: colorScheme.diffAddedText, alpha: 0.78)
        let removedNumColor = diffTintColor(from: colorScheme.diffRemovedText, alpha: 0.78)
        let addedRowBg = diffTintColor(from: colorScheme.diffAddedText, alpha: 0.16)
        let removedRowBg = diffTintColor(from: colorScheme.diffRemovedText, alpha: 0.17)
        let hunkBg = diffTintColor(from: colorScheme.diffHunkText, alpha: 0.07)
        let fileHeaderBg = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.035)
        let dividerColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)

        let signColW = ceil(fontSize * 1.45) + 4
        let signX = width - signColW - 1
        let numAreaW = max(0, signX - 6)
        let halfNumW = floor((numAreaW - 4) / 2)
        let numTextHeight = ceil(numFont.ascender - numFont.descender)
        let signTextHeight = ceil(signFont.ascender - signFont.descender)

        if firstVisible <= lastVisible {
            for idx in firstVisible...lastVisible {
                let line = document.lines[idx]
                let rowY = topPadding + CGFloat(idx) * lineHeight - scrollOffsetY
                let rowRect = NSRect(x: 0, y: rowY, width: width, height: lineHeight)
                guard rowRect.intersects(clipRect) else { continue }

                switch line.kind {
                case .added:
                    addedRowBg.setFill()
                    rowRect.fill(using: .sourceOver)
                    diffTintColor(from: colorScheme.diffAddedText, alpha: 0.85).setFill()
                    NSRect(x: 0, y: rowY, width: 2, height: lineHeight).fill(using: .sourceOver)

                case .removed:
                    removedRowBg.setFill()
                    rowRect.fill(using: .sourceOver)
                    diffTintColor(from: colorScheme.diffRemovedText, alpha: 0.85).setFill()
                    NSRect(x: 0, y: rowY, width: 2, height: lineHeight).fill(using: .sourceOver)

                case .hunkSeparator:
                    hunkBg.setFill()
                    rowRect.fill(using: .sourceOver)
                    dividerColor.setFill()
                    NSRect(x: 0, y: rowY, width: width, height: 0.5).fill(using: .sourceOver)
                    NSRect(x: 0, y: rowRect.maxY - 0.5, width: width, height: 0.5).fill(using: .sourceOver)

                case .fileHeader:
                    fileHeaderBg.setFill()
                    rowRect.fill(using: .sourceOver)
                    dividerColor.setFill()
                    if idx > 0 {
                        NSRect(x: 0, y: rowY, width: width, height: 1).fill(using: .sourceOver)
                    }
                    NSRect(x: 0, y: rowRect.maxY - 1, width: width, height: 1).fill(using: .sourceOver)

                case .truncated:
                    fileHeaderBg.setFill()
                    rowRect.fill(using: .sourceOver)

                case .context:
                    break
                }

                // Draw old/new line numbers when available
                if document.hasLineNumbers,
                   line.kind == .context || line.kind == .added || line.kind == .removed {
                    let numColor: NSColor = switch line.kind {
                    case .added: addedNumColor
                    case .removed: removedNumColor
                    default: mutedNumColor
                    }
                    let numAttrs: [NSAttributedString.Key: Any] = [
                        .font: numFont,
                        .foregroundColor: numColor,
                        .paragraphStyle: numParagraph,
                    ]
                    let numY = rowY + floor((lineHeight - numTextHeight) / 2)
                    if let oldNum = line.oldLineNumber {
                        NSString(string: "\(oldNum)").draw(
                            in: NSRect(x: 4, y: numY, width: halfNumW, height: numTextHeight + 2),
                            withAttributes: numAttrs
                        )
                    }
                    if let newNum = line.newLineNumber {
                        NSString(string: "\(newNum)").draw(
                            in: NSRect(x: 4 + halfNumW + 4, y: numY, width: halfNumW, height: numTextHeight + 2),
                            withAttributes: numAttrs
                        )
                    }
                }

                // Draw +/- semantic sign
                let sign: String?
                let signColor: NSColor
                switch line.kind {
                case .added:
                    sign = "+"
                    signColor = colorScheme.diffAddedText
                case .removed:
                    sign = "-"
                    signColor = colorScheme.diffRemovedText
                case .hunkSeparator:
                    sign = "⋯"
                    signColor = colorScheme.diffHunkText.withAlphaComponent(0.75)
                case .fileHeader:
                    sign = nil
                    signColor = mutedNumColor
                    if let path = line.filePath {
                        let iconSize = min(13, max(10, floor(lineHeight * 0.65)))
                        let icon = AgentFileIconRenderer.image(for: AgentFileIconKind.resolve(for: path), pointSize: iconSize)
                        let iconRect = NSRect(
                            x: floor((width - iconSize) / 2),
                            y: rowY + floor((lineHeight - iconSize) / 2),
                            width: iconSize,
                            height: iconSize
                        )
                        icon.draw(in: iconRect)
                    }
                default:
                    sign = nil
                    signColor = mutedNumColor
                }

                if let sign {
                    let signAttrs: [NSAttributedString.Key: Any] = [
                        .font: signFont,
                        .foregroundColor: signColor,
                        .paragraphStyle: signParagraph,
                    ]
                    let signY = rowY + floor((lineHeight - signTextHeight) / 2)
                    NSString(string: sign).draw(
                        in: NSRect(x: signX, y: signY, width: signColW, height: signTextHeight + 2),
                        withAttributes: signAttrs
                    )
                }
            }
        }

        // Right separator between gutter and code view
        dividerColor.setFill()
        NSRect(x: width - 1, y: clipRect.minY, width: 1, height: clipRect.height).fill(using: .sourceOver)
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Unified Reusable Diff Viewer Card

/// Lightweight, high-performance native AppKit Diff Viewer card reused by both
/// Timeline tool calls and Permission Approval previews.
@MainActor
final class AgentDiffViewerView: NSView {
    enum PresentationStyle: Equatable {
        /// Standard expandable card inside Timeline rows (includes optional `Raw` toggle & `Copy`).
        case timelineCard
        /// Compact preview embedded inside `AgentApprovalPanelView`.
        case approvalPreview
        /// Full-height diff inspector embedded inside `AgentTurnDiffReviewController`.
        case reviewPane
    }

    private let presentationStyle: PresentationStyle
    private let cardView = FlippedContainerView()
    private let headerBar = FlippedContainerView()
    private let headerDivider = NSView()
    private let fileIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")
    private let rawToggleButton = NSButton(title: "Raw", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)

    private let diffContainer = FlippedContainerView()
    private let gutterView = AgentDiffGutterView()
    private let codeScrollView: NSScrollView
    private let codeTextView = AgentDiffCodeTextView()

    private let rawScrollView = AgentPassthroughScrollView()
    private let rawTextView = SelectableDisplayTextView()

    private var document: AgentDiffDocument?
    private var rawDetailProvider: (() -> NSAttributedString)?
    private var rawPlainText: String = ""
    private var hasRawToggle = false
    private(set) var isShowingRaw = false
    private var typography: AgentPaneTypography = .default
    private var colorScheme: MarkdownColorScheme = .santtyDark
    private var cachedAttributedCode: NSAttributedString?
    private var cachedLineOffsets: [Int] = []
    private var cachedCodeWidth: CGFloat = 0
    private var cachedDocSignature: Int = 0
    private var cachedFontSize: CGFloat = 0
    private var cachedTypography: AgentPaneTypography?
    private var cachedSchemeID: MarkdownColorSchemeID?

    var onFocusClick: (() -> Void)? {
        didSet {
            codeTextView.onFocusClick = onFocusClick
            rawTextView.onFocusClick = onFocusClick
        }
    }
    var onReturnFocusToComposer: (() -> Void)? {
        didSet {
            codeTextView.onReturnFocusToComposer = onReturnFocusToComposer
            rawTextView.onReturnFocusToComposer = onReturnFocusToComposer
        }
    }
    var onToggleRawMode: ((Bool) -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(frame frameRect: NSRect = .zero, presentationStyle: PresentationStyle = .timelineCard) {
        self.presentationStyle = presentationStyle
        codeScrollView = presentationStyle == .reviewPane ? NSScrollView() : AgentPassthroughScrollView()
        super.init(frame: frameRect)
        configureSubviews()
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func configureSubviews() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        cardView.wantsLayer = true
        cardView.clipsToBounds = true
        cardView.layer?.cornerRadius = (presentationStyle == .reviewPane) ? 0 : 10
        cardView.layer?.masksToBounds = true
        addSubview(cardView)

        diffContainer.wantsLayer = true
        diffContainer.clipsToBounds = true
        diffContainer.layer?.masksToBounds = true
        diffContainer.layer?.backgroundColor = NSColor.clear.cgColor
        cardView.addSubview(diffContainer)

        gutterView.wantsLayer = true
        gutterView.codeScrollView = codeScrollView
        gutterView.clipsToBounds = true
        gutterView.layer?.masksToBounds = true
        gutterView.layer?.backgroundColor = NSColor.clear.cgColor
        diffContainer.addSubview(gutterView)

        codeScrollView.drawsBackground = false
        codeScrollView.backgroundColor = .clear
        codeScrollView.contentView.drawsBackground = false
        codeScrollView.contentView.backgroundColor = .clear
        codeScrollView.borderType = .noBorder
        codeScrollView.hasHorizontalScroller = true
        codeScrollView.hasVerticalScroller = true
        codeScrollView.autohidesScrollers = true
        codeScrollView.scrollerStyle = .overlay
        codeScrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(codeScrollBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: codeScrollView.contentView
        )

        codeTextView.isHorizontallyResizable = true
        codeTextView.isVerticallyResizable = true
        codeTextView.textContainer?.widthTracksTextView = false
        codeTextView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        codeScrollView.documentView = codeTextView
        diffContainer.addSubview(codeScrollView)

        rawScrollView.drawsBackground = false
        rawScrollView.backgroundColor = .clear
        rawScrollView.contentView.drawsBackground = false
        rawScrollView.contentView.backgroundColor = .clear
        rawScrollView.borderType = .noBorder
        rawScrollView.hasHorizontalScroller = false
        rawScrollView.hasVerticalScroller = true
        rawScrollView.autohidesScrollers = true
        rawScrollView.scrollerStyle = .overlay
        rawScrollView.isHidden = true

        rawTextView.isVerticallyResizable = true
        rawTextView.isHorizontallyResizable = false
        rawTextView.textContainer?.widthTracksTextView = true
        rawScrollView.documentView = rawTextView
        cardView.addSubview(rawScrollView)

        // Add headerBar last so it always sits cleanly above body content as one unified bar.
        headerBar.wantsLayer = true
        headerBar.clipsToBounds = true
        headerBar.layer?.masksToBounds = true
        cardView.addSubview(headerBar)

        headerDivider.wantsLayer = true
        headerBar.addSubview(headerDivider)

        fileIconView.unregisterDraggedTypes()
        fileIconView.imageScaling = .scaleProportionallyDown
        headerBar.addSubview(fileIconView)

        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        headerBar.addSubview(titleLabel)

        statsLabel.lineBreakMode = .byClipping
        statsLabel.maximumNumberOfLines = 1
        statsLabel.isEditable = false
        statsLabel.isSelectable = false
        headerBar.addSubview(statsLabel)

        rawToggleButton.isBordered = false
        rawToggleButton.refusesFirstResponder = true
        rawToggleButton.wantsLayer = true
        rawToggleButton.layer?.cornerRadius = 4
        rawToggleButton.target = self
        rawToggleButton.action = #selector(toggleRawTapped)
        rawToggleButton.isHidden = true
        headerBar.addSubview(rawToggleButton)

        copyButton.isBordered = false
        copyButton.wantsLayer = presentationStyle == .reviewPane
        copyButton.refusesFirstResponder = true
        copyButton.target = self
        copyButton.action = #selector(copyTapped)
        headerBar.addSubview(copyButton)
    }

    func configure(
        diffs: [AgentFileDiff],
        typography: AgentPaneTypography = .default,
        isShowingRaw: Bool = false,
        rawDetailProvider: (() -> NSAttributedString)? = nil
    ) {
        let doc = AgentDiffEngine.buildDocument(from: diffs)
        configure(
            document: doc,
            typography: typography,
            isShowingRaw: isShowingRaw,
            rawDetailProvider: rawDetailProvider
        )
    }

    func configure(
        document: AgentDiffDocument,
        typography: AgentPaneTypography = .default,
        isShowingRaw: Bool = false,
        rawDetailProvider: (() -> NSAttributedString)? = nil
    ) {
        self.document = document
        self.typography = typography
        self.colorScheme = MarkdownColorScheme.current
        self.rawDetailProvider = rawDetailProvider
        self.hasRawToggle = (presentationStyle == .timelineCard && rawDetailProvider != nil)
        self.isShowingRaw = hasRawToggle && isShowingRaw

        let fontSize = Self.codeFontSize(for: typography, style: presentationStyle)
        let lineH = Self.lineHeight(for: typography, style: presentationStyle)
        let topPad = Self.verticalCodePadding

        // Header metadata
        let headerFont = typography.codeFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        titleLabel.font = headerFont
        titleLabel.textColor = colorScheme.primaryText

        if document.files.count == 1, let file = document.files.first {
            let iconSize = max(12, ceil(typography.codeHeaderFontSize * 1.15))
            fileIconView.image = AgentFileIconRenderer.image(
                for: AgentFileIconKind.resolve(for: file.path),
                pointSize: iconSize
            )
            fileIconView.isHidden = false
            titleLabel.stringValue = Self.compactDisplayPath(file.path)
            titleLabel.toolTip = file.path
        } else if document.files.count > 1 {
            let iconSize = max(12, ceil(typography.codeHeaderFontSize * 1.15))
            fileIconView.image = AgentFileIconRenderer.image(for: .generic, pointSize: iconSize)
            fileIconView.isHidden = false
            titleLabel.stringValue = "\(document.files.count) files changed"
            titleLabel.toolTip = document.files.map(\.path).joined(separator: "\n")
        } else {
            fileIconView.isHidden = true
            titleLabel.stringValue = "Diff"
            titleLabel.toolTip = nil
        }

        statsLabel.attributedStringValue = Self.attributedStats(
            document.stats,
            fontSize: typography.codeHeaderFontSize,
            typography: typography,
            scheme: colorScheme
        )

        rawToggleButton.isHidden = !hasRawToggle
        rawToggleButton.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        rawToggleButton.title = "Raw"

        copyButton.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        copyButton.title = "Copy"

        // Build highlighted code text only when doc/typography/scheme changed
        var sigHasher = Hasher()
        sigHasher.combine(document.copyablePatch)
        sigHasher.combine(document.lines.count)
        sigHasher.combine(document.files.map(\.path))
        let signature = sigHasher.finalize()

        if cachedAttributedCode == nil
            || cachedDocSignature != signature
            || abs(cachedFontSize - fontSize) > 0.01
            || cachedTypography != typography
            || cachedSchemeID != colorScheme.id
        {
            let built = Self.buildCodeAttributedString(
                for: document,
                fontSize: fontSize,
                lineHeight: lineH,
                typography: typography,
                scheme: colorScheme
            )
            cachedAttributedCode = built.attributed
            cachedLineOffsets = built.lineOffsets
            cachedCodeWidth = built.maxLineWidth
            cachedDocSignature = signature
            cachedFontSize = fontSize
            cachedTypography = typography
            cachedSchemeID = colorScheme.id
        }

        gutterView.configure(
            document: document,
            lineHeight: lineH,
            topPadding: topPad,
            fontSize: fontSize,
            typography: typography,
            scheme: colorScheme
        )

        if let attributed = cachedAttributedCode {
            codeTextView.configure(
                lines: document.lines,
                lineCharOffsets: cachedLineOffsets,
                attributedText: attributed,
                lineHeight: lineH,
                topPadding: topPad,
                horizontalInset: Self.codeHorizontalInset,
                scheme: colorScheme
            )
        }

        applyViewMode()
        updateColors()
        needsLayout = true
    }

    func updateTheme() {
        guard let document else { return }
        configure(
            document: document,
            typography: typography,
            isShowingRaw: isShowingRaw,
            rawDetailProvider: rawDetailProvider
        )
    }

    private func applyViewMode() {
        diffContainer.isHidden = isShowingRaw
        rawScrollView.isHidden = !isShowingRaw
        if isShowingRaw, let provider = rawDetailProvider {
            let attr = provider()
            rawPlainText = attr.string
            rawTextView.applyMarkdownColorScheme(colorScheme)
            rawTextView.setAttributedContent(attr)
        }
        updateRawButtonAppearance()
    }

    @objc private func codeScrollBoundsDidChange() {
        gutterView.updateScrollOffsetY(codeScrollView.contentView.bounds.origin.y)
    }

    @objc private func toggleRawTapped() {
        guard hasRawToggle else { return }
        onFocusClick?()
        isShowingRaw.toggle()
        applyViewMode()
        onToggleRawMode?(isShowingRaw)
        needsLayout = true
        onReturnFocusToComposer?()
    }

    @objc private func copyTapped() {
        onFocusClick?()
        let textToCopy: String
        if isShowingRaw {
            textToCopy = rawPlainText
        } else {
            textToCopy = document?.copyablePatch ?? ""
        }
        guard !textToCopy.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(textToCopy, forType: .string)
        copyButton.title = "Copied"
        onReturnFocusToComposer?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.title = "Copy"
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let scheme = MarkdownColorScheme.current
        self.colorScheme = scheme
        let cardBgAlpha: CGFloat
        switch presentationStyle {
        case .approvalPreview: cardBgAlpha = 0.035
        case .timelineCard: cardBgAlpha = 0.025
        case .reviewPane: cardBgAlpha = 0.0
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: cardBgAlpha).cgColor
            cardView.layer?.borderWidth = (presentationStyle == .reviewPane) ? 0 : 1
            cardView.layer?.borderColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08).cgColor
            headerBar.layer?.backgroundColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: presentationStyle == .reviewPane ? 0.025 : 0.03).cgColor
            headerDivider.layer?.backgroundColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07).cgColor
        }
        titleLabel.textColor = scheme.primaryText.withAlphaComponent(0.92)
        copyButton.contentTintColor = scheme.secondaryText
        updateRawButtonAppearance()
    }

    var reviewButtons: [NSButton] { [rawToggleButton, copyButton] }

    var verticalScrollOffset: CGFloat {
        let scrollView = isShowingRaw ? rawScrollView : codeScrollView
        return scrollView.contentView.bounds.origin.y
    }

    func scrollToTop() {
        let scrollView = isShowingRaw ? rawScrollView : codeScrollView
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        if !isShowingRaw {
            gutterView.updateScrollOffsetY(0)
        }
    }

    func scrollVertically(byLines lineDelta: CGFloat) {
        let scrollView = isShowingRaw ? rawScrollView : codeScrollView
        guard let docView = scrollView.documentView else { return }
        let lineH = Self.lineHeight(for: typography, style: presentationStyle)
        let currentOrigin = scrollView.contentView.bounds.origin
        let visibleH = scrollView.contentView.bounds.height
        let maxY = max(0, docView.bounds.height - visibleH)
        let targetY = min(maxY, max(0, currentOrigin.y + lineDelta * lineH))
        scrollView.contentView.scroll(to: NSPoint(x: currentOrigin.x, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        if !isShowingRaw {
            gutterView.updateScrollOffsetY(targetY)
        }
    }

    private func updateRawButtonAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isShowingRaw {
                rawToggleButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
                rawToggleButton.contentTintColor = colorScheme.primaryText
            } else {
                rawToggleButton.layer?.backgroundColor = NSColor.clear.cgColor
                rawToggleButton.contentTintColor = colorScheme.secondaryText
            }
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        cardView.frame = bounds

        let headerH = Self.headerHeight(for: typography, style: presentationStyle)
        headerBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: headerH)
        headerDivider.frame = NSRect(x: 0, y: headerH - 1, width: bounds.width, height: 1)

        // Header right buttons
        let btnH = max(18, ceil(headerH - 8))
        if presentationStyle == .reviewPane {
            for button in reviewButtons {
                button.layer?.cornerRadius = btnH / 2
            }
        }
        let copyW = ceil(48 * typography.chromeScale)
        var rightCursor = bounds.width - 8 - copyW
        copyButton.frame = NSRect(x: rightCursor, y: floor((headerH - btnH) / 2), width: copyW, height: btnH)

        if !rawToggleButton.isHidden {
            let rawW = ceil(38 * typography.chromeScale)
            rightCursor -= (rawW + 6)
            rawToggleButton.frame = NSRect(x: rightCursor, y: floor((headerH - btnH) / 2), width: rawW, height: btnH)
        }

        // Header stats pill right next to title or before buttons
        let statsSize = statsLabel.attributedStringValue.size()
        let statsW = ceil(statsSize.width) + 4
        let statsH = max(15, ceil(typography.codeHeaderFontSize + 4))

        // Header left icon + title
        var leftCursor: CGFloat = 10
        if !fileIconView.isHidden {
            let iconSize = max(12, ceil(typography.codeHeaderFontSize * 1.15))
            fileIconView.frame = NSRect(
                x: leftCursor,
                y: floor((headerH - iconSize) / 2),
                width: iconSize,
                height: iconSize
            )
            leftCursor += iconSize + 6
        }

        let titleH = max(16, ceil(typography.codeHeaderFontSize + 5))
        let maxTitleAndStatsW = max(20, rightCursor - leftCursor - 10)
        let naturalTitleW = ceil(titleLabel.attributedStringValue.size().width) + 4
        let availableTitleW = max(20, maxTitleAndStatsW - statsW - (statsW > 4 ? 8 : 0))
        let titleW = min(naturalTitleW, availableTitleW)
        titleLabel.frame = NSRect(
            x: leftCursor,
            y: floor((headerH - titleH) / 2),
            width: titleW,
            height: titleH
        )
        statsLabel.frame = NSRect(
            x: titleLabel.frame.maxX + 8,
            y: floor((headerH - statsH) / 2),
            width: min(statsW, max(0, rightCursor - titleLabel.frame.maxX - 10)),
            height: statsH
        )

        // Body area
        let bodyFrame = NSRect(x: 0, y: headerH, width: bounds.width, height: max(12, bounds.height - headerH))
        diffContainer.frame = bodyFrame

        if !diffContainer.isHidden, let document {
            let fontSize = Self.codeFontSize(for: typography, style: presentationStyle)
            let lineH = Self.lineHeight(for: typography, style: presentationStyle)
            let gutterW = AgentDiffGutterView.requiredWidth(for: document, fontSize: fontSize)
            gutterView.frame = NSRect(x: 0, y: 0, width: gutterW, height: bodyFrame.height)

            let scrollFrame = NSRect(
                x: gutterW,
                y: 0,
                width: max(20, bodyFrame.width - gutterW),
                height: bodyFrame.height
            )
            codeScrollView.frame = scrollFrame

            let contentH = max(
                scrollFrame.height,
                Self.verticalCodePadding * 2 + CGFloat(max(1, document.lines.count)) * lineH
            )
            let contentW = max(scrollFrame.width, cachedCodeWidth + Self.codeHorizontalInset * 2 + 12)
            codeTextView.frame = NSRect(x: 0, y: 0, width: contentW, height: contentH)
            codeTextView.textContainer?.containerSize = NSSize(
                width: max(scrollFrame.width, contentW - Self.codeHorizontalInset * 2),
                height: .greatestFiniteMagnitude
            )
            gutterView.updateScrollOffsetY(codeScrollView.contentView.bounds.origin.y)
        }

        if !rawScrollView.isHidden {
            let insetX: CGFloat = 10
            let insetY: CGFloat = 8
            let scrollFrame = NSRect(
                x: insetX,
                y: bodyFrame.minY + insetY,
                width: max(20, bodyFrame.width - insetX * 2),
                height: max(12, bodyFrame.height - insetY * 2)
            )
            rawScrollView.frame = scrollFrame
            let measuredH: CGFloat
            if let attr = rawTextView.textStorage, attr.length > 0 {
                measuredH = SelectableDisplayTextView.measureHeight(for: attr, width: scrollFrame.width)
            } else {
                measuredH = scrollFrame.height
            }
            rawTextView.frame = NSRect(x: 0, y: 0, width: scrollFrame.width, height: max(scrollFrame.height, measuredH))
            rawTextView.textContainer?.containerSize = NSSize(width: scrollFrame.width, height: .greatestFiniteMagnitude)
        }
    }

    // MARK: - Metrics & O(1) Height Sizing

    private static let verticalCodePadding: CGFloat = 6
    private static let codeHorizontalInset: CGFloat = 10

    static func headerHeight(for typography: AgentPaneTypography, style: PresentationStyle) -> CGFloat {
        let base: CGFloat
        switch style {
        case .approvalPreview: base = 26
        case .timelineCard: base = 28
        case .reviewPane: base = 32
        }
        return ceil(base * typography.chromeScale)
    }

    static func codeFontSize(for typography: AgentPaneTypography, style: PresentationStyle) -> CGFloat {
        switch style {
        case .approvalPreview:
            return max(10.5, typography.toolDetailMonoFontSize)
        case .timelineCard:
            return typography.toolDetailMonoFontSize
        case .reviewPane:
            return typography.codeFontSize
        }
    }

    static func lineHeight(for typography: AgentPaneTypography, style: PresentationStyle) -> CGFloat {
        let fontSize = codeFontSize(for: typography, style: style)
        return max(16, ceil(fontSize * 1.58))
    }

    static func defaultMaxHeight(for typography: AgentPaneTypography, style: PresentationStyle) -> CGFloat {
        let base: CGFloat = (style == .approvalPreview) ? 220 : 360
        return ceil(base * max(1, typography.scale))
    }

    static func requiredHeight(
        diffs: [AgentFileDiff],
        style: PresentationStyle = .timelineCard,
        isShowingRaw: Bool = false,
        rawAttributedText: NSAttributedString? = nil,
        width: CGFloat = 600,
        typography: AgentPaneTypography = .default,
        maxHeightOverride: CGFloat? = nil
    ) -> CGFloat {
        let doc = AgentDiffEngine.buildDocument(from: diffs)
        return requiredHeight(
            document: doc,
            style: style,
            isShowingRaw: isShowingRaw,
            rawAttributedText: rawAttributedText,
            width: width,
            typography: typography,
            maxHeightOverride: maxHeightOverride
        )
    }

    static func requiredHeight(
        document: AgentDiffDocument,
        style: PresentationStyle = .timelineCard,
        isShowingRaw: Bool = false,
        rawAttributedText: NSAttributedString? = nil,
        width: CGFloat = 600,
        typography: AgentPaneTypography = .default,
        maxHeightOverride: CGFloat? = nil
    ) -> CGFloat {
        let headerH = headerHeight(for: typography, style: style)
        let maxH = maxHeightOverride ?? defaultMaxHeight(for: typography, style: style)

        if isShowingRaw, let rawAttributedText {
            let textW = max(40, width - 20)
            let bodyH = SelectableDisplayTextView.measureHeight(for: rawAttributedText, width: textW)
            return min(maxH, max(headerH + 34, headerH + bodyH + 18))
        }

        let lineH = lineHeight(for: typography, style: style)
        let lineCount = max(1, document.lines.count)
        let bodyH = verticalCodePadding * 2 + CGFloat(lineCount) * lineH + 4
        return min(maxH, max(headerH + lineH + verticalCodePadding * 2, headerH + bodyH))
    }

    // MARK: - Formatting Helpers

    static func attributedStats(
        _ stats: AgentDiffStats,
        fontSize: CGFloat,
        typography: AgentPaneTypography = .default,
        scheme: MarkdownColorScheme
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        guard !stats.isEmpty else { return out }
        let font = typography.monospacedDigitFont(ofSize: fontSize, weight: .medium)
        if stats.added > 0 {
            out.append(NSAttributedString(string: "+\(stats.added)", attributes: [
                .font: font,
                .foregroundColor: scheme.diffAddedText,
            ]))
        }
        if stats.removed > 0 {
            if out.length > 0 {
                out.append(NSAttributedString(string: " ", attributes: [.font: font]))
            }
            out.append(NSAttributedString(string: "-\(stats.removed)", attributes: [
                .font: font,
                .foregroundColor: scheme.diffRemovedText,
            ]))
        }
        return out
    }

    private static func compactDisplayPath(_ path: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        if components.count <= 3 {
            return path
        }
        return components.suffix(3).joined(separator: "/")
    }

    private struct BuiltCode {
        let attributed: NSAttributedString
        let lineOffsets: [Int]
        let maxLineWidth: CGFloat
    }

    private static func buildCodeAttributedString(
        for document: AgentDiffDocument,
        fontSize: CGFloat,
        lineHeight: CGFloat,
        typography: AgentPaneTypography,
        scheme: MarkdownColorScheme
    ) -> BuiltCode {
        let out = NSMutableAttributedString()
        var offsets: [Int] = []
        offsets.reserveCapacity(document.lines.count)

        let monoFont = typography.codeFont(ofSize: fontSize, weight: .regular)
        let metaFont = typography.codeFont(ofSize: max(10, fontSize - 0.5), weight: .medium)
        let glyphHeight = monoFont.ascender - monoFont.descender
        let baselineOffset = floor((lineHeight - glyphHeight) / 2)

        let fixedParagraph = NSMutableParagraphStyle()
        fixedParagraph.minimumLineHeight = lineHeight
        fixedParagraph.maximumLineHeight = lineHeight
        fixedParagraph.lineSpacing = 0

        let charAdvance = NSAttributedString(string: "M", attributes: [.font: monoFont]).size().width
        var maxWidth: CGFloat = 0

        for (idx, line) in document.lines.enumerated() {
            offsets.append(out.length)

            switch line.kind {
            case .context, .added, .removed:
                let highlighted: NSMutableAttributedString
                if line.text.isEmpty {
                    highlighted = NSMutableAttributedString(string: "")
                } else {
                    highlighted = NSMutableAttributedString(attributedString: LightweightCodeHighlighter.highlight(
                        line.text,
                        language: line.language,
                        fontSize: fontSize,
                        fontFamily: typography.codeFontFamily,
                        scheme: scheme
                    ))
                }
                let fullRange = NSRange(location: 0, length: highlighted.length)
                highlighted.addAttributes([
                    .paragraphStyle: fixedParagraph,
                    .baselineOffset: baselineOffset,
                ], range: fullRange)
                if line.kind == .context, fullRange.length > 0 {
                    // Keep unchanged context lines crisp while letting changed lines stand out.
                    highlighted.enumerateAttribute(.foregroundColor, in: fullRange, options: []) { value, range, _ in
                        if let color = value as? NSColor {
                            highlighted.addAttribute(
                                .foregroundColor,
                                value: color.withAlphaComponent(color.alphaComponent * 0.86),
                                range: range
                            )
                        }
                    }
                }
                out.append(highlighted)
                maxWidth = max(maxWidth, CGFloat((line.text as NSString).length) * charAdvance)

            case .hunkSeparator:
                let text = line.text
                out.append(NSAttributedString(string: text, attributes: [
                    .font: metaFont,
                    .foregroundColor: scheme.diffHunkText.withAlphaComponent(0.85),
                    .paragraphStyle: fixedParagraph,
                    .baselineOffset: baselineOffset,
                ]))
                maxWidth = max(maxWidth, CGFloat((text as NSString).length) * charAdvance)

            case .fileHeader:
                let displayPath = compactDisplayPath(line.filePath ?? line.text)
                let attr = NSMutableAttributedString(string: displayPath, attributes: [
                    .font: metaFont,
                    .foregroundColor: scheme.primaryText,
                    .paragraphStyle: fixedParagraph,
                    .baselineOffset: baselineOffset,
                ])
                if let stats = line.fileStats, !stats.isEmpty {
                    attr.append(NSAttributedString(string: "  ", attributes: [
                        .font: metaFont,
                        .paragraphStyle: fixedParagraph,
                        .baselineOffset: baselineOffset,
                    ]))
                    let statsAttr = NSMutableAttributedString(attributedString: attributedStats(
                        stats,
                        fontSize: max(10, fontSize - 0.5),
                        typography: typography,
                        scheme: scheme
                    ))
                    statsAttr.addAttributes([
                        .paragraphStyle: fixedParagraph,
                        .baselineOffset: baselineOffset,
                    ], range: NSRange(location: 0, length: statsAttr.length))
                    attr.append(statsAttr)
                }
                out.append(attr)
                maxWidth = max(maxWidth, ceil(attr.size().width))

            case .truncated:
                out.append(NSAttributedString(string: line.text, attributes: [
                    .font: metaFont,
                    .foregroundColor: scheme.secondaryText,
                    .paragraphStyle: fixedParagraph,
                    .baselineOffset: baselineOffset,
                ]))
                maxWidth = max(maxWidth, CGFloat((line.text as NSString).length) * charAdvance)
            }

            if idx < document.lines.count - 1 {
                out.append(NSAttributedString(string: "\n", attributes: [
                    .font: monoFont,
                    .paragraphStyle: fixedParagraph,
                    .baselineOffset: baselineOffset,
                ]))
            }
        }

        return BuiltCode(attributed: out, lineOffsets: offsets, maxLineWidth: maxWidth)
    }
}
