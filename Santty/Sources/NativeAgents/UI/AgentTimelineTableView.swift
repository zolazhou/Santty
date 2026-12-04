import AppKit

@MainActor
private final class FlippedEmptyContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// Virtualized single-column AppKit `NSTableView` timeline with cached row heights,
/// 33ms coalesced streaming updates, and sticky-bottom auto-scroll.
@MainActor
final class AgentTimelineTableView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyContainer = FlippedEmptyContainerView()
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptySubtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "Reconnect", target: nil, action: nil)
    private let jumpToBottomButton = NSButton(title: "↓ Latest", target: nil, action: nil)

    private var rows: [AgentTimelineRow] = []
    private var expandedRowIDs = Set<String>()
    private var cachedHeights: [String: (width: Int, row: AgentTimelineRow, height: CGFloat)] = [:]
    private var lastRenderedTurns: [AgentTurn] = []
    private var isPinnedToBottom = true
    private var coalesceTask: Task<Void, Never>?

    var onFocusRequest: (() -> Void)?
    var onApprovalDecision: ((String, AgentApprovalDecision) -> Void)?
    var onRetryConnection: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        configureTable()
        configureEmptyState()
        configureJumpButton()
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

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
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
        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        retryButton.isHidden = true
        emptyContainer.addSubview(retryButton)

        addSubview(emptyContainer)
    }

    private func configureJumpButton() {
        jumpToBottomButton.isBordered = false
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

    func scrollToBottom(animated: Bool = false) {
        isPinnedToBottom = true
        jumpToBottomButton.isHidden = true
        guard !rows.isEmpty else { return }
        tableView.layoutSubtreeIfNeeded()
        let maxY = max(0, tableView.bounds.height - scrollView.contentView.bounds.height)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: maxY))
            }
        } else {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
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
        let step = clip.bounds.height * fraction
        let maxY = max(0, tableView.bounds.height - clip.bounds.height)
        let targetY = min(max(0, clip.bounds.origin.y + step), maxY)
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
        let newRows = AgentTimelineRow.flatten(turns: lastRenderedTurns, expandedRowIDs: expandedRowIDs)
        rows = newRows
        emptyContainer.isHidden = !newRows.isEmpty

        if oldRows.count == newRows.count,
           oldRows.count > 0,
           zip(oldRows.dropLast(), newRows.dropLast()).allSatisfy({ $0 == $1 }) {
            // Fast path: only the trailing streaming row changed.
            let lastIndex = newRows.count - 1
            cachedHeights.removeValue(forKey: newRows[lastIndex].id)
            let indexSet = IndexSet(integer: lastIndex)
            tableView.reloadData(forRowIndexes: indexSet, columnIndexes: IndexSet(integer: 0))
            tableView.noteHeightOfRows(withIndexesChanged: indexSet)
        } else {
            tableView.reloadData()
        }

        if isPinnedToBottom {
            scrollToBottom(animated: false)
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

    @objc private func scrollBoundsChanged() {
        let clipBounds = scrollView.contentView.bounds
        let docHeight = tableView.bounds.height
        let distanceFromBottom = docHeight - clipBounds.maxY
        isPinnedToBottom = distanceFromBottom <= 28 || docHeight <= clipBounds.height
        jumpToBottomButton.isHidden = isPinnedToBottom || rows.isEmpty
    }

    @objc private func jumpToBottomTapped() {
        onFocusRequest?()
        scrollToBottom(animated: true)
    }

    @objc private func retryTapped() {
        onFocusRequest?()
        onRetryConnection?()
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

        let emptyWidth = min(360, max(180, bounds.width - 40))
        let emptyHeight: CGFloat = 150
        emptyContainer.frame = NSRect(
            x: floor((bounds.width - emptyWidth) / 2),
            y: floor((bounds.height - emptyHeight) / 2),
            width: emptyWidth,
            height: emptyHeight
        )
        emptyIconView.frame = NSRect(x: floor((emptyWidth - 32) / 2), y: 0, width: 32, height: 32)
        emptyTitleLabel.frame = NSRect(x: 0, y: 40, width: emptyWidth, height: 22)
        emptySubtitleLabel.frame = NSRect(x: 0, y: 66, width: emptyWidth, height: 48)
        retryButton.frame = NSRect(x: floor((emptyWidth - 96) / 2), y: 120, width: 96, height: 24)

        jumpToBottomButton.frame = NSRect(x: max(12, bounds.width - 84), y: max(12, bounds.height - 34), width: 70, height: 24)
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
        if let cached = cachedHeights[item.id], cached.width == widthBucket, cached.row == item {
            return cached.height
        }
        let height: CGFloat
        switch item {
        case let .userMessage(_, text):
            height = AgentUserMessageCellView.requiredHeight(text: text, width: width)
        case let .markdownProse(_, source, isFinal):
            height = AgentMarkdownCellView.requiredHeight(source: source, isFinal: isFinal, width: width)
        case let .codeBlock(_, _, code, _):
            height = AgentCodeBlockCellView.requiredHeight(code: code)
        case let .thinking(_, text, _, isExpanded):
            height = AgentThinkingCellView.requiredHeight(text: text, isExpanded: isExpanded, width: width)
        case let .toolCall(_, call, isExpanded):
            height = AgentToolCallCellView.requiredHeight(call: call, isExpanded: isExpanded, width: width)
        case let .approval(_, request, _):
            height = AgentApprovalCellView.requiredHeight(request: request, width: width)
        case let .plan(_, entries):
            height = AgentPlanCellView.requiredHeight(entries: entries, width: width)
        case .handoff:
            height = AgentHandoffCellView.requiredHeight()
        case let .notice(_, text, _):
            height = AgentNoticeCellView.requiredHeight(text: text, width: width)
        case let .turnStatus(_, status, usage):
            height = AgentNoticeCellView.requiredHeight(text: Self.statusLine(status: status, usage: usage), width: width)
        }
        cachedHeights[item.id] = (widthBucket, item, height)
        return height
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]

        switch item {
        case let .userMessage(_, text):
            let cell = (tableView.makeView(withIdentifier: AgentUserMessageCellView.reuseID, owner: self) as? AgentUserMessageCellView)
                ?? AgentUserMessageCellView()
            cell.identifier = AgentUserMessageCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.configure(text: text)
            return cell

        case let .markdownProse(_, source, isFinal):
            let cell = (tableView.makeView(withIdentifier: AgentMarkdownCellView.reuseID, owner: self) as? AgentMarkdownCellView)
                ?? AgentMarkdownCellView()
            cell.identifier = AgentMarkdownCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.configure(source: source, isFinal: isFinal)
            return cell

        case let .codeBlock(_, language, code, _):
            let cell = (tableView.makeView(withIdentifier: AgentCodeBlockCellView.reuseID, owner: self) as? AgentCodeBlockCellView)
                ?? AgentCodeBlockCellView()
            cell.identifier = AgentCodeBlockCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.configure(language: language, code: code)
            return cell

        case let .thinking(id, text, isStreaming, isExpanded):
            let cell = (tableView.makeView(withIdentifier: AgentThinkingCellView.reuseID, owner: self) as? AgentThinkingCellView)
                ?? AgentThinkingCellView()
            cell.identifier = AgentThinkingCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onToggle = { [weak self] in self?.toggleExpanded(rowID: id) }
            cell.configure(text: text, isStreaming: isStreaming, isExpanded: isExpanded)
            return cell

        case let .toolCall(id, call, isExpanded):
            let cell = (tableView.makeView(withIdentifier: AgentToolCallCellView.reuseID, owner: self) as? AgentToolCallCellView)
                ?? AgentToolCallCellView()
            cell.identifier = AgentToolCallCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onToggle = { [weak self] in self?.toggleExpanded(rowID: id) }
            cell.configure(call: call, isExpanded: isExpanded)
            return cell

        case let .approval(_, request, resolution):
            let cell = (tableView.makeView(withIdentifier: AgentApprovalCellView.reuseID, owner: self) as? AgentApprovalCellView)
                ?? AgentApprovalCellView()
            cell.identifier = AgentApprovalCellView.reuseID
            cell.onFocusClick = onFocusRequest
            cell.onDecision = onApprovalDecision
            cell.configure(request: request, resolution: resolution)
            return cell

        case let .plan(_, entries):
            let cell = (tableView.makeView(withIdentifier: AgentPlanCellView.reuseID, owner: self) as? AgentPlanCellView)
                ?? AgentPlanCellView()
            cell.identifier = AgentPlanCellView.reuseID
            cell.configure(entries: entries)
            return cell

        case let .handoff(_, fromProvider, toProvider):
            let cell = (tableView.makeView(withIdentifier: AgentHandoffCellView.reuseID, owner: self) as? AgentHandoffCellView)
                ?? AgentHandoffCellView()
            cell.identifier = AgentHandoffCellView.reuseID
            cell.configure(fromProvider: fromProvider, toProvider: toProvider)
            return cell

        case let .notice(_, text, isError):
            let cell = (tableView.makeView(withIdentifier: AgentNoticeCellView.reuseID, owner: self) as? AgentNoticeCellView)
                ?? AgentNoticeCellView()
            cell.identifier = AgentNoticeCellView.reuseID
            cell.configure(text: text, isError: isError)
            return cell

        case let .turnStatus(_, status, usage):
            let cell = (tableView.makeView(withIdentifier: AgentNoticeCellView.reuseID, owner: self) as? AgentNoticeCellView)
                ?? AgentNoticeCellView()
            cell.identifier = AgentNoticeCellView.reuseID
            let isError: Bool
            if case .failed = status { isError = true } else { isError = false }
            cell.configure(text: Self.statusLine(status: status, usage: usage), isError: isError)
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
