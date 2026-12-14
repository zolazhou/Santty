import AppKit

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
    private let detailScrollView = AgentPassthroughScrollView()
    private let detailView = SelectableDisplayTextView()
    private let diffViewer = AgentDiffViewerView(presentationStyle: .timelineCard)

    private var typography: AgentPaneTypography = .default
    private var currentStepID: String = ""
    private var canExpand = false
    private var isExpanded = false
    private var showsDiffViewer = false

    var isHeaderShimmerActive: Bool { headerShimmer.isActive }
    var isHeaderShimmerAnimating: Bool { headerShimmer.isAnimating }
    var isDiffViewerVisible: Bool { !diffViewer.isHidden }

    var onToggle: ((String) -> Void)?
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
        step: AgentActivityStep,
        approvedToolCallIDs: Set<String>,
        isExpanded: Bool,
        isShowingRaw: Bool = false,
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

            let hasDiffs = !call.diffs.isEmpty
            self.showsDiffViewer = self.isExpanded && hasDiffs
            diffViewer.isHidden = !self.showsDiffViewer
            detailCard.isHidden = !self.isExpanded || self.showsDiffViewer

            if self.showsDiffViewer {
                let hasRawDetails = AgentToolCallCellView.hasRawDetails(for: call)
                diffViewer.configure(
                    diffs: call.diffs,
                    typography: typography,
                    isShowingRaw: isShowingRaw,
                    rawDetailProvider: hasRawDetails ? {
                        AgentToolCallCellView.rawDetailAttributedString(for: call, typography: typography)
                    } : nil
                )
            } else if self.isExpanded {
                detailView.textStorage?.setAttributedString(
                    AgentToolCallCellView.detailAttributedString(for: call, typography: typography)
                )
                detailScrollView.contentView.scroll(to: .zero)
                detailScrollView.reflectScrolledClipView(detailScrollView.contentView)
            }

        case let .thinking(_, text, isStreaming, durationSeconds):
            let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            self.canExpand = hasContent
            self.isExpanded = isExpanded && hasContent
            self.showsDiffViewer = false
            diffViewer.isHidden = true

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
                detailScrollView.contentView.scroll(to: .zero)
                detailScrollView.reflectScrolledClipView(detailScrollView.contentView)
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
        let cardY = headerH + 4
        let cardH = max(24, bounds.height - cardY - 6)
        if !diffViewer.isHidden {
            diffViewer.frame = NSRect(x: 0, y: cardY, width: bounds.width, height: cardH)
        } else if !detailCard.isHidden {
            detailCard.frame = NSRect(x: 0, y: cardY, width: bounds.width, height: cardH)
            let scrollFrame = NSRect(x: 10, y: 8, width: max(20, bounds.width - 20), height: max(12, cardH - 16))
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

    static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(22, ceil(typography.toolHeaderFontSize + 11.5))
    }

    static func requiredHeight(
        step: AgentActivityStep,
        isExpanded: Bool,
        isShowingRaw: Bool = false,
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

            if !call.diffs.isEmpty {
                let rawAttr = isShowingRaw
                    ? AgentToolCallCellView.rawDetailAttributedString(for: call, typography: typography)
                    : nil
                let cardHeight = AgentDiffViewerView.requiredHeight(
                    diffs: call.diffs,
                    style: .timelineCard,
                    isShowingRaw: isShowingRaw,
                    rawAttributedText: rawAttr,
                    width: width,
                    typography: typography
                )
                return headerH + 4 + cardHeight + 6
            }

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
            .font: typography.bodyFont(ofSize: typography.thinkingFontSize, weight: .regular),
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
        let font = typography.bodyFont(ofSize: typography.toolHeaderFontSize, weight: .regular)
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
            out.append(AgentFileIconRenderer.disclosureChevronAttributedString(
                isExpanded: isExpanded,
                font: font,
                color: chevronColor,
                paragraphStyle: paragraph
            ))
        }
        return out
    }

    static func attributedTitle(
        for presentation: AgentToolCallPresentation,
        isExpanded: Bool,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let font = typography.bodyFont(ofSize: typography.toolHeaderFontSize, weight: .regular)
        let suffixFont = typography.bodyFont(ofSize: typography.toolHeaderSuffixFontSize, weight: .regular)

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

            if let diffStats = presentation.diffStats, !diffStats.isEmpty {
                out.append(NSAttributedString(string: "  ", attributes: [
                    .font: font,
                    .paragraphStyle: paragraph,
                ]))
                let statsAttr = NSMutableAttributedString(attributedString: AgentDiffViewerView.attributedStats(
                    diffStats,
                    fontSize: typography.toolHeaderSuffixFontSize,
                    typography: typography,
                    scheme: .current
                ))
                statsAttr.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: statsAttr.length))
                out.append(statsAttr)
            }

            appendStatusAndDisclosure(
                to: out,
                isRunning: presentation.isRunning,
                isFailed: presentation.isFailed,
                showChevron: showChevron || isExpanded,
                isExpanded: isExpanded,
                headerFont: font,
                suffixFont: suffixFont,
                chevronColor: chevronColor,
                paragraph: paragraph
            )

        case let .action(verb, iconKind, summary, showShield, showChevron):
            if let verb {
                out.append(NSAttributedString(string: verb + "  ", attributes: [
                    .font: font,
                    .foregroundColor: verbColor,
                    .paragraphStyle: paragraph,
                ]))
            }

            let iconSize = max(12, ceil(typography.toolHeaderFontSize * 1.08))
            let iconImage = AgentToolIconRenderer.image(for: iconKind, pointSize: iconSize)
            let iconAttachment = NSTextAttachment()
            iconAttachment.image = iconImage
            let iconYOffset = floor((font.capHeight - iconSize) / 2)
            iconAttachment.bounds = NSRect(x: 0, y: iconYOffset, width: iconSize, height: iconSize)
            let iconString = NSMutableAttributedString(attachment: iconAttachment)
            iconString.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: iconString.length))
            out.append(iconString)

            out.append(NSAttributedString(string: " " + summary, attributes: [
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

            if let diffStats = presentation.diffStats, !diffStats.isEmpty {
                out.append(NSAttributedString(string: "  ", attributes: [
                    .font: font,
                    .paragraphStyle: paragraph,
                ]))
                let statsAttr = NSMutableAttributedString(attributedString: AgentDiffViewerView.attributedStats(
                    diffStats,
                    fontSize: typography.toolHeaderSuffixFontSize,
                    typography: typography,
                    scheme: .current
                ))
                statsAttr.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: statsAttr.length))
                out.append(statsAttr)
            }

            appendStatusAndDisclosure(
                to: out,
                isRunning: presentation.isRunning,
                isFailed: presentation.isFailed,
                showChevron: showChevron,
                isExpanded: isExpanded,
                headerFont: font,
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
        headerFont: NSFont,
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
            out.append(AgentFileIconRenderer.disclosureChevronAttributedString(
                isExpanded: isExpanded,
                font: headerFont,
                color: chevronColor,
                paragraphStyle: paragraph
            ))
        }
    }
}

// MARK: - Virtualized Activity Group Header Cell

@MainActor
final class AgentActivityGroupHeaderCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentActivityGroupHeaderCell")

    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private lazy var headerShimmer = AgentTextShimmer(targetView: headerButton)

    private var indentLevel: Int = 0
    private var typography: AgentPaneTypography = .default

    var isHeaderShimmerActive: Bool { headerShimmer.isActive }
    var isHeaderShimmerAnimating: Bool { headerShimmer.isAnimating }
    var headerDisplayTitle: String { headerButton.attributedTitle.string }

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
        isActive: Bool,
        isExpanded: Bool,
        indentLevel: Int = 0,
        typography: AgentPaneTypography
    ) {
        self.indentLevel = indentLevel
        self.typography = typography

        let attributed = Self.headerAttributedTitle(
            title: title,
            isActive: isActive,
            isExpanded: isExpanded,
            typography: typography
        )
        headerButton.attributedTitle = attributed
        headerButton.toolTip = title
        headerShimmer.setActive(isActive, textWidth: ceil(attributed.size().width))
        needsLayout = true
    }

    @objc private func toggleTapped() {
        onFocusClick?()
        onToggle?()
        onReturnFocusToComposer?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        headerShimmer.updateWindowAttachment(isAttached: window != nil)
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let headerH = Self.headerHeight(for: typography)
        headerButton.frame = NSRect(x: col.x, y: 2, width: col.width, height: headerH)
        headerShimmer.updateLayout(textWidth: ceil(headerButton.attributedTitle.size().width))
    }

    static func headerHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(22, ceil(typography.toolHeaderFontSize + 10.5))
    }

    static func requiredHeight(typography: AgentPaneTypography = .default) -> CGFloat {
        headerHeight(for: typography) + 6
    }

    static func headerAttributedTitle(
        title: String,
        isActive: Bool,
        isExpanded: Bool,
        typography: AgentPaneTypography
    ) -> NSAttributedString {
        let titleColor = isActive
            ? NSColor.white.withAlphaComponent(0.94)
            : NSColor.white.withAlphaComponent(0.60)
        let chevronColor = isActive
            ? NSColor.white.withAlphaComponent(0.64)
            : NSColor.white.withAlphaComponent(0.42)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let headerFont = typography.bodyFont(ofSize: typography.toolHeaderFontSize, weight: .regular)
        let out = NSMutableAttributedString(string: title, attributes: [
            .font: headerFont,
            .foregroundColor: titleColor,
            .paragraphStyle: paragraph,
        ])
        out.append(AgentFileIconRenderer.disclosureChevronAttributedString(
            isExpanded: isExpanded,
            font: headerFont,
            color: chevronColor,
            paragraphStyle: paragraph
        ))
        return out
    }
}

// MARK: - Virtualized Activity Step Cell (Individual Tool Call or Thinking Step)

@MainActor
final class AgentActivityStepCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentActivityStepCell")
    private static let listIndent: CGFloat = 12

    private let stepView = AgentActivityItemRowView()
    private var indentLevel: Int = 0
    private var isDirect: Bool = false
    private var typography: AgentPaneTypography = .default

    var isHeaderShimmerActive: Bool { stepView.isHeaderShimmerActive }
    var isHeaderShimmerAnimating: Bool { stepView.isHeaderShimmerAnimating }
    var isDiffViewerVisible: Bool { stepView.isDiffViewerVisible }

    var onToggle: (() -> Void)?
    var onToggleRawMode: ((Bool) -> Void)? { didSet { stepView.onToggleRawMode = onToggleRawMode } }
    var onFocusClick: (() -> Void)? { didSet { stepView.onFocusClick = onFocusClick } }
    var onReturnFocusToComposer: (() -> Void)? { didSet { stepView.onReturnFocusToComposer = onReturnFocusToComposer } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        stepView.onToggle = { [weak self] _ in
            self?.onToggle?()
        }
        addSubview(stepView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        step: AgentActivityStep,
        isApproved: Bool,
        isExpanded: Bool,
        isShowingRaw: Bool = false,
        indentLevel: Int = 0,
        isDirect: Bool = false,
        typography: AgentPaneTypography
    ) {
        self.indentLevel = indentLevel
        self.isDirect = isDirect
        self.typography = typography

        let approvedIDs: Set<String>
        if isApproved, case let .toolCall(call) = step {
            approvedIDs = [call.id]
        } else {
            approvedIDs = []
        }

        stepView.configure(
            step: step,
            approvedToolCallIDs: approvedIDs,
            isExpanded: isExpanded,
            isShowingRaw: isShowingRaw,
            typography: typography
        )
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let extraIndent: CGFloat = isDirect ? 0 : Self.listIndent
        let stepX = col.x + extraIndent
        let stepW = max(40, col.width - extraIndent)
        let topPad: CGFloat = isDirect ? 2 : 0
        let bottomPad: CGFloat = isDirect ? 2 : 1
        stepView.frame = NSRect(
            x: stepX,
            y: topPad,
            width: stepW,
            height: max(20, bounds.height - topPad - bottomPad)
        )
    }

    static func requiredHeight(
        step: AgentActivityStep,
        isExpanded: Bool,
        isShowingRaw: Bool = false,
        width: CGFloat,
        indentLevel: Int = 0,
        isDirect: Bool = false,
        typography: AgentPaneTypography = .default
    ) -> CGFloat {
        let col = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography, indentLevel: indentLevel)
        let extraIndent: CGFloat = isDirect ? 0 : listIndent
        let stepWidth = max(40, col.width - extraIndent)
        let baseH = AgentActivityItemRowView.requiredHeight(
            step: step,
            isExpanded: isExpanded,
            isShowingRaw: isShowingRaw,
            width: stepWidth,
            typography: typography
        )
        return baseH + (isDirect ? 4 : 1)
    }

    static func attributedHeaderTitle(
        for presentation: AgentToolCallPresentation,
        isExpanded: Bool,
        typography: AgentPaneTypography = .default
    ) -> NSAttributedString {
        AgentActivityItemRowView.attributedTitle(
            for: presentation,
            isExpanded: isExpanded,
            typography: typography
        )
    }
}

// MARK: - Sticky Activity Group Header Overlay (Pinned Below Top Header While Scrolled Inside Group)

@MainActor
final class AgentStickyActivityHeaderView: NSView {
    private let glassView = NSVisualEffectView()
    private let tintView = NSView()
    private let bottomDividerView = NSView()
    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private lazy var headerShimmer = AgentTextShimmer(targetView: headerButton)

    private(set) var groupID: String?
    private var indentLevel: Int = 0
    private var typography: AgentPaneTypography = .default
    private var isActive = false
    private var isFloatingPane = false

    var isShimmerActive: Bool { headerShimmer.isActive }
    var isShimmerAnimating: Bool { headerShimmer.isAnimating }
    var displayTitle: String { headerButton.attributedTitle.string }
    var usesWithinWindowFrostedGlass: Bool {
        glassView.blendingMode == .withinWindow && glassView.state == .active
    }

    var onToggle: ((String) -> Void)?
    var onFocusClick: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        glassView.blendingMode = .withinWindow
        glassView.material = .hudWindow
        glassView.state = .active
        addSubview(glassView)

        tintView.wantsLayer = true
        addSubview(tintView)

        bottomDividerView.wantsLayer = true
        addSubview(bottomDividerView)

        headerButton.isBordered = false
        headerButton.refusesFirstResponder = true
        headerButton.alignment = .left
        headerButton.lineBreakMode = .byTruncatingTail
        headerButton.target = self
        headerButton.action = #selector(toggleTapped)
        addSubview(headerButton)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        groupID: String,
        title: String,
        isActive: Bool,
        indentLevel: Int,
        typography: AgentPaneTypography
    ) {
        self.groupID = groupID
        self.isActive = isActive
        self.indentLevel = indentLevel
        self.typography = typography

        let attributed = AgentActivityGroupHeaderCellView.headerAttributedTitle(
            title: title,
            isActive: isActive,
            isExpanded: true,
            typography: typography
        )
        headerButton.attributedTitle = attributed
        headerButton.toolTip = title
        headerShimmer.setActive(isActive, textWidth: ceil(attributed.size().width))
        needsLayout = true
    }

    func clear() {
        groupID = nil
        isActive = false
        headerShimmer.setActive(false, textWidth: 0)
        isHidden = true
    }

    func updateWindowAttachment(isAttached: Bool) {
        headerShimmer.updateWindowAttachment(isAttached: isAttached)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        headerShimmer.updateWindowAttachment(isAttached: window != nil)
    }

    func updateAppearance(isFloating: Bool? = nil) {
        if let isFloating {
            isFloatingPane = isFloating
        }
        glassView.blendingMode = .withinWindow
        glassView.material = .hudWindow
        glassView.state = .active
        let tintAlpha: CGFloat = 0.56

        effectiveAppearance.performAsCurrentDrawingAppearance {
            tintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(tintAlpha).cgColor
            bottomDividerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    @objc private func toggleTapped() {
        onFocusClick?()
        if let groupID {
            onToggle?(groupID)
        }
        onReturnFocusToComposer?()
    }

    override func layout() {
        super.layout()
        glassView.frame = bounds
        tintView.frame = bounds
        bottomDividerView.frame = NSRect(x: 0, y: max(0, bounds.height - 1), width: bounds.width, height: 1)

        let col = AgentColumnMetrics.timelineColumnFrame(in: bounds.width, typography: typography, indentLevel: indentLevel)
        let headerH = AgentActivityGroupHeaderCellView.headerHeight(for: typography)
        headerButton.frame = NSRect(x: col.x, y: floor((bounds.height - headerH) / 2), width: col.width, height: headerH)
        headerShimmer.updateLayout(textWidth: ceil(headerButton.attributedTitle.size().width))
    }
}
