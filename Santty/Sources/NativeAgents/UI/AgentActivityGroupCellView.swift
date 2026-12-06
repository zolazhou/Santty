import AppKit
import QuartzCore

// MARK: - Passthrough ScrollView (Never Traps Outer Timeline Scroll)

@MainActor
private final class PassthroughActivityScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let docH = documentView?.bounds.height ?? 0
        let clipBounds = contentView.bounds
        let maxScrollY = max(0, docH - clipBounds.height)

        if maxScrollY <= 0.5 {
            nextResponder?.scrollWheel(with: event)
            return
        }

        let deltaY = event.scrollingDeltaY
        let atTop = clipBounds.origin.y <= 0.5
        let atBottom = clipBounds.origin.y >= maxScrollY - 0.5

        if (deltaY > 0 && atTop) || (deltaY < 0 && atBottom) {
            nextResponder?.scrollWheel(with: event)
            return
        }

        super.scrollWheel(with: event)
    }
}

@MainActor
private final class FlippedActivityView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Inline Formatted Activity Item Row (Inside Activity Group)

@MainActor
private final class AgentActivityItemRowView: NSView {
    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private lazy var headerShimmer = AgentTextShimmer(targetView: headerButton)
    private let detailCard = FlippedActivityView()
    private let detailView = SelectableDisplayTextView()

    private var typography: AgentPaneTypography = .default
    private var currentCallID: String = ""
    private var canExpand = false
    private var isExpanded = false

    var onToggle: ((String) -> Void)?
    var onFocusClick: (() -> Void)? { didSet { detailView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { detailView.onReturnFocusToComposer = onReturnFocusToComposer } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        headerButton.isBordered = false
        headerButton.refusesFirstResponder = true
        headerButton.alignment = .left
        headerButton.lineBreakMode = .byTruncatingTail
        headerButton.target = self
        headerButton.action = #selector(rowTapped)
        addSubview(headerButton)

        detailCard.wantsLayer = true
        detailCard.layer?.cornerRadius = 8
        detailCard.isHidden = true
        addSubview(detailCard)
        detailCard.addSubview(detailView)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        call: AgentToolCallSnapshot,
        approvedToolCallIDs: Set<String>,
        isExpanded: Bool,
        typography: AgentPaneTypography
    ) {
        self.typography = typography
        self.currentCallID = call.id
        let presentation = AgentToolCallPresentation.format(call: call, approvedToolCallIDs: approvedToolCallIDs)
        self.canExpand = presentation.hasDetails
        self.isExpanded = isExpanded && presentation.hasDetails

        let attributed = Self.attributedTitle(
            for: presentation,
            isExpanded: self.isExpanded,
            typography: typography
        )
        headerButton.attributedTitle = attributed
        headerButton.toolTip = presentation.toolTip
        headerButton.isEnabled = presentation.hasDetails
        headerShimmer.setActive(presentation.isRunning, textWidth: ceil(attributed.size().width))

        detailCard.isHidden = !self.isExpanded
        if self.isExpanded {
            detailView.textStorage?.setAttributedString(
                AgentToolCallCellView.detailAttributedString(for: call, typography: typography)
            )
        }
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        headerShimmer.updateWindowAttachment(isAttached: window != nil)
    }

    @objc private func rowTapped() {
        onFocusClick?()
        if canExpand {
            onToggle?(currentCallID)
        }
        onReturnFocusToComposer?()
    }

    override func layout() {
        super.layout()
        let headerH = Self.headerHeight(for: typography)
        headerButton.frame = NSRect(x: 0, y: 0, width: bounds.width, height: headerH)
        headerShimmer.updateLayout(textWidth: ceil(headerButton.attributedTitle.size().width))
        if !detailCard.isHidden {
            let cardY = headerH + 4
            let cardH = max(24, bounds.height - cardY - 6)
            detailCard.frame = NSRect(x: 0, y: cardY, width: bounds.width, height: cardH)
            detailView.frame = NSRect(x: 10, y: 8, width: max(20, bounds.width - 20), height: max(12, cardH - 16))
            detailView.textContainer?.containerSize = NSSize(width: detailView.bounds.width, height: .greatestFiniteMagnitude)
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

    static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(22, ceil(typography.toolHeaderFontSize + 11.5))
    }

    static func requiredHeight(
        call: AgentToolCallSnapshot,
        isExpanded: Bool,
        width: CGFloat,
        typography: AgentPaneTypography
    ) -> CGFloat {
        let headerH = headerHeight(for: typography)
        let hasDetails = call.rawInput != nil
            || call.outputText?.isEmpty == false
            || !call.diffs.isEmpty
            || !call.locations.isEmpty
        guard isExpanded && hasDetails else { return headerH + 2 }

        let detailWidth = max(40, width - 20)
        let bodyHeight = SelectableDisplayTextView.measureHeight(
            for: AgentToolCallCellView.detailAttributedString(for: call, typography: typography),
            width: detailWidth
        )
        let cardHeight = min(ceil(320 * max(1, typography.scale)), bodyHeight + 18)
        return headerH + 4 + cardHeight + 6
    }

    static func attributedTitle(
        for presentation: AgentToolCallPresentation,
        isExpanded: Bool,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: typography.toolHeaderFontSize, weight: .regular)
        let suffixFont = NSFont.systemFont(ofSize: typography.toolHeaderSuffixFontSize, weight: .regular)

        let verbColor = presentation.isRunning
            ? NSColor.white.withAlphaComponent(0.90)
            : NSColor.white.withAlphaComponent(0.56)
        let targetColor = presentation.isRunning
            ? NSColor.white.withAlphaComponent(0.95)
            : NSColor.white.withAlphaComponent(0.68)
        let anchorColor = NSColor.white.withAlphaComponent(0.54)
        let chevronColor = NSColor.white.withAlphaComponent(0.38)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let out = NSMutableAttributedString()

        switch presentation.style {
        case let .file(verb, reference, showChevron):
            out.append(NSAttributedString(string: verb + "  ", attributes: [
                .font: font,
                .foregroundColor: verbColor,
                .paragraphStyle: paragraph,
            ]))

            let iconSize = max(12, ceil(typography.toolHeaderFontSize * 1.08))
            let iconImage = AgentFileIconRenderer.image(for: reference.iconKind, pointSize: iconSize)
            let attachment = NSTextAttachment()
            attachment.image = iconImage
            let yOffset = floor((font.capHeight - iconSize) / 2)
            attachment.bounds = NSRect(x: 0, y: yOffset, width: iconSize, height: iconSize)
            out.append(NSAttributedString(attachment: attachment))

            out.append(NSAttributedString(string: " " + reference.displayName, attributes: [
                .font: font,
                .foregroundColor: targetColor,
                .paragraphStyle: paragraph,
            ]))

            if let anchor = reference.lineAnchor {
                out.append(NSAttributedString(string: " " + anchor, attributes: [
                    .font: font,
                    .foregroundColor: anchorColor,
                    .paragraphStyle: paragraph,
                ]))
            }

            appendStatusAndDisclosure(
                to: out,
                isRunning: presentation.isRunning,
                isFailed: presentation.isFailed,
                showChevron: showChevron || isExpanded,
                isExpanded: isExpanded,
                suffixFont: suffixFont,
                chevronColor: chevronColor,
                paragraph: paragraph
            )

        case let .action(verb, summary, showShield, showChevron):
            if let verb {
                out.append(NSAttributedString(string: verb + " ", attributes: [
                    .font: font,
                    .foregroundColor: verbColor,
                    .paragraphStyle: paragraph,
                ]))
            }
            out.append(NSAttributedString(string: summary, attributes: [
                .font: font,
                .foregroundColor: targetColor,
                .paragraphStyle: paragraph,
            ]))

            if showShield {
                out.append(NSAttributedString(string: "  ", attributes: [
                    .font: font,
                    .paragraphStyle: paragraph,
                ]))
                let shieldSize = max(10.5, ceil(typography.toolHeaderFontSize * 0.88))
                let shieldImg = AgentFileIconRenderer.shieldImage(pointSize: shieldSize)
                let attachment = NSTextAttachment()
                attachment.image = shieldImg
                let yOffset = floor((font.capHeight - shieldImg.size.height) / 2)
                attachment.bounds = NSRect(x: 0, y: yOffset, width: shieldImg.size.width, height: shieldImg.size.height)
                out.append(NSAttributedString(attachment: attachment))
            }

            appendStatusAndDisclosure(
                to: out,
                isRunning: presentation.isRunning,
                isFailed: presentation.isFailed,
                showChevron: showChevron,
                isExpanded: isExpanded,
                suffixFont: suffixFont,
                chevronColor: chevronColor,
                paragraph: paragraph
            )
        }

        return out
    }

    private static func appendStatusAndDisclosure(
        to out: NSMutableAttributedString,
        isRunning: Bool,
        isFailed: Bool,
        showChevron: Bool,
        isExpanded: Bool,
        suffixFont: NSFont,
        chevronColor: NSColor,
        paragraph: NSParagraphStyle
    ) {
        if isRunning {
            out.append(NSAttributedString(string: "  …", attributes: [
                .font: suffixFont,
                .foregroundColor: chevronColor,
                .paragraphStyle: paragraph,
            ]))
        } else if isFailed {
            out.append(NSAttributedString(string: "  · Failed", attributes: [
                .font: suffixFont,
                .foregroundColor: NSColor.systemRed.withAlphaComponent(0.85),
                .paragraphStyle: paragraph,
            ]))
        }

        if showChevron {
            out.append(NSAttributedString(string: isExpanded ? "  ⌄" : "  ›", attributes: [
                .font: suffixFont,
                .foregroundColor: chevronColor,
                .paragraphStyle: paragraph,
            ]))
        }
    }
}

// MARK: - Collapsible Activity Group Cell (Header + Rolling Top-Fade Viewport)

@MainActor
final class AgentActivityGroupCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentActivityGroupCell")

    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private lazy var headerShimmer = AgentTextShimmer(targetView: headerButton)
    private let scrollMaskContainer = FlippedActivityView()
    private let scrollView = PassthroughActivityScrollView()
    private let listContainer = FlippedActivityView()
    private let fadeMaskLayer = CAGradientLayer()

    private var itemViews: [AgentActivityItemRowView] = []
    private var groupID: String = ""
    private var calls: [AgentToolCallSnapshot] = []
    private var approvedToolCallIDs = Set<String>()
    private var expandedCallIDs = Set<String>()
    private var isGroupExpanded = true
    private var isTurnActive = false
    private var typography: AgentPaneTypography = .default
    private var isInnerPinnedToBottom = true
    private var lastRenderedCallCount = 0

    var isHeaderShimmerActive: Bool { headerShimmer.isActive }
    var isHeaderShimmerAnimating: Bool { headerShimmer.isAnimating }

    var onToggleGroup: (() -> Void)?
    var onToggleCall: ((String) -> Void)?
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
        headerButton.action = #selector(toggleGroupTapped)
        addSubview(headerButton)

        scrollMaskContainer.wantsLayer = true
        addSubview(scrollMaskContainer)

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = listContainer
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(innerScrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        scrollMaskContainer.addSubview(scrollView)

        fadeMaskLayer.isGeometryFlipped = true
        fadeMaskLayer.startPoint = CGPoint(x: 0.5, y: 0)
        fadeMaskLayer.endPoint = CGPoint(x: 0.5, y: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func configure(
        groupID: String,
        calls: [AgentToolCallSnapshot],
        approvedToolCallIDs: Set<String>,
        isTurnActive: Bool,
        isGroupExpanded: Bool,
        expandedCallIDs: Set<String>,
        typography: AgentPaneTypography
    ) {
        let isSameGroup = (self.groupID == groupID)
        let grew = isSameGroup && calls.count > lastRenderedCallCount

        self.groupID = groupID
        self.calls = calls
        self.approvedToolCallIDs = approvedToolCallIDs
        self.isTurnActive = isTurnActive
        self.isGroupExpanded = isGroupExpanded
        self.expandedCallIDs = expandedCallIDs
        self.typography = typography
        if !isSameGroup {
            isInnerPinnedToBottom = true
        }
        lastRenderedCallCount = calls.count

        let headerTitle = Self.headerAttributedTitle(
            calls: calls,
            isTurnActive: isTurnActive,
            isExpanded: isGroupExpanded,
            typography: typography
        )
        headerButton.attributedTitle = headerTitle
        let shouldShimmerHeader = isTurnActive || calls.contains(where: { $0.status == .inProgress || $0.status == .pending })
        headerShimmer.setActive(shouldShimmerHeader, textWidth: ceil(headerTitle.size().width))

        scrollMaskContainer.isHidden = !isGroupExpanded
        if isGroupExpanded {
            syncItemViews()
        }

        needsLayout = true
        if isGroupExpanded && (!isSameGroup || (grew && isInnerPinnedToBottom) || (isTurnActive && isInnerPinnedToBottom)) {
            layoutSubtreeIfNeeded()
            scrollInnerToBottom()
        }
    }

    private func syncItemViews() {
        while itemViews.count < calls.count {
            let rowView = AgentActivityItemRowView()
            rowView.onFocusClick = { [weak self] in self?.onFocusClick?() }
            rowView.onReturnFocusToComposer = { [weak self] in self?.onReturnFocusToComposer?() }
            rowView.onToggle = { [weak self] callID in
                self?.onToggleCall?(callID)
            }
            listContainer.addSubview(rowView)
            itemViews.append(rowView)
        }
        while itemViews.count > calls.count {
            let removed = itemViews.removeLast()
            removed.removeFromSuperview()
        }

        for (idx, call) in calls.enumerated() {
            let rowID = "tool:\(call.id)"
            itemViews[idx].configure(
                call: call,
                approvedToolCallIDs: approvedToolCallIDs,
                isExpanded: expandedCallIDs.contains(rowID),
                typography: typography
            )
        }
    }

    @objc private func toggleGroupTapped() {
        onFocusClick?()
        onToggleGroup?()
        onReturnFocusToComposer?()
    }

    @objc private func innerScrollBoundsChanged() {
        let clipBounds = scrollView.contentView.bounds
        let docH = listContainer.bounds.height
        let distanceFromBottom = docH - clipBounds.maxY
        isInnerPinnedToBottom = distanceFromBottom <= 16 || docH <= clipBounds.height + 1
        updateFadeMask()
    }

    private func scrollInnerToBottom() {
        let docH = listContainer.bounds.height
        let clipH = scrollView.contentView.bounds.height
        let maxY = max(0, docH - clipH)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isInnerPinnedToBottom = true
        updateFadeMask()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        headerShimmer.updateWindowAttachment(isAttached: window != nil)
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width, typography: typography)
        let headerH = Self.headerHeight(for: typography)
        headerButton.frame = NSRect(x: col.x, y: 2, width: col.width, height: headerH)
        headerShimmer.updateLayout(textWidth: ceil(headerButton.attributedTitle.size().width))

        guard isGroupExpanded else { return }

        let indent = Self.listIndent
        let listWidth = max(40, col.width - indent)
        let topY = headerH + Self.headerToListSpacing
        let viewportH = max(0, bounds.height - topY - Self.bottomPadding)

        scrollMaskContainer.frame = NSRect(x: col.x + indent, y: topY, width: listWidth, height: viewportH)
        scrollView.frame = scrollMaskContainer.bounds

        var cursorY: CGFloat = 0
        for (idx, call) in calls.enumerated() where idx < itemViews.count {
            let rowID = "tool:\(call.id)"
            let rowH = AgentActivityItemRowView.requiredHeight(
                call: call,
                isExpanded: expandedCallIDs.contains(rowID),
                width: listWidth,
                typography: typography
            )
            itemViews[idx].frame = NSRect(x: 0, y: cursorY, width: listWidth, height: rowH)
            cursorY += rowH + Self.itemSpacing
        }
        let docH = max(viewportH, cursorY > 0 ? cursorY - Self.itemSpacing : 0)
        listContainer.frame = NSRect(x: 0, y: 0, width: listWidth, height: docH)

        if isInnerPinnedToBottom, docH > viewportH {
            let maxY = docH - viewportH
            if abs(scrollView.contentView.bounds.origin.y - maxY) > 0.5 {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
        updateFadeMask()
    }

    private func updateFadeMask() {
        let clipBounds = scrollView.contentView.bounds
        let docH = listContainer.bounds.height
        let maxScrollY = max(0, docH - clipBounds.height)

        guard maxScrollY > 2, clipBounds.height > 20 else {
            scrollMaskContainer.layer?.mask = nil
            return
        }

        let scrollY = clipBounds.origin.y
        let needsTopFade = scrollY > 1
        let needsBottomFade = scrollY < maxScrollY - 1

        guard needsTopFade || needsBottomFade else {
            scrollMaskContainer.layer?.mask = nil
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMaskLayer.frame = scrollMaskContainer.bounds

        let clear = NSColor.clear.cgColor
        let opaque = NSColor.black.cgColor
        let topFraction = Double(min(0.24, 34.0 / clipBounds.height))
        let bottomFraction = Double(min(0.12, 18.0 / clipBounds.height))

        switch (needsTopFade, needsBottomFade) {
        case (true, true):
            fadeMaskLayer.colors = [clear, opaque, opaque, clear]
            fadeMaskLayer.locations = [
                NSNumber(value: 0.0),
                NSNumber(value: topFraction),
                NSNumber(value: 1.0 - bottomFraction),
                NSNumber(value: 1.0),
            ]
        case (true, false):
            fadeMaskLayer.colors = [clear, opaque, opaque]
            fadeMaskLayer.locations = [
                NSNumber(value: 0.0),
                NSNumber(value: topFraction),
                NSNumber(value: 1.0),
            ]
        case (false, true):
            fadeMaskLayer.colors = [opaque, opaque, clear]
            fadeMaskLayer.locations = [
                NSNumber(value: 0.0),
                NSNumber(value: 1.0 - bottomFraction),
                NSNumber(value: 1.0),
            ]
        case (false, false):
            break
        }

        if scrollMaskContainer.layer?.mask !== fadeMaskLayer {
            scrollMaskContainer.layer?.mask = fadeMaskLayer
        }
        CATransaction.commit()
    }

    // MARK: - Metrics & Formatting

    private static let listIndent: CGFloat = 12
    private static let headerToListSpacing: CGFloat = 2
    private static let itemSpacing: CGFloat = 1
    private static let bottomPadding: CGFloat = 4

    static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(22, ceil(typography.toolHeaderFontSize + 10.5))
    }

    static func maxViewportHeight(for typography: AgentPaneTypography) -> CGFloat {
        ceil(320 * max(1, typography.scale))
    }

    private static func headerAttributedTitle(
        calls: [AgentToolCallSnapshot],
        isTurnActive: Bool,
        isExpanded: Bool,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let title = AgentToolCallPresentation.groupHeaderTitle(
            for: calls,
            isTurnActive: isTurnActive,
            isExpanded: isExpanded
        )
        let hasActiveCall = isTurnActive || calls.contains(where: { $0.status == .inProgress || $0.status == .pending })
        let titleColor = hasActiveCall
            ? NSColor.white.withAlphaComponent(0.94)
            : NSColor.white.withAlphaComponent(0.60)
        let chevronColor = hasActiveCall
            ? NSColor.white.withAlphaComponent(0.64)
            : NSColor.white.withAlphaComponent(0.42)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let out = NSMutableAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: typography.toolHeaderFontSize, weight: .regular),
            .foregroundColor: titleColor,
            .paragraphStyle: paragraph,
        ])
        out.append(NSAttributedString(string: isExpanded ? "  ⌄" : "  ›", attributes: [
            .font: NSFont.systemFont(ofSize: typography.toolHeaderSuffixFontSize, weight: .regular),
            .foregroundColor: chevronColor,
            .paragraphStyle: paragraph,
        ]))
        return out
    }

    static func requiredHeight(
        calls: [AgentToolCallSnapshot],
        isGroupExpanded: Bool,
        expandedCallIDs: Set<String>,
        width: CGFloat,
        typography: AgentPaneTypography = .default
    ) -> CGFloat {
        let headerH = headerHeight(for: typography)
        guard isGroupExpanded, !calls.isEmpty else {
            return headerH + 6
        }
        let col = AgentColumnMetrics.columnFrame(in: width, typography: typography)
        let listWidth = max(40, col.width - listIndent)
        var totalListHeight: CGFloat = 0
        for call in calls {
            let rowID = "tool:\(call.id)"
            totalListHeight += AgentActivityItemRowView.requiredHeight(
                call: call,
                isExpanded: expandedCallIDs.contains(rowID),
                width: listWidth,
                typography: typography
            )
            totalListHeight += itemSpacing
        }
        if totalListHeight > 0 {
            totalListHeight -= itemSpacing
        }

        // Allow expanded inline detail cards to stretch the viewport comfortably
        let hasExpandedDetail = calls.contains { expandedCallIDs.contains("tool:\($0.id)") }
        let cap = hasExpandedDetail
            ? maxViewportHeight(for: typography) + ceil(200 * max(1, typography.scale))
            : maxViewportHeight(for: typography)
        let viewportH = min(cap, totalListHeight)
        return 2 + headerH + headerToListSpacing + viewportH + bottomPadding
    }
}
