import AppKit

@MainActor
final class AgentDialogCountdown: NSTextField {
    private var tick: Task<Void, Never>?
    var expiresAt: Date? {
        didSet { if expiresAt != oldValue { refresh() } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }

    override func viewDidHide() {
        super.viewDidHide()
        tick?.cancel()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        refresh()
    }

    private func refresh() {
        tick?.cancel()
        guard let expiresAt else {
            stringValue = ""
            return
        }
        let remaining = max(0, expiresAt.timeIntervalSinceNow)
        let seconds = ceil(remaining)
        stringValue = String(format: "%.0fs", seconds)
        textColor = seconds <= 10 ? .systemOrange : SanttyColors.textSecondary
        guard remaining > 0, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        tick = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining - seconds + 1)) } catch { return }
            self?.refresh()
        }
    }
}

/// Interactive approval card supporting both standalone docked presentation and embedded rendering
/// inside `AgentComposerView`'s darker outer frosted-glass shell.
/// Features an attention-badged header, optional safety/reason subtitle, syntax-highlighted command preview,
/// numbered keyboard- and hover-selectable options (`1..N`), and a dedicated `Skip` + `Submit ↵` footer row.
@MainActor
final class AgentApprovalPanelView: NSView {
    enum PresentationMode: Equatable {
        /// Renders its own rounded frosted-glass card centered to `AgentColumnMetrics`.
        case standalone
        /// Renders flush inside a parent container (e.g. Composer's outer card) without duplicate glass or border.
        case embedded
    }

    let presentationMode: PresentationMode
    private let cardView = FlippedContainerView()
    private let glassBackgroundView = NSVisualEffectView()
    private let glassTintView = NSView()
    private let iconContainerView = FlippedContainerView()
    private var isFloatingPane = false
    private let iconView = NSImageView()
    private let attentionDotView = NSView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    let countdown = AgentDialogCountdown(labelWithString: "")
    private let queueBadgeLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let detailBox = FlippedContainerView()
    private let detailScrollView = NSScrollView()
    private let detailTextView = SelectableDisplayTextView()
    private let diffViewer = AgentDiffViewerView(presentationStyle: .approvalPreview)
    private var optionRows: [AgentApprovalOptionRowView] = []
    private let skipButton = AgentApprovalSkipButton()
    private let submitButton = AgentApprovalSubmitButton()

    private(set) var currentRequest: AgentApprovalRequest?
    private(set) var selectedIndex: Int = 0
    private var queueCount: Int = 0
    private(set) var typography: AgentPaneTypography = .default

    var optionRowFrames: [NSRect] { optionRows.map(\.frame) }
    var skipButtonFrame: NSRect { skipButton.frame }
    var submitButtonFrame: NSRect { submitButton.frame }

    var onDecision: ((String, AgentApprovalDecision) -> Void)?
    var onFocusRequest: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?
    var onWillCollapse: (() -> Void)?
    var onContentChange: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    init(frame frameRect: NSRect = .zero, presentationMode: PresentationMode = .standalone) {
        self.presentationMode = presentationMode
        super.init(frame: frameRect)
        wantsLayer = true
        configureSubviews()
        updateAppearance()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(markdownColorSchemeDidChange),
            name: MarkdownColorScheme.didChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func markdownColorSchemeDidChange() {
        diffViewer.updateTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureSubviews() {
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = presentationMode == .embedded ? 0 : 16
        cardView.layer?.masksToBounds = presentationMode != .embedded
        addSubview(cardView)

        glassBackgroundView.blendingMode = .withinWindow
        glassBackgroundView.material = .hudWindow
        glassBackgroundView.state = .active
        glassBackgroundView.isHidden = presentationMode == .embedded
        cardView.addSubview(glassBackgroundView)

        glassTintView.wantsLayer = true
        glassTintView.isHidden = presentationMode == .embedded
        cardView.addSubview(glassTintView)

        iconContainerView.wantsLayer = true
        cardView.addSubview(iconContainerView)

        iconView.unregisterDraggedTypes()
        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = SanttyColors.textPrimary
        iconContainerView.addSubview(iconView)

        attentionDotView.wantsLayer = true
        attentionDotView.layer?.cornerRadius = 3
        iconContainerView.addSubview(attentionDotView)

        titleLabel.font = typography.bodyFont(ofSize: typography.approvalTitleFontSize, weight: .semibold)
        titleLabel.textColor = SanttyColors.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        cardView.addSubview(titleLabel)

        queueBadgeLabel.font = typography.codeFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        queueBadgeLabel.textColor = SanttyColors.textTertiary
        queueBadgeLabel.alignment = .right
        cardView.addSubview(queueBadgeLabel)
        countdown.font = queueBadgeLabel.font
        countdown.alignment = .right
        cardView.addSubview(countdown)

        subtitleLabel.font = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
        subtitleLabel.textColor = SanttyColors.textSecondary
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.isEditable = false
        subtitleLabel.isSelectable = false
        subtitleLabel.isHidden = true
        cardView.addSubview(subtitleLabel)

        detailBox.wantsLayer = true
        detailBox.layer?.cornerRadius = 10
        detailBox.layer?.masksToBounds = true
        detailBox.isHidden = true
        cardView.addSubview(detailBox)

        detailTextView.isVerticallyResizable = true
        detailTextView.isHorizontallyResizable = false
        detailTextView.textContainer?.widthTracksTextView = true
        detailTextView.onFocusClick = { [weak self] in self?.onFocusRequest?() }
        detailTextView.onReturnFocusToComposer = { [weak self] in self?.onReturnFocusToComposer?() }

        detailScrollView.drawsBackground = false
        detailScrollView.contentView.drawsBackground = false
        detailScrollView.borderType = .noBorder
        detailScrollView.hasVerticalScroller = true
        detailScrollView.hasHorizontalScroller = false
        detailScrollView.autohidesScrollers = true
        detailScrollView.scrollerStyle = .overlay
        detailScrollView.documentView = detailTextView
        detailBox.addSubview(detailScrollView)

        diffViewer.isHidden = true
        diffViewer.onFocusClick = { [weak self] in self?.onFocusRequest?() }
        diffViewer.onReturnFocusToComposer = { [weak self] in self?.onReturnFocusToComposer?() }
        cardView.addSubview(diffViewer)

        skipButton.toolTip = "Skip / Cancel (Esc)"
        skipButton.onPress = { [weak self] in self?.skipTapped() }
        cardView.addSubview(skipButton)

        submitButton.toolTip = "Submit selection (Return)"
        submitButton.onPress = { [weak self] in self?.submitTapped() }
        cardView.addSubview(submitButton)
    }

    var hasPendingApproval: Bool {
        currentRequest != nil
    }

    var isShowingDiffPreview: Bool {
        !diffViewer.isHidden
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        titleLabel.font = typography.bodyFont(ofSize: typography.approvalTitleFontSize, weight: .semibold)
        subtitleLabel.font = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
        queueBadgeLabel.font = typography.codeFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        countdown.font = queueBadgeLabel.font
        skipButton.applyTypography(typography)
        submitButton.applyTypography(typography)
        if let request = currentRequest {
            configureIcon(for: request.kind)
            if !request.diffs.isEmpty {
                diffViewer.configure(diffs: request.diffs, typography: typography)
            } else if let detail = trimmedNonEmpty(request.detail) {
                detailTextView.textStorage?.setAttributedString(
                    Self.attributedDetail(detail, kind: request.kind, typography: typography)
                )
            }
        }
        for row in optionRows {
            row.applyTypography(typography)
        }
        needsLayout = true
    }

    func update(pendingApprovals: [AgentApprovalRequest]) {
        queueCount = pendingApprovals.count
        let next = pendingApprovals.first
        countdown.expiresAt = next?.expiresAt
        let hadFocusedDescendant: Bool = {
            guard next == nil, let view = window?.firstResponder as? NSView else { return false }
            return view.isDescendant(of: self)
        }()
        if next == nil, currentRequest != nil {
            onWillCollapse?()
        }
        isHidden = (next == nil)

        guard let next else {
            currentRequest = nil
            diffViewer.isHidden = true
            detailBox.isHidden = true
            clearOptionRows()
            if hadFocusedDescendant {
                onReturnFocusToComposer?()
            }
            onContentChange?()
            return
        }

        let isNewRequest = currentRequest?.id != next.id
        currentRequest = next
        if isNewRequest {
            selectedIndex = 0
        } else if !next.options.isEmpty {
            selectedIndex = min(selectedIndex, next.options.count - 1)
        }

        configureIcon(for: next.kind)
        titleLabel.stringValue = Self.formattedTitle(next.title)
        queueBadgeLabel.stringValue = queueCount > 1 ? "1 / \(queueCount)" : ""
        queueBadgeLabel.isHidden = queueCount <= 1

        if let subtitle = trimmedNonEmpty(next.subtitle) {
            subtitleLabel.stringValue = subtitle
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.stringValue = ""
            subtitleLabel.isHidden = true
        }

        if !next.diffs.isEmpty {
            detailBox.isHidden = true
            diffViewer.isHidden = false
            diffViewer.configure(diffs: next.diffs, typography: typography)
        } else if let detail = trimmedNonEmpty(next.detail) {
            diffViewer.isHidden = true
            detailBox.isHidden = false
            detailTextView.textStorage?.setAttributedString(
                Self.attributedDetail(detail, kind: next.kind, typography: typography)
            )
            detailScrollView.contentView.scroll(to: .zero)
            detailScrollView.reflectScrolledClipView(detailScrollView.contentView)
        } else {
            diffViewer.isHidden = true
            detailBox.isHidden = true
        }

        submitButton.isEnabled = !next.options.isEmpty

        let labelsChanged = optionRows.count != next.options.count
            || zip(optionRows, next.options).contains { $0.rawLabel != $1.label }
        if isNewRequest || labelsChanged {
            rebuildOptionRows(options: next.options)
        }
        refreshRowHighlights()
        needsLayout = true
        onContentChange?()
    }

    func moveSelection(by delta: Int) {
        guard let request = currentRequest, !request.options.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + request.options.count) % request.options.count
        refreshRowHighlights()
    }

    @discardableResult
    func selectOption(number: Int) -> Bool {
        guard let request = currentRequest else { return false }
        let idx = number - 1
        guard request.options.indices.contains(idx) else { return false }
        selectedIndex = idx
        refreshRowHighlights()
        return true
    }

    @discardableResult
    func activateOption(number: Int) -> Bool {
        guard let request = currentRequest else { return false }
        let idx = number - 1
        guard request.options.indices.contains(idx) else { return false }
        if selectedIndex == idx {
            submitSelected()
        } else {
            selectedIndex = idx
            refreshRowHighlights()
        }
        return true
    }

    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard hasPendingApproval else { return false }
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if (event.keyCode == 126 && mods.isEmpty) || (mods == .control && ch == "p") {
            moveSelection(by: -1)
            return true
        }
        if (event.keyCode == 125 && mods.isEmpty) || (mods == .control && ch == "n") {
            moveSelection(by: 1)
            return true
        }
        if (event.keyCode == 36 || event.keyCode == 76), mods.isEmpty {
            submitSelected()
            return true
        }
        if event.keyCode == 53, mods.isEmpty {
            skip()
            return true
        }
        if mods.isEmpty, let num = Self.optionNumber(for: event) {
            return activateOption(number: num)
        }
        return false
    }

    private static func optionNumber(for event: NSEvent) -> Int? {
        if let ch = event.charactersIgnoringModifiers, ch.count == 1,
           let num = Int(ch), (1...9).contains(num) {
            return num
        }
        switch event.keyCode {
        case 18, 83: return 1
        case 19, 84: return 2
        case 20, 85: return 3
        case 21, 86: return 4
        case 23, 87: return 5
        case 22, 88: return 6
        case 26, 89: return 7
        case 28, 91: return 8
        case 25, 92: return 9
        default: return nil
        }
    }

    func submitSelected() {
        guard let request = currentRequest, request.options.indices.contains(selectedIndex) else { return }
        let chosen = request.options[selectedIndex]
        onDecision?(request.id, .selected(optionID: chosen.id))
    }

    func skip() {
        guard let request = currentRequest else { return }
        if let reject = request.options.first(where: { $0.kind == .rejectOnce || $0.kind == .rejectAlways }) {
            onDecision?(request.id, .selected(optionID: reject.id))
        } else {
            onDecision?(request.id, .cancelled)
        }
    }

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        guard let request = currentRequest else { return 0 }
        let plan = computeLayout(for: request, containerWidth: width, maxCardHeight: nil)
        return presentationMode == .embedded ? plan.cardHeight : (plan.cardHeight + 8)
    }

    override func layout() {
        super.layout()
        guard let request = currentRequest else { return }
        let availableCardH: CGFloat
        if presentationMode == .embedded {
            availableCardH = max(80, bounds.height)
        } else {
            availableCardH = max(80, bounds.height - 8)
        }
        let plan = computeLayout(for: request, containerWidth: bounds.width, maxCardHeight: availableCardH)

        if presentationMode == .embedded {
            cardView.frame = bounds
            glassBackgroundView.frame = .zero
            glassTintView.frame = .zero
        } else {
            let col = AgentColumnMetrics.columnFrame(in: bounds.width, typography: typography)
            let cardH = min(availableCardH, max(80, plan.cardHeight))
            cardView.frame = NSRect(x: col.x, y: 4, width: col.width, height: cardH)
            glassBackgroundView.frame = cardView.bounds
            glassTintView.frame = cardView.bounds
        }

        // Header icon + blue attention dot
        iconContainerView.frame = plan.iconFrame
        iconView.frame = iconContainerView.bounds
        let dotSize = max(5, ceil(5.5 * typography.chromeScale))
        attentionDotView.layer?.cornerRadius = dotSize / 2
        attentionDotView.frame = NSRect(
            x: iconContainerView.bounds.width - dotSize + 1,
            y: -0.5,
            width: dotSize,
            height: dotSize
        )

        titleLabel.frame = plan.titleFrame
        countdown.frame = plan.countdownFrame
        if !queueBadgeLabel.isHidden {
            queueBadgeLabel.frame = plan.badgeFrame
        }
        if !subtitleLabel.isHidden {
            subtitleLabel.frame = plan.subtitleFrame
        }

        if let diffBoxFrame = plan.diffBoxFrame {
            diffViewer.frame = diffBoxFrame
        } else if let detailBoxFrame = plan.detailBoxFrame {
            detailBox.frame = detailBoxFrame
            let scrollInsetX: CGFloat = 12
            let scrollInsetY: CGFloat = 10
            let scrollFrame = NSRect(
                x: scrollInsetX,
                y: scrollInsetY,
                width: max(20, detailBoxFrame.width - scrollInsetX * 2),
                height: max(16, detailBoxFrame.height - scrollInsetY * 2)
            )
            detailScrollView.frame = scrollFrame
            let contentH = max(scrollFrame.height, plan.detailTextContentHeight)
            detailTextView.frame = NSRect(x: 0, y: 0, width: scrollFrame.width, height: contentH)
            detailTextView.textContainer?.containerSize = NSSize(width: scrollFrame.width, height: .greatestFiniteMagnitude)
        }

        for (idx, row) in optionRows.enumerated() where plan.optionFrames.indices.contains(idx) {
            row.frame = plan.optionFrames[idx]
        }

        skipButton.frame = plan.skipFrame
        submitButton.frame = plan.submitFrame
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hasPendingApproval else { return nil }
        let localPoint = convert(point, from: superview)
        guard cardView.frame.contains(localPoint) else { return nil }
        return super.hitTest(point)
    }

    func updateAppearance(isFloating: Bool? = nil) {
        if let isFloating {
            isFloatingPane = isFloating
        }
        if presentationMode == .standalone {
            glassBackgroundView.blendingMode = .withinWindow
            glassBackgroundView.material = .hudWindow
            glassBackgroundView.state = .active
        }
        let tintAlpha: CGFloat = 0.52

        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor.clear.cgColor
            if presentationMode == .embedded {
                cardView.layer?.borderWidth = 0
                cardView.layer?.borderColor = nil
            } else {
                cardView.layer?.borderWidth = 1
                cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor
                glassTintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(tintAlpha).cgColor
            }

            attentionDotView.layer?.backgroundColor = AppAppearanceSettings.accentColor.cgColor
            attentionDotView.layer?.borderWidth = 1
            attentionDotView.layer?.borderColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0).cgColor

            detailBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
            detailBox.layer?.borderWidth = 1
            detailBox.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
        skipButton.updateAppearance()
        submitButton.updateAppearance()
        refreshRowHighlights()
    }

    private func configureIcon(for kind: AgentToolCallKind) {
        let symbolConfig = NSImage.SymbolConfiguration(
            pointSize: max(12, ceil(14.5 * typography.chromeScale)),
            weight: .medium
        )
        iconView.image = NSImage(systemSymbolName: Self.symbolName(for: kind), accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
    }

    private func clearOptionRows() {
        for row in optionRows { row.removeFromSuperview() }
        optionRows.removeAll()
    }

    private func rebuildOptionRows(options: [AgentApprovalOption]) {
        clearOptionRows()
        for (idx, option) in options.enumerated() {
            let row = AgentApprovalOptionRowView(number: idx + 1, label: option.label, typography: typography)
            row.onClick = { [weak self] in
                guard let self else { return }
                self.onFocusRequest?()
                _ = self.activateOption(number: idx + 1)
                self.onReturnFocusToComposer?()
            }
            cardView.addSubview(row)
            optionRows.append(row)
        }
        // Keep action buttons above rows in z-order.
        cardView.addSubview(skipButton)
        cardView.addSubview(submitButton)
    }

    private func refreshRowHighlights() {
        for (idx, row) in optionRows.enumerated() {
            row.isSelectedOption = (idx == selectedIndex)
        }
    }

    private func skipTapped() {
        onFocusRequest?()
        skip()
        onReturnFocusToComposer?()
    }

    private func submitTapped() {
        onFocusRequest?()
        submitSelected()
        onReturnFocusToComposer?()
    }

    private func trimmedNonEmpty(_ string: String?) -> String? {
        guard let trimmed = string?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    // MARK: - Unified Layout Engine

    private struct LayoutPlan {
        let cardHeight: CGFloat
        let iconFrame: NSRect
        let titleFrame: NSRect
        let badgeFrame: NSRect
        let countdownFrame: NSRect
        let subtitleFrame: NSRect
        let diffBoxFrame: NSRect?
        let detailBoxFrame: NSRect?
        let detailTextContentHeight: CGFloat
        let optionFrames: [NSRect]
        let skipFrame: NSRect
        let submitFrame: NSRect
    }

    private func computeLayout(
        for request: AgentApprovalRequest,
        containerWidth: CGFloat,
        maxCardHeight: CGFloat?
    ) -> LayoutPlan {
        let cardWidth: CGFloat = presentationMode == .embedded
            ? max(120, containerWidth)
            : AgentColumnMetrics.columnFrame(in: containerWidth, typography: typography).width
        let padX: CGFloat = 16
        let padTop: CGFloat = presentationMode == .embedded ? 13 : 15
        let padBottom: CGFloat = presentationMode == .embedded ? 10 : 14
        let innerW = max(120, cardWidth - padX * 2)

        // 1. Header row
        let iconSize = ceil(17 * typography.chromeScale)
        let iconGap: CGFloat = 8
        let countdownW: CGFloat = request.expiresAt == nil ? 0 : ceil(58 * typography.chromeScale)
        let hasBadge = queueCount > 1
        let badgeH = max(16, ceil(typography.approvalBadgeFontSize + 5))
        let badgeW: CGFloat = hasBadge ? ceil(46 * typography.chromeScale) : 0
        let titleX = padX + iconSize + iconGap
        let titleW = max(40, cardWidth - padX - countdownW - badgeW - (hasBadge ? 6 : 0) - titleX)
        let formattedTitle = Self.formattedTitle(request.title)
        let titleFont = typography.bodyFont(ofSize: typography.approvalTitleFontSize, weight: .semibold)
        let singleLineTitleH = ceil(titleFont.ascender - titleFont.descender + titleFont.leading + 3)
        let measuredTitleH = SelectableDisplayTextView.measureHeight(
            for: NSAttributedString(string: formattedTitle, attributes: [.font: titleFont]),
            width: titleW
        )
        let titleH = min(ceil(singleLineTitleH * 2), max(singleLineTitleH, measuredTitleH))
        let headerRowH = max(iconSize, titleH)
        let iconFrame = NSRect(
            x: padX,
            y: padTop + floor((singleLineTitleH - iconSize) / 2),
            width: iconSize,
            height: iconSize
        )
        let titleFrame = NSRect(x: titleX, y: padTop, width: titleW, height: titleH)
        let badgeFrame = NSRect(
            x: cardWidth - padX - countdownW - badgeW,
            y: padTop + floor((singleLineTitleH - badgeH) / 2),
            width: badgeW,
            height: badgeH
        )

        var y = padTop + headerRowH

        // 2. Optional subtitle row
        var subtitleFrame = NSRect.zero
        if let subtitle = trimmedNonEmpty(request.subtitle) {
            y += 7
            let subFont = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
            let singleLineSubH = ceil(subFont.ascender - subFont.descender + subFont.leading + 2)
            let measuredSubH = SelectableDisplayTextView.measureHeight(
                for: NSAttributedString(string: subtitle, attributes: [.font: subFont]),
                width: innerW
            )
            let subH = min(ceil(singleLineSubH * 2), max(singleLineSubH, measuredSubH))
            subtitleFrame = NSRect(x: padX, y: y, width: innerW, height: subH)
            y += subH
        }

        // 3. Action button sizes (always rendered in a dedicated footer row below the option rows)
        let submitSize = submitButton.preferredSize(typography: typography)
        let skipSize = skipButton.preferredSize(typography: typography)
        let actionsGap: CGFloat = 10

        // 4. Pre-measure uniform full-width option rows + footer height
        let optionRowGap: CGFloat = 4
        var optionHeights: [CGFloat] = []
        for option in request.options {
            let rowH = AgentApprovalOptionRowView.requiredHeight(
                label: option.label,
                width: innerW,
                typography: typography
            )
            optionHeights.append(rowH)
        }

        let totalOptionsH: CGFloat = {
            guard !optionHeights.isEmpty else { return 0 }
            return optionHeights.reduce(0, +) + CGFloat(optionHeights.count - 1) * optionRowGap
        }()
        let standaloneFooterH: CGFloat = 10 + max(submitSize.height, skipSize.height)

        // 5. Optional diff preview or command detail box (gracefully shrinks if maxCardHeight clamps)
        var diffBoxFrame: NSRect?
        var detailBoxFrame: NSRect?
        var detailTextContentHeight: CGFloat = 0
        if !request.diffs.isEmpty {
            y += 12
            let desiredH = AgentDiffViewerView.requiredHeight(
                diffs: request.diffs,
                style: .approvalPreview,
                width: innerW,
                typography: typography
            )
            let minDiffH = AgentDiffViewerView.headerHeight(for: typography, style: .approvalPreview)
                + AgentDiffViewerView.lineHeight(for: typography, style: .approvalPreview) * 2
                + 14
            var boxH = desiredH
            if let maxCardHeight {
                let spaceAfterDetail = (request.options.isEmpty ? 0 : 12) + totalOptionsH + standaloneFooterH + padBottom
                let remainingForDiff = maxCardHeight - y - spaceAfterDetail
                if remainingForDiff < boxH {
                    boxH = max(min(desiredH, minDiffH), remainingForDiff)
                }
            }
            diffBoxFrame = NSRect(x: padX, y: y, width: innerW, height: max(40, boxH))
            y += max(40, boxH)
        } else if let detail = trimmedNonEmpty(request.detail) {
            y += 12
            let textW = max(40, innerW - 24)
            let attrDetail = Self.attributedDetail(detail, kind: request.kind, typography: typography)
            let measuredTextH = SelectableDisplayTextView.measureHeight(for: attrDetail, width: textW)
            detailTextContentHeight = measuredTextH
            let maxDetailTextH = ceil(104 * max(1, typography.scale))
            let minDetailTextH = max(20, ceil(typography.approvalDetailFontSize * 1.45))
            var clampedTextH = min(maxDetailTextH, max(minDetailTextH, measuredTextH))

            if let maxCardHeight {
                let spaceAfterDetail = (request.options.isEmpty ? 0 : 12) + totalOptionsH + standaloneFooterH + padBottom
                let remainingForDetailBox = maxCardHeight - y - spaceAfterDetail
                let availableTextH = remainingForDetailBox - 20
                if availableTextH < clampedTextH {
                    clampedTextH = max(minDetailTextH, availableTextH)
                }
            }

            let boxH = clampedTextH + 20
            detailBoxFrame = NSRect(x: padX, y: y, width: innerW, height: boxH)
            y += boxH
        }

        // 6. Position option rows (all full width)
        var optionFrames: [NSRect] = []
        if !request.options.isEmpty {
            y += 12
            for (idx, rowH) in optionHeights.enumerated() {
                optionFrames.append(NSRect(x: padX, y: y, width: innerW, height: rowH))
                y += rowH
                if idx < optionHeights.count - 1 {
                    y += optionRowGap
                }
            }
        }

        // 7. Position Skip + Submit ↵ buttons in a dedicated footer row below the options
        y += 10
        let footerH = max(submitSize.height, skipSize.height)
        let submitFrame = NSRect(
            x: cardWidth - padX - submitSize.width,
            y: y + floor((footerH - submitSize.height) / 2),
            width: submitSize.width,
            height: submitSize.height
        )
        let skipFrame = NSRect(
            x: submitFrame.minX - actionsGap - skipSize.width,
            y: y + floor((footerH - skipSize.height) / 2),
            width: skipSize.width,
            height: skipSize.height
        )
        y += footerH

        let cardHeight = y + padBottom
        return LayoutPlan(
            cardHeight: cardHeight,
            iconFrame: iconFrame,
            titleFrame: titleFrame,
            badgeFrame: badgeFrame,
            countdownFrame: NSRect(x: badgeFrame.maxX, y: badgeFrame.minY, width: countdownW, height: badgeH),
            subtitleFrame: subtitleFrame,
            diffBoxFrame: diffBoxFrame,
            detailBoxFrame: detailBoxFrame,
            detailTextContentHeight: detailTextContentHeight,
            optionFrames: optionFrames,
            skipFrame: skipFrame,
            submitFrame: submitFrame
        )
    }

    // MARK: - Formatting & Shell Highlighting

    private static func symbolName(for kind: AgentToolCallKind) -> String {
        switch kind {
        case .execute: "terminal"
        case .edit, .delete, .move: "pencil.line"
        case .read, .search: "doc.text.magnifyingglass"
        case .mcp: "puzzlepiece.extension"
        default: "checkmark.shield"
        }
    }

    static func formattedTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("allow ") || trimmed.hasSuffix("?") {
            return trimmed
        }
        return "Allow \(trimmed)?"
    }

    static func attributedDetail(
        _ detail: String,
        kind: AgentToolCallKind = .execute,
        typography: AgentPaneTypography = .default
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(2.5, (3.5 * typography.scale).rounded())
        let font = typography.codeFont(ofSize: typography.approvalDetailFontSize, weight: .regular)
        let baseColor = NSColor.white.withAlphaComponent(0.90)
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: baseColor,
            .paragraphStyle: style,
        ]

        guard kind == .execute else {
            return NSAttributedString(string: detail, attributes: baseAttrs)
        }
        return highlightShellCommand(detail, baseAttributes: baseAttrs)
    }

    /// Lightweight shell syntax highlighter matching the approval command preview:
    /// - Quoted string literals and command verbs render in warm olive-yellow
    /// - Environment variable names (`KEY=`), flags, arguments, and operators render in crisp off-white
    private static func highlightShellCommand(
        _ command: String,
        baseAttributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: command, attributes: baseAttributes)
        let accentColor = NSColor(srgbRed: 0.84, green: 0.86, blue: 0.45, alpha: 1.0)
        let ns = command as NSString
        let length = ns.length
        var i = 0
        var expectingCommand = true

        func isWhitespace(_ u: unichar) -> Bool {
            u == 32 || u == 9 || u == 13
        }

        func isOperatorStart(_ u: unichar) -> Bool {
            u == 38 || u == 124 || u == 59 || u == 40 || u == 41 || u == 10 // & | ; ( ) \n
        }

        func isIdentStart(_ u: unichar) -> Bool {
            (u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 95
        }

        func isIdentChar(_ u: unichar) -> Bool {
            isIdentStart(u) || (u >= 48 && u <= 57)
        }

        func scanQuoted(from start: Int, quote: unichar) -> Int {
            var idx = start + 1
            while idx < length {
                let c = ns.character(at: idx)
                if c == 92, quote == 34, idx + 1 < length { // backslash escape inside double quotes
                    idx += 2
                    continue
                }
                if c == quote {
                    return idx + 1
                }
                idx += 1
            }
            return length
        }

        while i < length {
            let ch = ns.character(at: i)
            if isWhitespace(ch) {
                i += 1
                continue
            }

            if isOperatorStart(ch) {
                if ch == 10 || ch == 59 || ch == 40 {
                    expectingCommand = true
                    i += 1
                } else if ch == 41 {
                    i += 1
                } else if ch == 38 || ch == 124 {
                    expectingCommand = true
                    if i + 1 < length, ns.character(at: i + 1) == ch {
                        i += 2
                    } else {
                        i += 1
                    }
                }
                continue
            }

            // Standalone quoted token
            if ch == 34 || ch == 39 {
                let end = scanQuoted(from: i, quote: ch)
                result.addAttribute(.foregroundColor, value: accentColor, range: NSRange(location: i, length: end - i))
                expectingCommand = false
                i = end
                continue
            }

            // Scan an unquoted token (stopping at whitespace or shell operators)
            let tokenStart = i
            var equalsPos: Int?
            var hasQuoteInside = false
            var quoteRanges: [NSRange] = []

            while i < length {
                let c = ns.character(at: i)
                if isWhitespace(c) || isOperatorStart(c) {
                    break
                }
                if c == 34 || c == 39 {
                    hasQuoteInside = true
                    let qEnd = scanQuoted(from: i, quote: c)
                    quoteRanges.append(NSRange(location: i, length: qEnd - i))
                    i = qEnd
                    continue
                }
                if c == 61, equalsPos == nil { // '='
                    equalsPos = i
                }
                i += 1
            }

            let tokenRange = NSRange(location: tokenStart, length: i - tokenStart)

            // Check for leading env assignment (`KEY=VALUE`)
            let isEnvAssignment: Bool = {
                guard expectingCommand, let eq = equalsPos, eq > tokenStart else { return false }
                guard isIdentStart(ns.character(at: tokenStart)) else { return false }
                for pos in (tokenStart + 1)..<eq {
                    if !isIdentChar(ns.character(at: pos)) { return false }
                }
                return true
            }()

            if isEnvAssignment {
                // Keep `KEY=` off-white; highlight any quoted value segments in olive-yellow.
                for qRange in quoteRanges {
                    result.addAttribute(.foregroundColor, value: accentColor, range: qRange)
                }
                // Still expecting the actual command verb after env assignment(s).
            } else if expectingCommand {
                result.addAttribute(.foregroundColor, value: accentColor, range: tokenRange)
                expectingCommand = false
            } else if hasQuoteInside {
                for qRange in quoteRanges {
                    result.addAttribute(.foregroundColor, value: accentColor, range: qRange)
                }
            }
        }

        return result
    }
}

// MARK: - Interactive Option Row

@MainActor
private final class AgentApprovalOptionRowView: NSView {
    private let keycapBox = FlippedContainerView()
    private let keycapLabel = NSTextField(labelWithString: "")
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    let rawLabel: String
    private var typography: AgentPaneTypography
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    var onClick: (() -> Void)?
    var isSelectedOption = false { didSet { updateAppearance() } }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(number: Int, label: String, typography: AgentPaneTypography = .default) {
        self.rawLabel = label
        self.typography = typography
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10

        keycapBox.wantsLayer = true
        keycapBox.layer?.cornerRadius = 6
        addSubview(keycapBox)

        keycapLabel.stringValue = "\(number)"
        keycapLabel.alignment = .center
        keycapLabel.lineBreakMode = .byClipping
        keycapLabel.maximumNumberOfLines = 1
        keycapLabel.isEditable = false
        keycapLabel.isSelectable = false
        keycapBox.addSubview(keycapLabel)

        textLabel.maximumNumberOfLines = 3
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.isEditable = false
        textLabel.isSelectable = false
        addSubview(textLabel)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        updateAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let keycapSize = Self.keycapSize(for: typography)
        let textX = 10 + keycapSize + 10
        let textW = max(40, bounds.width - textX - 10)
        let measuredTextH = SelectableDisplayTextView.measureHeight(for: textLabel.attributedStringValue, width: textW)
        let singleLineH = Self.singleLineTextHeight(for: typography)
        let isSingleLine = measuredTextH <= singleLineH + 2

        let keycapY: CGFloat = isSingleLine
            ? floor((bounds.height - keycapSize) / 2)
            : 7
        keycapBox.frame = NSRect(x: 10, y: keycapY, width: keycapSize, height: keycapSize)
        let digitH = max(13, ceil(keycapLabel.attributedStringValue.size().height))
        keycapLabel.frame = NSRect(
            x: 0,
            y: floor((keycapSize - digitH) / 2),
            width: keycapSize,
            height: digitH
        )

        let textH = min(max(singleLineH, measuredTextH), max(singleLineH, bounds.height - 14))
        let textY: CGFloat = isSingleLine
            ? floor((bounds.height - textH) / 2)
            : 7
        textLabel.frame = NSRect(x: textX, y: textY, width: textW, height: textH)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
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
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        let keycapFont = typography.codeFont(ofSize: typography.approvalKeycapFontSize, weight: .medium)
        keycapLabel.font = keycapFont
        keycapLabel.textColor = isSelectedOption
            ? SanttyColors.textPrimary
            : (isHovered ? NSColor.white.withAlphaComponent(0.82) : SanttyColors.textSecondary)

        textLabel.font = typography.bodyFont(
            ofSize: typography.approvalOptionFontSize,
            weight: isSelectedOption ? .medium : .regular
        )
        textLabel.attributedStringValue = Self.attributedOptionLabel(
            rawLabel,
            isSelected: isSelectedOption,
            isHovered: isHovered,
            typography: typography
        )

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedOption {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.075).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
                keycapBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
                keycapBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.095).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
                keycapBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.075).cgColor
            }
        }
    }

    static func keycapSize(for typography: AgentPaneTypography) -> CGFloat {
        max(22, ceil(22 * typography.chromeScale))
    }

    static func singleLineTextHeight(for typography: AgentPaneTypography) -> CGFloat {
        let font = typography.bodyFont(ofSize: typography.approvalOptionFontSize, weight: .medium)
        return ceil(font.ascender - font.descender + font.leading + 2)
    }

    static func singleLineHeight(typography: AgentPaneTypography = .default) -> CGFloat {
        max(keycapSize(for: typography) + 14, singleLineTextHeight(for: typography) + 14)
    }

    static func requiredHeight(
        label: String,
        width: CGFloat,
        typography: AgentPaneTypography = .default
    ) -> CGFloat {
        let keycap = keycapSize(for: typography)
        let textW = max(40, width - (10 + keycap + 20))
        let attributed = attributedOptionLabel(label, isSelected: true, isHovered: false, typography: typography)
        let measured = SelectableDisplayTextView.measureHeight(for: attributed, width: textW)
        let maxTextH = ceil(68 * max(1, typography.scale))
        return max(singleLineHeight(typography: typography), min(maxTextH, measured) + 14)
    }

    /// Formats an option label, dimming any trailing parenthetical explanation
    /// (e.g., `No (tell the agent what to do instead)`) to tertiary text color.
    static func attributedOptionLabel(
        _ label: String,
        isSelected: Bool,
        isHovered: Bool,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let mainFont = typography.bodyFont(
            ofSize: typography.approvalOptionFontSize,
            weight: isSelected ? .medium : .regular
        )
        let mainColor: NSColor = isSelected
            ? SanttyColors.textPrimary
            : (isHovered ? NSColor.white.withAlphaComponent(0.78) : SanttyColors.textSecondary)

        if label.hasSuffix(")"), let parenRange = label.range(of: " (", options: .backwards), parenRange.lowerBound > label.startIndex {
            let prefix = String(label[..<parenRange.lowerBound])
            let suffix = String(label[parenRange.lowerBound...])
            let result = NSMutableAttributedString(string: prefix, attributes: [
                .font: mainFont,
                .foregroundColor: mainColor,
            ])
            let hintFont = typography.bodyFont(ofSize: typography.approvalOptionFontSize, weight: .regular)
            let hintColor: NSColor = isSelected
                ? NSColor.white.withAlphaComponent(0.56)
                : SanttyColors.textTertiary
            result.append(NSAttributedString(string: suffix, attributes: [
                .font: hintFont,
                .foregroundColor: hintColor,
            ]))
            return result
        }

        return NSAttributedString(string: label, attributes: [
            .font: mainFont,
            .foregroundColor: mainColor,
        ])
    }
}

// MARK: - Action Buttons

@MainActor
private final class AgentApprovalSkipButton: NSControl {
    private let label = NSTextField(labelWithString: "Skip")
    private var typography: AgentPaneTypography = .default
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        addSubview(label)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        updateAppearance()
        needsLayout = true
    }

    func preferredSize(typography: AgentPaneTypography) -> NSSize {
        let font = typography.bodyFont(ofSize: typography.approvalButtonFontSize, weight: .medium)
        let textW = ceil(NSAttributedString(string: "Skip", attributes: [.font: font]).size().width)
        let h = max(30, ceil(30 * typography.chromeScale))
        return NSSize(width: max(50, textW + 20), height: h)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let textH = max(16, ceil(label.attributedStringValue.size().height))
        label.frame = NSRect(x: 0, y: floor((bounds.height - textH) / 2), width: bounds.width, height: textH)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateAppearance()
        if inside {
            onPress?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        let font = typography.bodyFont(ofSize: typography.approvalButtonFontSize, weight: .medium)
        let color = isHovered ? SanttyColors.textPrimary : SanttyColors.textSecondary
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        label.attributedStringValue = NSAttributedString(string: "Skip", attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle,
        ])
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isPressed {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

@MainActor
private final class AgentApprovalSubmitButton: NSControl {
    private let titleLabel = NSTextField(labelWithString: "Submit")
    private let returnIconView = NSImageView()
    private var typography: AgentPaneTypography = .default
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }
    override var isEnabled: Bool {
        didSet { updateAppearance() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        titleLabel.lineBreakMode = .byClipping
        titleLabel.maximumNumberOfLines = 1
        addSubview(titleLabel)

        returnIconView.unregisterDraggedTypes()
        returnIconView.imageScaling = .scaleProportionallyDown
        returnIconView.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        addSubview(returnIconView)

        configureReturnIcon()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        configureReturnIcon()
        updateAppearance()
        needsLayout = true
    }

    func preferredSize(typography: AgentPaneTypography) -> NSSize {
        let font = typography.bodyFont(ofSize: typography.approvalButtonFontSize, weight: .semibold)
        let textW = ceil(NSAttributedString(string: "Submit", attributes: [.font: font]).size().width) + 4
        let iconW = ceil(12 * typography.chromeScale)
        let h = max(32, ceil(32 * typography.chromeScale))
        let w = max(96, 15 + textW + 6 + iconW + 14)
        return NSSize(width: w, height: h)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let textSize = titleLabel.attributedStringValue.size()
        let textW = ceil(textSize.width) + 4
        let textH = max(16, ceil(textSize.height))
        let iconSize = ceil(11.5 * typography.chromeScale)
        let gap: CGFloat = 5
        let groupW = textW + gap + iconSize
        let startX = floor((bounds.width - groupW) / 2)
        titleLabel.frame = NSRect(x: startX, y: floor((bounds.height - textH) / 2), width: textW, height: textH)
        returnIconView.frame = NSRect(
            x: startX + textW + gap,
            y: floor((bounds.height - iconSize) / 2) + 0.5,
            width: iconSize,
            height: iconSize
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateAppearance()
        if inside {
            onPress?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func configureReturnIcon() {
        let cfg = NSImage.SymbolConfiguration(
            pointSize: max(10, ceil(11 * typography.chromeScale)),
            weight: .semibold
        )
        returnIconView.image = NSImage(systemSymbolName: "return", accessibilityDescription: "Return")?
            .withSymbolConfiguration(cfg)
    }

    func updateAppearance() {
        let font = typography.bodyFont(ofSize: typography.approvalButtonFontSize, weight: .semibold)
        titleLabel.attributedStringValue = NSAttributedString(string: "Submit", attributes: [
            .font: font,
            .foregroundColor: NSColor.white.withAlphaComponent(isEnabled ? 1.0 : 0.6),
        ])
        returnIconView.contentTintColor = NSColor.white.withAlphaComponent(isEnabled ? 0.92 : 0.55)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let base = AppAppearanceSettings.accentColor
            let srgbBase = base.usingColorSpace(.sRGB) ?? base
            let fill: NSColor
            if !isEnabled {
                fill = srgbBase.withAlphaComponent(0.35)
            } else if isPressed {
                fill = srgbBase.blended(withFraction: 0.14, of: .black) ?? srgbBase
            } else if isHovered {
                fill = srgbBase.blended(withFraction: 0.12, of: .white) ?? srgbBase
            } else {
                fill = srgbBase
            }
            layer?.backgroundColor = fill.cgColor
        }
    }
}
