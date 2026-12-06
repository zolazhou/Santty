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

// MARK: - Inline Formatted Activity Step Row (Tool Call or Thinking Inside Activity Group)

@MainActor
private final class AgentActivityItemRowView: NSView {
    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private lazy var headerShimmer = AgentTextShimmer(targetView: headerButton)
    private let detailCard = FlippedActivityView()
    private let detailView = SelectableDisplayTextView()

    private var typography: AgentPaneTypography = .default
    private var currentStepID: String = ""
    private var canExpand = false
    private var isExpanded = false

    var isHeaderShimmerActive: Bool { headerShimmer.isActive }
    var isHeaderShimmerAnimating: Bool { headerShimmer.isAnimating }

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
        detailCard.layer?.masksToBounds = true
        detailCard.isHidden = true
        addSubview(detailCard)
        detailCard.addSubview(detailView)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        step: AgentActivityStep,
        approvedToolCallIDs: Set<String>,
        isExpanded: Bool,
        typography: AgentPaneTypography
    ) {
        self.typography = typography
        self.currentStepID = step.id

        switch step {
        case let .toolCall(call):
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

        case let .thinking(_, text, isStreaming, durationSeconds):
            let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            self.canExpand = hasContent
            self.isExpanded = isExpanded && hasContent

            let attributed = Self.thinkingAttributedTitle(
                isStreaming: isStreaming,
                durationSeconds: durationSeconds,
                isExpanded: self.isExpanded,
                showChevron: hasContent || isStreaming,
                typography: typography
            )
            headerButton.attributedTitle = attributed
            headerButton.toolTip = nil
            headerButton.isEnabled = hasContent
            headerShimmer.setActive(isStreaming, textWidth: ceil(attributed.size().width))

            detailCard.isHidden = !self.isExpanded
            if self.isExpanded {
                detailView.textStorage?.setAttributedString(
                    Self.thinkingDetailAttributedString(text, typography: typography)
                )
            }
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
            onToggle?(currentStepID)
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
        step: AgentActivityStep,
        isExpanded: Bool,
        width: CGFloat,
        typography: AgentPaneTypography
    ) -> CGFloat {
        let headerH = headerHeight(for: typography)
        switch step {
        case let .toolCall(call):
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

        case let .thinking(_, text, _, _):
            let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard isExpanded && hasContent else { return headerH + 2 }

            let detailWidth = max(40, width - 20)
            let bodyHeight = SelectableDisplayTextView.measureHeight(
                for: thinkingDetailAttributedString(text, typography: typography),
                width: detailWidth
            )
            let cardHeight = min(ceil(320 * max(1, typography.scale)), bodyHeight + 18)
            return headerH + 4 + cardHeight + 6
        }
    }

    static func thinkingDetailAttributedString(
        _ text: String,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(2, (3 * typography.scale).rounded())
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: typography.thinkingFontSize, weight: .regular),
            .foregroundColor: ListPaneStyle.secondaryTextColor,
            .paragraphStyle: style,
        ])
    }

    static func thinkingAttributedTitle(
        isStreaming: Bool,
        durationSeconds: TimeInterval?,
        isExpanded: Bool,
        showChevron: Bool,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: typography.toolHeaderFontSize, weight: .regular)
        let suffixFont = NSFont.systemFont(ofSize: typography.toolHeaderSuffixFontSize, weight: .regular)
        let titleColor = isStreaming
            ? NSColor.white.withAlphaComponent(0.90)
            : NSColor.white.withAlphaComponent(0.56)
        let chevronColor = NSColor.white.withAlphaComponent(0.38)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let title = AgentDurationFormatter.thinkingTitle(isStreaming: isStreaming, durationSeconds: durationSeconds)
        let out = NSMutableAttributedString(string: title, attributes: [
            .font: font,
            .foregroundColor: titleColor,
            .paragraphStyle: paragraph,
        ])
        if showChevron {
            out.append(NSAttributedString(string: isExpanded ? "  ⌄" : "  ›", attributes: [
                .font: suffixFont,
                .foregroundColor: chevronColor,
                .paragraphStyle: paragraph,
            ]))
        }
        return out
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
    private let directStepView = AgentActivityItemRowView()
    private let scrollMaskContainer = FlippedActivityView()
    private let scrollView = PassthroughActivityScrollView()
    private let listContainer = FlippedActivityView()
    private let fadeMaskLayer = CAGradientLayer()

    private var itemViews: [AgentActivityItemRowView] = []
    private var groupID: String = ""
    private var titleOverride: String?
    private var steps: [AgentActivityStep] = []
    private var approvedToolCallIDs = Set<String>()
    private var expandedStepIDs = Set<String>()
    private var isGroupExpanded = true
    private var isTurnActive = false
    private var indentLevel: Int = 0
    private var isDirectSingleStepMode = false
    private var typography: AgentPaneTypography = .default
    private var isInnerPinnedToBottom = true
    private var lastRenderedStepCount = 0

    var isHeaderShimmerActive: Bool {
        isDirectSingleStepMode ? directStepView.isHeaderShimmerActive : headerShimmer.isActive
    }
    var isHeaderShimmerAnimating: Bool {
        isDirectSingleStepMode ? directStepView.isHeaderShimmerAnimating : headerShimmer.isAnimating
    }

    var onToggleGroup: (() -> Void)?
    var onToggleStep: ((String) -> Void)?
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

        directStepView.isHidden = true
        directStepView.onFocusClick = { [weak self] in self?.onFocusClick?() }
        directStepView.onReturnFocusToComposer = { [weak self] in self?.onReturnFocusToComposer?() }
        directStepView.onToggle = { [weak self] _ in self?.onToggleGroup?() }
        addSubview(directStepView)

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

    private static func usesDirectSingleStepMode(
        steps: [AgentActivityStep],
        titleOverride: String?,
        isTurnActive: Bool
    ) -> Bool {
        guard !isTurnActive, titleOverride == nil, steps.count == 1 else {
            return false
        }
        return !steps[0].isActive
    }

    func configure(
        groupID: String,
        titleOverride: String? = nil,
        steps: [AgentActivityStep],
        approvedToolCallIDs: Set<String>,
        isTurnActive: Bool,
        isGroupExpanded: Bool,
        expandedStepIDs: Set<String>,
        indentLevel: Int = 0,
        typography: AgentPaneTypography
    ) {
        let isSameGroup = (self.groupID == groupID)
        let grew = isSameGroup && steps.count > lastRenderedStepCount

        self.groupID = groupID
        self.titleOverride = titleOverride
        self.steps = steps
        self.approvedToolCallIDs = approvedToolCallIDs
        self.isTurnActive = isTurnActive
        self.isGroupExpanded = isGroupExpanded
        self.expandedStepIDs = expandedStepIDs
        self.indentLevel = indentLevel
        self.typography = typography
        if !isSameGroup {
            isInnerPinnedToBottom = true
        }
        lastRenderedStepCount = steps.count

        let directMode = Self.usesDirectSingleStepMode(
            steps: steps,
            titleOverride: titleOverride,
            isTurnActive: isTurnActive
        )
        self.isDirectSingleStepMode = directMode

        if directMode, let onlyStep = steps.first {
            headerButton.isHidden = true
            headerShimmer.setActive(false, textWidth: 0)
            scrollMaskContainer.isHidden = true
            directStepView.isHidden = false
            directStepView.configure(
                step: onlyStep,
                approvedToolCallIDs: approvedToolCallIDs,
                isExpanded: isGroupExpanded,
                typography: typography
            )
            needsLayout = true
            return
        }

        directStepView.isHidden = true
        headerButton.isHidden = false

        let headerTitle = Self.headerAttributedTitle(
            steps: steps,
            titleOverride: titleOverride,
            isTurnActive: isTurnActive,
            isExpanded: isGroupExpanded,
            typography: typography
        )
        headerButton.attributedTitle = headerTitle
        let shouldShimmerHeader = isTurnActive || steps.contains(where: \.isActive)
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
        while itemViews.count < steps.count {
            let rowView = AgentActivityItemRowView()
            rowView.onFocusClick = { [weak self] in self?.onFocusClick?() }
            rowView.onReturnFocusToComposer = { [weak self] in self?.onReturnFocusToComposer?() }
            rowView.onToggle = { [weak self] stepID in
                self?.onToggleStep?(stepID)
            }
            listContainer.addSubview(rowView)
            itemViews.append(rowView)
        }
        while itemViews.count > steps.count {
            let removed = itemViews.removeLast()
            removed.removeFromSuperview()
        }

        for (idx, step) in steps.enumerated() {
            itemViews[idx].configure(
                step: step,
                approvedToolCallIDs: approvedToolCallIDs,
                isExpanded: expandedStepIDs.contains(step.id),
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
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)

        if isDirectSingleStepMode {
            directStepView.frame = NSRect(x: col.x, y: 2, width: col.width, height: max(20, bounds.height - 4))
            return
        }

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
        for (idx, step) in steps.enumerated() where idx < itemViews.count {
            let rowH = AgentActivityItemRowView.requiredHeight(
                step: step,
                isExpanded: expandedStepIDs.contains(step.id),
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
        steps: [AgentActivityStep],
        titleOverride: String?,
        isTurnActive: Bool,
        isExpanded: Bool,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let title = AgentToolCallPresentation.groupHeaderTitle(
            forSteps: steps,
            isTurnActive: isTurnActive,
            isExpanded: isExpanded,
            titleOverride: titleOverride
        )
        let hasActiveStep = isTurnActive || steps.contains(where: \.isActive)
        let titleColor = hasActiveStep
            ? NSColor.white.withAlphaComponent(0.94)
            : NSColor.white.withAlphaComponent(0.60)
        let chevronColor = hasActiveStep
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
        steps: [AgentActivityStep],
        titleOverride: String? = nil,
        isTurnActive: Bool = false,
        isGroupExpanded: Bool,
        expandedStepIDs: Set<String>,
        width: CGFloat,
        indentLevel: Int = 0,
        typography: AgentPaneTypography = .default
    ) -> CGFloat {
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)

        if usesDirectSingleStepMode(steps: steps, titleOverride: titleOverride, isTurnActive: isTurnActive),
           let onlyStep = steps.first {
            return AgentActivityItemRowView.requiredHeight(
                step: onlyStep,
                isExpanded: isGroupExpanded,
                width: col.width,
                typography: typography
            ) + 4
        }

        let headerH = headerHeight(for: typography)
        guard isGroupExpanded, !steps.isEmpty else {
            return headerH + 6
        }
        let listWidth = max(40, col.width - listIndent)
        var totalListHeight: CGFloat = 0
        for step in steps {
            totalListHeight += AgentActivityItemRowView.requiredHeight(
                step: step,
                isExpanded: expandedStepIDs.contains(step.id),
                width: listWidth,
                typography: typography
            )
            totalListHeight += itemSpacing
        }
        if totalListHeight > 0 {
            totalListHeight -= itemSpacing
        }

        // Allow expanded inline detail cards to stretch the viewport comfortably
        let hasExpandedDetail = steps.contains { expandedStepIDs.contains($0.id) }
        let cap = hasExpandedDetail
            ? maxViewportHeight(for: typography) + ceil(200 * max(1, typography.scale))
            : maxViewportHeight(for: typography)
        let viewportH = min(cap, totalListHeight)
        return 2 + headerH + headerToListSpacing + viewportH + bottomPadding
    }
}
