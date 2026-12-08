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
    private let jumpToBottomContainer = FlippedEmptyContainerView()
    private let jumpToBottomButton = NSButton(title: "↓ Latest", target: nil, action: nil)
    private lazy var jumpButtonShimmer = AgentTextShimmer(targetView: jumpToBottomButton)

    static let baseBottomScrollPadding: CGFloat = 24
    static let bottomFadeMidAlpha: CGFloat = 0.65
    static let bottomFadeCardTopAlpha: CGFloat = 0.28
    static let bottomFadeSettleAlpha: CGFloat = 0.15
    static let bottomFadeFloorAlpha: CGFloat = 0.0

    private var rows: [AgentTimelineRow] = []
    private var expandedRowIDs = Set<String>()
    private var rawModeRowIDs = Set<String>()
    private var cachedHeights: [String: (width: Int, fontSize: CGFloat, isRaw: Bool, row: AgentTimelineRow, height: CGFloat)] = [:]
    private var lastRenderedTurns: [AgentTurn] = []
    private var workingDirectory: String?
    private var isPinnedToBottom = true
    private var lastLayoutContentWidth: CGFloat = 0
    private var lastLayoutBoundsSize: NSSize = .zero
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
    var isJumpToBottomShimmerActive: Bool { jumpButtonShimmer.isActive }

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
        tableView.reloadData()
        if !rows.isEmpty {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                ctx.allowsImplicitAnimation = false
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            }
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
        emptyTitleLabel.textColor = ListPaneStyle.primaryTextColor
        emptyTitleLabel.alignment = .center
        emptyContainer.addSubview(emptyTitleLabel)

        emptySubtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptySubtitleLabel.textColor = ListPaneStyle.secondaryTextColor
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
        jumpToBottomContainer.layer?.cornerRadius = 12
        jumpToBottomContainer.layer?.masksToBounds = true
        jumpToBottomContainer.isHidden = true
        addSubview(jumpToBottomContainer)

        jumpToBottomButton.isBordered = false
        jumpToBottomButton.refusesFirstResponder = true
        jumpToBottomButton.lineBreakMode = .byTruncatingTail
        jumpToBottomButton.alignment = .center
        jumpToBottomButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        jumpToBottomButton.contentTintColor = ListPaneStyle.primaryTextColor
        jumpToBottomButton.target = self
        jumpToBottomButton.action = #selector(jumpToBottomTapped)
        jumpToBottomContainer.addSubview(jumpToBottomButton)
        updateJumpButtonAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let attached = window != nil
        stickyActivityHeaderView.updateWindowAttachment(isAttached: attached)
        jumpButtonShimmer.updateWindowAttachment(isAttached: attached)
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        emptyTitleLabel.font = NSFont.systemFont(ofSize: typography.emptyTitleFontSize, weight: .semibold)
        emptySubtitleLabel.font = NSFont.systemFont(ofSize: typography.emptySubtitleFontSize, weight: .regular)
        jumpToBottomButton.font = NSFont.systemFont(ofSize: typography.jumpButtonFontSize, weight: .medium)
        applyScrollInsets()
        cachedHeights.removeAll(keepingCapacity: true)
        tableView.reloadData()
        if !rows.isEmpty {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                ctx.allowsImplicitAnimation = false
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            }
            relayoutVisibleRowViews()
        }
        if isPinnedToBottom {
            scrollToBottom(animated: false)
        }
        updateBottomBlurOverlay()
        needsLayout = true
    }

    func invalidateLayoutForContainerChange() {
        cachedHeights.removeAll(keepingCapacity: true)
        lastLayoutContentWidth = 0
        needsLayout = true
    }

    private func relayoutVisibleRowViews() {
        tableView.needsLayout = true
        tableView.layoutSubtreeIfNeeded()
        tableView.enumerateAvailableRowViews { rowView, _ in
            rowView.needsLayout = true
            for col in 0..<rowView.numberOfColumns {
                if let cell = rowView.view(atColumn: col) as? NSView {
                    cell.needsLayout = true
                }
            }
        }
        tableView.layoutSubtreeIfNeeded()
    }

    func update(state: AgentThreadState, immediate: Bool = false) {
        workingDirectory = state.workingDirectory
        updateEmptyState(state: state)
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
        let clamped = max(0, ceil(inset))
        guard abs(topDockInset - clamped) > 0.5 else { return }
        let wasPinned = isPinnedToBottom
        topDockInset = clamped
        applyScrollInsets()
        needsLayout = true
        if wasPinned, !rows.isEmpty {
            scrollToBottom(animated: false)
        } else {
            scrollBoundsChanged()
        }
    }

    func setBottomContentInset(_ inset: CGFloat) {
        let clamped = max(0, ceil(inset))
        guard abs(bottomDockInset - clamped) > 0.5 else { return }
        let wasPinned = isPinnedToBottom
        bottomDockInset = clamped
        applyScrollInsets()
        needsLayout = true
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
    }

    func scrollToApproval(requestID: String) {
        let targetID = "approval:\(requestID)"
        guard let rowIndex = rows.firstIndex(where: { $0.id == targetID }) else { return }
        tableView.scrollRowToVisible(rowIndex)
    }

    func scrollByPageFraction(_ fraction: CGFloat) {
        let clip = scrollView.contentView
        let visibleHeight = max(40, clip.bounds.height - topDockInset - bottomDockInset)
        let step = visibleHeight * fraction
        let targetY = min(max(minScrollY, clip.bounds.origin.y + step), maxScrollY)
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(clip)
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
        let newRows = AgentTimelineRow.flatten(
            turns: lastRenderedTurns,
            expandedRowIDs: expandedRowIDs
        )
        rows = newRows
        emptyContainer.isHidden = !newRows.isEmpty

        if oldRows.count == newRows.count, !oldRows.isEmpty {
            var changedIndexes = IndexSet()
            for idx in oldRows.indices where oldRows[idx] != newRows[idx] {
                changedIndexes.insert(idx)
                if changedIndexes.count > 3 { break }
            }
            if changedIndexes.isEmpty {
                updateJumpToBottomButton()
                updateStickyActivityHeader()
                return
            }
            if changedIndexes.count <= 3 {
                for idx in changedIndexes {
                    cachedHeights.removeValue(forKey: newRows[idx].id)
                }
                tableView.reloadData(forRowIndexes: changedIndexes, columnIndexes: IndexSet(integer: 0))
                tableView.noteHeightOfRows(withIndexesChanged: changedIndexes)
            } else {
                tableView.reloadData()
            }
        } else {
            tableView.reloadData()
        }

        if isPinnedToBottom {
            scrollToBottom(animated: false)
        } else {
            updateJumpToBottomButton()
            updateStickyActivityHeader()
        }
        updateBottomBlurOverlay()
        if let window, window.isKeyWindow, window.firstResponder === window {
            onReturnFocusToComposer?()
        }
    }

    func setRowExpanded(_ expanded: Bool, rowID: String) {
        if expanded {
            expandedRowIDs.insert(rowID)
        } else {
            expandedRowIDs.remove(rowID)
        }
        cachedHeights.removeValue(forKey: rowID)
        applyFlattenedRows()
    }

    private func toggleExpanded(rowID: String) {
        if expandedRowIDs.contains(rowID) {
            expandedRowIDs.remove(rowID)
        } else {
            expandedRowIDs.insert(rowID)
        }
        cachedHeights.removeValue(forKey: rowID)
        applyFlattenedRows()
    }

    private func toggleActivityStep(rowID: String, toggleKey: String) {
        if expandedRowIDs.contains(toggleKey) {
            expandedRowIDs.remove(toggleKey)
        } else {
            expandedRowIDs.insert(toggleKey)
        }
        cachedHeights.removeValue(forKey: rowID)
        applyFlattenedRows()
    }

    private func setRawMode(rowID: String, isShowingRaw: Bool) {
        if isShowingRaw {
            rawModeRowIDs.insert(rowID)
        } else {
            rawModeRowIDs.remove(rowID)
        }
        cachedHeights.removeValue(forKey: rowID)
        if let idx = rows.firstIndex(where: { $0.id == rowID }) {
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: idx))
        }
    }

    private func collapseStickyActivityGroup(groupID: String) {
        let headerRowIndex = rows.firstIndex { $0.id == groupID }
        expandedRowIDs.remove(groupID)
        cachedHeights.removeValue(forKey: groupID)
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
        jumpToBottomContainer.layer?.cornerRadius = jumpH / 2
        jumpToBottomContainer.frame = NSRect(
            x: max(12, bounds.width - jumpW - 14),
            y: max(topDockInset + 12, bounds.height - bottomDockInset - jumpH - 10),
            width: jumpW,
            height: jumpH
        )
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
        updateJumpToBottomButton()
        updateStickyActivityHeader()
        updateBottomBlurOverlay()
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
        let wasPinned = isPinnedToBottom
        let boundsSizeChanged = abs(lastLayoutBoundsSize.width - bounds.width) > 0.5
            || abs(lastLayoutBoundsSize.height - bounds.height) > 0.5
        lastLayoutBoundsSize = bounds.size

        isUpdatingLayout = true
        scrollView.frame = bounds
        scrollView.tile()
        let contentWidth = max(120, scrollView.contentSize.width)
        let widthChanged = abs(lastLayoutContentWidth - contentWidth) > 0.5
        if let col = tableView.tableColumns.first, abs(col.width - contentWidth) > 0.5 {
            col.width = contentWidth
        }
        if widthChanged {
            lastLayoutContentWidth = contentWidth
            cachedHeights.removeAll(keepingCapacity: true)
            if !rows.isEmpty {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    ctx.allowsImplicitAnimation = false
                    tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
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
            .font: emptySubtitleLabel.font ?? NSFont.systemFont(ofSize: typography.emptySubtitleFontSize, weight: .regular),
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

        if widthChanged || boundsSizeChanged {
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
    }

    func updateAppearance(isFloating: Bool) {
        updateJumpButtonAppearance()
        stickyActivityHeaderView.updateAppearance(isFloating: isFloating)
        updateBottomBlurOverlay()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateJumpButtonAppearance()
        stickyActivityHeaderView.updateAppearance()
        updateBottomBlurOverlay()
    }

    private func updateJumpButtonAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            jumpToBottomContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
            jumpToBottomContainer.layer?.borderWidth = 1
            jumpToBottomContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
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
        let widthBucket = Int(width.rounded())
        let isShowingRaw = rawModeRowIDs.contains(item.id)
        if let cached = cachedHeights[item.id],
           cached.width == widthBucket,
           cached.fontSize == typography.baseFontSize,
           cached.isRaw == isShowingRaw,
           cached.row == item {
            return cached.height
        }
        let height: CGFloat
        switch item {
        case let .userMessage(_, text, imagePaths):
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
        case let .markdownTable(_, source, isFinal, indentLevel):
            height = AgentMarkdownTableCellView.requiredHeight(
                source: source,
                isFinal: isFinal,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case let .codeBlock(_, _, code, _, _):
            height = AgentCodeBlockCellView.requiredHeight(code: code, typography: typography)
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
        case let .plan(_, entries, indentLevel):
            height = AgentPlanCellView.requiredHeight(
                entries: entries,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case .handoff:
            height = AgentHandoffCellView.requiredHeight(typography: typography)
        case let .notice(_, text, _, indentLevel):
            height = AgentNoticeCellView.requiredHeight(
                text: text,
                width: width,
                typography: typography,
                indentLevel: indentLevel
            )
        case let .turnStatus(_, status, usage):
            height = AgentNoticeCellView.requiredHeight(text: Self.statusLine(status: status, usage: usage), width: width, typography: typography)
        case let .turnChangesSummary(_, _, summary):
            height = AgentTurnChangesSummaryCellView.requiredHeight(summary: summary, typography: typography)
        }
        cachedHeights[item.id] = (widthBucket, typography.baseFontSize, isShowingRaw, item, height)
        return height
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]

        switch item {
        case let .userMessage(_, text, imagePaths):
            let cell = (tableView.makeView(withIdentifier: AgentUserMessageCellView.reuseID, owner: self) as? AgentUserMessageCellView)
                ?? AgentUserMessageCellView()
            cell.identifier = AgentUserMessageCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onPreviewImage = { [weak self] paths, index in
                guard let self else { return }
                AgentImagePreviewController.shared.present(
                    imagePaths: paths,
                    initialIndex: index,
                    in: self.window,
                    onDismiss: { [weak self] in
                        self?.onReturnFocusToComposer?()
                    }
                )
            }
            cell.configure(text: text, imagePaths: imagePaths, typography: typography)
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

        case let .codeBlock(_, language, code, _, indentLevel):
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

        case let .turnStatus(_, status, usage):
            let cell = (tableView.makeView(withIdentifier: AgentNoticeCellView.reuseID, owner: self) as? AgentNoticeCellView)
                ?? AgentNoticeCellView()
            cell.identifier = AgentNoticeCellView.reuseID
            let isError: Bool
            if case .failed = status { isError = true } else { isError = false }
            let isShimmering: Bool
            if case .running = status { isShimmering = true } else { isShimmering = false }
            cell.configure(
                text: Self.statusLine(status: status, usage: usage),
                isError: isError,
                isShimmering: isShimmering,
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

    private static func statusLine(status: AgentTurnStatus, usage: AgentTokenUsage?) -> String {
        switch status {
        case .running:
            return "Working…"
        case .waitingApproval:
            return "Waiting for user input"
        case let .failed(message):
            return "✕ \(message)"
        case .completed:
            var parts: [String] = []
            if let input = usage?.inputTokens, let output = usage?.outputTokens {
                parts.append("tokens \(input) in / \(output) out")
            }
            if let cost = usage?.costUSD {
                parts.append(String(format: "$%.4f", cost))
            }
            return parts.joined(separator: " · ")
        }
    }
}
