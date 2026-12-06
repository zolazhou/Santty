import AppKit

@MainActor
private final class FlippedEmptyContainerView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class NonFocusingTimelineTableView: NSTableView {
    var onBlankClick: (() -> Void)?

    override var acceptsFirstResponder: Bool { false }

    override func mouseDown(with event: NSEvent) {
        onBlankClick?()
        super.mouseDown(with: event)
    }
}

/// Virtualized single-column AppKit `NSTableView` timeline with cached row heights,
/// 33ms coalesced streaming updates, and sticky-bottom auto-scroll.
@MainActor
final class AgentTimelineTableView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let scrollView = NSScrollView()
    private let tableView = NonFocusingTimelineTableView()
    private let emptyContainer = FlippedEmptyContainerView()
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptySubtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "Reconnect", target: nil, action: nil)
    private let jumpToBottomButton = NSButton(title: "↓ Latest", target: nil, action: nil)

    private var rows: [AgentTimelineRow] = []
    private var expandedRowIDs = Set<String>()
    private var collapsedGroupIDs = Set<String>()
    private var cachedHeights: [String: (width: Int, fontSize: CGFloat, row: AgentTimelineRow, height: CGFloat)] = [:]
    private var lastRenderedTurns: [AgentTurn] = []
    private var isPinnedToBottom = true
    private var coalesceTask: Task<Void, Never>?
    private(set) var bottomContentInset: CGFloat = 0
    private(set) var typography: AgentPaneTypography = .default

    var onFocusRequest: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?
    var onApprovalDecision: ((String, AgentApprovalDecision) -> Void)?
    var onRetryConnection: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        configureTable()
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
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        }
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

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        addSubview(scrollView)
    }

    private func configureEmptyState() {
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
        jumpToBottomButton.isBordered = false
        jumpToBottomButton.refusesFirstResponder = true
        jumpToBottomButton.wantsLayer = true
        jumpToBottomButton.layer?.cornerRadius = 12
        jumpToBottomButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        jumpToBottomButton.contentTintColor = ListPaneStyle.primaryTextColor
        jumpToBottomButton.target = self
        jumpToBottomButton.action = #selector(jumpToBottomTapped)
        jumpToBottomButton.isHidden = true
        addSubview(jumpToBottomButton)
        updateJumpButtonAppearance()
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        emptyTitleLabel.font = NSFont.systemFont(ofSize: typography.emptyTitleFontSize, weight: .semibold)
        emptySubtitleLabel.font = NSFont.systemFont(ofSize: typography.emptySubtitleFontSize, weight: .regular)
        jumpToBottomButton.font = NSFont.systemFont(ofSize: typography.jumpButtonFontSize, weight: .medium)
        cachedHeights.removeAll(keepingCapacity: true)
        tableView.reloadData()
        if !rows.isEmpty {
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        }
        if isPinnedToBottom {
            scrollToBottom(animated: false)
        }
        needsLayout = true
    }

    func update(state: AgentThreadState, immediate: Bool = false) {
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

    func setBottomContentInset(_ inset: CGFloat) {
        let clamped = max(0, ceil(inset))
        guard abs(bottomContentInset - clamped) > 0.5 else { return }
        let wasPinned = isPinnedToBottom
        bottomContentInset = clamped
        let edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: clamped, right: 0)
        scrollView.contentInsets = edgeInsets
        scrollView.scrollerInsets = edgeInsets
        needsLayout = true
        if wasPinned, !rows.isEmpty {
            scrollToBottom(animated: false)
        } else {
            scrollBoundsChanged()
        }
    }

    private var maxScrollY: CGFloat {
        max(0, tableView.bounds.height + bottomContentInset - scrollView.contentView.bounds.height)
    }

    func scrollToBottom(animated: Bool = false) {
        isPinnedToBottom = true
        jumpToBottomButton.isHidden = true
        guard !rows.isEmpty else { return }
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
    }

    func scrollToApproval(requestID: String) {
        let targetID = "approval:\(requestID)"
        guard let rowIndex = rows.firstIndex(where: { $0.id == targetID }) else { return }
        tableView.scrollRowToVisible(rowIndex)
    }

    func scrollByPageFraction(_ fraction: CGFloat) {
        let clip = scrollView.contentView
        let visibleHeight = max(40, clip.bounds.height - bottomContentInset)
        let step = visibleHeight * fraction
        let targetY = min(max(0, clip.bounds.origin.y + step), maxScrollY)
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
            expandedRowIDs: expandedRowIDs,
            collapsedGroupIDs: collapsedGroupIDs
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
        }
        if let window, window.isKeyWindow, window.firstResponder === window {
            onReturnFocusToComposer?()
        }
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

    private func toggleGroupExpanded(groupID: String) {
        if collapsedGroupIDs.contains(groupID) {
            collapsedGroupIDs.remove(groupID)
        } else {
            collapsedGroupIDs.insert(groupID)
        }
        cachedHeights.removeValue(forKey: groupID)
        applyFlattenedRows()
    }

    private func toggleToolCallInGroup(groupID: String, callID: String) {
        let rowID = "tool:\(callID)"
        if expandedRowIDs.contains(rowID) {
            expandedRowIDs.remove(rowID)
        } else {
            expandedRowIDs.insert(rowID)
        }
        cachedHeights.removeValue(forKey: groupID)
        applyFlattenedRows()
    }

    @objc private func scrollBoundsChanged() {
        let clipBounds = scrollView.contentView.bounds
        let maxY = maxScrollY
        let distanceFromBottom = maxY - clipBounds.origin.y
        isPinnedToBottom = distanceFromBottom <= 28 || maxY <= 0.5
        jumpToBottomButton.isHidden = isPinnedToBottom || rows.isEmpty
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
        scrollView.frame = bounds
        let contentWidth = max(120, scrollView.contentSize.width)
        if let col = tableView.tableColumns.first, abs(col.width - contentWidth) > 0.5 {
            col.width = contentWidth
            cachedHeights.removeAll(keepingCapacity: true)
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        }

        let visibleHeight = max(120, bounds.height - bottomContentInset)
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
            y: max(12, floor((visibleHeight - emptyHeight) / 2)),
            width: emptyWidth,
            height: emptyHeight
        )
        emptyIconView.frame = NSRect(x: floor((emptyWidth - iconSize) / 2), y: 0, width: iconSize, height: iconSize)
        emptyTitleLabel.frame = NSRect(x: 0, y: iconSize + 8, width: emptyWidth, height: titleH)
        emptySubtitleLabel.frame = NSRect(x: 0, y: emptyTitleLabel.frame.maxY + 4, width: emptyWidth, height: subtitleH)
        retryButton.frame = NSRect(x: floor((emptyWidth - 96) / 2), y: emptySubtitleLabel.frame.maxY + 6, width: 96, height: retryH)

        let jumpW = max(70, ceil(jumpToBottomButton.attributedTitle.size().width) + 24)
        let jumpH = max(24, ceil(24 * typography.chromeScale))
        jumpToBottomButton.layer?.cornerRadius = jumpH / 2
        jumpToBottomButton.frame = NSRect(
            x: max(12, bounds.width - jumpW - 14),
            y: max(12, visibleHeight - jumpH - 10),
            width: jumpW,
            height: jumpH
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateJumpButtonAppearance()
    }

    private func updateJumpButtonAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            jumpToBottomButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
            jumpToBottomButton.layer?.borderWidth = 1
            jumpToBottomButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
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
        if let cached = cachedHeights[item.id],
           cached.width == widthBucket,
           cached.fontSize == typography.baseFontSize,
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
        case let .markdownProse(_, source, isFinal):
            height = AgentMarkdownCellView.requiredHeight(source: source, isFinal: isFinal, width: width, typography: typography)
        case let .markdownTable(_, source, isFinal):
            height = AgentMarkdownTableCellView.requiredHeight(source: source, isFinal: isFinal, width: width, typography: typography)
        case let .codeBlock(_, _, code, _):
            height = AgentCodeBlockCellView.requiredHeight(code: code, typography: typography)
        case let .thinking(_, text, _, isExpanded):
            height = AgentThinkingCellView.requiredHeight(text: text, isExpanded: isExpanded, width: width, typography: typography)
        case let .activityGroup(_, calls, _, _, isExpanded, expandedCallIDs):
            height = AgentActivityGroupCellView.requiredHeight(
                calls: calls,
                isGroupExpanded: isExpanded,
                expandedCallIDs: expandedCallIDs,
                width: width,
                typography: typography
            )
        case let .toolCall(_, call, isExpanded):
            height = AgentToolCallCellView.requiredHeight(call: call, isExpanded: isExpanded, width: width, typography: typography)
        case let .approval(_, request, _):
            height = AgentApprovalCellView.requiredHeight(request: request, width: width, typography: typography)
        case let .plan(_, entries):
            height = AgentPlanCellView.requiredHeight(entries: entries, width: width, typography: typography)
        case .handoff:
            height = AgentHandoffCellView.requiredHeight(typography: typography)
        case let .notice(_, text, _):
            height = AgentNoticeCellView.requiredHeight(text: text, width: width, typography: typography)
        case let .turnStatus(_, status, usage):
            height = AgentNoticeCellView.requiredHeight(text: Self.statusLine(status: status, usage: usage), width: width, typography: typography)
        }
        cachedHeights[item.id] = (widthBucket, typography.baseFontSize, item, height)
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

        case let .markdownProse(_, source, isFinal):
            let cell = (tableView.makeView(withIdentifier: AgentMarkdownCellView.reuseID, owner: self) as? AgentMarkdownCellView)
                ?? AgentMarkdownCellView()
            cell.identifier = AgentMarkdownCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.configure(source: source, isFinal: isFinal, typography: typography)
            return cell

        case let .markdownTable(_, source, isFinal):
            let cell = (tableView.makeView(withIdentifier: AgentMarkdownTableCellView.reuseID, owner: self) as? AgentMarkdownTableCellView)
                ?? AgentMarkdownTableCellView()
            cell.identifier = AgentMarkdownTableCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.configure(source: source, isFinal: isFinal, typography: typography)
            return cell

        case let .codeBlock(_, language, code, _):
            let cell = (tableView.makeView(withIdentifier: AgentCodeBlockCellView.reuseID, owner: self) as? AgentCodeBlockCellView)
                ?? AgentCodeBlockCellView()
            cell.identifier = AgentCodeBlockCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.configure(language: language, code: code, typography: typography)
            return cell

        case let .thinking(id, text, isStreaming, isExpanded):
            let cell = (tableView.makeView(withIdentifier: AgentThinkingCellView.reuseID, owner: self) as? AgentThinkingCellView)
                ?? AgentThinkingCellView()
            cell.identifier = AgentThinkingCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onToggle = { [weak self] in self?.toggleExpanded(rowID: id) }
            cell.configure(text: text, isStreaming: isStreaming, isExpanded: isExpanded, typography: typography)
            return cell

        case let .activityGroup(id, calls, approvedToolCallIDs, isTurnActive, isExpanded, expandedCallIDs):
            let cell = (tableView.makeView(withIdentifier: AgentActivityGroupCellView.reuseID, owner: self) as? AgentActivityGroupCellView)
                ?? AgentActivityGroupCellView()
            cell.identifier = AgentActivityGroupCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.onToggleGroup = { [weak self] in self?.toggleGroupExpanded(groupID: id) }
            cell.onToggleCall = { [weak self] callID in self?.toggleToolCallInGroup(groupID: id, callID: callID) }
            cell.configure(
                groupID: id,
                calls: calls,
                approvedToolCallIDs: approvedToolCallIDs,
                isTurnActive: isTurnActive,
                isGroupExpanded: isExpanded,
                expandedCallIDs: expandedCallIDs,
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
            cell.configure(call: call, isExpanded: isExpanded, typography: typography)
            return cell

        case let .approval(_, request, resolution):
            let cell = (tableView.makeView(withIdentifier: AgentApprovalCellView.reuseID, owner: self) as? AgentApprovalCellView)
                ?? AgentApprovalCellView()
            cell.identifier = AgentApprovalCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onDecision = onApprovalDecision
            cell.configure(request: request, resolution: resolution, typography: typography)
            return cell

        case let .plan(_, entries):
            let cell = (tableView.makeView(withIdentifier: AgentPlanCellView.reuseID, owner: self) as? AgentPlanCellView)
                ?? AgentPlanCellView()
            cell.identifier = AgentPlanCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onReturnFocusToComposer = onReturnFocusToComposer
            cell.configure(entries: entries, typography: typography)
            return cell

        case let .handoff(_, fromProvider, toProvider):
            let cell = (tableView.makeView(withIdentifier: AgentHandoffCellView.reuseID, owner: self) as? AgentHandoffCellView)
                ?? AgentHandoffCellView()
            cell.identifier = AgentHandoffCellView.reuseID
            cell.configure(fromProvider: fromProvider, toProvider: toProvider, typography: typography)
            return cell

        case let .notice(_, text, isError):
            let cell = (tableView.makeView(withIdentifier: AgentNoticeCellView.reuseID, owner: self) as? AgentNoticeCellView)
                ?? AgentNoticeCellView()
            cell.identifier = AgentNoticeCellView.reuseID
            cell.configure(text: text, isError: isError, typography: typography)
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
