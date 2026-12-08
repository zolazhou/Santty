import AppKit

/// Searchable, 100% keyboard-driven floating key panel for choosing a Model + Reasoning Effort tier.
/// - Type immediately to filter models (supports large model catalogs like Pi / OpenCode).
/// - `↑` / `↓` (or `Ctrl-P` / `Ctrl-N`) selects the model.
/// - `Tab` / `Shift-Tab` (or `←` / `→` when search is empty) cycles reasoning effort.
/// - `Return` commits `(modelID, reasoningEffort)` and restores Composer focus.
/// - `Esc` cancels and restores Composer focus.
@MainActor
final class AgentModelPickerPopoverController: NSObject {
    private var panelController: AgentFloatingPanelController?
    private let pickerView: AgentModelPickerView

    init(
        models: [NativeAgentModelInfo],
        selectedModelID: String?,
        selectedReasoningEffort: String?,
        previousFirstResponder: NSResponder?,
        onCommit: @escaping (String, String?) -> Void,
        onClose: @escaping () -> Void = {}
    ) {
        self.pickerView = AgentModelPickerView(
            models: models,
            selectedModelID: selectedModelID,
            selectedReasoningEffort: selectedReasoningEffort
        )
        super.init()

        let controller = AgentFloatingPanelController(
            contentView: pickerView,
            initialSize: NSSize(width: 360, height: pickerView.preferredHeight),
            previousFirstResponder: previousFirstResponder,
            onKeyDown: { [weak self] event in
                guard let self, self.panelController?.hasActiveMarkedText != true else { return false }
                return self.pickerView.handleKeyDown(event)
            },
            onClose: onClose
        )
        self.panelController = controller

        pickerView.onCommit = { [weak self] modelID, reasoning in
            self?.panelController?.close(restoreFocus: true)
            onCommit(modelID, reasoning)
        }
        pickerView.onCancel = { [weak self] in
            self?.panelController?.close(restoreFocus: true)
        }
        pickerView.onPreferredHeightChange = { [weak self] height in
            self?.panelController?.updateSize(NSSize(width: 360, height: height), keepBottomEdgePinned: true)
        }
    }

    var isShown: Bool { panelController?.isShown == true }

    func show(relativeTo anchorView: NSView) {
        panelController?.show(
            placement: .aboveView(anchorView, alignment: .leading),
            size: NSSize(width: 360, height: pickerView.preferredHeight),
            initialFirstResponder: { [weak pickerView] in pickerView?.searchField }
        )
    }

    func close() {
        panelController?.close(restoreFocus: true)
    }
}

@MainActor
final class AgentModelPickerView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let allModels: [NativeAgentModelInfo]
    private var filteredModels: [NativeAgentModelInfo]
    private let activeModelID: String?
    private let activeReasoningEffort: String?

    private var highlightedIndex: Int = 0
    private var selectedReasoningByModel: [String: String] = [:]

    private let headerLabel = NSTextField(labelWithString: "Model")
    private let searchContainer = FlippedContainerView()
    private let searchIcon = NSImageView()
    let searchField = NSTextField()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "No matching models")
    private let reasoningDivider = NSView()
    private let reasoningTitleLabel = NSTextField(labelWithString: "Reasoning")
    private let reasoningHintLabel = NSTextField(labelWithString: "Tab · ←→")
    private let reasoningStack = NSStackView()
    private var reasoningButtons: [NSButton] = []

    var onCommit: ((String, String?) -> Void)?
    var onCancel: (() -> Void)?
    var onPreferredHeightChange: ((CGFloat) -> Void)?

    override var isFlipped: Bool { true }

    var preferredHeight: CGFloat {
        let visibleRows = min(7, max(1, filteredModels.count))
        let listHeight = CGFloat(visibleRows) * 34 + 6
        let reasoningHeight: CGFloat = currentReasoningOptions.isEmpty ? 0 : 62
        return 76 + listHeight + reasoningHeight + 8
    }

    init(
        models: [NativeAgentModelInfo],
        selectedModelID: String?,
        selectedReasoningEffort: String?
    ) {
        self.allModels = models
        self.filteredModels = models
        self.activeModelID = selectedModelID
        self.activeReasoningEffort = selectedReasoningEffort

        for model in models {
            if model.id == selectedModelID, let selectedReasoningEffort, !selectedReasoningEffort.isEmpty {
                selectedReasoningByModel[model.id] = selectedReasoningEffort
            } else if let def = model.defaultReasoningID {
                selectedReasoningByModel[model.id] = def
            } else if let first = model.reasoningOptions.first?.id {
                selectedReasoningByModel[model.id] = first
            }
        }
        if let selectedModelID, let idx = models.firstIndex(where: { $0.id == selectedModelID }) {
            self.highlightedIndex = idx
        }

        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: 260))
        wantsLayer = true
        configureSubviews()
        rebuildReasoningBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func focusSearchField() {
        window?.makeFirstResponder(searchField)
    }

    private func configureSubviews() {
        headerLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        headerLabel.textColor = ListPaneStyle.secondaryTextColor
        addSubview(headerLabel)

        searchContainer.wantsLayer = true
        searchContainer.layer?.cornerRadius = 8
        addSubview(searchContainer)

        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")
        searchIcon.contentTintColor = ListPaneStyle.tertiaryTextColor
        searchContainer.addSubview(searchIcon)

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        searchField.textColor = ListPaneStyle.primaryTextColor
        searchField.placeholderString = "Search models…"
        searchField.delegate = self
        searchContainer.addSubview(searchField)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("model"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = 34
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(tableClicked)

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView
        addSubview(scrollView)

        emptyLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptyLabel.textColor = ListPaneStyle.tertiaryTextColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = !filteredModels.isEmpty
        addSubview(emptyLabel)

        reasoningDivider.wantsLayer = true
        addSubview(reasoningDivider)

        reasoningTitleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        reasoningTitleLabel.textColor = ListPaneStyle.secondaryTextColor
        addSubview(reasoningTitleLabel)

        reasoningHintLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        reasoningHintLabel.textColor = ListPaneStyle.tertiaryTextColor
        reasoningHintLabel.alignment = .right
        addSubview(reasoningHintLabel)

        reasoningStack.orientation = .horizontal
        reasoningStack.spacing = 6
        reasoningStack.alignment = .centerY
        reasoningStack.distribution = .fillEqually
        addSubview(reasoningStack)

        updateAppearance()
    }

    private var highlightedModel: NativeAgentModelInfo? {
        guard filteredModels.indices.contains(highlightedIndex) else { return nil }
        return filteredModels[highlightedIndex]
    }

    private var currentReasoningOptions: [NativeAgentReasoningOption] {
        highlightedModel?.reasoningOptions ?? []
    }

    private func selectedReasoning(for model: NativeAgentModelInfo) -> String? {
        guard !model.reasoningOptions.isEmpty else { return nil }
        if let saved = selectedReasoningByModel[model.id],
           model.reasoningOptions.contains(where: { $0.id == saved }) {
            return saved
        }
        return model.defaultReasoningID ?? model.reasoningOptions.first?.id
    }

    func applySearchFilter(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            filteredModels = allModels
        } else {
            let terms = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            filteredModels = allModels.filter { model in
                let haystack = [model.displayName, model.id, model.detail ?? ""].joined(separator: " ").lowercased()
                return terms.allSatisfy { CommandPaletteFilter.matches(query: $0, title: haystack) }
            }
        }
        if let activeModelID, let idx = filteredModels.firstIndex(where: { $0.id == activeModelID }) {
            highlightedIndex = idx
        } else {
            highlightedIndex = 0
        }
        emptyLabel.isHidden = !filteredModels.isEmpty
        tableView.reloadData()
        if !filteredModels.isEmpty {
            tableView.scrollRowToVisible(highlightedIndex)
        }
        rebuildReasoningBar()
        onPreferredHeightChange?(preferredHeight)
        needsLayout = true
    }

    func moveHighlight(by delta: Int) {
        guard !filteredModels.isEmpty else { return }
        highlightedIndex = (highlightedIndex + delta + filteredModels.count) % filteredModels.count
        tableView.reloadData()
        tableView.scrollRowToVisible(highlightedIndex)
        rebuildReasoningBar()
        onPreferredHeightChange?(preferredHeight)
        needsLayout = true
    }

    func cycleReasoning(by delta: Int) {
        guard let model = highlightedModel else { return }
        let options = model.reasoningOptions
        guard options.count > 1 else { return }
        let currentID = selectedReasoning(for: model)
        let currentIndex = options.firstIndex(where: { $0.id == currentID }) ?? 0
        let nextIndex = (currentIndex + delta + options.count) % options.count
        selectedReasoningByModel[model.id] = options[nextIndex].id
        tableView.reloadData(forRowIndexes: IndexSet(integer: highlightedIndex), columnIndexes: IndexSet(integer: 0))
        rebuildReasoningBar()
    }

    func commitSelection() {
        guard let model = highlightedModel else { return }
        onCommit?(model.id, selectedReasoning(for: model))
    }

    private func rebuildReasoningBar() {
        for view in reasoningStack.arrangedSubviews {
            reasoningStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        reasoningButtons.removeAll()

        let options = currentReasoningOptions
        let hasReasoning = !options.isEmpty
        reasoningDivider.isHidden = !hasReasoning
        reasoningTitleLabel.isHidden = !hasReasoning
        reasoningHintLabel.isHidden = !hasReasoning
        reasoningStack.isHidden = !hasReasoning

        guard hasReasoning, let model = highlightedModel else { return }
        let chosenID = selectedReasoning(for: model)

        for (idx, option) in options.enumerated() {
            let button = NSButton(title: option.label, target: self, action: #selector(reasoningButtonTapped(_:)))
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            button.font = NSFont.systemFont(ofSize: 11.5, weight: option.id == chosenID ? .semibold : .regular)
            button.tag = idx
            let isSelected = option.id == chosenID
            button.contentTintColor = isSelected ? ListPaneStyle.primaryTextColor : ListPaneStyle.secondaryTextColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                button.layer?.backgroundColor = (isSelected
                    ? AppAppearanceSettings.accentColor.withAlphaComponent(0.32)
                    : NSColor.white.withAlphaComponent(0.06)).cgColor
                button.layer?.borderWidth = 1
                button.layer?.borderColor = (isSelected
                    ? AppAppearanceSettings.accentColor.withAlphaComponent(0.65)
                    : NSColor.white.withAlphaComponent(0.08)).cgColor
            }
            reasoningStack.addArrangedSubview(button)
            reasoningButtons.append(button)
        }
    }

    @objc private func reasoningButtonTapped(_ sender: NSButton) {
        guard let model = highlightedModel, model.reasoningOptions.indices.contains(sender.tag) else { return }
        let option = model.reasoningOptions[sender.tag]
        selectedReasoningByModel[model.id] = option.id
        onCommit?(model.id, option.id)
    }

    @objc private func tableClicked() {
        let clicked = tableView.clickedRow
        guard filteredModels.indices.contains(clicked) else { return }
        highlightedIndex = clicked
        commitSelection()
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 12
        let contentW = max(80, bounds.width - pad * 2)

        headerLabel.frame = NSRect(x: pad, y: 10, width: contentW, height: 16)
        searchContainer.frame = NSRect(x: pad, y: 32, width: contentW, height: 30)
        searchIcon.frame = NSRect(x: 8, y: 8, width: 14, height: 14)
        searchField.frame = NSRect(x: 28, y: 6, width: max(40, contentW - 36), height: 18)

        let reasoningSectionH: CGFloat = reasoningStack.isHidden ? 0 : 62
        let listY: CGFloat = 70
        let listH = max(36, bounds.height - listY - reasoningSectionH - 8)
        scrollView.frame = NSRect(x: pad, y: listY, width: contentW, height: listH)
        tableView.tableColumns.first?.width = scrollView.contentSize.width
        emptyLabel.frame = NSRect(x: pad, y: listY + 10, width: contentW, height: 20)

        if !reasoningStack.isHidden {
            let sectionY = scrollView.frame.maxY + 4
            reasoningDivider.frame = NSRect(x: pad, y: sectionY, width: contentW, height: 1)
            reasoningTitleLabel.frame = NSRect(x: pad, y: sectionY + 8, width: 100, height: 15)
            reasoningHintLabel.frame = NSRect(x: bounds.width - pad - 100, y: sectionY + 8, width: 100, height: 15)
            reasoningStack.frame = NSRect(x: pad, y: sectionY + 28, width: contentW, height: 26)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
        rebuildReasoningBar()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            searchContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            searchContainer.layer?.borderWidth = 1
            searchContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
            reasoningDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
        }
    }

    // MARK: - NSTextFieldDelegate (Keyboard-Driven Navigation)

    func controlTextDidChange(_ obj: Notification) {
        applySearchFilter(searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            moveHighlight(by: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            moveHighlight(by: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertTab(_:)) {
            cycleReasoning(by: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
            cycleReasoning(by: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveLeft(_:)), searchField.stringValue.isEmpty {
            cycleReasoning(by: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveRight(_:)), searchField.stringValue.isEmpty {
            cycleReasoning(by: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitSelection()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        return false
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 53 { // Escape
            onCancel?()
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return
            commitSelection()
            return true
        }
        if event.keyCode == 126 || (mods == .control && ch == "p") { // Up / Ctrl-P
            moveHighlight(by: -1)
            return true
        }
        if event.keyCode == 125 || (mods == .control && ch == "n") { // Down / Ctrl-N
            moveHighlight(by: 1)
            return true
        }
        if event.keyCode == 48 { // Tab / Shift-Tab
            cycleReasoning(by: mods.contains(.shift) ? -1 : 1)
            return true
        }
        if event.keyCode == 123, mods.isEmpty, searchField.stringValue.isEmpty { // Left
            cycleReasoning(by: -1)
            return true
        }
        if event.keyCode == 124, mods.isEmpty, searchField.stringValue.isEmpty { // Right
            cycleReasoning(by: 1)
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .control, ch == "p" {
            moveHighlight(by: -1)
            return true
        }
        if mods == .control, ch == "n" {
            moveHighlight(by: 1)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredModels.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filteredModels.indices.contains(row) else { return nil }
        let model = filteredModels[row]
        let cell = (tableView.makeView(withIdentifier: AgentModelPickerRowCell.reuseID, owner: self) as? AgentModelPickerRowCell)
            ?? AgentModelPickerRowCell()
        cell.identifier = AgentModelPickerRowCell.reuseID
        let reasoningID = selectedReasoning(for: model)
        let reasoningLabel = reasoningID.map { NativeAgentReasoningOption.displayLabel(for: $0) }
        cell.configure(
            name: model.displayName,
            reasoningLabel: reasoningLabel,
            detail: model.detail,
            isActive: model.id == activeModelID,
            isHighlighted: row == highlightedIndex
        )
        return cell
    }
}

@MainActor
private final class AgentModelPickerRowCell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentModelPickerRowCell")

    private let bgView = FlippedContainerView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let rightIndicator = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bgView.wantsLayer = true
        bgView.layer?.cornerRadius = 7
        addSubview(bgView)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        bgView.addSubview(titleLabel)

        rightIndicator.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        rightIndicator.alignment = .right
        bgView.addSubview(rightIndicator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        name: String,
        reasoningLabel: String?,
        detail: String?,
        isActive: Bool,
        isHighlighted: Bool
    ) {
        let attributed = NSMutableAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: isActive ? .semibold : .medium),
            .foregroundColor: ListPaneStyle.primaryTextColor,
        ])
        if let reasoningLabel, !reasoningLabel.isEmpty {
            attributed.append(NSAttributedString(string: "  \(reasoningLabel)", attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: ListPaneStyle.secondaryTextColor,
            ]))
        }
        if let detail, !detail.isEmpty, detail.count <= 24 {
            attributed.append(NSAttributedString(string: "  \(detail)", attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: ListPaneStyle.tertiaryTextColor,
            ]))
        }
        titleLabel.attributedStringValue = attributed
        rightIndicator.stringValue = isActive ? "✓" : ""
        rightIndicator.textColor = ListPaneStyle.primaryTextColor

        effectiveAppearance.performAsCurrentDrawingAppearance {
            bgView.layer?.backgroundColor = (isHighlighted
                ? NSColor.white.withAlphaComponent(0.11)
                : NSColor.clear).cgColor
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        bgView.frame = NSRect(x: 0, y: 2, width: bounds.width, height: max(24, bounds.height - 4))
        rightIndicator.frame = NSRect(x: bgView.bounds.width - 24, y: 6, width: 16, height: 18)
        titleLabel.frame = NSRect(x: 10, y: 6, width: max(20, bgView.bounds.width - 38), height: 18)
    }
}

/// Compact keyboard-driven floating key panel for choosing Permission Mode (`Ask` / `Auto Edit` / `Auto` / `Full Access`).
@MainActor
final class AgentPermissionPickerPopoverController: NSObject {
    private var panelController: AgentFloatingPanelController?
    private let pickerView: AgentPermissionPickerView

    init(
        currentMode: NativeAgentPermissionMode,
        availableModes: [NativeAgentPermissionMode] = NativeAgentPermissionMode.allCases,
        previousFirstResponder: NSResponder?,
        onSelect: @escaping (NativeAgentPermissionMode) -> Void,
        onClose: @escaping () -> Void = {}
    ) {
        self.pickerView = AgentPermissionPickerView(currentMode: currentMode, modes: availableModes)
        super.init()

        let controller = AgentFloatingPanelController(
            contentView: pickerView,
            initialSize: pickerView.preferredSize,
            previousFirstResponder: previousFirstResponder,
            onKeyDown: { [weak pickerView] event in
                pickerView?.handleKeyDown(event) ?? false
            },
            onClose: onClose
        )
        self.panelController = controller

        pickerView.onSelect = { [weak self] mode in
            self?.panelController?.close(restoreFocus: true)
            onSelect(mode)
        }
        pickerView.onCancel = { [weak self] in
            self?.panelController?.close(restoreFocus: true)
        }
    }

    var isShown: Bool { panelController?.isShown == true }

    func show(relativeTo anchorView: NSView) {
        panelController?.show(
            placement: .aboveView(anchorView, alignment: .trailing),
            size: pickerView.preferredSize,
            initialFirstResponder: { [weak pickerView] in pickerView }
        )
    }

    func close() {
        panelController?.close(restoreFocus: true)
    }
}

@MainActor
private final class AgentPermissionPickerView: NSView {
    private let modes: [NativeAgentPermissionMode]
    private let activeMode: NativeAgentPermissionMode
    private var selectedIndex: Int
    private let titleLabel = NSTextField(labelWithString: "Permissions")
    private let hintLabel = NSTextField(labelWithString: "⇧Tab · ↑↓ · ⏎")
    private var rowViews: [AgentPermissionRowView] = []

    var onSelect: ((NativeAgentPermissionMode) -> Void)?
    var onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    var preferredSize: NSSize {
        NSSize(width: 288, height: max(88, 34 + CGFloat(modes.count) * 44 + 10))
    }

    init(currentMode: NativeAgentPermissionMode, modes: [NativeAgentPermissionMode]) {
        let resolvedModes = modes.isEmpty ? NativeAgentPermissionMode.standardWithoutAuto : modes
        self.modes = resolvedModes
        self.activeMode = currentMode
        self.selectedIndex = resolvedModes.firstIndex(of: currentMode) ?? 0
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: 288, height: max(88, 34 + CGFloat(resolvedModes.count) * 44 + 10))))
        wantsLayer = true

        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = ListPaneStyle.secondaryTextColor
        addSubview(titleLabel)

        hintLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        hintLabel.textColor = ListPaneStyle.tertiaryTextColor
        hintLabel.alignment = .right
        addSubview(hintLabel)

        for (idx, mode) in modes.enumerated() {
            let row = AgentPermissionRowView(mode: mode, isActive: mode == activeMode)
            row.onClick = { [weak self] in
                self?.selectedIndex = idx
                self?.confirm()
            }
            addSubview(row)
            rowViews.append(row)
        }
        refreshSelection()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let pad: CGFloat = 10
        titleLabel.frame = NSRect(x: pad + 2, y: 10, width: 110, height: 16)
        hintLabel.frame = NSRect(x: bounds.width - pad - 110, y: 10, width: 110, height: 16)
        var y: CGFloat = 34
        for row in rowViews {
            row.frame = NSRect(x: pad, y: y, width: bounds.width - pad * 2, height: 42)
            y += 44
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handleKeyDown(event) {
            super.keyDown(with: event)
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.keyCode == 53 { onCancel?(); return true }
        if event.keyCode == 36 || event.keyCode == 76 { confirm(); return true }
        if event.keyCode == 126 || (mods == .control && ch == "p") {
            selectedIndex = (selectedIndex - 1 + modes.count) % modes.count
            refreshSelection()
            return true
        }
        if event.keyCode == 125 || (mods == .control && ch == "n") {
            selectedIndex = (selectedIndex + 1) % modes.count
            refreshSelection()
            return true
        }
        if mods.isEmpty, let digit = Int(ch), digit >= 1, digit <= modes.count {
            selectedIndex = digit - 1
            confirm()
            return true
        }
        return false
    }

    private func confirm() {
        guard modes.indices.contains(selectedIndex) else { return }
        onSelect?(modes[selectedIndex])
    }

    private func refreshSelection() {
        for (idx, row) in rowViews.enumerated() {
            row.isHighlightedRow = (idx == selectedIndex)
        }
    }
}

@MainActor
private final class AgentPermissionRowView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let checkLabel = NSTextField(labelWithString: "")
    var onClick: (() -> Void)?
    var isHighlightedRow = false { didSet { updateAppearance() } }

    override var isFlipped: Bool { true }

    init(mode: NativeAgentPermissionMode, isActive: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7

        titleLabel.stringValue = mode.displayName
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = ListPaneStyle.primaryTextColor
        addSubview(titleLabel)

        subtitleLabel.stringValue = Self.subtitle(for: mode)
        subtitleLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = ListPaneStyle.secondaryTextColor
        addSubview(subtitleLabel)

        checkLabel.stringValue = isActive ? "✓" : ""
        checkLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        checkLabel.textColor = ListPaneStyle.primaryTextColor
        checkLabel.alignment = .right
        addSubview(checkLabel)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func subtitle(for mode: NativeAgentPermissionMode) -> String {
        mode.subtitle
    }

    override func layout() {
        super.layout()
        checkLabel.frame = NSRect(x: bounds.width - 24, y: 12, width: 16, height: 18)
        titleLabel.frame = NSRect(x: 10, y: 5, width: max(20, bounds.width - 40), height: 16)
        subtitleLabel.frame = NSRect(x: 10, y: 22, width: max(20, bounds.width - 40), height: 14)
    }

    override func mouseDown(with event: NSEvent) { onClick?() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isHighlightedRow ? NSColor.white.withAlphaComponent(0.11) : .clear).cgColor
        }
    }
}
