import AppKit

@MainActor
private final class FlippedEmptyContainerView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

@MainActor
private final class NonDraggableTimelineClipView: NSClipView {
    override var mouseDownCanMoveWindow: Bool { false }
}

@MainActor
private final class NonDraggableTimelineScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { false }
}

@MainActor
private final class NonFocusingTimelineTableView: NSTableView {
    var onBlankClick: (() -> Void)?

    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        onBlankClick?()
        super.mouseDown(with: event)
    }
}

/// Virtualized single-column AppKit `NSTableView` timeline with cached row heights,
/// 33ms coalesced streaming updates, and sticky-bottom auto-scroll.
@MainActor
final class AgentTimelineTableView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let scrollView = NonDraggableTimelineScrollView()
    private let tableView = NonFocusingTimelineTableView()
    private let emptyContainer = FlippedEmptyContainerView()
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptySubtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "Reconnect", target: nil, action: nil)
    private let bottomFadeMaskLayer = CAGradientLayer()
    private let stickyActivityHeaderView = AgentStickyActivityHeaderView()
    private enum JumpToBottomBackdrop {
        /// macOS 26+ native Liquid Glass (`NSGlassEffectView`) hosting a flipped content container.
        case liquidGlass(view: NSView, contentHost: FlippedEmptyContainerView)
        /// macOS 14–15 frosted glass fallback (`NSVisualEffectView` + tint + border).
        case legacyFrosted(surfaceView: FlippedEmptyContainerView, glassView: NSVisualEffectView, tintView: NSView)
    }

    private let jumpToBottomContainer = FlippedEmptyContainerView()
    private var jumpToBottomBackdrop: JumpToBottomBackdrop?
    private let jumpToBottomButton = NSButton(title: "↓ Latest", target: nil, action: nil)
    private lazy var jumpButtonShimmer = AgentTextShimmer(targetView: jumpToBottomButton)
    private let turnMinimapRailView = AgentTurnMinimapRailView()
    private let turnPreviewCardView = AgentTurnPreviewCardView()

    static let baseBottomScrollPadding: CGFloat = 24
    static let bottomFadeMidAlpha: CGFloat = 0.65
    static let bottomFadeCardTopAlpha: CGFloat = 0.28
    static let bottomFadeSettleAlpha: CGFloat = 0.15
    static let bottomFadeFloorAlpha: CGFloat = 0.0

    private struct HeightCacheKey: Hashable {
        let turnID: String?
        let rowID: String
    }

    private var rows: [AgentTimelineRow] = []
    private var rowTurnIDs: [String?] = []
    private var rowAssistantTurnIDs: [String?] = []
    private var turnFooterRowIndexByTurnID: [String: Int] = [:]
    private var hoveredAssistantTurnID: String?
    private var turnHoverTrackingArea: NSTrackingArea?
    private var turnOutlineItems: [AgentTurnOutlineItem] = []
    private var cachedTurnSummaries: [String: (turn: AgentTurn, title: String, summary: String?)] = [:]
    private var isTurnPreviewShown = false
    private var expandedRowIDs = Set<String>()
    private var rawModeRowIDs = Set<String>()
    // Keep both docked and floating measurements without retaining every resize width.
    private var cachedHeights: [HeightCacheKey: (
        typography: AgentPaneTypography, isRaw: Bool, row: AgentTimelineRow, size: NSSize, previous: NSSize?
    )] = [:]
    private var forkOrigin: AgentThreadForkOrigin?
    var originAvailable = false {
        didSet { if oldValue != originAvailable { applyFlattenedRows() } }
    }
    var isForking = false {
        didSet {
            tableView.enumerateAvailableRowViews { row, _ in
                (row.view(atColumn: 0) as? AgentTurnFooterCellView)?.isForking = self.isForking
            }
        }
    }
    var onFork: ((String) -> Void)?
    var onOpenOrigin: (() -> Void)?
    private var lastRenderedTurns: [AgentTurn] = []
    private var workingDirectory: String?
    var isRemote = false
    private var outputImages: AgentOutputImageResolver?
    private(set) var scrollMode: AgentTimelineScrollMode?
    private var isPinnedToBottom = true
    private var keyboardScroll: (link: CADisplayLink, from: CGFloat, to: CGFloat, start: CFTimeInterval, duration: CFTimeInterval)?
    var isScrollingByKeyboard: Bool { keyboardScroll != nil }
    private var followsOutput: Bool { isPinnedToBottom && scrollMode == nil && !isScrollingByKeyboard }
    private var lastLayoutContentWidth: CGFloat = 0
    private var lastLayoutBoundsSize: NSSize = .zero
    private var scrollInsetsDirty = false
    private var isUpdatingLayout = false
    private var coalesceTask: Task<Void, Never>?
    private(set) var topDockInset: CGFloat = 0
    private(set) var bottomDockInset: CGFloat = 0
    private(set) var bottomBlurOverlayOpacity: CGFloat = 0
    private(set) var typography: AgentPaneTypography = .default

    var isStickyActivityHeaderVisible: Bool { !stickyActivityHeaderView.isHidden }
    var stickyActivityHeaderGroupID: String? { stickyActivityHeaderView.isHidden ? nil : stickyActivityHeaderView.groupID }
    var stickyActivityHeaderTitle: String { stickyActivityHeaderView.displayTitle }
    var stickyActivityHeaderFrame: NSRect { stickyActivityHeaderView.frame }
    var stickyActivityHeaderUsesFrostedGlass: Bool { stickyActivityHeaderView.usesWithinWindowFrostedGlass }
    var isJumpToBottomVisible: Bool { !jumpToBottomContainer.isHidden }
    var jumpToBottomTitle: String { jumpToBottomButton.title }
    var jumpToBottomFrame: NSRect { jumpToBottomContainer.frame }
    var jumpToBottomUsesLiquidGlass: Bool {
        guard #available(macOS 26.0, *),
              case let .liquidGlass(view, contentHost) = jumpToBottomBackdrop,
              let glassView = view as? NSGlassEffectView else {
            return false
        }
        return glassView.superview === jumpToBottomContainer
            && glassView.contentView === contentHost
            && jumpToBottomButton.superview === contentHost
            && glassView.style == .regular
    }
    var jumpToBottomUsesFrostedGlass: Bool {
        guard case let .legacyFrosted(_, glassView, _) = jumpToBottomBackdrop else {
            return false
        }
        return glassView.blendingMode == .withinWindow && glassView.state == .active
    }
    var jumpToBottomCornerRadius: CGFloat {
        switch jumpToBottomBackdrop {
        case let .liquidGlass(view, _):
            if #available(macOS 26.0, *), let glassView = view as? NSGlassEffectView {
                return glassView.cornerRadius
            }
            return 0
        case let .legacyFrosted(surfaceView, _, _):
            return surfaceView.layer?.cornerRadius ?? 0
        case nil:
            return 0
        }
    }
    var isJumpToBottomShimmerActive: Bool { jumpButtonShimmer.isActive }
    var isTurnMinimapVisible: Bool { !turnMinimapRailView.isHidden }
    var turnMinimapItemCount: Int { turnOutlineItems.count }
    var turnMinimapActiveIndex: Int? { turnMinimapRailView.activeIndex }
    var turnMinimapHoveredIndex: Int? { turnMinimapRailView.hoveredIndex }
    var turnMinimapFrame: NSRect { turnMinimapRailView.frame }
    var isTurnPreviewVisible: Bool { !turnPreviewCardView.isHidden && turnPreviewCardView.alphaValue > 0.01 }
    var turnPreviewTitle: String? { turnPreviewCardView.currentItem?.title }
    var turnPreviewSummary: String? { turnPreviewCardView.currentItem?.summary }
    var turnPreviewFrame: NSRect { turnPreviewCardView.frame }
    var hoveredAssistantTurnIDForTesting: String? { hoveredAssistantTurnID }
    #if DEBUG
    private(set) var heightMeasurementsForTesting = 0
    #endif

    var bottomScrollPadding: CGFloat {
        ceil(Self.baseBottomScrollPadding * typography.chromeScale)
    }

    /// Total bottom scroll inset reserving both the docked Composer/Approval height and
    /// breathing room so the final timeline row never crowds the Composer top edge.
    var bottomContentInset: CGFloat {
        bottomDockInset > 0.5 ? bottomDockInset + bottomScrollPadding : 0
    }

    var bottomBlurOverlayFrame: NSRect {
        guard bottomDockInset > 0.5 else { return .zero }
        let overlayTop = max(0, bounds.height - bottomDockInset - bottomFadeAboveDockHeight)
        let overlayH = max(0, bounds.height - overlayTop)
        let width = scrollView.contentView.frame.width > 0 ? scrollView.contentView.frame.width : bounds.width
        return NSRect(x: 0, y: overlayTop, width: width, height: overlayH)
    }

    var isBottomFadeMaskActive: Bool {
        scrollView.contentView.layer?.mask === bottomFadeMaskLayer
    }

    var bottomFadeMaskColors: [CGColor] {
        (bottomFadeMaskLayer.colors as? [CGColor]) ?? []
    }

    var onFocusRequest: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?
    var onApprovalDecision: ((String, AgentApprovalDecision) -> Void)?
    var onRetryConnection: (() -> Void)?
    var onOpenFileLink: ((MarkdownFileLink) -> Void)?
    var onOpenTurnReview: ((AgentTurnChangesSummary, Int) -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        configureTable()
        configureStickyActivityHeader()
        configureEmptyState()
        configureJumpButton()
        configureTurnMinimap()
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
        cachedHeights.removeAll(keepingCapacity: true)
        performWithoutAnimation {
            tableView.reloadData()
            if !rows.isEmpty, tableView.numberOfRows == rows.count {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            }
        }
        if !rows.isEmpty {
            relayoutVisibleRowViews()
        }
        updateBottomBlurOverlay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureTable() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("timeline"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.focusRingType = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.onBlankClick = { [weak self] in
            self?.onFocusRequest?()
            self?.onReturnFocusToComposer?()
        }

        let clipView = NonDraggableTimelineClipView()
        clipView.drawsBackground = false
        clipView.wantsLayer = true
        scrollView.contentView = clipView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView
        scrollView.contentView.postsBoundsChangedNotifications = true
        bottomFadeMaskLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        bottomFadeMaskLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(stopKeyboardScroll),
            name: NSScrollView.willStartLiveScrollNotification, object: scrollView
        )
        addSubview(scrollView)
    }

    private func configureStickyActivityHeader() {
        stickyActivityHeaderView.isHidden = true
        stickyActivityHeaderView.onFocusClick = { [weak self] in self?.onFocusRequest?() }
        stickyActivityHeaderView.onReturnFocusToComposer = { [weak self] in self?.onReturnFocusToComposer?() }
        stickyActivityHeaderView.onToggle = { [weak self] groupID in
            self?.collapseStickyActivityGroup(groupID: groupID)
        }
        addSubview(stickyActivityHeaderView)
    }

    private func configureEmptyState() {
        emptyIconView.unregisterDraggedTypes()
        emptyIconView.imageScaling = .scaleProportionallyUpOrDown
        emptyContainer.addSubview(emptyIconView)

        emptyTitleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        emptyTitleLabel.textColor = SanttyColors.textPrimary
        emptyTitleLabel.alignment = .center
        emptyContainer.addSubview(emptyTitleLabel)

        emptySubtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptySubtitleLabel.textColor = SanttyColors.textSecondary
        emptySubtitleLabel.alignment = .center
        emptyContainer.addSubview(emptySubtitleLabel)

        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .small
        retryButton.refusesFirstResponder = true
        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        retryButton.isHidden = true
        emptyContainer.addSubview(retryButton)

        addSubview(emptyContainer)
    }

    private func configureJumpButton() {
        jumpToBottomContainer.wantsLayer = true
        jumpToBottomContainer.layer?.masksToBounds = false
        jumpToBottomContainer.isHidden = true
        addSubview(jumpToBottomContainer)

        jumpToBottomButton.isBordered = false
        jumpToBottomButton.refusesFirstResponder = true
        jumpToBottomButton.lineBreakMode = .byTruncatingTail
        jumpToBottomButton.alignment = .center
        jumpToBottomButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        jumpToBottomButton.contentTintColor = SanttyColors.textPrimary
        jumpToBottomButton.target = self
        jumpToBottomButton.action = #selector(jumpToBottomTapped)

        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView()
            glassView.style = .regular
            glassView.cornerRadius = 12
            if #available(macOS 27.0, *) {
                glassView.effectIsInteractive = true
            }

            let contentHost = FlippedEmptyContainerView()
            contentHost.autoresizingMask = [.width, .height]
            contentHost.addSubview(jumpToBottomButton)
            glassView.contentView = contentHost

            jumpToBottomContainer.addSubview(glassView)
            jumpToBottomBackdrop = .liquidGlass(view: glassView, contentHost: contentHost)
        } else {
            let surfaceView = FlippedEmptyContainerView()
            surfaceView.wantsLayer = true
            surfaceView.layer?.cornerRadius = 12
            surfaceView.layer?.masksToBounds = true
            jumpToBottomContainer.addSubview(surfaceView)

            let glassView = NSVisualEffectView()
            glassView.blendingMode = .withinWindow
            glassView.material = .hudWindow
            glassView.state = .active
            surfaceView.addSubview(glassView)

            let tintView = NSView()
            tintView.wantsLayer = true
            surfaceView.addSubview(tintView)

            surfaceView.addSubview(jumpToBottomButton)
            jumpToBottomBackdrop = .legacyFrosted(
                surfaceView: surfaceView,
                glassView: glassView,
                tintView: tintView
            )
        }

        updateJumpButtonAppearance()
    }

    private func configureTurnMinimap() {
        turnMinimapRailView.isHidden = true
        turnMinimapRailView.onHoverIndexChange = { [weak self] index in
            self?.updateTurnPreviewCard(hoveredIndex: index)
        }
        turnMinimapRailView.onSelectTurn = { [weak self] turnID in
            self?.handleMinimapSelectTurn(turnID)
        }
        turnMinimapRailView.onScrollWheel = { [weak self] event in
            self?.scrollView.scrollWheel(with: event)
        }
        addSubview(turnMinimapRailView)
        addSubview(turnPreviewCardView)
    }

    func hoverTurnMinimapForTesting(at index: Int?) {
        turnMinimapRailView.setHoveredIndexForTesting(index)
    }

    func hoverTimelineRowForTesting(_ rowIndex: Int?, animated: Bool = false) {
        guard let rowIndex, rowAssistantTurnIDs.indices.contains(rowIndex) else {
            setHoveredAssistantTurn(nil, animated: animated)
            return
        }
        let candidate = rowAssistantTurnIDs[rowIndex]
        let valid = candidate.flatMap { turnFooterRowIndexByTurnID[$0] != nil ? $0 : nil }
        setHoveredAssistantTurn(valid, animated: animated)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let turnHoverTrackingArea {
            removeTrackingArea(turnHoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        turnHoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        if let area = event.trackingArea, area !== turnHoverTrackingArea {
            super.mouseEntered(with: event)
            return
        }
        updateHoveredAssistantTurn(forWindowPoint: event.locationInWindow, animated: true)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoveredAssistantTurn(forWindowPoint: event.locationInWindow, animated: true)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if let area = event.trackingArea, area !== turnHoverTrackingArea {
            super.mouseExited(with: event)
            return
        }
        setHoveredAssistantTurn(nil, animated: true)
    }

    private func rebuildAssistantTurnHoverMaps(anchors: [AgentTimelineTurnAnchor]) {
        var allRowTurnIDs = Array<String?>(repeating: nil, count: rows.count)
        var assistantRowTurnIDs = Array<String?>(repeating: nil, count: rows.count)
        var footerIndexes: [String: Int] = [:]
        for anchor in anchors {
            for rowIdx in anchor.rowRange where rows.indices.contains(rowIdx) {
                allRowTurnIDs[rowIdx] = anchor.turnID
                if case .userMessage = rows[rowIdx] {
                    continue
                }
                assistantRowTurnIDs[rowIdx] = anchor.turnID
                if case let .turnFooter(_, turnID, _, _, _) = rows[rowIdx] {
                    footerIndexes[turnID] = rowIdx
                }
            }
        }
        rowTurnIDs = allRowTurnIDs
        rowAssistantTurnIDs = assistantRowTurnIDs
        turnFooterRowIndexByTurnID = footerIndexes
        if let current = hoveredAssistantTurnID, footerIndexes[current] == nil {
            hoveredAssistantTurnID = nil
        }
    }

    private func updateHoveredAssistantTurn(forWindowPoint windowPoint: NSPoint, animated: Bool) {
        let pointInSelf = convert(windowPoint, from: nil)
        guard bounds.contains(pointInSelf) else {
            setHoveredAssistantTurn(nil, animated: animated)
            return
        }
        if pointInSelf.y < topDockInset || pointInSelf.y > bounds.height - bottomDockInset {
            setHoveredAssistantTurn(nil, animated: animated)
            return
        }
        if !jumpToBottomContainer.isHidden, jumpToBottomContainer.frame.contains(pointInSelf) {
            setHoveredAssistantTurn(nil, animated: animated)
            return
        }
        if !turnMinimapRailView.isHidden, turnMinimapRailView.frame.contains(pointInSelf) {
            setHoveredAssistantTurn(nil, animated: animated)
            return
        }
        let pointInTable = tableView.convert(windowPoint, from: nil)
        let row = tableView.row(at: pointInTable)
        guard row >= 0, rowAssistantTurnIDs.indices.contains(row) else {
            setHoveredAssistantTurn(nil, animated: animated)
            return
        }
        let candidateTurnID = rowAssistantTurnIDs[row]
        let nextTurnID = candidateTurnID.flatMap { turnFooterRowIndexByTurnID[$0] != nil ? $0 : nil }
        setHoveredAssistantTurn(nextTurnID, animated: animated)
    }

    private func setHoveredAssistantTurn(_ nextTurnID: String?, animated: Bool) {
        guard hoveredAssistantTurnID != nextTurnID else { return }
        let previousTurnID = hoveredAssistantTurnID
        hoveredAssistantTurnID = nextTurnID
        if let previousTurnID,
           let prevRow = turnFooterRowIndexByTurnID[previousTurnID],
           let prevCell = tableView.view(atColumn: 0, row: prevRow, makeIfNecessary: false) as? AgentTurnFooterCellView {
            prevCell.setTurnHovered(false, animated: animated)
        }
        if let nextTurnID,
           let nextRow = turnFooterRowIndexByTurnID[nextTurnID],
           let nextCell = tableView.view(atColumn: 0, row: nextRow, makeIfNecessary: false) as? AgentTurnFooterCellView {
            nextCell.setTurnHovered(true, animated: animated)
        }
    }

    override var acceptsFirstResponder: Bool { scrollMode != nil }

    func enterScrollMode() {
        guard scrollMode == nil, let window else { return }
        stopKeyboardScroll()
        let mode = AgentTimelineScrollMode(timeline: self, table: tableView)
        scrollMode = mode
        guard window.makeFirstResponder(self) else {
            scrollMode = nil
            return
        }
        addSubview(mode.overlay)
        mode.refresh()
    }

    func exitScrollMode() {
        guard let scrollMode else { return }
        stopKeyboardScroll()
        scrollMode.overlay.removeFromSuperview()
        self.scrollMode = nil
        scrollBoundsChanged()
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        exitScrollMode()
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard scrollMode != nil, NSApp.currentEvent?.type != .scrollWheel else { return hit }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        stopKeyboardScroll()
        scrollMode?.point(at: event.locationInWindow, dragging: false)
    }

    override func mouseDragged(with event: NSEvent) {
        scrollMode?.point(at: event.locationInWindow, dragging: true)
    }

    override func viewDidHide() {
        super.viewDidHide()
        stopKeyboardScroll()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let attached = window != nil
        if !attached {
            stopKeyboardScroll()
            exitScrollMode()
        }
        stickyActivityHeaderView.updateWindowAttachment(isAttached: attached)
        jumpButtonShimmer.updateWindowAttachment(isAttached: attached)
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        scrollMode?.reset()
        emptyTitleLabel.font = typography.bodyFont(ofSize: typography.emptyTitleFontSize, weight: .semibold)
        emptySubtitleLabel.font = typography.bodyFont(ofSize: typography.emptySubtitleFontSize, weight: .regular)
        jumpToBottomButton.font = typography.bodyFont(ofSize: typography.jumpButtonFontSize, weight: .medium)
        applyScrollInsets()
        cachedHeights.removeAll(keepingCapacity: true)
        performWithoutAnimation {
            tableView.reloadData()
            if !rows.isEmpty, tableView.numberOfRows == rows.count {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            }
        }
        if !rows.isEmpty {
            relayoutVisibleRowViews()
        }
        if followsOutput {
            scrollToBottom(animated: false)
        }
        updateBottomBlurOverlay()
        updateTurnMinimap()
        needsLayout = true
    }

    private func performWithoutAnimation(_ body: () -> Void) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            ctx.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            body()
            CATransaction.commit()
        }
    }

    private func heightCacheKey(forRow row: Int, rowID: String) -> HeightCacheKey {
        let turnID = rowTurnIDs.indices.contains(row) ? rowTurnIDs[row] : nil
        return HeightCacheKey(turnID: turnID, rowID: rowID)
    }

    private func removeCachedHeights(forRowID rowID: String) {
        cachedHeights = cachedHeights.filter { $0.key.rowID != rowID }
    }

    private func relayoutVisibleRowViews() {
        performWithoutAnimation {
            tableView.needsLayout = true
            tableView.layoutSubtreeIfNeeded()
            tableView.enumerateAvailableRowViews { rowView, rowIndex in
                rowView.layer?.removeAllAnimations()
                if rows.indices.contains(rowIndex), tableView.numberOfRows == rows.count {
                    let expectedRect = tableView.rect(ofRow: rowIndex)
                    if abs(rowView.frame.origin.y - expectedRect.origin.y) > 0.5
                        || abs(rowView.frame.height - expectedRect.height) > 0.5
                        || abs(rowView.frame.width - expectedRect.width) > 0.5 {
                        rowView.frame = expectedRect
                    }
                }
                rowView.needsLayout = true
                for col in 0..<rowView.numberOfColumns {
                    if let cell = rowView.view(atColumn: col) as? NSView {
                        cell.layer?.removeAllAnimations()
                        if rowView.numberOfColumns == 1,
                           rowView.bounds.height > 0,
                           (abs(cell.frame.width - rowView.bounds.width) > 0.5
                            || abs(cell.frame.height - rowView.bounds.height) > 0.5
                            || abs(cell.frame.origin.x) > 0.5
                            || abs(cell.frame.origin.y) > 0.5)
                        {
                            cell.frame = rowView.bounds
                        }
                        cell.needsLayout = true
                    }
                }
            }
            tableView.layoutSubtreeIfNeeded()
        }
    }

    func update(state: AgentThreadState, immediate: Bool = false) {
        if isRemote {
            outputImages = nil
        } else if outputImages?.workingDirectory != state.workingDirectory {
            outputImages = AgentOutputImageResolver(workingDirectory: state.workingDirectory)
        }
        workingDirectory = state.workingDirectory
        updateEmptyState(state: state)
        forkOrigin = state.core.forkOrigin
        lastRenderedTurns = state.turns

        if immediate {
            coalesceTask?.cancel()
            coalesceTask = nil
            applyFlattenedRows()
            return
        }

        guard coalesceTask == nil else { return }
        coalesceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(33))
            guard let self else { return }
            self.coalesceTask = nil
            self.applyFlattenedRows()
        }
    }

    func setTopContentInset(_ inset: CGFloat) {
        setContentInsets(top: inset, bottom: bottomDockInset, deferScrollToLayout: false)
    }

    func setBottomContentInset(_ inset: CGFloat) {
        setContentInsets(top: topDockInset, bottom: inset, deferScrollToLayout: false)
    }

    func setContentInsets(top: CGFloat, bottom: CGFloat, deferScrollToLayout: Bool) {
        let clampedTop = max(0, ceil(top))
        let clampedBottom = max(0, ceil(bottom))
        guard abs(topDockInset - clampedTop) > 0.5 || abs(bottomDockInset - clampedBottom) > 0.5 else {
            return
        }
        let wasPinned = followsOutput
        topDockInset = clampedTop
        bottomDockInset = clampedBottom
        applyScrollInsets()
        scrollInsetsDirty = true
        needsLayout = true
        guard !deferScrollToLayout else { return }
        if wasPinned, !rows.isEmpty {
            scrollToBottom(animated: false)
        } else {
            scrollBoundsChanged()
        }
    }

    private func applyScrollInsets() {
        let totalBottomInset = bottomContentInset
        scrollView.contentInsets = NSEdgeInsets(top: topDockInset, left: 0, bottom: totalBottomInset, right: 0)
        // AppKit adds `scrollerInsets` on top of `contentInsets`; negate the bottom inset so
        // the vertical scrollbar spans from below the pinned top header down to the Composer bottom.
        scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: -totalBottomInset, right: 0)
    }

    private var minScrollY: CGFloat {
        -topDockInset
    }

    private var maxScrollY: CGFloat {
        max(minScrollY, tableView.bounds.height + bottomContentInset - scrollView.contentView.bounds.height)
    }

    func scrollToBottom(animated: Bool = false) {
        stopKeyboardScroll()
        isPinnedToBottom = true
        updateJumpToBottomButton()
        guard !rows.isEmpty else {
            stickyActivityHeaderView.clear()
            return
        }
        tableView.layoutSubtreeIfNeeded()
        let targetY = maxScrollY
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
            }
        } else {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        }
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateStickyActivityHeader()
        updateBottomBlurOverlay()
        updateTurnMinimapActiveTurn()
        if let window, window.isVisible {
            updateHoveredAssistantTurn(forWindowPoint: window.mouseLocationOutsideOfEventStream, animated: true)
        }
    }

    func scrollToTurn(id turnID: String, animated: Bool = true) {
        guard let targetIndex = turnOutlineItems.firstIndex(where: { $0.turnID == turnID }) else { return }
        let rowRange = turnOutlineItems[targetIndex].rowRange
        guard !rowRange.isEmpty, rows.indices.contains(rowRange.lowerBound) else { return }

        tableView.layoutSubtreeIfNeeded()
        stopKeyboardScroll()
        let rowRect = tableView.rect(ofRow: rowRange.lowerBound)
        let targetY = min(maxScrollY, max(minScrollY, rowRect.minY - topDockInset - 6))
        let maxY = maxScrollY
        isPinnedToBottom = (maxY - targetY) <= 28 || maxY <= minScrollY + 0.5

        if animated, window != nil {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
                    self.scrollBoundsChanged()
                    self.turnMinimapRailView.setActiveIndex(targetIndex)
                }
            })
        } else {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        }
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateJumpToBottomButton()
        updateStickyActivityHeader()
        updateBottomBlurOverlay()
        turnMinimapRailView.setActiveIndex(targetIndex)
    }

    func scrollToApproval(requestID: String) {
        let targetID = "approval:\(requestID)"
        guard let rowIndex = rows.firstIndex(where: { $0.id == targetID }) else { return }
        stopKeyboardScroll()
        tableView.scrollRowToVisible(rowIndex)
    }

    func scrollByPageFraction(_ fraction: CGFloat) {
        let clip = scrollView.contentView
        let visibleHeight = max(40, clip.bounds.height - topDockInset - bottomDockInset)
        scrollTimeline(by: visibleHeight * fraction)
    }

    func scrollTimeline(by distance: CGFloat) {
        let current = scrollView.contentView.bounds.minY
        // Repeated keys extend the destination while easing from the current frame.
        let target = min(max(minScrollY, (keyboardScroll?.to ?? current) + distance), maxScrollY)
        guard window?.isVisible == true, !isHiddenOrHasHiddenAncestor,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, abs(target - current) > 1 else {
            stopKeyboardScroll()
            setScrollPosition(target)
            return
        }
        guard target != keyboardScroll?.to else { return }
        let link = keyboardScroll?.link ?? displayLink(target: self, selector: #selector(advanceKeyboardScroll(_:)))
        let duration = min(0.20, 0.09 + 0.09 * abs(target - current) / max(1, bounds.height))
        if keyboardScroll == nil { link.add(to: .main, forMode: .common) }
        keyboardScroll = (link, current, target, CACurrentMediaTime(), duration)
    }

    @objc private func advanceKeyboardScroll(_ link: CADisplayLink) {
        guard link === keyboardScroll?.link else { return }
        advanceKeyboardScroll(at: link.targetTimestamp)
    }

    func advanceKeyboardScroll(at timestamp: CFTimeInterval) {
        guard let scroll = keyboardScroll else { return }
        let progress = min(1, max(0, (timestamp - scroll.start) / scroll.duration))
        if progress >= 1 {
            finishKeyboardScroll()
        } else {
            let remaining = 1 - progress
            setScrollPosition(scroll.to + (scroll.from - scroll.to) * remaining * remaining * remaining)
        }
    }

    private func setScrollPosition(_ y: CGFloat) {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: min(max(minScrollY, y), maxScrollY)))
        scrollView.reflectScrolledClipView(clip)
    }

    @objc private func stopKeyboardScroll() {
        keyboardScroll?.link.invalidate()
        keyboardScroll = nil
    }

    func finishKeyboardScroll() {
        guard let scroll = keyboardScroll else { return }
        setScrollPosition(scroll.to)
        tableView.layoutSubtreeIfNeeded()
        stopKeyboardScroll()
        scrollMode?.refresh()
    }

    private func updateEmptyState(state: AgentThreadState) {
        let descriptor = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)
        emptyIconView.image = descriptor?.brandIcon?.image(size: 32)
        emptyTitleLabel.stringValue = descriptor?.displayName ?? state.providerID.rawValue

        switch state.connectionState {
        case .idle:
            emptySubtitleLabel.stringValue = "Send a message to start a session in \((state.workingDirectory as NSString).abbreviatingWithTildeInPath)."
            retryButton.isHidden = true
        case .connecting:
            emptySubtitleLabel.stringValue = "Connecting to \(descriptor?.displayName ?? state.providerID.rawValue)…"
            retryButton.isHidden = true
        case .ready:
            let server = [state.serverName, state.serverVersion].compactMap { $0 }.joined(separator: " ")
            let detail = server.isEmpty ? "Ready" : "Connected · \(server)"
            emptySubtitleLabel.stringValue = "\(detail)\n\((state.workingDirectory as NSString).abbreviatingWithTildeInPath)"
            retryButton.isHidden = true
        case let .failed(reason):
            emptySubtitleLabel.stringValue = reason
            retryButton.isHidden = false
        case .closed:
            emptySubtitleLabel.stringValue = "Session closed."
            retryButton.isHidden = false
        }
    }

    private func applyFlattenedRows() {
        let oldRows = rows
        let oldRowTurnIDs = rowTurnIDs
        let flattened = AgentTimelineRow.flattenWithTurnAnchors(
            turns: lastRenderedTurns,
            expandedRowIDs: expandedRowIDs,
            forkOrigin: forkOrigin,
            originAvailable: originAvailable,
            outputImages: outputImages
        )
        let newRows = flattened.rows
        rows = newRows
        rebuildAssistantTurnHoverMaps(anchors: flattened.turnAnchors)
        if let mode = scrollMode, mode.trackedRows.contains(where: { index in
            !newRows.indices.contains(index) || !oldRows.indices.contains(index)
                || oldRows[index].id != newRows[index].id || oldRowTurnIDs[index] != rowTurnIDs[index]
        }) {
            mode.reset()
        }
        rebuildTurnOutlineItems(turns: lastRenderedTurns, anchors: flattened.turnAnchors)
        emptyContainer.isHidden = !newRows.isEmpty

        if oldRows.count == newRows.count, !oldRows.isEmpty, tableView.numberOfRows == oldRows.count {
            var changedIndexes = IndexSet()
            for idx in oldRows.indices where oldRows[idx] != newRows[idx] {
                changedIndexes.insert(idx)
                if changedIndexes.count > 3 { break }
            }
            if changedIndexes.isEmpty {
                updateJumpToBottomButton()
                updateStickyActivityHeader()
                updateTurnMinimap()
                return
            }
            if changedIndexes.count <= 3 {
                for idx in changedIndexes {
                    let oldTurnID = oldRowTurnIDs.indices.contains(idx) ? oldRowTurnIDs[idx] : nil
                    cachedHeights.removeValue(forKey: HeightCacheKey(turnID: oldTurnID, rowID: oldRows[idx].id))
                    cachedHeights.removeValue(forKey: heightCacheKey(forRow: idx, rowID: newRows[idx].id))
                }
                performWithoutAnimation {
                    tableView.reloadData(forRowIndexes: changedIndexes, columnIndexes: IndexSet(integer: 0))
                    tableView.noteHeightOfRows(withIndexesChanged: changedIndexes)
                }
                relayoutVisibleRowViews()
            } else {
                pruneStaleCachedHeights()
                performWithoutAnimation {
                    tableView.reloadData()
                }
                relayoutVisibleRowViews()
            }
        } else {
            pruneStaleCachedHeights()
            performWithoutAnimation {
                tableView.reloadData()
            }
            if !newRows.isEmpty {
                relayoutVisibleRowViews()
            }
        }

        if followsOutput {
            scrollToBottom(animated: false)
        } else {
            updateJumpToBottomButton()
            updateStickyActivityHeader()
        }
        updateBottomBlurOverlay()
        updateTurnMinimap()
        scrollMode?.refresh()
        if let window, window.isKeyWindow, window.firstResponder === window {
            onReturnFocusToComposer?()
        }
    }

    private func pruneStaleCachedHeights() {
        guard !cachedHeights.isEmpty else { return }
        var activeKeys = Set<HeightCacheKey>()
        activeKeys.reserveCapacity(rows.count)
        for idx in rows.indices {
            activeKeys.insert(heightCacheKey(forRow: idx, rowID: rows[idx].id))
        }
        if cachedHeights.count > activeKeys.count {
            cachedHeights = cachedHeights.filter { activeKeys.contains($0.key) }
        }
    }

    private func rebuildTurnOutlineItems(turns: [AgentTurn], anchors: [AgentTimelineTurnAnchor]) {
        guard turns.count == anchors.count else {
            turnOutlineItems = []
            cachedTurnSummaries.removeAll(keepingCapacity: true)
            return
        }

        var items: [AgentTurnOutlineItem] = []
        items.reserveCapacity(turns.count)
        var activeTurnIDs = Set<String>()
        activeTurnIDs.reserveCapacity(turns.count)

        for (index, turn) in turns.enumerated() {
            activeTurnIDs.insert(turn.id)
            let title: String
            let summary: String?
            if let cached = cachedTurnSummaries[turn.id], cached.turn == turn {
                title = cached.title
                summary = cached.summary
            } else {
                let extracted = AgentTurnSummaryExtractor.extractTitleAndSummary(for: turn, index: index)
                title = extracted.title
                summary = extracted.summary
                cachedTurnSummaries[turn.id] = (turn, title, summary)
            }
            items.append(AgentTurnOutlineItem(
                turnID: turn.id,
                title: title,
                summary: summary,
                rowRange: anchors[index].rowRange
            ))
        }

        if cachedTurnSummaries.count > activeTurnIDs.count {
            cachedTurnSummaries = cachedTurnSummaries.filter { activeTurnIDs.contains($0.key) }
        }
        turnOutlineItems = items
    }

    private func updateTurnMinimap() {
        let safeTop = topDockInset + 12
        let safeBottom = bounds.height - bottomDockInset - 12
        let safeHeight = max(0, safeBottom - safeTop)
        let shouldShow = turnOutlineItems.count >= 2
            && bounds.width >= AgentTurnMinimapRailView.minimumPaneWidth
            && safeHeight >= 36

        guard shouldShow else {
            turnMinimapRailView.isHidden = true
            hideTurnPreviewCard()
            return
        }

        let targetFrame = NSRect(
            x: 0,
            y: safeTop,
            width: AgentTurnMinimapRailView.railWidth,
            height: safeHeight
        )
        if turnMinimapRailView.frame != targetFrame {
            turnMinimapRailView.frame = targetFrame
        }
        if turnMinimapRailView.isHidden {
            turnMinimapRailView.isHidden = false
        }
        turnMinimapRailView.update(items: turnOutlineItems, activeIndex: resolvedActiveTurnIndex())
        turnMinimapRailView.layoutSubtreeIfNeeded()

        if let hovered = turnMinimapRailView.hoveredIndex {
            updateTurnPreviewCard(hoveredIndex: hovered)
        } else if isTurnPreviewShown {
            hideTurnPreviewCard()
        }
    }

    private func updateTurnMinimapActiveTurn() {
        guard !turnMinimapRailView.isHidden else { return }
        turnMinimapRailView.setActiveIndex(resolvedActiveTurnIndex())
        if let hovered = turnMinimapRailView.hoveredIndex {
            updateTurnPreviewCard(hoveredIndex: hovered)
        }
    }

    private func resolvedActiveTurnIndex() -> Int? {
        guard turnOutlineItems.count >= 2 else { return nil }
        if isPinnedToBottom {
            return turnOutlineItems.count - 1
        }
        let probeY = scrollView.contentView.bounds.origin.y + topDockInset + 28
        let rowIndex = tableView.row(at: NSPoint(x: 0, y: probeY))
        if rowIndex >= 0 {
            var low = 0
            var high = turnOutlineItems.count - 1
            var fallback = 0
            while low <= high {
                let mid = (low + high) / 2
                let range = turnOutlineItems[mid].rowRange
                if range.contains(rowIndex) {
                    return mid
                }
                if rowIndex < range.lowerBound {
                    high = mid - 1
                } else {
                    fallback = mid
                    low = mid + 1
                }
            }
            return fallback
        }
        return probeY <= 0 ? 0 : (turnOutlineItems.count - 1)
    }

    private func updateTurnPreviewCard(hoveredIndex: Int?) {
        guard let index = hoveredIndex,
              !turnMinimapRailView.isHidden,
              turnOutlineItems.indices.contains(index) else {
            hideTurnPreviewCard()
            return
        }

        let item = turnOutlineItems[index]
        turnPreviewCardView.configure(item: item, typography: typography)

        let cardX = turnMinimapRailView.frame.maxX + 8
        let maxCardW = max(120, bounds.width - cardX - 16)
        let cardSize = turnPreviewCardView.fittingSize(maxAvailableWidth: maxCardW)
        let anchorY = turnMinimapRailView.frame.minY
            + (turnMinimapRailView.barCenterY(at: index) ?? (turnMinimapRailView.bounds.height / 2))
        let minY = topDockInset + 10
        let maxY = max(minY, bounds.height - bottomDockInset - cardSize.height - 10)
        let cardY = min(maxY, max(minY, floor(anchorY - cardSize.height / 2)))
        let targetFrame = NSRect(x: cardX, y: cardY, width: cardSize.width, height: cardSize.height)

        let wasShown = isTurnPreviewShown
        isTurnPreviewShown = true
        turnPreviewCardView.isHidden = false

        if !wasShown {
            turnPreviewCardView.frame = targetFrame
            turnPreviewCardView.layoutSubtreeIfNeeded()
            if window != nil {
                turnPreviewCardView.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.10
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    turnPreviewCardView.animator().alphaValue = 1
                }
            } else {
                turnPreviewCardView.alphaValue = 1
            }
        } else if window != nil {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                turnPreviewCardView.animator().frame = targetFrame
                turnPreviewCardView.animator().alphaValue = 1
            }
            turnPreviewCardView.layoutSubtreeIfNeeded()
        } else {
            turnPreviewCardView.frame = targetFrame
            turnPreviewCardView.alphaValue = 1
            turnPreviewCardView.layoutSubtreeIfNeeded()
        }
    }

    private func hideTurnPreviewCard() {
        guard isTurnPreviewShown || !turnPreviewCardView.isHidden else { return }
        isTurnPreviewShown = false
        turnPreviewCardView.alphaValue = 0
        turnPreviewCardView.isHidden = true
    }

    private func handleMinimapSelectTurn(_ turnID: String) {
        onFocusRequest?()
        scrollToTurn(id: turnID, animated: true)
        onReturnFocusToComposer?()
    }

    func setRowExpanded(_ expanded: Bool, rowID: String) {
        if expanded {
            expandedRowIDs.insert(rowID)
        } else {
            expandedRowIDs.remove(rowID)
        }
        removeCachedHeights(forRowID: rowID)
        applyFlattenedRows()
    }

    private func toggleExpanded(rowID: String) {
        if expandedRowIDs.contains(rowID) {
            expandedRowIDs.remove(rowID)
        } else {
            expandedRowIDs.insert(rowID)
        }
        removeCachedHeights(forRowID: rowID)
        applyFlattenedRows()
    }

    private func toggleActivityStep(rowID: String, toggleKey: String) {
        if expandedRowIDs.contains(toggleKey) {
            expandedRowIDs.remove(toggleKey)
        } else {
            expandedRowIDs.insert(toggleKey)
        }
        removeCachedHeights(forRowID: rowID)
        applyFlattenedRows()
    }

    private func setRawMode(rowID: String, isShowingRaw: Bool) {
        if isShowingRaw {
            rawModeRowIDs.insert(rowID)
        } else {
            rawModeRowIDs.remove(rowID)
        }
        removeCachedHeights(forRowID: rowID)
        if let idx = rows.firstIndex(where: { $0.id == rowID }),
           tableView.numberOfRows == rows.count {
            performWithoutAnimation {
                tableView.reloadData(forRowIndexes: IndexSet(integer: idx), columnIndexes: IndexSet(integer: 0))
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: idx))
            }
            relayoutVisibleRowViews()
        }
    }

    private func handleMermaidRenderCompleted(rowID: String) {
        removeCachedHeights(forRowID: rowID)
        guard let idx = rows.firstIndex(where: { $0.id == rowID }),
              tableView.numberOfRows == rows.count else {
            return
        }

        let wasPinned = followsOutput
        let clipView = scrollView.contentView
        let oldOriginY = clipView.bounds.origin.y
        let oldRowRect = tableView.rect(ofRow: idx)
        let isAboveViewport = !wasPinned && oldRowRect.maxY <= oldOriginY + topDockInset + 1

        performWithoutAnimation {
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: idx))
        }
        relayoutVisibleRowViews()

        if wasPinned {
            scrollToBottom(animated: false)
        } else if isAboveViewport {
            let newRowRect = tableView.rect(ofRow: idx)
            let deltaH = newRowRect.height - oldRowRect.height
            if abs(deltaH) > 0.5 {
                let adjustedY = min(maxScrollY, max(minScrollY, oldOriginY + deltaH))
                clipView.scroll(to: NSPoint(x: 0, y: adjustedY))
                scrollView.reflectScrolledClipView(clipView)
            }
        }
        updateBottomBlurOverlay()
    }

    private func collapseStickyActivityGroup(groupID: String) {
        let headerRowIndex = rows.firstIndex { $0.id == groupID }
        expandedRowIDs.remove(groupID)
        removeCachedHeights(forRowID: groupID)
        applyFlattenedRows()
        if let headerRowIndex, headerRowIndex < rows.count {
            tableView.layoutSubtreeIfNeeded()
            let headerRect = tableView.rect(ofRow: headerRowIndex)
            let targetY = min(maxScrollY, max(minScrollY, headerRect.minY - topDockInset))
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            scrollBoundsChanged()
        }
    }

    private func updateStickyActivityHeader() {
        guard !rows.isEmpty, bounds.width > 1, bounds.height > topDockInset + 20 else {
            stickyActivityHeaderView.clear()
            return
        }

        let visibleTopInTable = scrollView.contentView.bounds.origin.y + topDockInset
        let stickyH = AgentActivityGroupHeaderCellView.requiredHeight(typography: typography)

        var index = 0
        while index < rows.count {
            guard case let .activityGroupHeader(groupID, title, isActive, isExpanded, indentLevel) = rows[index],
                  isExpanded else {
                index += 1
                continue
            }

            var lastStepIndex = index
            var scan = index + 1
            while scan < rows.count {
                if case let .activityStep(_, stepGroupID, _, _, _, _, _) = rows[scan], stepGroupID == groupID {
                    lastStepIndex = scan
                    scan += 1
                } else {
                    break
                }
            }

            if lastStepIndex > index {
                let headerRect = tableView.rect(ofRow: index)
                let lastStepRect = tableView.rect(ofRow: lastStepIndex)
                let groupTopY = headerRect.minY
                let groupBottomY = lastStepRect.maxY

                if groupTopY < visibleTopInTable - 0.5, groupBottomY > visibleTopInTable + 2 {
                    let remaining = groupBottomY - visibleTopInTable
                    let y = min(topDockInset, topDockInset + remaining - stickyH)
                    stickyActivityHeaderView.isHidden = false
                    stickyActivityHeaderView.configure(
                        groupID: groupID,
                        title: title,
                        isActive: isActive,
                        indentLevel: indentLevel,
                        typography: typography
                    )
                    stickyActivityHeaderView.frame = NSRect(x: 0, y: y, width: bounds.width, height: stickyH)
                    return
                }
            }

            index = scan
        }

        stickyActivityHeaderView.clear()
    }

    private func updateJumpToBottomButton() {
        let shouldShow = !isPinnedToBottom && !rows.isEmpty
        jumpToBottomContainer.isHidden = !shouldShow
        guard shouldShow else {
            jumpButtonShimmer.setActive(false, textWidth: 0)
            return
        }

        let liveSummary = lastRenderedTurns.last.flatMap { AgentToolCallPresentation.liveActivitySummary(for: $0) }
        let title: String
        let isShimmering: Bool
        if let liveSummary, !liveSummary.isEmpty {
            title = "↓ \(liveSummary)"
            jumpToBottomButton.toolTip = liveSummary
            isShimmering = true
        } else {
            title = "↓ Latest"
            jumpToBottomButton.toolTip = nil
            isShimmering = false
        }

        if jumpToBottomButton.title != title {
            jumpToBottomButton.title = title
        }
        let textW = ceil(jumpToBottomButton.attributedTitle.size().width)
        let maxJumpW = min(max(70, bounds.width - 28), ceil(280 * typography.chromeScale))
        let jumpW = min(maxJumpW, max(70, textW + 24))
        let jumpH = max(24, ceil(24 * typography.chromeScale))
        let cornerRadius = jumpH / 2
        jumpToBottomContainer.frame = NSRect(
            x: max(0, floor((bounds.width - jumpW) / 2)),
            y: max(topDockInset + 12, bounds.height - bottomDockInset - jumpH - 10),
            width: jumpW,
            height: jumpH
        )
        let pillBounds = jumpToBottomContainer.bounds
        switch jumpToBottomBackdrop {
        case let .liquidGlass(view, contentHost):
            jumpToBottomContainer.layer?.shadowPath = nil
            view.frame = pillBounds
            if #available(macOS 26.0, *), let glassView = view as? NSGlassEffectView {
                glassView.cornerRadius = cornerRadius
            }
            contentHost.frame = view.bounds
        case let .legacyFrosted(surfaceView, glassView, tintView):
            jumpToBottomContainer.layer?.shadowPath = CGPath(
                roundedRect: pillBounds,
                cornerWidth: cornerRadius,
                cornerHeight: cornerRadius,
                transform: nil
            )
            surfaceView.frame = pillBounds
            surfaceView.layer?.cornerRadius = cornerRadius
            glassView.frame = pillBounds
            tintView.frame = pillBounds
        case nil:
            break
        }
        jumpToBottomButton.frame = NSRect(x: 10, y: 0, width: max(20, jumpW - 20), height: jumpH)
        jumpButtonShimmer.setActive(isShimmering, textWidth: min(jumpToBottomButton.bounds.width, textW))
        jumpButtonShimmer.updateLayout(textWidth: min(jumpToBottomButton.bounds.width, textW))
    }

    private var bottomFadeAboveDockHeight: CGFloat {
        ceil(12 * typography.chromeScale)
    }

    private func updateBottomBlurOverlay() {
        let clipBounds = scrollView.contentView.bounds
        guard bottomDockInset > 0.5,
              clipBounds.height > 1,
              !rows.isEmpty,
              tableView.numberOfRows > 0 else {
            bottomBlurOverlayOpacity = 0
            if scrollView.contentView.layer?.mask != nil {
                scrollView.contentView.layer?.mask = nil
            }
            return
        }

        let dockTopY = bounds.height - bottomDockInset
        let lastRowMaxY = tableView.rect(ofRow: tableView.numberOfRows - 1).maxY
        let contentBottomInViewport = lastRowMaxY - clipBounds.origin.y
        let overlap = max(0, contentBottomInViewport - dockTopY)
        let fadeRange = max(18, ceil(24 * typography.chromeScale))
        let progress = min(1, overlap / fadeRange)
        let smoothOpacity = progress * progress * (3 - 2 * progress)

        guard smoothOpacity > 0.001 else {
            bottomBlurOverlayOpacity = 0
            if scrollView.contentView.layer?.mask != nil {
                scrollView.contentView.layer?.mask = nil
            }
            return
        }

        bottomBlurOverlayOpacity = smoothOpacity

        // Alpha-mask `scrollView.contentView` across its full width (no extra vibrancy layer outside
        // Composer so tiled/hidden/floating backgrounds never mismatch). Content feathers visibly
        // over the ~16pt band leading into Composer's top rim (1.0 -> 0.65 -> 0.28), slides softly
        // behind Composer's frosted glass (0.28 -> 0.15), and fades to 0 before the bottom gap.
        let totalH = clipBounds.height
        let fadeStartY = max(0, dockTopY - bottomFadeAboveDockHeight)
        let cardTopY = min(totalH, dockTopY + 4)
        let fadeMidY = (fadeStartY + cardTopY) * 0.5
        let settleY = min(totalH, dockTopY + ceil(28 * typography.chromeScale))
        let cardBottomY = max(settleY, min(totalH, totalH - 14))

        let startLoc = max(0, min(1, fadeStartY / totalH))
        let midLoc = max(startLoc, min(1, fadeMidY / totalH))
        let cardTopLoc = max(midLoc, min(1, cardTopY / totalH))
        let settleLoc = max(cardTopLoc, min(1, settleY / totalH))
        let bottomLoc = max(settleLoc, min(1, cardBottomY / totalH))

        func maskedColor(_ targetResidualAlpha: CGFloat) -> CGColor {
            let alpha = 1.0 - smoothOpacity * (1.0 - targetResidualAlpha)
            return NSColor.black.withAlphaComponent(alpha).cgColor
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bottomFadeMaskLayer.frame = clipBounds
        bottomFadeMaskLayer.locations = [
            NSNumber(value: 0.0),
            NSNumber(value: Double(startLoc)),
            NSNumber(value: Double(midLoc)),
            NSNumber(value: Double(cardTopLoc)),
            NSNumber(value: Double(settleLoc)),
            NSNumber(value: Double(bottomLoc)),
            NSNumber(value: 1.0),
        ]
        bottomFadeMaskLayer.colors = [
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            maskedColor(Self.bottomFadeMidAlpha),
            maskedColor(Self.bottomFadeCardTopAlpha),
            maskedColor(Self.bottomFadeSettleAlpha),
            maskedColor(Self.bottomFadeFloorAlpha),
            maskedColor(Self.bottomFadeFloorAlpha),
        ]
        if scrollView.contentView.layer?.mask !== bottomFadeMaskLayer {
            scrollView.contentView.layer?.mask = bottomFadeMaskLayer
        }
        CATransaction.commit()
    }

    @objc private func scrollBoundsChanged() {
        guard !isUpdatingLayout else { return }
        let clipBounds = scrollView.contentView.bounds
        let maxY = maxScrollY
        let distanceFromBottom = maxY - clipBounds.origin.y
        isPinnedToBottom = distanceFromBottom <= 28 || maxY <= minScrollY + 0.5
        scrollMode?.refresh()
        updateJumpToBottomButton()
        updateStickyActivityHeader()
        updateBottomBlurOverlay()
        updateTurnMinimapActiveTurn()
        if let window, window.isVisible {
            updateHoveredAssistantTurn(forWindowPoint: window.mouseLocationOutsideOfEventStream, animated: true)
        }
    }

    @objc private func jumpToBottomTapped() {
        onFocusRequest?()
        scrollToBottom(animated: true)
        onReturnFocusToComposer?()
    }

    @objc private func retryTapped() {
        onFocusRequest?()
        onRetryConnection?()
        onReturnFocusToComposer?()
    }

    override func layout() {
        super.layout()
        let wasPinned = followsOutput
        let boundsSizeChanged = abs(lastLayoutBoundsSize.width - bounds.width) > 0.5
            || abs(lastLayoutBoundsSize.height - bounds.height) > 0.5
        let insetsChanged = scrollInsetsDirty
        lastLayoutBoundsSize = bounds.size

        isUpdatingLayout = true
        let scrollFrameChanged = scrollView.frame != bounds
        if scrollFrameChanged {
            scrollView.frame = bounds
        }
        if scrollFrameChanged || insetsChanged {
            scrollView.tile()
            scrollInsetsDirty = false
        }
        let contentWidth = max(120, scrollView.contentSize.width)
        let widthChanged = abs(lastLayoutContentWidth - contentWidth) > 0.5
        if let col = tableView.tableColumns.first, abs(col.width - contentWidth) > 0.5 {
            col.width = contentWidth
        }
        if widthChanged {
            lastLayoutContentWidth = contentWidth
            if !rows.isEmpty {
                performWithoutAnimation {
                    if tableView.numberOfRows == rows.count {
                        tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
                    } else {
                        tableView.reloadData()
                    }
                }
                relayoutVisibleRowViews()
            }
        }
        isUpdatingLayout = false

        let visibleHeight = max(120, bounds.height - topDockInset - bottomDockInset)
        let emptyWidth = min(ceil(360 * max(1, typography.scale)), max(180, bounds.width - 40))
        let iconSize = ceil(32 * typography.chromeScale)
        let titleH = max(22, ceil(emptyTitleLabel.attributedStringValue.size().height) + 4)
        let subtitleAttrs: [NSAttributedString.Key: Any] = [
            .font: emptySubtitleLabel.font ?? typography.bodyFont(ofSize: typography.emptySubtitleFontSize, weight: .regular),
        ]
        let subtitleMeasuredH = SelectableDisplayTextView.measureHeight(
            for: NSAttributedString(string: emptySubtitleLabel.stringValue, attributes: subtitleAttrs),
            width: emptyWidth
        )
        let subtitleH = max(48, min(ceil(120 * max(1, typography.scale)), subtitleMeasuredH + 6))
        let retryH: CGFloat = 24
        let emptyHeight = iconSize + 8 + titleH + 4 + subtitleH + 6 + retryH
        emptyContainer.frame = NSRect(
            x: floor((bounds.width - emptyWidth) / 2),
            y: max(topDockInset + 12, topDockInset + floor((visibleHeight - emptyHeight) / 2)),
            width: emptyWidth,
            height: emptyHeight
        )
        emptyIconView.frame = NSRect(x: floor((emptyWidth - iconSize) / 2), y: 0, width: iconSize, height: iconSize)
        emptyTitleLabel.frame = NSRect(x: 0, y: iconSize + 8, width: emptyWidth, height: titleH)
        emptySubtitleLabel.frame = NSRect(x: 0, y: emptyTitleLabel.frame.maxY + 4, width: emptyWidth, height: subtitleH)
        retryButton.frame = NSRect(x: floor((emptyWidth - 96) / 2), y: emptySubtitleLabel.frame.maxY + 6, width: 96, height: retryH)

        if widthChanged || boundsSizeChanged || insetsChanged {
            if wasPinned, !rows.isEmpty {
                scrollToBottom(animated: false)
            } else {
                tableView.layoutSubtreeIfNeeded()
                let clip = scrollView.contentView
                let clampedY = min(max(minScrollY, clip.bounds.origin.y), maxScrollY)
                if abs(clip.bounds.origin.y - clampedY) > 0.5 {
                    clip.scroll(to: NSPoint(x: 0, y: clampedY))
                }
                scrollView.reflectScrolledClipView(clip)
                scrollBoundsChanged()
            }
        } else {
            updateJumpToBottomButton()
            updateStickyActivityHeader()
            updateBottomBlurOverlay()
        }
        updateTurnMinimap()
        if widthChanged { scrollMode?.reset() }
        scrollMode?.refresh()
    }

    func updateAppearance(isFloating: Bool) {
        updateJumpButtonAppearance()
        stickyActivityHeaderView.updateAppearance(isFloating: isFloating)
        turnPreviewCardView.updateAppearance(isFloating: isFloating)
        updateBottomBlurOverlay()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateJumpButtonAppearance()
        stickyActivityHeaderView.updateAppearance()
        turnPreviewCardView.updateAppearance()
        updateBottomBlurOverlay()
    }

    private func updateJumpButtonAppearance() {
        switch jumpToBottomBackdrop {
        case let .liquidGlass(view, _):
            if #available(macOS 26.0, *), let glassView = view as? NSGlassEffectView {
                glassView.style = .regular
                glassView.tintColor = nil
                if #available(macOS 27.0, *) {
                    glassView.effectIsInteractive = true
                }
            }
            jumpToBottomContainer.layer?.shadowOpacity = 0
            jumpToBottomContainer.layer?.shadowPath = nil
        case let .legacyFrosted(surfaceView, glassView, tintView):
            glassView.blendingMode = .withinWindow
            glassView.material = .hudWindow
            glassView.state = .active

            effectiveAppearance.performAsCurrentDrawingAppearance {
                surfaceView.layer?.backgroundColor = NSColor.clear.cgColor
                surfaceView.layer?.borderWidth = 1
                surfaceView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
                tintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.56).cgColor

                jumpToBottomContainer.layer?.shadowColor = NSColor.black.cgColor
                jumpToBottomContainer.layer?.shadowOpacity = 0.36
                jumpToBottomContainer.layer?.shadowRadius = 8
                jumpToBottomContainer.layer?.shadowOffset = CGSize(width: 0, height: -2)
            }
        case nil:
            break
        }
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return 24 }
        let item = rows[row]
        let width = max(160, scrollView.contentSize.width)
        let columnWidth = AgentColumnMetrics.timelineColumnFrame(in: width, typography: typography).width
        let isShowingRaw = rawModeRowIDs.contains(item.id)
        let cacheKey = heightCacheKey(forRow: row, rowID: item.id)
        var previous: NSSize?
        if let cached = cachedHeights[cacheKey],
           cached.typography == typography,
           cached.isRaw == isShowingRaw,
           cached.row == item {
            if cached.size.width == columnWidth { return cached.size.height }
            if let other = cached.previous, other.width == columnWidth { return other.height }
            previous = cached.size
        }
        #if DEBUG
        heightMeasurementsForTesting += 1
        #endif
        let height: CGFloat
        switch item {
        case let .userMessage(_, text, imagePaths, _):
            height = AgentUserMessageCellView.requiredHeight(
                text: text,
                imagePaths: imagePaths,
                width: width,
                typography: typography
            )
        case .turnWorkHeader:
            height = AgentTurnWorkHeaderCellView.requiredHeight(typography: typography)
        case let .markdownProse(_, source, isFinal, indentLevel):
            height = AgentMarkdownCellView.requiredHeight(
                source: source,
                isFinal: isFinal,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case let .outputImages(_, images, indentLevel):
            height = AgentOutputImagesCellView.requiredHeight(
                count: images.count, width: width, typography: typography, indentLevel: indentLevel
            )
        case .markdownDivider:
            height = AgentMarkdownDividerCellView.requiredHeight(typography: typography)
        case let .markdownTable(_, source, isFinal, indentLevel):
            height = AgentMarkdownTableCellView.requiredHeight(
                source: source,
                isFinal: isFinal,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case let .codeBlock(_, language, code, isFinal, indentLevel):
            if MermaidBlockDetector.isMermaidLanguage(language) {
                height = AgentMermaidCellView.requiredHeight(
                    code: code,
                    isFinal: isFinal,
                    isShowingRaw: isShowingRaw,
                    width: width,
                    typography: typography,
                    indentLevel: indentLevel,
                    renderScale: AgentMermaidCellView.renderScale(for: window)
                )
            } else {
                height = AgentCodeBlockCellView.requiredHeight(code: code, typography: typography)
            }
        case let .thinking(_, text, _, _, isExpanded, indentLevel):
            height = AgentThinkingCellView.requiredHeight(
                text: text,
                isExpanded: isExpanded,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case .activityGroupHeader:
            height = AgentActivityGroupHeaderCellView.requiredHeight(typography: typography)
        case let .activityStep(_, _, step, _, isExpanded, indentLevel, isDirect):
            height = AgentActivityStepCellView.requiredHeight(
                step: step,
                isExpanded: isExpanded,
                isShowingRaw: isShowingRaw,
                width: width,
                indentLevel: indentLevel,
                isDirect: isDirect,
                typography: typography
            )
        case let .toolCall(_, call, isExpanded):
            height = AgentToolCallCellView.requiredHeight(
                call: call,
                isExpanded: isExpanded,
                isShowingRaw: isShowingRaw,
                width: width,
                typography: typography
            )
        case let .approval(_, request, _, _):
            height = AgentApprovalCellView.requiredHeight(request: request, width: width, typography: typography)
        case let .question(_, request, resolution, indentLevel):
            height = AgentQuestionFeedbackCellView.requiredHeight(
                request: request,
                resolution: resolution,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case let .plan(_, entries, indentLevel):
            height = AgentPlanCellView.requiredHeight(
                entries: entries,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case .handoff, .forkOrigin:
            height = AgentHandoffCellView.requiredHeight(typography: typography)
        case let .notice(_, text, _, indentLevel):
            height = AgentNoticeCellView.requiredHeight(
                text: text,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case let .turnStatus(_, status):
            height = AgentNoticeCellView.requiredHeight(text: Self.statusLine(status: status), width: width, typography: typography)
        case .turnFooter:
            height = AgentTurnFooterCellView.requiredHeight(typography: typography)
        case let .turnChangesSummary(_, _, summary):
            height = AgentTurnChangesSummaryCellView.requiredHeight(summary: summary, typography: typography)
        }
        cachedHeights[cacheKey] = (typography, isShowingRaw, item, NSSize(width: columnWidth, height: height), previous)
        return height
    }

    private func previewImage(path: String, row: Int) {
        guard rowTurnIDs.indices.contains(row), let turnID = rowTurnIDs[row],
              let turn = lastRenderedTurns.first(where: { $0.id == turnID }) else { return }
        // Include intermediate output even when the completed work section is collapsed.
        let allRows = AgentTimelineRow.flattenWithTurnAnchors(
            turns: [turn], expandedRowIDs: ["work:\(turnID)"], outputImages: outputImages
        ).rows
        var paths: [String] = []
        var captions: [String: String] = [:]
        for item in allRows {
            switch item {
            case let .userMessage(_, _, attachments, _):
                for attachment in attachments where captions[attachment] == nil {
                    paths.append(attachment)
                    captions[attachment] = (attachment as NSString).lastPathComponent
                }
            case let .outputImages(_, images, _):
                for image in images where captions[image.path] == nil {
                    paths.append(image.path)
                    captions[image.path] = image.caption
                }
            default: break
            }
        }
        guard let index = paths.firstIndex(of: path) else { return }
        AgentImagePreviewController.shared.present(
            imagePaths: paths, initialIndex: index, in: window, sidebarCaptions: captions,
            onDismiss: { [weak self] in self?.onReturnFocusToComposer?() }
        )
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]

        switch item {
        case let .userMessage(_, text, imagePaths, timestamp):
            let cell = (tableView.makeView(withIdentifier: AgentUserMessageCellView.reuseID, owner: self) as? AgentUserMessageCellView)
                ?? AgentUserMessageCellView()
            cell.identifier = AgentUserMessageCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onOpenFileLink = onOpenFileLink
            cell.onPreviewImage = { [weak self] paths, index in
                self?.previewImage(path: paths[index], row: row)
            }
            cell.configure(
                text: text,
                imagePaths: imagePaths,
                timestamp: timestamp,
                typography: typography,
                workingDirectory: workingDirectory
            )
            return cell

        case let .turnWorkHeader(id, title, isExpanded):
            let cell = (tableView.makeView(withIdentifier: AgentTurnWorkHeaderCellView.reuseID, owner: self) as? AgentTurnWorkHeaderCellView)
                ?? AgentTurnWorkHeaderCellView()
            cell.identifier = AgentTurnWorkHeaderCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onToggle = { [weak self] in self?.toggleExpanded(rowID: id) }
            cell.configure(title: title, isExpanded: isExpanded, typography: typography)
            return cell

        case let .markdownProse(_, source, isFinal, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentMarkdownCellView.reuseID, owner: self) as? AgentMarkdownCellView)
                ?? AgentMarkdownCellView()
            cell.identifier = AgentMarkdownCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onOpenFileLink = onOpenFileLink
            cell.configure(
                source: source,
                isFinal: isFinal,
                typography: typography,
                indentLevel: indentLevel,
                workingDirectory: workingDirectory
            )
            return cell

        case let .outputImages(_, images, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentOutputImagesCellView.reuseID, owner: self) as? AgentOutputImagesCellView)
                ?? AgentOutputImagesCellView()
            cell.identifier = AgentOutputImagesCellView.reuseID
            cell.onPreview = { [weak self] path in
                self?.onFocusRequest?()
                self?.previewImage(path: path, row: row)
            }
            cell.configure(images: images, typography: typography, indentLevel: indentLevel)
            return cell

        case let .markdownDivider(_, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentMarkdownDividerCellView.reuseID, owner: self) as? AgentMarkdownDividerCellView)
                ?? AgentMarkdownDividerCellView()
            cell.identifier = AgentMarkdownDividerCellView.reuseID
            cell.configure(typography: typography, indentLevel: indentLevel)
            return cell

        case let .markdownTable(_, source, isFinal, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentMarkdownTableCellView.reuseID, owner: self) as? AgentMarkdownTableCellView)
                ?? AgentMarkdownTableCellView()
            cell.identifier = AgentMarkdownTableCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onOpenFileLink = onOpenFileLink
            cell.configure(
                source: source,
                isFinal: isFinal,
                typography: typography,
                indentLevel: indentLevel,
                workingDirectory: workingDirectory
            )
            return cell

        case let .codeBlock(id, language, code, isFinal, indentLevel):
            if MermaidBlockDetector.isMermaidLanguage(language) {
                let cell = (tableView.makeView(withIdentifier: AgentMermaidCellView.reuseID, owner: self) as? AgentMermaidCellView)
                    ?? AgentMermaidCellView()
                cell.identifier = AgentMermaidCellView.reuseID
                cell.onFocusClick = onFocusRequest
                cell.onReturnFocusToComposer = onReturnFocusToComposer
                cell.onToggleRawMode = { [weak self] showingRaw in
                    self?.setRawMode(rowID: id, isShowingRaw: showingRaw)
                }
                cell.onExpandDiagram = { [weak self] source, scheme, bodyFontFamily in
                    guard let self else { return }
                    AgentImagePreviewController.shared.presentMermaid(
                        source: source,
                        scheme: scheme,
                        bodyFontFamily: bodyFontFamily,
                        in: self.window,
                        onDismiss: { [weak self] in self?.onReturnFocusToComposer?() }
                    )
                }
                cell.onRenderCompleted = { [weak self] completedRowID in
                    self?.handleMermaidRenderCompleted(rowID: completedRowID)
                }
                cell.configure(
                    rowID: id,
                    language: language,
                    code: code,
                    isFinal: isFinal,
                    isShowingRaw: rawModeRowIDs.contains(id),
                    typography: typography,
                    indentLevel: indentLevel
                )
                return cell
            }

            let cell = (tableView.makeView(withIdentifier: AgentCodeBlockCellView.reuseID, owner: self) as? AgentCodeBlockCellView)
                ?? AgentCodeBlockCellView()
            cell.identifier = AgentCodeBlockCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.configure(language: language, code: code, typography: typography, indentLevel: indentLevel)
            return cell

        case let .thinking(id, text, isStreaming, durationSeconds, isExpanded, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentThinkingCellView.reuseID, owner: self) as? AgentThinkingCellView)
                ?? AgentThinkingCellView()
            cell.identifier = AgentThinkingCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onToggle = { [weak self] in self?.toggleExpanded(rowID: id) }
            cell.configure(
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds,
                isExpanded: isExpanded,
                typography: typography,
                indentLevel: indentLevel
            )
            return cell

        case let .activityGroupHeader(id, title, isActive, isExpanded, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentActivityGroupHeaderCellView.reuseID, owner: self) as? AgentActivityGroupHeaderCellView)
                ?? AgentActivityGroupHeaderCellView()
            cell.identifier = AgentActivityGroupHeaderCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onToggle = { [weak self] in
                self?.toggleExpanded(rowID: id)
            }
            cell.configure(
                title: title,
                isActive: isActive,
                isExpanded: isExpanded,
                indentLevel: indentLevel,
                typography: typography
            )
            return cell

        case let .activityStep(id, _, step, isApproved, isExpanded, indentLevel, isDirect):
            let cell = (tableView.makeView(withIdentifier: AgentActivityStepCellView.reuseID, owner: self) as? AgentActivityStepCellView)
                ?? AgentActivityStepCellView()
            cell.identifier = AgentActivityStepCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            let toggleKey = isDirect ? id : step.id
            cell.onToggle = { [weak self] in
                self?.toggleActivityStep(rowID: id, toggleKey: toggleKey)
            }
            cell.onToggleRawMode = { [weak self] showingRaw in
                self?.setRawMode(rowID: id, isShowingRaw: showingRaw)
            }
            cell.configure(
                step: step,
                isApproved: isApproved,
                isExpanded: isExpanded,
                isShowingRaw: rawModeRowIDs.contains(id),
                indentLevel: indentLevel,
                isDirect: isDirect,
                typography: typography
            )
            return cell

        case let .toolCall(id, call, isExpanded):
            let cell = (tableView.makeView(withIdentifier: AgentToolCallCellView.reuseID, owner: self) as? AgentToolCallCellView)
                ?? AgentToolCallCellView()
            cell.identifier = AgentToolCallCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onToggle = { [weak self] in self?.toggleExpanded(rowID: id) }
            cell.onToggleRawMode = { [weak self] showingRaw in
                self?.setRawMode(rowID: id, isShowingRaw: showingRaw)
            }
            cell.configure(
                call: call,
                isExpanded: isExpanded,
                isShowingRaw: rawModeRowIDs.contains(id),
                typography: typography
            )
            return cell

        case let .approval(_, request, resolution, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentApprovalCellView.reuseID, owner: self) as? AgentApprovalCellView)
                ?? AgentApprovalCellView()
            cell.identifier = AgentApprovalCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onDecision = onApprovalDecision
            cell.configure(request: request, resolution: resolution, typography: typography, indentLevel: indentLevel)
            return cell

        case let .question(_, request, resolution, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentQuestionFeedbackCellView.reuseID, owner: self) as? AgentQuestionFeedbackCellView)
                ?? AgentQuestionFeedbackCellView()
            cell.identifier = AgentQuestionFeedbackCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.configure(request: request, resolution: resolution, typography: typography, indentLevel: indentLevel)
            return cell

        case let .plan(_, entries, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentPlanCellView.reuseID, owner: self) as? AgentPlanCellView)
                ?? AgentPlanCellView()
            cell.identifier = AgentPlanCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.configure(entries: entries, typography: typography, indentLevel: indentLevel)
            return cell

        case let .handoff(_, fromProvider, toProvider):
            let cell = (tableView.makeView(withIdentifier: AgentHandoffCellView.reuseID, owner: self) as? AgentHandoffCellView)
                ?? AgentHandoffCellView()
            cell.identifier = AgentHandoffCellView.reuseID
            cell.configure(fromProvider: fromProvider, toProvider: toProvider, typography: typography)
            return cell

        case let .notice(_, text, isError, indentLevel):
            let cell = (tableView.makeView(withIdentifier: AgentNoticeCellView.reuseID, owner: self) as? AgentNoticeCellView)
                ?? AgentNoticeCellView()
            cell.identifier = AgentNoticeCellView.reuseID
            cell.configure(text: text, isError: isError, typography: typography, indentLevel: indentLevel)
            return cell

        case let .turnStatus(_, status):
            let cell = (tableView.makeView(withIdentifier: AgentNoticeCellView.reuseID, owner: self) as? AgentNoticeCellView)
                ?? AgentNoticeCellView()
            cell.identifier = AgentNoticeCellView.reuseID
            let isError: Bool
            if case .failed = status { isError = true } else { isError = false }
            let isShimmering: Bool
            if case .running = status { isShimmering = true } else { isShimmering = false }
            cell.configure(
                text: Self.statusLine(status: status),
                isError: isError,
                isShimmering: isShimmering,
                typography: typography
            )
            return cell

        case let .forkOrigin(origin, available):
            let cell = (tableView.makeView(withIdentifier: AgentHandoffCellView.reuseID, owner: self) as? AgentHandoffCellView)
                ?? AgentHandoffCellView()
            cell.identifier = AgentHandoffCellView.reuseID
            cell.configure(origin: origin, typography: typography, onOpen: available ? onOpenOrigin : nil)
            return cell

        case let .turnFooter(_, turnID, copyText, timestamp, canFork):
            let cell = (tableView.makeView(withIdentifier: AgentTurnFooterCellView.reuseID, owner: self) as? AgentTurnFooterCellView)
                ?? AgentTurnFooterCellView()
            cell.identifier = AgentTurnFooterCellView.reuseID
            cell.onFork = canFork ? onFork : nil
            cell.isForking = isForking
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.configure(
                turnID: turnID,
                copyText: copyText,
                timestamp: timestamp,
                isHovered: hoveredAssistantTurnID == turnID,
                typography: typography
            )
            return cell

        case let .turnChangesSummary(_, _, summary):
            let cell = (tableView.makeView(withIdentifier: AgentTurnChangesSummaryCellView.reuseID, owner: self) as? AgentTurnChangesSummaryCellView)
                ?? AgentTurnChangesSummaryCellView()
            cell.identifier = AgentTurnChangesSummaryCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onOpenReview = { [weak self] fileIndex in
                self?.onOpenTurnReview?(summary, fileIndex)
            }
            cell.configure(summary: summary, typography: typography)
            return cell
        }
    }

    private static func statusLine(status: AgentTurnStatus) -> String {
        switch status {
        case .running:
            return "Working…"
        case .waitingApproval:
            return "Waiting for user input"
        case let .failed(message):
            return "✕ \(message)"
        case .completed:
            return ""
        }
    }
}
