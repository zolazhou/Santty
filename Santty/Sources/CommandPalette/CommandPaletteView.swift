import AppKit
import SwiftUI

@MainActor
final class CommandPaletteView: NSView {
    enum PresentationMode: Equatable {
        /// Hosted inside `CommandPalettePanel` with its own behind-window vibrancy and fixed size.
        case window
        /// Rendered independently inside an arbitrary parent `NSView` (e.g. Composer outer card),
        /// filling its host bounds, inheriting host background, and managing its own event monitors.
        case embedded
    }

    private struct StackedPageEntry {
        let page: CommandPalettePage
        var savedQuery: String = ""
        var savedFilterIndex: Int = 0
        var savedSelectedID: String? = nil
    }

    var onDismiss: (() -> Void)?
    var onOutsideClickDismiss: (() -> Void)?
    var onPerformCommand: ((AppCommand) -> Void)?

    let presentationMode: PresentationMode

    private var commands: [AppCommand]
    private var filteredCommands: [AppCommand] = []
    private var selectedIndex: Int?

    private var pageStack: [StackedPageEntry] = []
    private var isStandalonePageSession = false
    private var rootSavedQuery = ""
    private var rootSavedKindSegment = 0
    private var rootSavedSelectedID: String?
    private var pageLoadTask: Task<Void, Never>?
    private var pageLoadGeneration: UInt64 = 0
    private var isEmbeddedSessionActive = false
    nonisolated(unsafe) private var embeddedKeyMonitor: Any?
    nonisolated(unsafe) private var embeddedMouseMonitor: Any?

    private let panelView = NSView()
    private let vibrancyView = AppAppearanceDefaults.makeVibrancyView()
    private let searchContainerView: CommandPaletteSearchContainerView
    private let scrollView = NSScrollView()
    private let viewportFadeMaskLayer = CAGradientLayer()
    private let tableView = CommandPaletteTableView()
    private let tableColumn = NSTableColumn(identifier: .commandPaletteCommand)
    private let searchField = NSTextField()
    private let kindPicker = NSSegmentedControl(
        labels: ["All"] + PaletteItemKind.allCases.map(\.rawValue), trackingMode: .selectOne,
        target: nil, action: nil)

    static let viewportFadeHeight: CGFloat = 24
    static let viewportFadeRange: CGFloat = 24
    static let viewportFadeEdgeAlpha: CGFloat = 0.0
    static let viewportFadeOuterAlpha: CGFloat = 0.28
    static let viewportFadeMidAlpha: CGFloat = 0.65

    private(set) var topFadeOpacity: CGFloat = 0
    private(set) var bottomFadeOpacity: CGFloat = 0

    // Sub-page chrome (breadcrumb header + scope filter + empty state)
    private let subpageHeaderView = NSView()
    private let backButton = NSButton(title: "", target: nil, action: nil)
    private let breadcrumbLabel = NSTextField(labelWithString: "")
    private let pageFilterControl = NSSegmentedControl(labels: [], trackingMode: .selectOne, target: nil, action: nil)
    private let emptyStateLabel = NSTextField(wrappingLabelWithString: "")
    private var breadcrumbLeadingToBackConstraint: NSLayoutConstraint?
    private var breadcrumbLeadingToHeaderConstraint: NSLayoutConstraint?
    private var contentWidthConstraint: NSLayoutConstraint?
    private var contentHeightConstraint: NSLayoutConstraint?

    let preferredContentSize = NSSize(width: 620, height: 560)

    private var searchHeight: CGFloat { presentationMode == .embedded ? 38 : 56 }
    private var searchFieldHeight: CGFloat { presentationMode == .embedded ? 28 : 44 }
    private var searchFontSize: CGFloat { presentationMode == .embedded ? 15 : 22 }
    private var searchHorizontalInset: CGFloat { presentationMode == .embedded ? 14 : 18 }
    private var rowHeight: CGFloat { presentationMode == .embedded ? 40 : 44 }
    private let contentInset: CGFloat = 8

    override var acceptsFirstResponder: Bool {
        true
    }

    var isShowingSubpage: Bool { !pageStack.isEmpty }
    var currentPageID: String? { pageStack.last?.page.id }
    var canPopPage: Bool { isStandalonePageSession ? pageStack.count > 1 : !pageStack.isEmpty }
    var displayedCommandIDs: [String] { filteredCommands.map(\.id) }
    var selectedCommandID: String? {
        guard let selectedIndex, filteredCommands.indices.contains(selectedIndex) else { return nil }
        return filteredCommands[selectedIndex].id
    }
    var isOwningFirstResponder: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === self || responder === searchField { return true }
        if let view = responder as? NSView {
            return view.isDescendant(of: self)
        }
        return false
    }
    var isViewportFadeMaskActive: Bool {
        scrollView.contentView.layer?.mask === viewportFadeMaskLayer
    }
    var viewportFadeMaskColors: [CGColor] {
        (viewportFadeMaskLayer.colors as? [CGColor]) ?? []
    }
    var viewportFadeMaskLocations: [Double] {
        (viewportFadeMaskLayer.locations ?? []).map(\.doubleValue)
    }

    init(
        commands: [AppCommand] = [],
        searchQuery: String = "",
        presentationMode: PresentationMode = .window
    ) {
        self.commands = commands
        self.presentationMode = presentationMode
        self.searchContainerView = CommandPaletteSearchContainerView(usesVibrancy: presentationMode == .window)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        configurePanel()
        configureSearchContainer()
        configureSearchField()
        kindPicker.selectedSegment = 0
        kindPicker.target = self
        kindPicker.action = #selector(changeKind)
        kindPicker.setAccessibilityLabel("Search category")
        kindPicker.translatesAutoresizingMaskIntoConstraints = false
        panelView.addSubview(kindPicker)
        configureSubpageChrome()
        configureTableView()
        configureConstraints()
        searchField.stringValue = searchQuery
        applyFilter()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let embeddedKeyMonitor {
            NSEvent.removeMonitor(embeddedKeyMonitor)
        }
        if let embeddedMouseMonitor {
            NSEvent.removeMonitor(embeddedMouseMonitor)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, presentationMode == .embedded {
            removeEmbeddedMonitors()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if presentationMode == .window {
            window?.makeFirstResponder(searchField)
        } else if window != nil, isEmbeddedSessionActive {
            installEmbeddedMonitorsIfNeeded()
        }
        updateViewportFadeMask()
    }

    override func layout() {
        super.layout()
        tableColumn.width = scrollView.contentSize.width
        updateViewportFadeMask()
    }

    func focusSearchField(moveCaretToEnd: Bool = false) {
        guard let window else { return }
        if window.firstResponder !== searchField.currentEditor() {
            window.makeFirstResponder(searchField)
        }
        if moveCaretToEnd, let editor = searchField.currentEditor() {
            let length = (searchField.stringValue as NSString).length
            editor.selectedRange = NSRange(location: length, length: 0)
        }
    }

    /// Activates local keyboard & outside-click handling for `.embedded` rendering inside a host `NSView`.
    func activateEmbeddedSession() {
        guard presentationMode == .embedded else { return }
        isEmbeddedSessionActive = true
        installEmbeddedMonitorsIfNeeded()
    }

    /// Deactivates embedded monitoring, cancels any in-flight page load, and ends search-field editing.
    func deactivateEmbeddedSession() {
        isEmbeddedSessionActive = false
        removeEmbeddedMonitors()
        cancelPendingPageLoad()
        if isOwningFirstResponder {
            window?.endEditing(for: nil)
        }
    }

    private func installEmbeddedMonitorsIfNeeded() {
        guard presentationMode == .embedded, isEmbeddedSessionActive, window != nil else { return }
        if embeddedKeyMonitor == nil {
            embeddedKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                      self.isEmbeddedSessionActive,
                      !self.isHiddenOrHasHiddenAncestor,
                      let win = self.window,
                      event.window === win,
                      self.isOwningFirstResponder
                else { return event }
                return self.handleKeyDown(event) ? nil : event
            }
        }
        if embeddedMouseMonitor == nil {
            embeddedMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self,
                      self.isEmbeddedSessionActive,
                      !self.isHiddenOrHasHiddenAncestor,
                      let win = self.window,
                      event.window === win
                else { return event }
                let localPoint = self.convert(event.locationInWindow, from: nil)
                if !self.bounds.contains(localPoint) {
                    if let onOutsideClickDismiss = self.onOutsideClickDismiss {
                        onOutsideClickDismiss()
                    } else {
                        self.onDismiss?()
                    }
                }
                return event
            }
        }
    }

    private func removeEmbeddedMonitors() {
        if let embeddedKeyMonitor {
            NSEvent.removeMonitor(embeddedKeyMonitor)
            self.embeddedKeyMonitor = nil
        }
        if let embeddedMouseMonitor {
            NSEvent.removeMonitor(embeddedMouseMonitor)
            self.embeddedMouseMonitor = nil
        }
    }

    func setContentSize(_ size: NSSize) {
        contentWidthConstraint?.constant = size.width
        contentHeightConstraint?.constant = size.height
        needsLayout = true
    }

    func updateCommands(_ commands: [AppCommand], resetSearch: Bool) {
        self.commands = commands
        if resetSearch {
            resetToRoot()
            return
        }
        guard !isShowingSubpage else { return }
        applyFilter(preserveSelection: true)
    }

    func resetToRoot() {
        cancelPendingPageLoad()
        pageStack.removeAll()
        isStandalonePageSession = false
        rootSavedQuery = ""
        rootSavedKindSegment = 0
        rootSavedSelectedID = nil
        searchField.stringValue = ""
        kindPicker.selectedSegment = 0
        updateSearchPlaceholder("Search anything ...")
        updateChromeForCurrentLevel()
        applyFilter(preserveSelection: false)
    }

    func pushPage(_ page: CommandPalettePage, standalone: Bool = false, initialQuery: String = "") {
        cancelPendingPageLoad()
        if standalone {
            pageStack.removeAll()
            isStandalonePageSession = true
        } else if pageStack.isEmpty {
            rootSavedQuery = searchField.stringValue
            rootSavedKindSegment = kindPicker.selectedSegment
            rootSavedSelectedID = selectedCommandID
        } else {
            let lastIdx = pageStack.count - 1
            pageStack[lastIdx].savedQuery = searchField.stringValue
            pageStack[lastIdx].savedFilterIndex = max(0, pageFilterControl.selectedSegment)
            pageStack[lastIdx].savedSelectedID = selectedCommandID
        }

        let initialFilter: Int
        switch page.filterControl {
        case .none:
            initialFilter = 0
        case let .segmented(_, initialIndex):
            initialFilter = initialIndex
        }
        pageStack.append(StackedPageEntry(page: page, savedQuery: initialQuery, savedFilterIndex: initialFilter))
        searchField.stringValue = initialQuery
        updateSearchPlaceholder(page.searchPlaceholder)
        updateChromeForCurrentLevel()
        focusSearchField(moveCaretToEnd: !initialQuery.isEmpty)
        reloadCurrentPage(preserveSelection: false)
    }

    @discardableResult
    func popPage() -> Bool {
        guard canPopPage else { return false }
        cancelPendingPageLoad()
        _ = pageStack.popLast()

        if let current = pageStack.last {
            searchField.stringValue = current.savedQuery
            updateSearchPlaceholder(current.page.searchPlaceholder)
            updateChromeForCurrentLevel()
            if case .segmented = current.page.filterControl,
               current.savedFilterIndex >= 0,
               current.savedFilterIndex < pageFilterControl.segmentCount {
                pageFilterControl.selectedSegment = current.savedFilterIndex
            }
            focusSearchField()
            reloadCurrentPage(preserveSelection: true, preferredSelectedID: current.savedSelectedID)
        } else {
            isStandalonePageSession = false
            searchField.stringValue = rootSavedQuery
            kindPicker.selectedSegment = rootSavedKindSegment
            updateSearchPlaceholder("Search anything ...")
            updateChromeForCurrentLevel()
            focusSearchField()
            applyFilter(preserveSelection: false)
            if let rootSavedSelectedID,
               let idx = filteredCommands.firstIndex(where: { $0.id == rootSavedSelectedID }) {
                selectedIndex = idx
                updateTableSelection()
                scrollRowToVisibleClearingFade(idx)
            }
            updateViewportFadeMask()
        }
        return true
    }

    func cancelPendingPageLoad() {
        pageLoadTask?.cancel()
        pageLoadTask = nil
        pageLoadGeneration &+= 1
    }

    func reloadCurrentPage(preserveSelection: Bool = true, preferredSelectedID: String? = nil) {
        guard let current = pageStack.last?.page else {
            applyFilter(preserveSelection: preserveSelection)
            return
        }
        let targetSelectionID = preferredSelectedID ?? (preserveSelection ? selectedCommandID : nil)
        let query = searchField.stringValue
        let filterIndex = max(0, pageFilterControl.selectedSegment)
        pageLoadTask?.cancel()
        pageLoadGeneration &+= 1
        let generation = pageLoadGeneration

        pageLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let loaded = await current.loadItems(query, filterIndex)
            guard !Task.isCancelled, self.pageLoadGeneration == generation else { return }
            self.filteredCommands = loaded
            self.selectedIndex =
                targetSelectionID.flatMap { id in loaded.firstIndex { $0.id == id && $0.isEnabled } }
                ?? loaded.firstIndex(where: \.isEnabled)
                ?? loaded.indices.first
            self.tableView.reloadData()
            // Settle the clip bounds before scrolling and computing the first fade for these rows.
            self.layoutSubtreeIfNeeded()
            self.updateTableSelection()
            if let idx = self.selectedIndex {
                self.scrollRowToVisibleClearingFade(idx)
            }
            self.updateSubpageEmptyState(for: current, query: query, filterIndex: filterIndex)
            self.updateViewportFadeMask()
        }
    }

    private func updateSearchPlaceholder(_ text: String) {
        searchField.placeholderAttributedString = NSAttributedString(
            string: text,
            attributes: [
                .foregroundColor: CommandPaletteColors.placeholderText,
                .font: NSFont.systemFont(ofSize: searchFontSize, weight: .regular),
            ]
        )
    }

    private func configureSubpageChrome() {
        subpageHeaderView.translatesAutoresizingMaskIntoConstraints = false
        subpageHeaderView.isHidden = true
        panelView.addSubview(subpageHeaderView)

        backButton.isBordered = false
        backButton.wantsLayer = true
        backButton.layer?.cornerRadius = 6
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
        backButton.imageScaling = .scaleProportionallyDown
        backButton.contentTintColor = CommandPaletteColors.primaryText
        backButton.toolTip = "Back (Esc)"
        backButton.target = self
        backButton.action = #selector(backButtonTapped)
        backButton.translatesAutoresizingMaskIntoConstraints = false
        subpageHeaderView.addSubview(backButton)

        breadcrumbLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        breadcrumbLabel.textColor = CommandPaletteColors.primaryText
        breadcrumbLabel.lineBreakMode = .byTruncatingHead
        breadcrumbLabel.translatesAutoresizingMaskIntoConstraints = false
        subpageHeaderView.addSubview(breadcrumbLabel)

        pageFilterControl.target = self
        pageFilterControl.action = #selector(changePageFilter)
        pageFilterControl.translatesAutoresizingMaskIntoConstraints = false
        subpageHeaderView.addSubview(pageFilterControl)

        emptyStateLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyStateLabel.textColor = CommandPaletteColors.secondaryText
        emptyStateLabel.alignment = .center
        emptyStateLabel.isHidden = true
        emptyStateLabel.translatesAutoresizingMaskIntoConstraints = false
        panelView.addSubview(emptyStateLabel)
    }

    private func updateChromeForCurrentLevel() {
        let onSubpage = isShowingSubpage
        kindPicker.isHidden = onSubpage
        subpageHeaderView.isHidden = !onSubpage

        if let entry = pageStack.last {
            let showBack = canPopPage
            backButton.isHidden = !showBack
            breadcrumbLeadingToBackConstraint?.isActive = showBack
            breadcrumbLeadingToHeaderConstraint?.isActive = !showBack

            let titles = pageStack.map(\.page.title)
            breadcrumbLabel.stringValue = titles.joined(separator: "  ›  ")

            switch entry.page.filterControl {
            case .none:
                pageFilterControl.isHidden = true
                pageFilterControl.segmentCount = 0
            case let .segmented(labels, initialIndex):
                pageFilterControl.isHidden = labels.isEmpty
                pageFilterControl.segmentCount = labels.count
                for (idx, label) in labels.enumerated() {
                    pageFilterControl.setLabel(label, forSegment: idx)
                }
                if !labels.isEmpty {
                    let clamped = max(0, min(initialIndex, labels.count - 1))
                    pageFilterControl.selectedSegment = clamped
                }
            }
            emptyStateLabel.isHidden = true
        } else {
            emptyStateLabel.isHidden = true
        }
    }

    private func updateSubpageEmptyState(for page: CommandPalettePage, query: String, filterIndex: Int) {
        let isEmpty = filteredCommands.isEmpty
        emptyStateLabel.isHidden = !isEmpty
        if isEmpty {
            emptyStateLabel.stringValue = page.emptyMessage(query, filterIndex)
        }
    }

    @objc private func backButtonTapped() {
        _ = popPage()
    }

    @objc private func changePageFilter() {
        reloadCurrentPage(preserveSelection: false)
        focusSearchField()
    }

    private func configureSearchField() {
        searchField.cell = CommandPaletteSearchFieldCell(textCell: "")
        searchField.placeholderAttributedString = NSAttributedString(
            string: "Search anything ...",
            attributes: [
                .foregroundColor: CommandPaletteColors.placeholderText,
                .font: NSFont.systemFont(ofSize: searchFontSize, weight: .regular),
            ]
        )
        searchField.font = .systemFont(ofSize: searchFontSize, weight: .regular)
        searchField.textColor = CommandPaletteColors.primaryText
        searchField.focusRingType = .none
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.isEditable = true
        searchField.isSelectable = true
        searchField.drawsBackground = false
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureSearchContainer() {
        searchContainerView.translatesAutoresizingMaskIntoConstraints = false
        panelView.addSubview(searchContainerView)

        searchContainerView.contentView.addSubview(searchField)
    }

    private func configurePanel() {
        panelView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panelView)

        vibrancyView.translatesAutoresizingMaskIntoConstraints = false
        vibrancyView.material = .popover
        vibrancyView.blendingMode = .behindWindow
        vibrancyView.isHidden = presentationMode == .embedded
        panelView.addSubview(vibrancyView)
    }

    private func configureTableView() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(
            top: 0,
            left: 0,
            bottom: 0,
            right: 0
        )
        scrollView.documentView = tableView
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.wantsLayer = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        viewportFadeMaskLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        viewportFadeMaskLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        panelView.addSubview(scrollView, positioned: .below, relativeTo: searchContainerView)

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .clear
        tableView.enclosingScrollView?.drawsBackground = false
        tableView.headerView = nil
        tableView.rowHeight = rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.selectionHighlightStyle = .regular
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.dataSource = self
        tableView.delegate = self
        tableColumn.resizingMask = .autoresizingMask
        tableView.addTableColumn(tableColumn)
        tableView.onPressRow = { [weak self] row in
            self?.performCommand(at: row)
        }
    }

    private func configureConstraints() {
        let breadcrumbToBack = breadcrumbLabel.leadingAnchor.constraint(
            equalTo: backButton.trailingAnchor,
            constant: 6
        )
        let breadcrumbToHeader = breadcrumbLabel.leadingAnchor.constraint(
            equalTo: subpageHeaderView.leadingAnchor
        )
        breadcrumbToHeader.isActive = false
        self.breadcrumbLeadingToBackConstraint = breadcrumbToBack
        self.breadcrumbLeadingToHeaderConstraint = breadcrumbToHeader

        let scrollBottomInset: CGFloat = presentationMode == .embedded ? 4 : contentInset

        var constraints: [NSLayoutConstraint] = [
            panelView.leadingAnchor.constraint(equalTo: leadingAnchor),
            panelView.trailingAnchor.constraint(equalTo: trailingAnchor),
            panelView.topAnchor.constraint(equalTo: topAnchor),
            panelView.bottomAnchor.constraint(equalTo: bottomAnchor),

            vibrancyView.leadingAnchor.constraint(equalTo: panelView.leadingAnchor),
            vibrancyView.trailingAnchor.constraint(equalTo: panelView.trailingAnchor),
            vibrancyView.topAnchor.constraint(equalTo: panelView.topAnchor),
            vibrancyView.bottomAnchor.constraint(equalTo: panelView.bottomAnchor),

            searchContainerView.leadingAnchor.constraint(equalTo: panelView.leadingAnchor),
            searchContainerView.trailingAnchor.constraint(equalTo: panelView.trailingAnchor),
            searchContainerView.topAnchor.constraint(equalTo: kindPicker.bottomAnchor, constant: 6),
            searchContainerView.heightAnchor.constraint(equalToConstant: searchHeight),

            kindPicker.centerXAnchor.constraint(equalTo: panelView.centerXAnchor),
            kindPicker.topAnchor.constraint(equalTo: panelView.topAnchor, constant: presentationMode == .embedded ? 10 : 14),
            kindPicker.heightAnchor.constraint(equalToConstant: 24),

            subpageHeaderView.leadingAnchor.constraint(equalTo: panelView.leadingAnchor, constant: 14),
            subpageHeaderView.trailingAnchor.constraint(equalTo: panelView.trailingAnchor, constant: -14),
            subpageHeaderView.topAnchor.constraint(equalTo: panelView.topAnchor, constant: presentationMode == .embedded ? 10 : 12),
            subpageHeaderView.heightAnchor.constraint(equalToConstant: 26),

            backButton.leadingAnchor.constraint(equalTo: subpageHeaderView.leadingAnchor),
            backButton.centerYAnchor.constraint(equalTo: subpageHeaderView.centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 24),
            backButton.heightAnchor.constraint(equalToConstant: 24),

            breadcrumbToBack,
            breadcrumbLabel.centerYAnchor.constraint(equalTo: subpageHeaderView.centerYAnchor),
            breadcrumbLabel.trailingAnchor.constraint(lessThanOrEqualTo: pageFilterControl.leadingAnchor, constant: -10),

            pageFilterControl.trailingAnchor.constraint(equalTo: subpageHeaderView.trailingAnchor),
            pageFilterControl.centerYAnchor.constraint(equalTo: subpageHeaderView.centerYAnchor),
            pageFilterControl.heightAnchor.constraint(equalToConstant: 24),

            searchField.leadingAnchor.constraint(
                equalTo: searchContainerView.contentView.leadingAnchor,
                constant: searchHorizontalInset
            ),
            searchField.trailingAnchor.constraint(
                equalTo: searchContainerView.contentView.trailingAnchor,
                constant: -searchHorizontalInset
            ),
            searchField.centerYAnchor.constraint(
                equalTo: searchContainerView.contentView.centerYAnchor
            ),
            searchField.heightAnchor.constraint(equalToConstant: searchFieldHeight),

            scrollView.leadingAnchor.constraint(
                equalTo: panelView.leadingAnchor,
                constant: contentInset
            ),
            scrollView.trailingAnchor.constraint(
                equalTo: panelView.trailingAnchor,
                constant: -contentInset
            ),
            scrollView.topAnchor.constraint(
                equalTo: searchContainerView.bottomAnchor,
                constant: presentationMode == .embedded ? 4 : 8
            ),
            scrollView.bottomAnchor.constraint(
                equalTo: panelView.bottomAnchor,
                constant: -scrollBottomInset
            ),

            emptyStateLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyStateLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyStateLabel.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -40),

            tableView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            tableView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
        ]

        if presentationMode == .window {
            let widthConstraint = widthAnchor.constraint(equalToConstant: preferredContentSize.width)
            let heightConstraint = heightAnchor.constraint(equalToConstant: preferredContentSize.height)
            self.contentWidthConstraint = widthConstraint
            self.contentHeightConstraint = heightConstraint
            constraints.append(contentsOf: [widthConstraint, heightConstraint])
        }

        NSLayoutConstraint.activate(constraints)
    }

    @discardableResult
    func handleKeyDown(_ event: NSEvent) -> Bool {
        if (window?.firstResponder as? NSTextView)?.hasMarkedText() == true {
            return false
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if let currentPage = pageStack.last?.page {
            // Tab / Shift-Tab cycles sub-page scope filter.
            if event.keyCode == 48, !pageFilterControl.isHidden, pageFilterControl.segmentCount > 1 {
                let delta = mods.contains(.shift) ? -1 : 1
                let count = pageFilterControl.segmentCount
                pageFilterControl.selectedSegment = (pageFilterControl.selectedSegment + delta + count) % count
                reloadCurrentPage(preserveSelection: false)
                return true
            }
            // Backspace on empty search pops back to parent level (Raycast convention).
            if event.keyCode == 51, mods.isEmpty, searchField.stringValue.isEmpty, canPopPage {
                _ = popPage()
                return true
            }
            // Sub-page specific secondary actions (e.g. ⌘P pin, ⌘⌫ delete).
            let selectedItem = selectedIndex.flatMap {
                filteredCommands.indices.contains($0) ? filteredCommands[$0] : nil
            }
            if let asyncAction = currentPage.keyAction?(event, selectedItem) {
                Task { @MainActor [weak self] in
                    let shouldReload = await asyncAction()
                    if shouldReload {
                        self?.reloadCurrentPage(preserveSelection: true)
                    }
                }
                return true
            }
        }

        switch CommandPaletteKeyAction(event: event) {
        case .confirm:
            performSelectedCommand()
        case .cancel:
            if canPopPage {
                _ = popPage()
            } else {
                onDismiss?()
            }
        case .moveSelection(let direction):
            moveSelection(by: direction)
        case nil:
            return false
        }

        return true
    }

    @objc private func changeKind() { applyFilter() }

    private func applyFilter(preserveSelection: Bool = false) {
        let previousID =
            preserveSelection
            ? selectedIndex.flatMap {
                filteredCommands.indices.contains($0) ? filteredCommands[$0].id : nil
            } : nil
        let kind =
            kindPicker.selectedSegment > 0
            ? PaletteItemKind.allCases[kindPicker.selectedSegment - 1] : nil
        filteredCommands = CommandPaletteFilter.results(
            commands, query: searchField.stringValue, kind: kind)
        selectedIndex =
            previousID.flatMap { id in filteredCommands.firstIndex { $0.id == id } }
            ?? filteredCommands.indices.first
        tableView.reloadData()
        updateTableSelection()
        updateViewportFadeMask()
    }

    private func moveSelection(by direction: Int) {
        let enabledIndices = filteredCommands.indices.filter { filteredCommands[$0].isEnabled }
        guard !enabledIndices.isEmpty else {
            selectedIndex = nil
            updateTableSelection()
            return
        }

        guard let selectedIndex,
            let currentEnabledPosition = enabledIndices.firstIndex(of: selectedIndex)
        else {
            self.selectedIndex = enabledIndices.first
            updateTableSelection()
            return
        }

        let nextPosition =
            (currentEnabledPosition + direction + enabledIndices.count) % enabledIndices.count
        self.selectedIndex = enabledIndices[nextPosition]
        updateTableSelection()
        scrollRowToVisibleClearingFade(enabledIndices[nextPosition])
    }

    private func scrollRowToVisibleClearingFade(_ row: Int) {
        let rowCount = tableView.numberOfRows
        guard row >= 0, row < rowCount else { return }
        let rowRect = tableView.rect(ofRow: row)
        let clipHeight = scrollView.contentView.bounds.height
        guard clipHeight > rowRect.height else {
            tableView.scrollRowToVisible(row)
            updateViewportFadeMask()
            return
        }
        let maxMargin = max(0, min(Self.viewportFadeHeight, (clipHeight - rowRect.height) * 0.5))
        let minY = row > 0 ? rowRect.minY - maxMargin : 0
        let maxY = row < rowCount - 1 ? rowRect.maxY + maxMargin : tableView.bounds.maxY
        let expandedRect = NSRect(
            x: rowRect.origin.x,
            y: minY,
            width: rowRect.width,
            height: max(rowRect.height, maxY - minY)
        ).intersection(tableView.bounds)
        if !expandedRect.isNull, !expandedRect.isEmpty {
            tableView.scrollToVisible(expandedRect)
        } else {
            tableView.scrollRowToVisible(row)
        }
        updateViewportFadeMask()
    }

    @objc private func scrollBoundsChanged() {
        updateViewportFadeMask()
    }

    private func updateViewportFadeMask() {
        let clipView = scrollView.contentView
        let clipBounds = clipView.bounds
        let rowCount = tableView.numberOfRows
        guard clipBounds.height > 1,
              !filteredCommands.isEmpty,
              rowCount > 0 else {
            topFadeOpacity = 0
            bottomFadeOpacity = 0
            if clipView.layer?.mask != nil {
                clipView.layer?.mask = nil
            }
            return
        }

        let firstRowMinY = tableView.rect(ofRow: 0).minY
        let lastRowMaxY = tableView.rect(ofRow: rowCount - 1).maxY

        let topOverlap = max(0, clipBounds.minY - firstRowMinY)
        let bottomOverlap = max(0, lastRowMaxY - clipBounds.maxY)

        let topProgress = min(1, topOverlap / Self.viewportFadeRange)
        let bottomProgress = min(1, bottomOverlap / Self.viewportFadeRange)
        let nextTopOpacity = topProgress * topProgress * (3 - 2 * topProgress)
        let nextBottomOpacity = bottomProgress * bottomProgress * (3 - 2 * bottomProgress)

        guard nextTopOpacity > 0.001 || nextBottomOpacity > 0.001 else {
            topFadeOpacity = 0
            bottomFadeOpacity = 0
            if clipView.layer?.mask != nil {
                clipView.layer?.mask = nil
            }
            return
        }

        topFadeOpacity = nextTopOpacity
        bottomFadeOpacity = nextBottomOpacity

        let totalH = clipBounds.height
        let fadeH = min(Self.viewportFadeHeight, totalH * 0.45)

        let topOuterLoc = max(0, min(1, (fadeH * 0.35) / totalH))
        let topMidLoc = max(topOuterLoc, min(1, (fadeH * 0.70) / totalH))
        let topEndLoc = max(topMidLoc, min(1, fadeH / totalH))

        let bottomStartLoc = max(topEndLoc, min(1, (totalH - fadeH) / totalH))
        let bottomMidLoc = max(bottomStartLoc, min(1, (totalH - fadeH * 0.70) / totalH))
        let bottomOuterLoc = max(bottomMidLoc, min(1, (totalH - fadeH * 0.35) / totalH))

        func maskedColor(opacity: CGFloat, targetResidualAlpha: CGFloat) -> CGColor {
            let alpha = 1.0 - opacity * (1.0 - targetResidualAlpha)
            return NSColor.black.withAlphaComponent(alpha).cgColor
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        viewportFadeMaskLayer.frame = clipBounds
        viewportFadeMaskLayer.locations = [
            NSNumber(value: 0.0),
            NSNumber(value: Double(topOuterLoc)),
            NSNumber(value: Double(topMidLoc)),
            NSNumber(value: Double(topEndLoc)),
            NSNumber(value: Double(bottomStartLoc)),
            NSNumber(value: Double(bottomMidLoc)),
            NSNumber(value: Double(bottomOuterLoc)),
            NSNumber(value: 1.0),
        ]
        viewportFadeMaskLayer.colors = [
            maskedColor(opacity: nextTopOpacity, targetResidualAlpha: Self.viewportFadeEdgeAlpha),
            maskedColor(opacity: nextTopOpacity, targetResidualAlpha: Self.viewportFadeOuterAlpha),
            maskedColor(opacity: nextTopOpacity, targetResidualAlpha: Self.viewportFadeMidAlpha),
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            maskedColor(opacity: nextBottomOpacity, targetResidualAlpha: Self.viewportFadeMidAlpha),
            maskedColor(opacity: nextBottomOpacity, targetResidualAlpha: Self.viewportFadeOuterAlpha),
            maskedColor(opacity: nextBottomOpacity, targetResidualAlpha: Self.viewportFadeEdgeAlpha),
        ]
        if clipView.layer?.mask !== viewportFadeMaskLayer {
            clipView.layer?.mask = viewportFadeMaskLayer
        }
        CATransaction.commit()
    }

    private func updateTableSelection() {
        guard let selectedIndex else {
            tableView.deselectAll(nil)
            return
        }

        tableView.selectRowIndexes(IndexSet(integer: selectedIndex), byExtendingSelection: false)
    }

    private func performSelectedCommand() {
        guard let selectedIndex else {
            return
        }

        performCommand(at: selectedIndex)
    }

    private func performCommand(at row: Int) {
        guard filteredCommands.indices.contains(row) else {
            return
        }

        performCommand(filteredCommands[row])
    }

    private func performCommand(_ command: AppCommand) {
        guard command.isEnabled else {
            NSSound.beep()
            return
        }

        if let makeSubpage = command.opensSubpage {
            pushPage(makeSubpage(), standalone: false)
            return
        }

        onPerformCommand?(command)
    }

}

extension CommandPaletteView: NSTextFieldDelegate {
    func control(
        _ control: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector
    )
        -> Bool
    {
        guard control === searchField,
              commandSelector == #selector(NSResponder.insertTab(_:))
                || commandSelector == #selector(NSResponder.insertBacktab(_:))
        else { return false }
        let delta = commandSelector == #selector(NSResponder.insertBacktab(_:)) ? -1 : 1
        if isShowingSubpage {
            if !pageFilterControl.isHidden, pageFilterControl.segmentCount > 1 {
                let count = pageFilterControl.segmentCount
                pageFilterControl.selectedSegment = (pageFilterControl.selectedSegment + delta + count) % count
                reloadCurrentPage(preserveSelection: false)
            }
            return true
        }
        let count = kindPicker.segmentCount
        kindPicker.selectedSegment = (kindPicker.selectedSegment + delta + count) % count
        applyFilter()
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as AnyObject? === searchField else {
            return
        }

        if isShowingSubpage {
            reloadCurrentPage(preserveSelection: false)
        } else {
            applyFilter()
        }
    }
}

extension CommandPaletteView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        guard tableView === self.tableView else {
            return 0
        }

        return filteredCommands.count
    }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard tableView === self.tableView,
            tableColumn?.identifier == .commandPaletteCommand,
            filteredCommands.indices.contains(row)
        else {
            return nil
        }

        let cellView =
            tableView.makeView(
                withIdentifier: .commandPaletteCommandCell,
                owner: self
            ) as? CommandPaletteCellView
            ?? CommandPaletteCellView()
        cellView.identifier = .commandPaletteCommandCell
        cellView.command = filteredCommands[row]
        return cellView
    }

    func tableView(
        _ tableView: NSTableView,
        rowViewForRow row: Int
    ) -> NSTableRowView? {
        guard tableView === self.tableView,
            filteredCommands.indices.contains(row)
        else {
            return nil
        }

        return CommandPaletteRowView()
    }

    func tableView(
        _ tableView: NSTableView,
        shouldSelectRow row: Int
    ) -> Bool {
        guard tableView === self.tableView,
            filteredCommands.indices.contains(row)
        else {
            return false
        }

        return filteredCommands[row].isEnabled
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard notification.object as AnyObject? === tableView else {
            return
        }

        let selectedRow = tableView.selectedRow
        selectedIndex = selectedRow >= 0 ? selectedRow : nil
    }
}

private enum CommandPaletteColors {
    static let rowSelected = NSColor.white.withAlphaComponent(0.18)
    static let rowSelectedBorder = NSColor.white.withAlphaComponent(0.12)
    static let iconBackground = NSColor(calibratedRed: 0.13, green: 0.18, blue: 0.18, alpha: 1)
    static let iconBorder = NSColor.white.withAlphaComponent(0.12)
    static let primaryText = NSColor.white.withAlphaComponent(0.94)
    static let secondaryText = NSColor.white.withAlphaComponent(0.56)
    static let placeholderText = NSColor.white.withAlphaComponent(0.42)
    static let skillIconTint = NSColor(srgbRed: 0.80, green: 0.66, blue: 1.0, alpha: 0.96)
    static let skillIconBackground = NSColor(srgbRed: 0.52, green: 0.34, blue: 0.94, alpha: 0.22)
    static let skillIconBorder = NSColor(srgbRed: 0.76, green: 0.60, blue: 1.0, alpha: 0.36)
    static let skillBadgeText = NSColor(srgbRed: 0.85, green: 0.74, blue: 1.0, alpha: 0.96)
    static let skillBadgeBackground = NSColor(srgbRed: 0.54, green: 0.36, blue: 0.96, alpha: 0.20)
    static let skillBadgeBorder = NSColor(srgbRed: 0.76, green: 0.60, blue: 1.0, alpha: 0.38)
    static let fileIconTint = NSColor(srgbRed: 0.68, green: 0.84, blue: 1.0, alpha: 0.94)
    static let fileIconBackground = NSColor(srgbRed: 0.30, green: 0.54, blue: 0.92, alpha: 0.18)
    static let fileIconBorder = NSColor(srgbRed: 0.58, green: 0.78, blue: 1.0, alpha: 0.30)
    static let fileBadgeText = NSColor(srgbRed: 0.76, green: 0.88, blue: 1.0, alpha: 0.92)
    static let fileBadgeBackground = NSColor(srgbRed: 0.30, green: 0.54, blue: 0.92, alpha: 0.16)
    static let fileBadgeBorder = NSColor(srgbRed: 0.58, green: 0.78, blue: 1.0, alpha: 0.30)
    static let folderIconTint = NSColor(srgbRed: 0.98, green: 0.80, blue: 0.44, alpha: 0.96)
    static let folderIconBackground = NSColor(srgbRed: 0.92, green: 0.64, blue: 0.20, alpha: 0.18)
    static let folderIconBorder = NSColor(srgbRed: 0.98, green: 0.78, blue: 0.40, alpha: 0.34)
    static let folderBadgeText = NSColor(srgbRed: 0.98, green: 0.84, blue: 0.54, alpha: 0.95)
    static let folderBadgeBackground = NSColor(srgbRed: 0.92, green: 0.64, blue: 0.20, alpha: 0.16)
    static let folderBadgeBorder = NSColor(srgbRed: 0.98, green: 0.78, blue: 0.40, alpha: 0.32)
}

enum CommandPaletteKeyAction: Equatable {
    case cancel
    case confirm
    case moveSelection(Int)

    init?(event: NSEvent) {
        switch event.keyCode {
        case 36:
            self = .confirm
            return
        case 53:
            self = .cancel
            return
        case 125:
            self = .moveSelection(1)
            return
        case 126:
            self = .moveSelection(-1)
            return
        default:
            break
        }

        let modifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifierFlags.contains(.control),
            modifierFlags.intersection([.command, .option]).isEmpty
        else {
            return nil
        }

        switch event.keyCode {
        case 45:
            self = .moveSelection(1)
        case 35:
            self = .moveSelection(-1)
        default:
            return nil
        }
    }
}

extension NSUserInterfaceItemIdentifier {
    fileprivate static let commandPaletteCommand = NSUserInterfaceItemIdentifier("command")
    fileprivate static let commandPaletteCommandCell = NSUserInterfaceItemIdentifier(
        "commandPaletteCommandCell")
}

@MainActor
private final class CommandPaletteSearchContainerView: NSView {
    let contentView = NSView()
    private let usesVibrancy: Bool

    init(usesVibrancy: Bool = true) {
        self.usesVibrancy = usesVibrancy
        super.init(frame: .zero)
        configureEffectView()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private func configureEffectView() {
        contentView.translatesAutoresizingMaskIntoConstraints = false

        if usesVibrancy {
            let vibrancyView = NSVisualEffectView()
            vibrancyView.translatesAutoresizingMaskIntoConstraints = false
            vibrancyView.material = .popover
            vibrancyView.blendingMode = .behindWindow
            vibrancyView.state = .active

            addSubview(vibrancyView)
            pin(vibrancyView, to: self)
        }

        addSubview(contentView)
        pin(contentView, to: self)
    }

    private func pin(_ childView: NSView, to parentView: NSView) {
        NSLayoutConstraint.activate([
            childView.leadingAnchor.constraint(equalTo: parentView.leadingAnchor),
            childView.trailingAnchor.constraint(equalTo: parentView.trailingAnchor),
            childView.topAnchor.constraint(equalTo: parentView.topAnchor),
            childView.bottomAnchor.constraint(equalTo: parentView.bottomAnchor),
        ])
    }
}

private final class CommandPaletteSearchFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        centeredTextRect(forBounds: rect)
    }

    override func edit(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        event: NSEvent?
    ) {
        super.edit(
            withFrame: centeredTextRect(forBounds: rect),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            event: event
        )
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        super.select(
            withFrame: centeredTextRect(forBounds: rect),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            start: selStart,
            length: selLength
        )
    }

    private func centeredTextRect(forBounds rect: NSRect) -> NSRect {
        var textRect = super.drawingRect(forBounds: rect)
        let textHeight = cellSize(forBounds: rect).height
        textRect.origin.y = rect.origin.y + max(0, (rect.height - textHeight) / 2)
        textRect.size.height = min(textHeight, rect.height)
        return textRect
    }
}

@MainActor
private final class CommandPaletteTableView: NSTableView {
    var onPressRow: ((Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: point)
        guard clickedRow >= 0 else {
            super.mouseDown(with: event)
            return
        }

        selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
        onPressRow?(clickedRow)
    }
}

@MainActor
private final class CommandPaletteRowView: NSTableRowView {
    override var isSelected: Bool {
        didSet {
            needsDisplay = true
        }
    }

    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else {
            return
        }

        let selectionRect = bounds.insetBy(dx: 0, dy: 2)
        let path = NSBezierPath(roundedRect: selectionRect, xRadius: 12, yRadius: 12)
        CommandPaletteColors.rowSelected.setFill()
        path.fill()
        CommandPaletteColors.rowSelectedBorder.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

@MainActor
private final class CommandPaletteCellView: NSTableCellView {
    var command: AppCommand? {
        didSet {
            updateContent()
        }
    }

    private let titleLabel = NSTextField(labelWithString: "")
    private let categoryLabel = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let badgeContainerView = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let iconContainerView = NSView()
    private let iconView = NSImageView()
    private var shortcutWidthConstraint: NSLayoutConstraint?
    private var titleTrailingToShortcutConstraint: NSLayoutConstraint?
    private var titleTrailingToBadgeConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        iconContainerView.translatesAutoresizingMaskIntoConstraints = false
        iconContainerView.wantsLayer = true
        iconContainerView.layer?.cornerRadius = 8
        iconContainerView.layer?.borderWidth = 1
        addSubview(iconContainerView)

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        iconView.contentTintColor = CommandPaletteColors.primaryText
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconContainerView.addSubview(iconView)

        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.backgroundColor = .clear
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        categoryLabel.font = .systemFont(ofSize: 12, weight: .regular)
        categoryLabel.lineBreakMode = .byTruncatingTail
        categoryLabel.backgroundColor = .clear
        categoryLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(categoryLabel)

        shortcutLabel.font = .systemFont(ofSize: 13, weight: .medium)
        shortcutLabel.alignment = .right
        shortcutLabel.lineBreakMode = .byTruncatingTail
        shortcutLabel.backgroundColor = .clear
        shortcutLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(shortcutLabel)

        badgeContainerView.translatesAutoresizingMaskIntoConstraints = false
        badgeContainerView.wantsLayer = true
        badgeContainerView.layer?.cornerRadius = 10
        badgeContainerView.layer?.borderWidth = 1
        badgeContainerView.isHidden = true
        addSubview(badgeContainerView)

        badgeLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        badgeLabel.alignment = .center
        badgeLabel.lineBreakMode = .byClipping
        badgeLabel.backgroundColor = .clear
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeContainerView.addSubview(badgeLabel)

        configureConstraints()
        applyLayerColors()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    private func badgePalette(for style: AppCommandBadgeStyle?) -> (
        iconTint: NSColor,
        iconBackground: NSColor,
        iconBorder: NSColor,
        badgeText: NSColor,
        badgeBackground: NSColor,
        badgeBorder: NSColor
    ) {
        switch style {
        case .skill:
            return (
                CommandPaletteColors.skillIconTint,
                CommandPaletteColors.skillIconBackground,
                CommandPaletteColors.skillIconBorder,
                CommandPaletteColors.skillBadgeText,
                CommandPaletteColors.skillBadgeBackground,
                CommandPaletteColors.skillBadgeBorder
            )
        case .file:
            return (
                CommandPaletteColors.fileIconTint,
                CommandPaletteColors.fileIconBackground,
                CommandPaletteColors.fileIconBorder,
                CommandPaletteColors.fileBadgeText,
                CommandPaletteColors.fileBadgeBackground,
                CommandPaletteColors.fileBadgeBorder
            )
        case .folder:
            return (
                CommandPaletteColors.folderIconTint,
                CommandPaletteColors.folderIconBackground,
                CommandPaletteColors.folderIconBorder,
                CommandPaletteColors.folderBadgeText,
                CommandPaletteColors.folderBadgeBackground,
                CommandPaletteColors.folderBadgeBorder
            )
        case nil:
            return (
                CommandPaletteColors.primaryText,
                CommandPaletteColors.iconBackground,
                CommandPaletteColors.iconBorder,
                CommandPaletteColors.secondaryText,
                CommandPaletteColors.iconBackground,
                CommandPaletteColors.iconBorder
            )
        }
    }

    private func applyLayerColors() {
        let palette = badgePalette(for: command?.badge?.style)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            iconContainerView.layer?.backgroundColor = palette.iconBackground.cgColor
            iconContainerView.layer?.borderColor = palette.iconBorder.cgColor
            badgeContainerView.layer?.backgroundColor = palette.badgeBackground.cgColor
            badgeContainerView.layer?.borderColor = palette.badgeBorder.cgColor
        }
    }

    private func updateContent() {
        let palette = badgePalette(for: command?.badge?.style)
        let isPathItem = command?.badge?.style == .file || command?.badge?.style == .folder
        titleLabel.stringValue = command?.title ?? ""
        categoryLabel.lineBreakMode = isPathItem ? .byTruncatingMiddle : .byTruncatingTail
        categoryLabel.stringValue = command?.subtitle ?? command.map(Self.categoryTitle(for:)) ?? ""

        if let badge = command?.badge {
            shortcutLabel.isHidden = true
            badgeContainerView.isHidden = false
            badgeLabel.stringValue = badge.text
            badgeLabel.textColor = palette.badgeText
            titleTrailingToShortcutConstraint?.isActive = false
            titleTrailingToBadgeConstraint?.isActive = true
        } else {
            badgeContainerView.isHidden = true
            shortcutLabel.isHidden = false
            if let shortcut = command?.shortcut {
                shortcutLabel.stringValue = shortcut
            } else if command?.opensSubpage != nil {
                shortcutLabel.stringValue = "Open ›"
            } else {
                shortcutLabel.stringValue =
                    (command?.isCurrent == true ? "Current · " : "") + Self.kindTitle(for: command)
            }
            shortcutWidthConstraint?.constant = command?.shortcut == nil ? 138 : 176
            titleTrailingToBadgeConstraint?.isActive = false
            titleTrailingToShortcutConstraint?.isActive = true
        }

        iconView.image =
            command.map(Self.icon(for:))
            ?? NSImage(systemSymbolName: "command", accessibilityDescription: nil)
        iconView.contentTintColor = iconView.image?.isTemplate == true ? palette.iconTint : nil
        alphaValue = command?.isEnabled == false ? 0.45 : 1
        titleLabel.textColor = CommandPaletteColors.primaryText
        categoryLabel.textColor = CommandPaletteColors.secondaryText
        shortcutLabel.textColor = CommandPaletteColors.secondaryText
        applyLayerColors()
    }

    private static func categoryTitle(for command: AppCommand) -> String {
        switch command.id.split(separator: ".").first {
        case "pane":
            return "Pane Management"
        case "tab":
            return "Tabs"
        case "window":
            return "Window Management"
        default:
            return "Command"
        }
    }

    private static func kindTitle(for command: AppCommand?) -> String {
        guard command != nil else {
            return ""
        }

        return command?.kind.rawValue ?? ""
    }

    private static func icon(for command: AppCommand) -> NSImage? {
        if let image = command.brandIcon?.image() { return image }
        if let symbol = command.symbol {
            return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        let symbolName: String
        switch command.id.split(separator: ".").first {
        case "pane":
            symbolName = "rectangle.split.2x1"
        case "tab":
            symbolName = "rectangle.on.rectangle"
        case "window":
            symbolName = "macwindow"
        default:
            symbolName = "command"
        }

        return NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
    }

    private func configureConstraints() {
        let shortcutWidthConstraint = shortcutLabel.widthAnchor.constraint(equalToConstant: 138)
        self.shortcutWidthConstraint = shortcutWidthConstraint

        let titleTrailingToShortcut = titleLabel.trailingAnchor.constraint(
            equalTo: shortcutLabel.leadingAnchor,
            constant: -16
        )
        let titleTrailingToBadge = titleLabel.trailingAnchor.constraint(
            equalTo: badgeContainerView.leadingAnchor,
            constant: -16
        )
        titleTrailingToBadge.isActive = false
        self.titleTrailingToShortcutConstraint = titleTrailingToShortcut
        self.titleTrailingToBadgeConstraint = titleTrailingToBadge

        NSLayoutConstraint.activate([
            iconContainerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            iconContainerView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconContainerView.widthAnchor.constraint(equalToConstant: 28),
            iconContainerView.heightAnchor.constraint(equalToConstant: 28),

            iconView.centerXAnchor.constraint(equalTo: iconContainerView.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconContainerView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),

            shortcutLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28),
            shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcutLabel.heightAnchor.constraint(equalToConstant: 24),
            shortcutWidthConstraint,

            badgeContainerView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28),
            badgeContainerView.centerYAnchor.constraint(equalTo: centerYAnchor),
            badgeContainerView.heightAnchor.constraint(equalToConstant: 20),

            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainerView.leadingAnchor, constant: 8),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainerView.trailingAnchor, constant: -8),
            badgeLabel.centerYAnchor.constraint(equalTo: badgeContainerView.centerYAnchor),

            titleLabel.leadingAnchor.constraint(
                equalTo: iconContainerView.trailingAnchor,
                constant: 12
            ),
            titleTrailingToShortcut,
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            titleLabel.heightAnchor.constraint(equalToConstant: 18),

            categoryLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            categoryLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            categoryLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor),
            categoryLabel.heightAnchor.constraint(equalToConstant: 14),
        ])
    }
}

#Preview("Command Palette") {
    CommandPaletteViewPreview()
        .frame(width: 860, height: 680)
}

@MainActor
private struct CommandPaletteViewPreview: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSView {
        let view = CommandPaletteView(
            commands: Self.commands,
            searchQuery: "split"
        )
        view.translatesAutoresizingMaskIntoConstraints = false

        let containerView = CommandPalettePreviewContainerView()
        containerView.addSubview(view)

        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            view.centerYAnchor.constraint(equalTo: containerView.centerYAnchor),
        ])

        return containerView
    }

    func updateNSView(_: NSView, context _: Context) {}

    private static let commands: [AppCommand] = [
        AppCommand(
            id: "pane.splitHorizontal",
            title: "Split Horizontally",
            shortcut: "⇧⌘\\",
            isEnabled: true
        ) {},
        AppCommand(
            id: "pane.splitVertical",
            title: "Split Vertically",
            shortcut: "⇧⌘-",
            isEnabled: true
        ) {},
        AppCommand(
            id: "pane.equalizeSplits",
            title: "Equalize Splits",
            shortcut: "⇧⌘=",
            isEnabled: false
        ) {},
        AppCommand(
            id: "pane.focusNext",
            title: "Focus Next Pane",
            shortcut: "⌘]",
            isEnabled: true
        ) {},
        AppCommand(
            id: "tab.new",
            title: "New Tab",
            shortcut: "⌘T",
            isEnabled: true
        ) {},
        AppCommand(
            id: "window.close",
            title: "Close Window",
            shortcut: "⌘W",
            isEnabled: true
        ) {},
    ]
}

@MainActor
private final class CommandPalettePreviewContainerView: NSView {
    override var isFlipped: Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.10, green: 0.15, blue: 0.28, alpha: 1),
            NSColor(calibratedRed: 0.52, green: 0.17, blue: 0.34, alpha: 1),
            NSColor(calibratedRed: 0.10, green: 0.34, blue: 0.30, alpha: 1),
        ])
        gradient?.draw(in: bounds, angle: 32)
    }
}
