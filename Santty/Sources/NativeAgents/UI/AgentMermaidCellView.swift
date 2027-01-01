import AppKit

/// Timeline card cell that renders Mermaid fenced code blocks natively via `MermaidDiagramRenderer`.
/// Streams as syntax-highlighted source until the fence closes, then renders an inline diagram with
/// Code/Diagram toggling, full-window interactive lightbox zoom/pan, and graceful fallback on errors
/// or unsupported Mermaid diagram types.
@MainActor
final class AgentMermaidCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentMermaidCell")

    private final class DiagramSurfaceView: NSView {
        var onClick: (() -> Void)?
        var onContextMenuCopyImage: (() -> Void)?
        var onContextMenuCopySVG: (() -> Void)?
        var onContextMenuCopySource: (() -> Void)?
        var onContextMenuToggleCode: (() -> Void)?
        var onContextMenuExpand: (() -> Void)?

        let imageView = NSImageView()

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { false }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.imageAlignment = .alignCenter
            imageView.unregisterDraggedTypes()
            addSubview(imageView)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func resetCursorRects() {
            super.resetCursorRects()
            if imageView.image != nil {
                addCursorRect(bounds, cursor: .pointingHand)
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.type == .leftMouseDown, imageView.image != nil {
                onClick?()
                return
            }
            super.mouseDown(with: event)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard imageView.image != nil else { return nil }
            let menu = NSMenu()
            let expand = NSMenuItem(title: "Open Interactive Preview", action: #selector(handleExpand), keyEquivalent: "")
            expand.target = self
            menu.addItem(expand)

            let viewCode = NSMenuItem(title: "View Source Code", action: #selector(handleToggleCode), keyEquivalent: "")
            viewCode.target = self
            menu.addItem(viewCode)

            menu.addItem(.separator())

            let copyImage = NSMenuItem(title: "Copy Image", action: #selector(handleCopyImage), keyEquivalent: "")
            copyImage.target = self
            menu.addItem(copyImage)

            let copySVG = NSMenuItem(title: "Copy SVG", action: #selector(handleCopySVG), keyEquivalent: "")
            copySVG.target = self
            menu.addItem(copySVG)

            let copySource = NSMenuItem(title: "Copy Mermaid Code", action: #selector(handleCopySource), keyEquivalent: "")
            copySource.target = self
            menu.addItem(copySource)
            return menu
        }

        @objc private func handleExpand() { onContextMenuExpand?() }
        @objc private func handleToggleCode() { onContextMenuToggleCode?() }
        @objc private func handleCopyImage() { onContextMenuCopyImage?() }
        @objc private func handleCopySVG() { onContextMenuCopySVG?() }
        @objc private func handleCopySource() { onContextMenuCopySource?() }
    }

    private let cardView = FlippedContainerView()
    private let headerBar = FlippedContainerView()
    private let languageLabel = NSTextField(labelWithString: "")
    private let statusBadgeLabel = NSTextField(labelWithString: "")
    private let modeButton = NSButton(title: "Code", target: nil, action: nil)
    private let expandButton = NSButton(title: "", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)

    private let diagramSurface = DiagramSurfaceView()
    private let codeScrollView = AgentPassthroughScrollView()
    private let codeTextView = SelectableDisplayTextView()

    private var rowID = ""
    private var rawLanguage: String? = "mermaid"
    private var rawCode = ""
    private var isFinal = false
    private var isShowingRaw = false
    private var typography: AgentPaneTypography = .default
    private var indentLevel = 0
    private var currentOutcome: MermaidRenderOutcome?
    private var renderRequestToken: UInt64 = 0
    private var copiedResetWorkItem: DispatchWorkItem?

    var onFocusClick: (() -> Void)? { didSet { codeTextView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { codeTextView.onReturnFocusToComposer = onReturnFocusToComposer } }
    var onToggleRawMode: ((Bool) -> Void)?
    var onExpandDiagram: ((String, MarkdownColorScheme, String?) -> Void)?
    var onRenderCompleted: ((String) -> Void)?

    // Testing inspection hooks
    var isShowingDiagramForTesting: Bool { !diagramSurface.isHidden && diagramSurface.imageView.image != nil }
    var isShowingCodeForTesting: Bool { !codeScrollView.isHidden }
    var statusBadgeTextForTesting: String { statusBadgeLabel.isHidden ? "" : statusBadgeLabel.stringValue }
    var modeButtonTitleForTesting: String { modeButton.isHidden ? "" : modeButton.title }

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

        statusBadgeLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        statusBadgeLabel.textColor = SanttyColors.textSecondary.withAlphaComponent(0.78)
        statusBadgeLabel.lineBreakMode = .byTruncatingTail
        statusBadgeLabel.isHidden = true
        headerBar.addSubview(statusBadgeLabel)

        modeButton.isBordered = false
        modeButton.refusesFirstResponder = true
        modeButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        modeButton.contentTintColor = SanttyColors.textSecondary
        modeButton.target = self
        modeButton.action = #selector(toggleModeTapped)
        modeButton.isHidden = true
        headerBar.addSubview(modeButton)

        expandButton.isBordered = false
        expandButton.refusesFirstResponder = true
        expandButton.imagePosition = .imageOnly
        expandButton.imageScaling = .scaleProportionallyDown
        expandButton.contentTintColor = SanttyColors.textSecondary
        expandButton.toolTip = "Open interactive preview"
        expandButton.setAccessibilityLabel("Expand Mermaid diagram")
        expandButton.target = self
        expandButton.action = #selector(expandTapped)
        expandButton.isHidden = true
        headerBar.addSubview(expandButton)

        copyButton.isBordered = false
        copyButton.refusesFirstResponder = true
        copyButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        copyButton.contentTintColor = SanttyColors.textSecondary
        copyButton.target = self
        copyButton.action = #selector(copyCode)
        headerBar.addSubview(copyButton)

        diagramSurface.isHidden = true
        diagramSurface.onClick = { [weak self] in self?.expandTapped() }
        diagramSurface.onContextMenuExpand = { [weak self] in self?.expandTapped() }
        diagramSurface.onContextMenuToggleCode = { [weak self] in self?.toggleModeTapped() }
        diagramSurface.onContextMenuCopyImage = { [weak self] in self?.copyDiagramImage() }
        diagramSurface.onContextMenuCopySVG = { [weak self] in self?.copyDiagramSVG() }
        diagramSurface.onContextMenuCopySource = { [weak self] in self?.copyCode() }
        cardView.addSubview(diagramSurface)

        codeScrollView.drawsBackground = false
        codeScrollView.contentView.drawsBackground = false
        codeScrollView.borderType = .noBorder
        codeScrollView.hasHorizontalScroller = true
        codeScrollView.hasVerticalScroller = false
        codeScrollView.autohidesScrollers = true
        codeTextView.isHorizontallyResizable = true
        codeTextView.isVerticallyResizable = true
        codeTextView.textContainer?.widthTracksTextView = false
        codeTextView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        codeScrollView.documentView = codeTextView
        cardView.addSubview(codeScrollView)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        renderRequestToken &+= 1
        copiedResetWorkItem?.cancel()
        copiedResetWorkItem = nil
        copyButton.title = "Copy"
        currentOutcome = nil
        diagramSurface.imageView.image = nil
        diagramSurface.isHidden = true
        codeScrollView.isHidden = false
        statusBadgeLabel.isHidden = true
        statusBadgeLabel.toolTip = nil
        modeButton.isHidden = true
        expandButton.isHidden = true
    }

    func configure(
        rowID: String,
        language: String?,
        code: String,
        isFinal: Bool,
        isShowingRaw: Bool,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0
    ) {
        let contentChanged = self.rowID != rowID || self.rawCode != code
        self.rowID = rowID
        self.rawLanguage = language
        self.rawCode = code
        self.isFinal = isFinal
        self.isShowingRaw = isShowingRaw
        self.typography = typography
        self.indentLevel = indentLevel

        let scheme = MarkdownColorScheme.current
        codeTextView.applyMarkdownColorScheme(scheme)
        languageLabel.font = typography.codeFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        languageLabel.stringValue = (language?.isEmpty == false ? language! : "mermaid").lowercased()
        statusBadgeLabel.font = typography.bodyFont(ofSize: max(10, typography.codeHeaderFontSize - 0.5), weight: .regular)
        modeButton.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
        copyButton.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)

        let iconSize = max(11, floor(typography.chromeScaled(11.5)))
        expandButton.image = NSImage(
            systemSymbolName: "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: "Expand Mermaid diagram"
        )?.withSymbolConfiguration(.init(pointSize: iconSize, weight: .medium))

        if contentChanged {
            copiedResetWorkItem?.cancel()
            copiedResetWorkItem = nil
            copyButton.title = "Copy"
        }

        let highlighted = LightweightCodeHighlighter.highlight(
            code,
            language: language,
            fontSize: typography.codeFontSize,
            fontFamily: typography.codeFontFamily,
            scheme: scheme
        )
        codeTextView.textStorage?.setAttributedString(highlighted)

        renderRequestToken &+= 1
        let activeToken = renderRequestToken

        if !isFinal {
            currentOutcome = nil
            applyPresentationState()
        } else {
            let scale = Self.renderScale(for: window)
            if let cached = MermaidDiagramRenderer.shared.cachedOutcome(
                for: code,
                scheme: scheme,
                bodyFontFamily: typography.bodyFontFamily,
                scale: scale,
                transparentBackground: true
            ) {
                currentOutcome = cached
                applyPresentationState()
            } else {
                currentOutcome = nil
                applyPresentationState()
                let capturedRowID = rowID
                MermaidDiagramRenderer.shared.requestRender(
                    source: code,
                    scheme: scheme,
                    bodyFontFamily: typography.bodyFontFamily,
                    scale: scale,
                    transparentBackground: true
                ) { [weak self] outcome in
                    guard let self, self.renderRequestToken == activeToken else { return }
                    self.currentOutcome = outcome
                    self.applyPresentationState()
                    self.needsLayout = true
                    self.onRenderCompleted?(capturedRowID)
                }
            }
        }

        updateColors()
        needsLayout = true
    }

    private func applyPresentationState() {
        if !isFinal {
            diagramSurface.isHidden = true
            diagramSurface.imageView.image = nil
            codeScrollView.isHidden = false
            modeButton.isHidden = true
            expandButton.isHidden = true
            statusBadgeLabel.stringValue = "streaming…"
            statusBadgeLabel.toolTip = nil
            statusBadgeLabel.isHidden = false
            return
        }

        switch currentOutcome {
        case let .rendered(diagram):
            diagramSurface.imageView.image = diagram.image
            modeButton.isHidden = false
            modeButton.title = isShowingRaw ? "Diagram" : "Code"
            expandButton.isHidden = false
            statusBadgeLabel.isHidden = true
            statusBadgeLabel.toolTip = nil
            if isShowingRaw {
                diagramSurface.isHidden = true
                codeScrollView.isHidden = false
            } else {
                diagramSurface.isHidden = false
                codeScrollView.isHidden = true
            }

        case let .fallback(reason):
            diagramSurface.isHidden = true
            diagramSurface.imageView.image = nil
            codeScrollView.isHidden = false
            modeButton.isHidden = true
            expandButton.isHidden = true
            statusBadgeLabel.stringValue = "source"
            statusBadgeLabel.toolTip = reason
            statusBadgeLabel.isHidden = false

        case nil:
            diagramSurface.isHidden = true
            diagramSurface.imageView.image = nil
            codeScrollView.isHidden = false
            modeButton.isHidden = true
            expandButton.isHidden = true
            statusBadgeLabel.stringValue = "rendering…"
            statusBadgeLabel.toolTip = nil
            statusBadgeLabel.isHidden = false
        }

        window?.invalidateCursorRects(for: diagramSurface)
    }

    @objc private func toggleModeTapped() {
        onFocusClick?()
        onToggleRawMode?(!isShowingRaw)
        onReturnFocusToComposer?()
    }

    @objc private func expandTapped() {
        guard case .rendered = currentOutcome else { return }
        onFocusClick?()
        onExpandDiagram?(rawCode, MarkdownColorScheme.current, typography.bodyFontFamily)
    }

    @objc private func copyCode() {
        onFocusClick?()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawCode, forType: .string)
        showCopiedFeedback()
        onReturnFocusToComposer?()
    }

    private func copyDiagramImage() {
        onFocusClick?()
        let outcome = MermaidDiagramRenderer.shared.renderSynchronously(
            source: rawCode,
            scheme: .current,
            bodyFontFamily: typography.bodyFontFamily,
            scale: 3.0,
            transparentBackground: false,
            cacheable: false
        )
        if case let .rendered(diagram) = outcome,
           let tiff = diagram.image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let png = bitmap.representation(using: .png, properties: [:]) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(png, forType: .png)
            showCopiedFeedback()
        }
        onReturnFocusToComposer?()
    }

    private func copyDiagramSVG() {
        onFocusClick?()
        if let svg = MermaidDiagramRenderer.shared.renderSVG(
            source: rawCode,
            scheme: .current,
            bodyFontFamily: typography.bodyFontFamily,
            transparentBackground: false
        ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(svg, forType: .string)
            showCopiedFeedback()
        }
        onReturnFocusToComposer?()
    }

    private func showCopiedFeedback() {
        copyButton.title = "Copied"
        needsLayout = true
        copiedResetWorkItem?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            self?.copyButton.title = "Copy"
            self?.needsLayout = true
        }
        copiedResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: reset)
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let headerH = Self.headerHeight(for: typography)
        let cardHeight = max(headerH + 22, bounds.height - 10)
        cardView.frame = NSRect(x: col.x, y: 5, width: col.width, height: cardHeight)
        headerBar.frame = NSRect(x: 0, y: 0, width: col.width, height: headerH)

        let labelH = max(16, ceil(typography.codeHeaderFontSize + 5))
        let buttonH = max(20, ceil(headerH - 6))
        let buttonY = floor((headerH - buttonH) / 2)

        var rightCursor = col.width - 8
        let copyTextW = ceil(copyButton.attributedTitle.size().width)
        let copyW = max(ceil(44 * typography.chromeScale), copyTextW + 12)
        copyButton.frame = NSRect(x: rightCursor - copyW, y: buttonY, width: copyW, height: buttonH)
        rightCursor = copyButton.frame.minX - 4

        if !expandButton.isHidden {
            let expandW = buttonH
            expandButton.frame = NSRect(x: rightCursor - expandW, y: buttonY, width: expandW, height: buttonH)
            rightCursor = expandButton.frame.minX - 4
        } else {
            expandButton.frame = .zero
        }

        if !modeButton.isHidden {
            let modeTextW = ceil(modeButton.attributedTitle.size().width)
            let modeW = max(ceil(44 * typography.chromeScale), modeTextW + 12)
            modeButton.frame = NSRect(x: rightCursor - modeW, y: buttonY, width: modeW, height: buttonH)
            rightCursor = modeButton.frame.minX - 8
        } else {
            modeButton.frame = .zero
        }

        let langTextW = ceil(languageLabel.attributedStringValue.size().width)
        let langW = min(max(20, rightCursor - 12), langTextW + 4)
        languageLabel.frame = NSRect(x: 12, y: floor((headerH - labelH) / 2), width: langW, height: labelH)

        if !statusBadgeLabel.isHidden {
            let badgeX = languageLabel.frame.maxX + 6
            let badgeW = max(0, rightCursor - badgeX)
            statusBadgeLabel.frame = NSRect(x: badgeX, y: floor((headerH - labelH) / 2), width: badgeW, height: labelH)
        } else {
            statusBadgeLabel.frame = .zero
        }

        let bodyRect = NSRect(
            x: 0,
            y: headerH,
            width: col.width,
            height: max(12, cardHeight - headerH)
        )

        if !diagramSurface.isHidden, case let .rendered(diagram) = currentOutcome {
            diagramSurface.frame = bodyRect
            let hPad = Self.diagramHorizontalPadding
            let vPad = Self.diagramVerticalPadding
            let availW = max(20, bodyRect.width - hPad * 2)
            let availH = max(20, bodyRect.height - vPad * 2)
            let drawSize = Self.fittedDiagramSize(
                intrinsicSize: diagram.intrinsicSize,
                maxWidth: availW,
                maxHeight: availH
            )
            diagramSurface.imageView.frame = NSRect(
                x: floor((bodyRect.width - drawSize.width) / 2),
                y: floor((bodyRect.height - drawSize.height) / 2),
                width: drawSize.width,
                height: drawSize.height
            )
        } else {
            diagramSurface.frame = .zero
        }

        if !codeScrollView.isHidden {
            let scrollFrame = NSRect(
                x: 12,
                y: headerH + 6,
                width: max(20, col.width - 24),
                height: max(12, cardHeight - headerH - 14)
            )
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

    private static let diagramHorizontalPadding: CGFloat = 14
    private static let diagramVerticalPadding: CGFloat = 12
    private static let minimumDiagramHeight: CGFloat = 80

    private static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        ceil(26 * typography.chromeScale)
    }

    static func renderScale(for window: NSWindow? = nil) -> CGFloat {
        max(2.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
    }

    private static func fittedDiagramSize(
        intrinsicSize: CGSize,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> CGSize {
        let natW = max(1, intrinsicSize.width)
        let natH = max(1, intrinsicSize.height)
        // Do not upscale small diagrams beyond 1.0x logical size so crisp typography is preserved.
        let scale = min(1.0, maxWidth / natW, maxHeight / natH)
        return CGSize(
            width: max(1, floor(natW * scale)),
            height: max(1, floor(natH * scale))
        )
    }

    static func requiredHeight(
        code: String,
        isFinal: Bool,
        isShowingRaw: Bool,
        width: CGFloat,
        typography: AgentPaneTypography = .default,
        indentLevel: Int = 0,
        renderScale: CGFloat = renderScale()
    ) -> CGFloat {
        guard isFinal, !isShowingRaw else {
            return AgentCodeBlockCellView.requiredHeight(code: code, typography: typography)
        }
        guard let cached = MermaidDiagramRenderer.shared.cachedOutcome(
            for: code,
            scheme: .current,
            bodyFontFamily: typography.bodyFontFamily,
            scale: renderScale,
            transparentBackground: true
        ), case let .rendered(diagram) = cached else {
            return AgentCodeBlockCellView.requiredHeight(code: code, typography: typography)
        }

        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
        let availW = max(60, col.width - diagramHorizontalPadding * 2)
        let maxDiagramH = ceil(520 * max(1, typography.scale))
        let fitted = fittedDiagramSize(
            intrinsicSize: diagram.intrinsicSize,
            maxWidth: availW,
            maxHeight: maxDiagramH
        )
        let bodyH = max(minimumDiagramHeight, fitted.height + diagramVerticalPadding * 2)
        return headerHeight(for: typography) + bodyH + 10
    }
}
