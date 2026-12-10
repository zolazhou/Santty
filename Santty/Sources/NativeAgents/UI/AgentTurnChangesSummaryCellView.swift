import AppKit

/// Interactive single file row inside `AgentTurnChangesSummaryCellView`.
/// Clicking opens the multi-file Diff Review panel jumped straight to this file.
@MainActor
private final class AgentTurnSummaryFileRowView: NSView {
    private let fileIconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let dirLabel = NSTextField(labelWithString: "")
    private let kindBadgeLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")

    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var typography: AgentPaneTypography = .default
    private var changeKind: AgentTurnFileChangeKind = .modified

    var onClick: (() -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6

        fileIconView.unregisterDraggedTypes()
        fileIconView.imageScaling = .scaleProportionallyDown
        addSubview(fileIconView)

        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        addSubview(nameLabel)

        dirLabel.lineBreakMode = .byTruncatingHead
        dirLabel.maximumNumberOfLines = 1
        addSubview(dirLabel)

        kindBadgeLabel.alignment = .center
        kindBadgeLabel.maximumNumberOfLines = 1
        addSubview(kindBadgeLabel)

        statsLabel.alignment = .right
        statsLabel.lineBreakMode = .byClipping
        statsLabel.maximumNumberOfLines = 1
        addSubview(statsLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(file: AgentTurnFileChange, typography: AgentPaneTypography) {
        self.typography = typography
        self.changeKind = file.kind
        let scheme = MarkdownColorScheme.current

        let iconSize = max(12, ceil(typography.codeHeaderFontSize * 1.15))
        fileIconView.image = AgentFileIconRenderer.image(
            for: AgentFileIconKind.resolve(for: file.path),
            pointSize: iconSize
        )

        let nsPath = file.path as NSString
        let fileName = nsPath.lastPathComponent
        let parentDir = nsPath.deletingLastPathComponent

        let fontSize = typography.toolHeaderSuffixFontSize
        nameLabel.font = typography.codeFont(ofSize: fontSize, weight: .medium)
        nameLabel.textColor = scheme.primaryText.withAlphaComponent(0.92)
        nameLabel.stringValue = fileName.isEmpty ? file.path : fileName

        dirLabel.font = typography.codeFont(ofSize: max(10, fontSize - 1), weight: .regular)
        dirLabel.textColor = ListPaneStyle.tertiaryTextColor
        if file.kind == .renamed, let previousPath = file.previousPath, !previousPath.isEmpty {
            let prevName = (previousPath as NSString).lastPathComponent
            dirLabel.stringValue = parentDir.isEmpty ? "← \(prevName)" : "\(parentDir)  ← \(prevName)"
            dirLabel.isHidden = false
        } else if !parentDir.isEmpty {
            dirLabel.stringValue = parentDir
            dirLabel.isHidden = false
        } else {
            dirLabel.stringValue = ""
            dirLabel.isHidden = true
        }

        kindBadgeLabel.font = typography.codeFont(ofSize: max(9.5, typography.codeHeaderFontSize - 0.5), weight: .semibold)
        kindBadgeLabel.stringValue = file.kind.shortBadge
        kindBadgeLabel.textColor = Self.color(for: file.kind, scheme: scheme)

        if file.isBinary {
            statsLabel.attributedStringValue = NSAttributedString(
                string: "Binary",
                attributes: [
                    .font: typography.codeFont(ofSize: typography.codeHeaderFontSize, weight: .medium),
                    .foregroundColor: ListPaneStyle.tertiaryTextColor,
                ]
            )
        } else {
            statsLabel.attributedStringValue = AgentDiffViewerView.attributedStats(
                file.stats,
                fontSize: typography.codeHeaderFontSize,
                typography: typography,
                scheme: scheme
            )
        }

        toolTip = file.path
        updateAppearance()
        needsLayout = true
    }

    static func color(for kind: AgentTurnFileChangeKind, scheme: MarkdownColorScheme) -> NSColor {
        switch kind {
        case .added: scheme.diffAddedText
        case .modified: ListPaneStyle.secondaryTextColor
        case .deleted: scheme.diffRemovedText
        case .renamed: scheme.link
        }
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

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered
                ? NSColor.white.withAlphaComponent(0.065).cgColor
                : NSColor.clear.cgColor
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let leftPad: CGFloat = 8
        let rightPad: CGFloat = 8

        let iconSize = max(12, ceil(typography.codeHeaderFontSize * 1.15))
        fileIconView.frame = NSRect(x: leftPad, y: floor((h - iconSize) / 2), width: iconSize, height: iconSize)

        let statsSize = statsLabel.attributedStringValue.size()
        let statsW = statsSize.width > 0 ? ceil(statsSize.width) + 4 : 0
        let statsH = max(14, ceil(statsSize.height) + 2)
        statsLabel.frame = NSRect(
            x: max(leftPad, bounds.width - rightPad - statsW),
            y: floor((h - statsH) / 2),
            width: statsW,
            height: statsH
        )

        let badgeW = ceil(16 * typography.chromeScale)
        let badgeH = max(14, ceil(kindBadgeLabel.attributedStringValue.size().height) + 2)
        let badgeRightEdge = statsW > 0 ? statsLabel.frame.minX - 6 : bounds.width - rightPad
        kindBadgeLabel.frame = NSRect(
            x: max(leftPad, badgeRightEdge - badgeW),
            y: floor((h - badgeH) / 2),
            width: badgeW,
            height: badgeH
        )

        let textStartX = fileIconView.frame.maxX + 7
        let textRightLimit = max(textStartX, kindBadgeLabel.frame.minX - 8)
        let availableTextW = max(0, textRightLimit - textStartX)

        // The text cell includes drawing insets that the label's intrinsic size omits.
        let nameSize = nameLabel.cell?.cellSize ?? nameLabel.intrinsicContentSize
        let nameH = max(15, ceil(nameSize.height))
        let naturalNameW = ceil(nameSize.width)

        if dirLabel.isHidden || availableTextW <= naturalNameW + 18 {
            nameLabel.frame = NSRect(
                x: textStartX,
                y: floor((h - nameH) / 2),
                width: availableTextW,
                height: nameH
            )
            dirLabel.frame = .zero
        } else {
            nameLabel.frame = NSRect(
                x: textStartX,
                y: floor((h - nameH) / 2),
                width: naturalNameW,
                height: nameH
            )
            let dirX = nameLabel.frame.maxX + 8
            let dirW = max(0, textRightLimit - dirX)
            let dirH = max(14, ceil(dirLabel.attributedStringValue.size().height) + 2)
            dirLabel.frame = NSRect(
                x: dirX,
                y: floor((h - dirH) / 2),
                width: dirW,
                height: dirH
            )
        }
    }
}

/// Hoverable pill button for the "Review" CTA on `AgentTurnChangesSummaryCellView`.
@MainActor
private final class AgentTurnReviewPillButton: NSControl {
    private let titleLabel = NSTextField(labelWithString: "Review")
    private let iconView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var typography: AgentPaneTypography = .default

    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7

        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = ListPaneStyle.primaryTextColor
        titleLabel.maximumNumberOfLines = 1
        addSubview(titleLabel)

        iconView.unregisterDraggedTypes()
        iconView.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: "Review changes")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = ListPaneStyle.secondaryTextColor
        addSubview(iconView)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        titleLabel.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .semibold)
        needsLayout = true
    }

    func fittingWidth() -> CGFloat {
        let textW = ceil(titleLabel.attributedStringValue.size().width)
        let iconW = ceil(11 * typography.chromeScale)
        return max(66, 10 + textW + 5 + iconW + 9)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let textSize = titleLabel.attributedStringValue.size()
        let textW = ceil(textSize.width) + 2
        let textH = max(14, ceil(textSize.height) + 2)
        let iconW = ceil(10 * typography.chromeScale)
        let totalW = textW + 4 + iconW
        let startX = max(8, floor((bounds.width - totalW) / 2))
        titleLabel.frame = NSRect(x: startX, y: floor((h - textH) / 2), width: textW, height: textH)
        iconView.frame = NSRect(x: titleLabel.frame.maxX + 4, y: floor((h - iconW) / 2), width: iconW, height: iconW)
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

    override func mouseDown(with event: NSEvent) {
        onPress?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.16 : 0.09).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.28 : 0.16).cgColor
        }
    }
}

/// Trailing Timeline summary card showing all Git net changes produced in a completed turn,
/// with per-file rows and a "Review" entry button that launches the multi-file Diff Review panel.
@MainActor
final class AgentTurnChangesSummaryCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentTurnChangesSummaryCell")
    static let maxVisibleFileRows = 5

    private let cardView = FlippedContainerView()
    private let headerBar = FlippedContainerView()
    private let headerDivider = NSView()
    private let headerIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")
    private let reviewButton = AgentTurnReviewPillButton()
    private var fileRowViews: [AgentTurnSummaryFileRowView] = []
    private let overflowButton = NSButton(title: "", target: nil, action: nil)

    private var currentSummary: AgentTurnChangesSummary?
    private var typography: AgentPaneTypography = .default

    var onFocusClick: (() -> Void)?
    var onOpenReview: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var displayedHeaderTitle: String { titleLabel.stringValue }
    var visibleFileRowCount: Int { fileRowViews.filter { !$0.isHidden }.count }
    var isOverflowButtonVisible: Bool { !overflowButton.isHidden }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        cardView.layer?.masksToBounds = true
        addSubview(cardView)

        headerBar.wantsLayer = true
        cardView.addSubview(headerBar)

        headerDivider.wantsLayer = true
        headerBar.addSubview(headerDivider)

        headerIconView.unregisterDraggedTypes()
        headerIconView.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Changed files")?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        headerIconView.imageScaling = .scaleProportionallyDown
        headerIconView.contentTintColor = ListPaneStyle.secondaryTextColor
        headerBar.addSubview(headerIconView)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        headerBar.addSubview(titleLabel)

        statsLabel.lineBreakMode = .byClipping
        statsLabel.maximumNumberOfLines = 1
        headerBar.addSubview(statsLabel)

        reviewButton.onPress = { [weak self] in
            self?.onFocusClick?()
            self?.onOpenReview?(0)
        }
        headerBar.addSubview(reviewButton)

        overflowButton.isBordered = false
        overflowButton.refusesFirstResponder = true
        overflowButton.alignment = .left
        overflowButton.contentTintColor = ListPaneStyle.secondaryTextColor
        overflowButton.target = self
        overflowButton.action = #selector(overflowTapped)
        overflowButton.isHidden = true
        cardView.addSubview(overflowButton)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        summary: AgentTurnChangesSummary,
        typography: AgentPaneTypography = .default
    ) {
        self.currentSummary = summary
        self.typography = typography
        let scheme = MarkdownColorScheme.current

        let count = summary.fileCount
        titleLabel.font = typography.bodyFont(ofSize: typography.toolHeaderFontSize, weight: .medium)
        titleLabel.textColor = scheme.primaryText.withAlphaComponent(0.92)
        titleLabel.stringValue = count == 1 ? "1 file changed" : "\(count) files changed"

        statsLabel.attributedStringValue = AgentDiffViewerView.attributedStats(
            summary.stats,
            fontSize: typography.codeHeaderFontSize,
            typography: typography,
            scheme: scheme
        )
        reviewButton.applyTypography(typography)

        let visibleFiles = Array(summary.files.prefix(Self.maxVisibleFileRows))
        while fileRowViews.count < visibleFiles.count {
            let rowView = AgentTurnSummaryFileRowView()
            cardView.addSubview(rowView)
            fileRowViews.append(rowView)
        }
        for (idx, rowView) in fileRowViews.enumerated() {
            if idx < visibleFiles.count {
                rowView.isHidden = false
                rowView.configure(file: visibleFiles[idx], typography: typography)
                rowView.onClick = { [weak self] in
                    self?.onFocusClick?()
                    self?.onOpenReview?(idx)
                }
            } else {
                rowView.isHidden = true
                rowView.onClick = nil
            }
        }

        let remaining = summary.files.count - visibleFiles.count
        if remaining > 0 {
            overflowButton.isHidden = false
            overflowButton.font = typography.bodyFont(ofSize: typography.codeHeaderFontSize, weight: .medium)
            overflowButton.title = remaining == 1
                ? "+ 1 more file · Review all"
                : "+ \(remaining) more files · Review all"
        } else {
            overflowButton.isHidden = true
        }

        updateAppearance()
        needsLayout = true
    }

    func triggerReview(fileIndex: Int = 0) {
        onFocusClick?()
        onOpenReview?(fileIndex)
    }

    @objc private func overflowTapped() {
        onFocusClick?()
        onOpenReview?(Self.maxVisibleFileRows)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
            headerBar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.025).cgColor
            headerDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        }
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography)
        let cardHeight = max(44, bounds.height - Self.topPadding - Self.bottomPadding)
        cardView.frame = NSRect(x: col.x, y: Self.topPadding, width: col.width, height: cardHeight)

        let headerH = Self.headerHeight(for: typography)
        headerBar.frame = NSRect(x: 0, y: 0, width: col.width, height: headerH)
        headerDivider.frame = NSRect(x: 0, y: max(0, headerH - 1), width: col.width, height: 1)

        let buttonH = ceil(22 * typography.chromeScale)
        let buttonW = min(reviewButton.fittingWidth(), max(58, col.width * 0.35))
        reviewButton.frame = NSRect(
            x: max(10, col.width - 10 - buttonW),
            y: floor((headerH - buttonH) / 2),
            width: buttonW,
            height: buttonH
        )

        let iconSize = ceil(13 * typography.chromeScale)
        headerIconView.frame = NSRect(x: 12, y: floor((headerH - iconSize) / 2), width: iconSize, height: iconSize)

        let titleX = headerIconView.frame.maxX + 7
        let rightLimit = max(titleX, reviewButton.frame.minX - 10)
        let statsSize = statsLabel.attributedStringValue.size()
        let statsW = statsSize.width > 0 ? ceil(statsSize.width) + 4 : 0
        let statsH = max(14, ceil(statsSize.height) + 2)
        let titleSize = titleLabel.cell?.cellSize ?? titleLabel.intrinsicContentSize
        let titleH = max(16, ceil(titleSize.height))
        let naturalTitleW = ceil(titleSize.width)

        let maxTitleW = max(20, rightLimit - titleX - (statsW > 0 ? statsW + 8 : 0))
        let titleW = min(naturalTitleW, maxTitleW)
        titleLabel.frame = NSRect(x: titleX, y: floor((headerH - titleH) / 2), width: titleW, height: titleH)

        let statsX = titleLabel.frame.maxX + 8
        let availableStatsW = max(0, rightLimit - statsX)
        statsLabel.isHidden = statsW == 0 || availableStatsW < 18
        statsLabel.frame = NSRect(
            x: statsX,
            y: floor((headerH - statsH) / 2),
            width: min(statsW, availableStatsW),
            height: statsH
        )

        var cursorY = headerH + Self.bodyVerticalPadding
        let rowH = Self.fileRowHeight(for: typography)
        let rowW = max(40, col.width - 12)
        for rowView in fileRowViews where !rowView.isHidden {
            rowView.frame = NSRect(x: 6, y: cursorY, width: rowW, height: rowH)
            cursorY += rowH
        }

        if !overflowButton.isHidden {
            let overflowH = Self.overflowRowHeight(for: typography)
            overflowButton.frame = NSRect(x: 14, y: cursorY, width: max(40, col.width - 28), height: overflowH)
        }
    }

    // MARK: - Height Metrics

    private static let topPadding: CGFloat = 8
    private static let bottomPadding: CGFloat = 8
    private static let bodyVerticalPadding: CGFloat = 5

    static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        ceil(34 * typography.chromeScale)
    }

    static func fileRowHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(24, ceil(26 * typography.chromeScale))
    }

    static func overflowRowHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(22, ceil(24 * typography.chromeScale))
    }

    static func requiredHeight(
        summary: AgentTurnChangesSummary,
        typography: AgentPaneTypography = .default
    ) -> CGFloat {
        let visibleCount = min(summary.files.count, maxVisibleFileRows)
        let hasOverflow = summary.files.count > maxVisibleFileRows
        return topPadding
            + headerHeight(for: typography)
            + bodyVerticalPadding * 2
            + CGFloat(visibleCount) * fileRowHeight(for: typography)
            + (hasOverflow ? overflowRowHeight(for: typography) : 0)
            + bottomPadding
    }
}
