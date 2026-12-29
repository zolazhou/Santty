import AppKit

/// Searchable, 100% keyboard-driven floating key panel merging Agent + Model + Thinking Level selection.
/// - Left rail shows available Agents (collapses automatically while searching globally across all cached agents).
/// - Middle column filters models (`Search models…`) with `⌘1`–`⌘9` quick-commit badges.
/// - Right column displays Thinking Level options for the highlighted model.
/// - `↑` / `↓` (or `⌃P` / `⌃N`) navigates models; `Tab` / `⇧Tab` cycles Thinking Level;
///   `←` / `→` (when search is empty) or `⌘[` / `⌘]` / `⌃←` / `⌃→` switches Agents;
///   `⌘1`–`⌘9` or `Return` commits; `Esc` cancels and restores Composer focus.
@MainActor
final class AgentModelPickerPopoverController: NSObject {
    static let panelSize = NSSize(width: 564, height: 364)

    private var panelController: AgentFloatingPanelController?
    let pickerView: AgentModelPickerView

    init(
        providers: [NativeAgentProviderDescriptor],
        activeProviderID: NativeAgentProviderID,
        activeModelID: String?,
        activeReasoningEffort: String?,
        modelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]],
        rememberedSelectionByProvider: [NativeAgentProviderID: NativeAgentModelSelection] = [:],
        unavailableReasonByProvider: [NativeAgentProviderID: String] = [:],
        isBusy: Bool = false,
        previousFirstResponder: NSResponder?,
        onRequestProbeProvider: ((NativeAgentProviderID) -> Void)? = nil,
        onCommit: @escaping (NativeAgentProviderID, String?, String?) -> Void,
        onClose: @escaping () -> Void = {}
    ) {
        self.pickerView = AgentModelPickerView(
            providers: providers,
            activeProviderID: activeProviderID,
            activeModelID: activeModelID,
            activeReasoningEffort: activeReasoningEffort,
            modelsByProvider: modelsByProvider,
            rememberedSelectionByProvider: rememberedSelectionByProvider,
            unavailableReasonByProvider: unavailableReasonByProvider,
            isBusy: isBusy
        )
        super.init()

        let controller = AgentFloatingPanelController(
            contentView: pickerView,
            initialSize: Self.panelSize,
            previousFirstResponder: previousFirstResponder,
            onKeyDown: { [weak self] event in
                guard let self, self.panelController?.hasActiveMarkedText != true else { return false }
                return self.pickerView.handleKeyDown(event)
            },
            onClose: onClose
        )
        self.panelController = controller

        pickerView.onRequestProbeProvider = onRequestProbeProvider
        pickerView.onCommit = { [weak self] providerID, modelID, reasoning in
            self?.panelController?.close(restoreFocus: true)
            onCommit(providerID, modelID, reasoning)
        }
        pickerView.onCancel = { [weak self] in
            self?.panelController?.close(restoreFocus: true)
        }
    }

    var isShown: Bool { panelController?.isShown == true }

    func show(relativeTo anchorView: NSView) {
        panelController?.show(
            placement: .aboveView(anchorView, alignment: .leading),
            size: Self.panelSize,
            initialFirstResponder: { [weak pickerView] in pickerView?.searchField }
        )
    }

    func setProviderLoading(_ providerID: NativeAgentProviderID, isLoading: Bool) {
        pickerView.setProviderLoading(providerID, isLoading: isLoading)
    }

    func updateModels(
        _ models: [NativeAgentModelInfo],
        for providerID: NativeAgentProviderID,
        errorMessage: String? = nil
    ) {
        pickerView.updateModels(models, for: providerID, errorMessage: errorMessage)
    }

    func updateUnavailableReasons(_ reasons: [NativeAgentProviderID: String]) {
        pickerView.updateUnavailableReasons(reasons)
    }

    func close() {
        panelController?.close(restoreFocus: true)
    }
}

@MainActor
final class AgentModelPickerView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    struct Entry: Equatable {
        let provider: NativeAgentProviderDescriptor
        let model: NativeAgentModelInfo
    }

    private struct ModelKey: Hashable {
        let providerID: NativeAgentProviderID
        let modelID: String
    }

    private static let railWidth: CGFloat = 52
    private static let rightColumnWidth: CGFloat = 182
    private static let headerHeight: CGFloat = 46

    let providers: [NativeAgentProviderDescriptor]
    private let providersByID: [NativeAgentProviderID: NativeAgentProviderDescriptor]
    let activeProviderID: NativeAgentProviderID
    private let activeModelID: String?
    private let activeReasoningEffort: String?
    private let rememberedSelectionByProvider: [NativeAgentProviderID: NativeAgentModelSelection]
    let isBusy: Bool

    private(set) var selectedProviderID: NativeAgentProviderID
    private var modelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]]
    private var unavailableReasonByProvider: [NativeAgentProviderID: String]
    private var loadingProviders: Set<NativeAgentProviderID> = []
    private var errorByProvider: [NativeAgentProviderID: String] = [:]
    private var probedProviders: Set<NativeAgentProviderID> = []

    private var currentQuery: String = ""
    private(set) var displayedEntries: [Entry] = []
    private var highlightedIndex: Int = 0
    private var selectedReasoningByKey: [ModelKey: String] = [:]
    private var lastHoveredTableRow: Int = -1
    private var tableTrackingArea: NSTrackingArea?

    // Left provider rail
    private let railScrollView = NSScrollView()
    private let railContentView = FlippedContainerView()
    private var railButtons: [AgentProviderRailButton] = []
    private let railDivider = NSView()

    // Middle search & model list
    private let searchIcon = NSImageView()
    let searchField = NSTextField()
    private let searchUnderline = NSView()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let statusContainer = FlippedContainerView()
    private let loadingIndicator = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let retryButton = AgentPickerActionButton(title: "Retry")
    private let switchFallbackButton = AgentPickerActionButton(title: "Switch Agent")

    // Right thinking level column
    private let rightDivider = NSView()
    private let rightHeaderLabel = NSTextField(labelWithString: "Thinking Level")
    private let rightModelLabel = NSTextField(labelWithString: "")
    private let rightHeaderDivider = NSView()
    private let rightScrollView = NSScrollView()
    private let rightContentView = FlippedContainerView()
    private var thinkingRowViews: [AgentThinkingLevelRowView] = []
    private let thinkingEmptyLabel = NSTextField(labelWithString: "Default")

    private var favorites = Set<AgentModelFavorite>()
    var onSetFavorite: ((AgentModelFavorite, Bool) -> Void)?

    func updateFavorites(_ favorites: [AgentModelFavorite]) {
        self.favorites = Set(favorites)
        rebuildDisplayedEntries(preserveHighlight: true)
    }

    var onRequestProbeProvider: ((NativeAgentProviderID) -> Void)?
    var onCommit: ((NativeAgentProviderID, String?, String?) -> Void)?
    var onCancel: (() -> Void)?

    override var isFlipped: Bool { true }

    var isGlobalSearchActive: Bool {
        !currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var highlightedEntry: Entry? {
        guard displayedEntries.indices.contains(highlightedIndex) else { return nil }
        return displayedEntries[highlightedIndex]
    }

    init(
        providers: [NativeAgentProviderDescriptor],
        activeProviderID: NativeAgentProviderID,
        activeModelID: String?,
        activeReasoningEffort: String?,
        modelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]],
        rememberedSelectionByProvider: [NativeAgentProviderID: NativeAgentModelSelection] = [:],
        unavailableReasonByProvider: [NativeAgentProviderID: String] = [:],
        isBusy: Bool = false
    ) {
        var seen = Set<NativeAgentProviderID>()
        var resolvedProviders = providers.filter { seen.insert($0.id).inserted }
        if !resolvedProviders.contains(where: { $0.id == activeProviderID }) {
            let fallback = NativeAgentProviderDescriptor.builtIn(for: activeProviderID)
                ?? NativeAgentProviderDescriptor(
                    id: activeProviderID,
                    displayName: activeProviderID.rawValue,
                    brandIcon: nil,
                    executableName: activeProviderID.rawValue,
                    defaultArguments: [],
                    protocolKind: .acp
                )
            resolvedProviders.insert(fallback, at: 0)
        }

        self.providers = resolvedProviders
        self.providersByID = Dictionary(uniqueKeysWithValues: resolvedProviders.map { ($0.id, $0) })
        self.activeProviderID = activeProviderID
        self.activeModelID = activeModelID
        self.activeReasoningEffort = activeReasoningEffort
        self.modelsByProvider = modelsByProvider
        self.rememberedSelectionByProvider = rememberedSelectionByProvider
        self.unavailableReasonByProvider = unavailableReasonByProvider
        self.isBusy = isBusy
        self.selectedProviderID = activeProviderID

        super.init(frame: NSRect(origin: .zero, size: AgentModelPickerPopoverController.panelSize))
        wantsLayer = true

        for (providerID, models) in modelsByProvider {
            seedReasoningDefaults(for: models, providerID: providerID)
        }

        configureSubviews()
        rebuildDisplayedEntries(preserveHighlight: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func focusSearchField() {
        window?.makeFirstResponder(searchField)
    }

    private func seedReasoningDefaults(for models: [NativeAgentModelInfo], providerID: NativeAgentProviderID) {
        let remembered = rememberedSelectionByProvider[providerID]
        for model in models {
            let key = ModelKey(providerID: providerID, modelID: model.id)
            if selectedReasoningByKey[key] != nil { continue }
            if providerID == activeProviderID,
               model.id == activeModelID,
               let activeReasoningEffort, !activeReasoningEffort.isEmpty,
               model.reasoningOptions.contains(where: { $0.id.lowercased() == activeReasoningEffort.lowercased() }) {
                selectedReasoningByKey[key] = model.reasoningOptions.first {
                    $0.id.lowercased() == activeReasoningEffort.lowercased()
                }?.id
            } else if remembered?.modelID == model.id,
                      let rememberedEffort = remembered?.reasoningEffort, !rememberedEffort.isEmpty,
                      let matched = model.reasoningOptions.first(where: { $0.id.lowercased() == rememberedEffort.lowercased() }) {
                selectedReasoningByKey[key] = matched.id
            } else if let def = model.defaultReasoningID {
                selectedReasoningByKey[key] = def
            } else if let first = model.reasoningOptions.first?.id {
                selectedReasoningByKey[key] = first
            }
        }
    }

    private func configureSubviews() {
        let typography = NativeAgentFontSettings.currentTypography()

        // Left provider rail
        railScrollView.drawsBackground = false
        railScrollView.contentView.drawsBackground = false
        railScrollView.borderType = .noBorder
        railScrollView.hasHorizontalScroller = false
        railScrollView.autohidesScrollers = true
        railScrollView.scrollerStyle = .overlay
        railScrollView.documentView = railContentView
        addSubview(railScrollView)

        for provider in providers {
            let button = AgentProviderRailButton(descriptor: provider)
            let busyDisabled = isBusy && provider.id != activeProviderID
            let unavailableReason = unavailableReasonByProvider[provider.id]
            button.isDisabled = busyDisabled || unavailableReason != nil
            button.isSelectedProvider = (provider.id == selectedProviderID)
            if busyDisabled {
                button.toolTip = "\(provider.displayName) — Wait for current turn to finish to switch agent"
            } else if let unavailableReason {
                button.toolTip = "\(provider.displayName) — \(unavailableReason)"
            } else {
                button.toolTip = provider.displayName
            }
            button.onClick = { [weak self] in
                guard let self else { return }
                if busyDisabled {
                    NSSound.beep()
                    return
                }
                self.selectProvider(provider.id)
            }
            railContentView.addSubview(button)
            railButtons.append(button)
        }

        railDivider.wantsLayer = true
        addSubview(railDivider)

        // Middle search header
        searchIcon.unregisterDraggedTypes()
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")
        searchIcon.imageScaling = .scaleProportionallyDown
        searchIcon.contentTintColor = SanttyColors.textTertiary
        addSubview(searchIcon)

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = typography.bodyFont(ofSize: 13.5, weight: .regular)
        searchField.textColor = SanttyColors.textPrimary
        searchField.placeholderString = "Search models…"
        searchField.delegate = self
        addSubview(searchField)

        searchUnderline.wantsLayer = true
        addSubview(searchUnderline)

        // Model table
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("model"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = 38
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
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = tableView
        addSubview(scrollView)

        // Empty / loading / error status overlay
        statusContainer.isHidden = true
        addSubview(statusContainer)

        loadingIndicator.style = .spinning
        loadingIndicator.controlSize = .small
        loadingIndicator.isDisplayedWhenStopped = false
        statusContainer.addSubview(loadingIndicator)

        statusLabel.font = typography.bodyFont(ofSize: 12.5, weight: .regular)
        statusLabel.textColor = SanttyColors.textSecondary
        statusLabel.alignment = .center
        statusLabel.maximumNumberOfLines = 3
        statusLabel.lineBreakMode = .byWordWrapping
        statusContainer.addSubview(statusLabel)

        retryButton.onPress = { [weak self] in
            guard let self else { return }
            self.errorByProvider.removeValue(forKey: self.selectedProviderID)
            self.probedProviders.insert(self.selectedProviderID)
            self.onRequestProbeProvider?(self.selectedProviderID)
            self.refreshStatusOverlay()
        }
        statusContainer.addSubview(retryButton)

        switchFallbackButton.isPrimary = true
        switchFallbackButton.onPress = { [weak self] in
            guard let self, !self.isBusy, self.selectedProviderID != self.activeProviderID else { return }
            self.onCommit?(self.selectedProviderID, nil, nil)
        }
        statusContainer.addSubview(switchFallbackButton)

        // Right column: Thinking Level
        rightDivider.wantsLayer = true
        addSubview(rightDivider)

        rightHeaderLabel.font = typography.bodyFont(ofSize: 12.5, weight: .medium)
        rightHeaderLabel.textColor = SanttyColors.textSecondary
        rightHeaderLabel.lineBreakMode = .byClipping
        addSubview(rightHeaderLabel)

        rightModelLabel.font = typography.bodyFont(ofSize: 12, weight: .regular)
        rightModelLabel.textColor = SanttyColors.textTertiary
        rightModelLabel.alignment = .right
        rightModelLabel.lineBreakMode = .byTruncatingTail
        addSubview(rightModelLabel)

        rightHeaderDivider.wantsLayer = true
        addSubview(rightHeaderDivider)

        rightScrollView.drawsBackground = false
        rightScrollView.contentView.drawsBackground = false
        rightScrollView.borderType = .noBorder
        rightScrollView.hasVerticalScroller = true
        rightScrollView.hasHorizontalScroller = false
        rightScrollView.autohidesScrollers = true
        rightScrollView.scrollerStyle = .overlay
        rightScrollView.documentView = rightContentView
        addSubview(rightScrollView)

        thinkingEmptyLabel.font = typography.bodyFont(ofSize: 12.5, weight: .regular)
        thinkingEmptyLabel.textColor = SanttyColors.textTertiary
        thinkingEmptyLabel.isHidden = true
        rightContentView.addSubview(thinkingEmptyLabel)

        updateAppearance()
    }

    // MARK: - Provider & Model State Updates

    func selectProvider(_ providerID: NativeAgentProviderID) {
        guard providersByID[providerID] != nil else { return }
        if isBusy && providerID != activeProviderID {
            NSSound.beep()
            return
        }
        selectedProviderID = providerID
        if !currentQuery.isEmpty {
            currentQuery = ""
            searchField.stringValue = ""
        }
        refreshRailSelection()
        triggerProbeIfNeeded(for: providerID)
        rebuildDisplayedEntries(preserveHighlight: false)
    }

    func cycleProvider(by delta: Int) {
        guard !isBusy, providers.count > 1 else { return }
        let currentIndex = providers.firstIndex(where: { $0.id == selectedProviderID }) ?? 0
        let nextIndex = (currentIndex + delta + providers.count) % providers.count
        selectProvider(providers[nextIndex].id)
    }

    func setProviderLoading(_ providerID: NativeAgentProviderID, isLoading: Bool) {
        if isLoading {
            loadingProviders.insert(providerID)
            errorByProvider.removeValue(forKey: providerID)
        } else {
            loadingProviders.remove(providerID)
        }
        if !isGlobalSearchActive && selectedProviderID == providerID {
            refreshStatusOverlay()
        }
    }

    func updateModels(
        _ models: [NativeAgentModelInfo],
        for providerID: NativeAgentProviderID,
        errorMessage: String? = nil
    ) {
        loadingProviders.remove(providerID)
        if !models.isEmpty {
            modelsByProvider[providerID] = models
            errorByProvider.removeValue(forKey: providerID)
            seedReasoningDefaults(for: models, providerID: providerID)
        } else if let errorMessage, !errorMessage.isEmpty {
            errorByProvider[providerID] = errorMessage
        }
        if isGlobalSearchActive || selectedProviderID == providerID {
            rebuildDisplayedEntries(preserveHighlight: true)
        }
    }

    private func triggerProbeIfNeeded(for providerID: NativeAgentProviderID) {
        let existing = modelsByProvider[providerID] ?? []
        guard existing.isEmpty,
              !loadingProviders.contains(providerID),
              !probedProviders.contains(providerID)
        else { return }
        probedProviders.insert(providerID)
        onRequestProbeProvider?(providerID)
    }

    private func selectedReasoning(for entry: Entry) -> String? {
        guard !entry.model.reasoningOptions.isEmpty else { return nil }
        let key = ModelKey(providerID: entry.provider.id, modelID: entry.model.id)
        if let saved = selectedReasoningByKey[key],
           entry.model.reasoningOptions.contains(where: { $0.id == saved }) {
            return saved
        }
        return entry.model.defaultReasoningID ?? entry.model.reasoningOptions.first?.id
    }

    func applySearchFilter(_ query: String) {
        currentQuery = query
        rebuildDisplayedEntries(preserveHighlight: false)
    }

    private func rebuildDisplayedEntries(preserveHighlight: Bool) {
        let previousHighlighted = preserveHighlight ? highlightedEntry : nil
        let trimmed = currentQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            if let descriptor = providersByID[selectedProviderID] {
                let models = unavailableReasonByProvider[selectedProviderID] == nil ? modelsByProvider[selectedProviderID] ?? [] : []
                let starred = Set(favorites.filter { $0.providerID == selectedProviderID }.map(\.modelID))
                displayedEntries = models.sorted { starred.contains($0.id) && !starred.contains($1.id) }
                    .map { Entry(provider: descriptor, model: $0) }
            } else {
                displayedEntries = []
            }
        } else {
            let terms = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            let normalizedQuery = trimmed.lowercased()
            let eligibleProviders = isBusy
                ? providers.filter { $0.id == activeProviderID }
                : providers.filter { unavailableReasonByProvider[$0.id] == nil }

            var scored: [(rank: Int, activeBonus: Int, order: Int, entry: Entry)] = []
            var orderIndex = 0
            for provider in eligibleProviders {
                let models = modelsByProvider[provider.id] ?? []
                for model in models {
                    let visibleHaystack = [
                        model.displayName,
                        model.detail ?? "",
                        provider.displayName,
                    ].joined(separator: " ").lowercased()
                    let idHaystack = [model.id, provider.id.rawValue].joined(separator: " ").lowercased()
                    guard terms.allSatisfy({
                        CommandPaletteFilter.matches(query: $0, title: visibleHaystack)
                            || CommandPaletteFilter.matches(query: $0, title: idHaystack)
                    }) else {
                        orderIndex += 1
                        continue
                    }
                    let lowerName = model.displayName.lowercased()
                    let lowerID = model.id.lowercased()
                    let rank: Int
                    if lowerName == normalizedQuery || lowerID == normalizedQuery {
                        rank = 0
                    } else if lowerName.hasPrefix(normalizedQuery) || lowerID.hasPrefix(normalizedQuery) {
                        rank = 1
                    } else if lowerName.contains(normalizedQuery) || lowerID.contains(normalizedQuery) {
                        rank = 2
                    } else {
                        rank = 3
                    }
                    let isActive = (provider.id == activeProviderID && model.id == activeModelID)
                    let activeBonus = isActive ? 0 : (provider.id == activeProviderID ? 1 : 2)
                    scored.append((rank, activeBonus, orderIndex, Entry(provider: provider, model: model)))
                    orderIndex += 1
                }
            }
            scored.sort { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                if lhs.activeBonus != rhs.activeBonus { return lhs.activeBonus < rhs.activeBonus }
                return lhs.order < rhs.order
            }
            displayedEntries = scored.map(\.entry)
        }

        if let previousHighlighted,
           let preservedIndex = displayedEntries.firstIndex(where: {
               $0.provider.id == previousHighlighted.provider.id && $0.model.id == previousHighlighted.model.id
           }) {
            highlightedIndex = preservedIndex
        } else if let activeModelID,
                  let activeIndex = displayedEntries.firstIndex(where: {
                      $0.provider.id == activeProviderID && $0.model.id == activeModelID
                  }) {
            highlightedIndex = activeIndex
        } else if !isGlobalSearchActive,
                  let rememberedID = rememberedSelectionByProvider[selectedProviderID]?.modelID,
                  let rememberedIndex = displayedEntries.firstIndex(where: { $0.model.id == rememberedID }) {
            highlightedIndex = rememberedIndex
        } else {
            highlightedIndex = 0
        }

        lastHoveredTableRow = -1
        let hideRail = isGlobalSearchActive
        railScrollView.isHidden = hideRail
        railDivider.isHidden = hideRail

        tableView.reloadData()
        if displayedEntries.indices.contains(highlightedIndex) {
            tableView.scrollRowToVisible(highlightedIndex)
        }
        refreshRailSelection()
        refreshStatusOverlay()
        rebuildThinkingColumn()
        needsLayout = true
    }

    private func refreshRailSelection() {
        for button in railButtons {
            button.isSelectedProvider = (button.descriptor.id == selectedProviderID)
        }
    }

    func updateUnavailableReasons(_ reasons: [NativeAgentProviderID: String]) {
        unavailableReasonByProvider = reasons
        for button in railButtons {
            let busyDisabled = isBusy && button.descriptor.id != activeProviderID
            let reason = reasons[button.descriptor.id]
            button.isDisabled = busyDisabled || reason != nil
            if busyDisabled {
                button.toolTip = "\(button.descriptor.displayName) — Wait for current turn to finish to switch agent"
            } else if let reason {
                button.toolTip = "\(button.descriptor.displayName) — \(reason)"
            } else {
                button.toolTip = button.descriptor.displayName
            }
        }
        rebuildDisplayedEntries(preserveHighlight: true)
    }

    private func refreshStatusOverlay() {
        let isEmpty = displayedEntries.isEmpty
        statusContainer.isHidden = !isEmpty
        scrollView.isHidden = isEmpty
        guard isEmpty else {
            loadingIndicator.stopAnimation(nil)
            return
        }

        if isGlobalSearchActive {
            loadingIndicator.stopAnimation(nil)
            loadingIndicator.isHidden = true
            statusLabel.stringValue = "No matching models"
            retryButton.isHidden = true
            switchFallbackButton.isHidden = true
        } else {
            let providerName = providersByID[selectedProviderID]?.displayName ?? selectedProviderID.rawValue
            let unavailableReason = unavailableReasonByProvider[selectedProviderID]
            let canFallbackSwitch = !isBusy && selectedProviderID != activeProviderID && unavailableReason == nil
            switchFallbackButton.titleText = "Switch to \(providerName)"

            if let unavailableReason {
                loadingIndicator.stopAnimation(nil)
                loadingIndicator.isHidden = true
                statusLabel.stringValue = unavailableReason
                retryButton.isHidden = (onRequestProbeProvider == nil)
                switchFallbackButton.isHidden = true
            } else if loadingProviders.contains(selectedProviderID) {
                loadingIndicator.isHidden = false
                loadingIndicator.startAnimation(nil)
                statusLabel.stringValue = "Loading \(providerName) models…"
                retryButton.isHidden = true
                switchFallbackButton.isHidden = !canFallbackSwitch
            } else {
                loadingIndicator.stopAnimation(nil)
                loadingIndicator.isHidden = true
                if let error = errorByProvider[selectedProviderID], !error.isEmpty {
                    statusLabel.stringValue = error
                } else {
                    statusLabel.stringValue = "No models available for \(providerName)"
                }
                retryButton.isHidden = (onRequestProbeProvider == nil)
                switchFallbackButton.isHidden = !canFallbackSwitch
            }
        }
        needsLayout = true
    }

    func moveHighlight(by delta: Int) {
        guard !displayedEntries.isEmpty else { return }
        highlightedIndex = (highlightedIndex + delta + displayedEntries.count) % displayedEntries.count
        tableView.reloadData()
        tableView.scrollRowToVisible(highlightedIndex)
        rebuildThinkingColumn()
    }

    func cycleReasoning(by delta: Int) {
        guard let entry = highlightedEntry else { return }
        let options = entry.model.reasoningOptions
        guard options.count > 1 else { return }
        let currentID = selectedReasoning(for: entry)
        let currentIndex = options.firstIndex(where: { $0.id == currentID }) ?? 0
        let nextIndex = (currentIndex + delta + options.count) % options.count
        let key = ModelKey(providerID: entry.provider.id, modelID: entry.model.id)
        selectedReasoningByKey[key] = options[nextIndex].id
        rebuildThinkingColumn()
    }

    func commitSelection() {
        if let entry = highlightedEntry {
            if isBusy && entry.provider.id != activeProviderID {
                NSSound.beep()
                return
            }
            onCommit?(entry.provider.id, entry.model.id, selectedReasoning(for: entry))
            return
        }
        // Allow switching to an empty/unprobed non-active provider on Return when not searching.
        if !isGlobalSearchActive, !isBusy, selectedProviderID != activeProviderID, unavailableReasonByProvider[selectedProviderID] == nil {
            onCommit?(selectedProviderID, nil, nil)
        }
    }

    @discardableResult
    func commitVisibleRow(at index: Int) -> Bool {
        guard displayedEntries.indices.contains(index) else { return false }
        highlightedIndex = index
        commitSelection()
        return true
    }

    private func rebuildThinkingColumn() {
        for view in thinkingRowViews {
            view.removeFromSuperview()
        }
        thinkingRowViews.removeAll()

        guard let entry = highlightedEntry else {
            rightModelLabel.stringValue = ""
            thinkingEmptyLabel.stringValue = "—"
            thinkingEmptyLabel.isHidden = false
            needsLayout = true
            return
        }

        rightModelLabel.stringValue = Self.shortModelLabel(for: entry.model.displayName)
        let options = entry.model.reasoningOptions
        if options.isEmpty {
            thinkingEmptyLabel.stringValue = "Default"
            thinkingEmptyLabel.isHidden = false
            needsLayout = true
            return
        }

        thinkingEmptyLabel.isHidden = true
        let chosenID = selectedReasoning(for: entry)
        for option in options {
            let row = AgentThinkingLevelRowView(
                label: option.label,
                isSelected: option.id == chosenID
            )
            row.onClick = { [weak self] in
                guard let self, let current = self.highlightedEntry else { return }
                if self.isBusy && current.provider.id != self.activeProviderID {
                    NSSound.beep()
                    return
                }
                let key = ModelKey(providerID: current.provider.id, modelID: current.model.id)
                self.selectedReasoningByKey[key] = option.id
                self.onCommit?(current.provider.id, current.model.id, option.id)
            }
            rightContentView.addSubview(row)
            thinkingRowViews.append(row)
        }
        needsLayout = true
    }

    static func shortModelLabel(for displayName: String) -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Gemini ", "Claude ", "OpenAI "] {
            if trimmed.hasPrefix(prefix) {
                let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { return rest }
            }
        }
        return trimmed
    }

    @objc private func tableClicked() {
        let clicked = tableView.clickedRow
        guard displayedEntries.indices.contains(clicked) else { return }
        highlightedIndex = clicked
        commitSelection()
    }

    // MARK: - Hover Tracking for Model List

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tableTrackingArea { removeTrackingArea(tableTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tableTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard !scrollView.isHidden else { return }
        let pointInScroll = scrollView.convert(event.locationInWindow, from: nil)
        guard scrollView.bounds.contains(pointInScroll) else { return }
        let pointInTable = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: pointInTable)
        guard displayedEntries.indices.contains(row), row != lastHoveredTableRow else { return }
        lastHoveredTableRow = row
        if row != highlightedIndex {
            highlightedIndex = row
            tableView.reloadData()
            rebuildThinkingColumn()
        }
    }

    // MARK: - Layout & Appearance

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let headerH = Self.headerHeight
        let rightW = Self.rightColumnWidth
        let showRail = !isGlobalSearchActive
        let railW: CGFloat = showRail ? Self.railWidth : 0

        if showRail {
            railScrollView.frame = NSRect(x: 0, y: 0, width: railW, height: h)
            let buttonH: CGFloat = 44
            var y: CGFloat = 8
            for button in railButtons {
                button.frame = NSRect(x: 0, y: y, width: railW, height: buttonH)
                y += buttonH + 2
            }
            let contentHeight = y + 8
            let overflows = contentHeight > h
            railScrollView.hasVerticalScroller = overflows
            railScrollView.verticalScrollElasticity = overflows ? .automatic : .none
            railContentView.frame = NSRect(x: 0, y: 0, width: railW, height: max(h, contentHeight))
            railDivider.frame = NSRect(x: railW, y: 0, width: 1, height: h)
        } else {
            railScrollView.frame = .zero
            railDivider.frame = .zero
        }

        let middleX = showRail ? railW + 1 : 0
        let rightX = max(middleX + 120, w - rightW)
        let middleW = max(120, rightX - middleX - 1)

        // Search header
        let searchPad: CGFloat = 14
        searchIcon.frame = NSRect(x: middleX + searchPad, y: floor((headerH - 15) / 2), width: 15, height: 15)
        let fieldX = searchIcon.frame.maxX + 8
        searchField.frame = NSRect(
            x: fieldX,
            y: floor((headerH - 20) / 2),
            width: max(40, middleX + middleW - fieldX - searchPad),
            height: 20
        )
        searchUnderline.frame = NSRect(x: middleX + 12, y: headerH - 1.5, width: max(20, middleW - 24), height: 1.5)

        // Middle content area
        let listY = headerH + 6
        let listH = max(40, h - listY - 8)
        scrollView.frame = NSRect(x: middleX + 6, y: listY, width: max(40, middleW - 12), height: listH)
        tableView.tableColumns.first?.width = scrollView.contentSize.width

        // Status overlay
        statusContainer.frame = NSRect(x: middleX + 14, y: listY, width: max(80, middleW - 28), height: listH)
        let statusW = statusContainer.bounds.width
        let centerY = floor(statusContainer.bounds.height * 0.40)
        if !loadingIndicator.isHidden {
            loadingIndicator.frame = NSRect(x: floor((statusW - 16) / 2), y: centerY - 24, width: 16, height: 16)
        }
        statusLabel.frame = NSRect(x: 8, y: centerY, width: max(40, statusW - 16), height: 40)

        var visibleActions: [AgentPickerActionButton] = []
        if !retryButton.isHidden { visibleActions.append(retryButton) }
        if !switchFallbackButton.isHidden { visibleActions.append(switchFallbackButton) }
        if !visibleActions.isEmpty {
            let buttonH: CGFloat = 28
            let spacing: CGFloat = 8
            let widths = visibleActions.map { $0.fittingWidth() }
            let totalW = widths.reduce(0, +) + CGFloat(max(0, visibleActions.count - 1)) * spacing
            var bx = floor((statusW - totalW) / 2)
            let by = statusLabel.frame.maxY + 8
            for (idx, button) in visibleActions.enumerated() {
                button.frame = NSRect(x: bx, y: by, width: widths[idx], height: buttonH)
                bx += widths[idx] + spacing
            }
        }

        // Right Thinking Level column
        rightDivider.frame = NSRect(x: rightX - 1, y: 0, width: 1, height: h)
        let rightPad: CGFloat = 14
        let rightInnerW = max(40, w - rightX - rightPad * 2)
        let titleW: CGFloat = 94
        rightHeaderLabel.frame = NSRect(x: rightX + rightPad, y: floor((headerH - 18) / 2), width: titleW, height: 18)
        rightModelLabel.frame = NSRect(
            x: rightHeaderLabel.frame.maxX + 4,
            y: floor((headerH - 17) / 2),
            width: max(20, rightInnerW - titleW - 4),
            height: 17
        )
        rightHeaderDivider.frame = NSRect(x: rightX, y: headerH - 1, width: w - rightX, height: 1)

        rightScrollView.frame = NSRect(x: rightX, y: headerH + 8, width: w - rightX, height: max(40, h - headerH - 14))
        var ry: CGFloat = 0
        let rowPadX: CGFloat = 8
        let rowW = max(40, rightScrollView.bounds.width - rowPadX * 2)
        if !thinkingEmptyLabel.isHidden {
            thinkingEmptyLabel.frame = NSRect(x: rightPad, y: 8, width: max(40, rightScrollView.bounds.width - rightPad * 2), height: 20)
            ry = 36
        } else {
            for row in thinkingRowViews {
                row.frame = NSRect(x: rowPadX, y: ry, width: rowW, height: 36)
                ry += 38
            }
        }
        rightContentView.frame = NSRect(x: 0, y: 0, width: rightScrollView.bounds.width, height: max(rightScrollView.bounds.height, ry + 8))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dividerColor = NSColor.white.withAlphaComponent(0.09).cgColor
            railDivider.layer?.backgroundColor = dividerColor
            rightDivider.layer?.backgroundColor = dividerColor
            rightHeaderDivider.layer?.backgroundColor = dividerColor
            searchUnderline.layer?.backgroundColor = AppAppearanceSettings.accentColor.withAlphaComponent(0.85).cgColor
        }
        for button in railButtons {
            button.updateAppearance()
        }
        for row in thinkingRowViews {
            row.updateAppearance()
        }
        retryButton.updateAppearance()
        switchFallbackButton.updateAppearance()
    }

    // MARK: - NSTextFieldDelegate & Keyboard Navigation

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
        if commandSelector == #selector(NSResponder.moveLeft(_:)), !isGlobalSearchActive {
            cycleProvider(by: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveRight(_:)), !isGlobalSearchActive {
            cycleProvider(by: 1)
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
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 53 { // Escape
            onCancel?()
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return
            commitSelection()
            return true
        }
        if (event.keyCode == 126 && mods.isEmpty) || (mods == .control && ch == "p") { // Up / Ctrl-P
            moveHighlight(by: -1)
            return true
        }
        if (event.keyCode == 125 && mods.isEmpty) || (mods == .control && ch == "n") { // Down / Ctrl-N
            moveHighlight(by: 1)
            return true
        }
        if event.keyCode == 48 { // Tab / Shift-Tab -> Thinking Level
            cycleReasoning(by: mods.contains(.shift) ? -1 : 1)
            return true
        }
        // ⌘1 - ⌘9 -> Quick commit visible row 1..9
        if mods == .command, let digit = Int(ch), (1...9).contains(digit) {
            return commitVisibleRow(at: digit - 1)
        }
        // ⌘[ / ⌘] or ⌃← / ⌃→ -> Switch Agent
        if (mods == .command && ch == "[") || (mods == .control && event.keyCode == 123) {
            cycleProvider(by: -1)
            return true
        }
        if (mods == .command && ch == "]") || (mods == .control && event.keyCode == 124) {
            cycleProvider(by: 1)
            return true
        }
        // ← / → when search is empty -> Switch Agent
        if event.keyCode == 123, mods.isEmpty, !isGlobalSearchActive {
            cycleProvider(by: -1)
            return true
        }
        if event.keyCode == 124, mods.isEmpty, !isGlobalSearchActive {
            cycleProvider(by: 1)
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleKeyDown(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedEntries.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard displayedEntries.indices.contains(row) else { return nil }
        let entry = displayedEntries[row]
        let cell = (tableView.makeView(withIdentifier: AgentModelPickerRowCell.reuseID, owner: self) as? AgentModelPickerRowCell)
            ?? AgentModelPickerRowCell()
        cell.identifier = AgentModelPickerRowCell.reuseID
        let isActive = (entry.provider.id == activeProviderID && entry.model.id == activeModelID)
        let favorite = AgentModelFavorite(providerID: entry.provider.id, modelID: entry.model.id)
        let isFavorite = favorites.contains(favorite)
        cell.onFavorite = { [weak self] in self?.onSetFavorite?(favorite, !isFavorite) }
        cell.configure(
            isFavorite: isFavorite,
            provider: entry.provider,
            model: entry.model,
            shortcutIndex: row < 9 ? (row + 1) : nil,
            isActive: isActive,
            isHighlighted: row == highlightedIndex
        )
        return cell
    }
}

// MARK: - Provider Icon Helper

@MainActor
private enum AgentProviderIconBadge {
    static func iconImage(for descriptor: NativeAgentProviderDescriptor, size: CGFloat) -> NSImage {
        if let brand = descriptor.brandIcon?.image(size: size) {
            return brand
        }
        let monogram = monogramText(for: descriptor.displayName)
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: size * 0.28, yRadius: size * 0.28)
            NSColor.white.withAlphaComponent(0.14).setFill()
            path.fill()
            NSColor.white.withAlphaComponent(0.24).setStroke()
            path.lineWidth = 1
            path.stroke()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: max(8, floor(size * 0.44)), weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.90),
            ]
            let attributed = NSAttributedString(string: monogram, attributes: attrs)
            let textSize = attributed.size()
            let pt = NSPoint(
                x: floor((rect.width - textSize.width) / 2),
                y: floor((rect.height - textSize.height) / 2)
            )
            attributed.draw(at: pt)
            return true
        }
        img.isTemplate = false
        return img
    }

    private static func monogramText(for name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        if words.count >= 2 {
            let a = words[0].prefix(1)
            let b = words[1].prefix(1)
            return (a + b).uppercased()
        }
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return "A" }
        return String(cleaned.prefix(2)).uppercased()
    }
}

// MARK: - Left Rail Provider Button

@MainActor
private final class AgentProviderRailButton: NSView {
    let descriptor: NativeAgentProviderDescriptor
    private let hoverPill = NSView()
    private let iconView = NSImageView()
    private let activeIndicator = NSView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    var isSelectedProvider = false { didSet { updateAppearance() } }
    var isDisabled = false { didSet { updateAppearance() } }
    var onClick: (() -> Void)?

    override var isFlipped: Bool { true }

    init(descriptor: NativeAgentProviderDescriptor) {
        self.descriptor = descriptor
        super.init(frame: .zero)
        wantsLayer = true

        hoverPill.wantsLayer = true
        hoverPill.layer?.cornerRadius = 8
        addSubview(hoverPill)

        iconView.unregisterDraggedTypes()
        iconView.image = AgentProviderIconBadge.iconImage(for: descriptor, size: 22)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        activeIndicator.wantsLayer = true
        activeIndicator.layer?.cornerRadius = 1.25
        addSubview(activeIndicator)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let pillSize: CGFloat = 34
        hoverPill.frame = NSRect(
            x: floor((bounds.width - pillSize) / 2),
            y: floor((bounds.height - pillSize) / 2),
            width: pillSize,
            height: pillSize
        )
        let iconSize: CGFloat = 22
        iconView.frame = NSRect(
            x: floor((bounds.width - iconSize) / 2),
            y: floor((bounds.height - iconSize) / 2),
            width: iconSize,
            height: iconSize
        )
        let indH: CGFloat = 20
        activeIndicator.frame = NSRect(
            x: bounds.width - 4,
            y: floor((bounds.height - indH) / 2),
            width: 2.5,
            height: indH
        )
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

    func updateAppearance() {
        iconView.alphaValue = isDisabled ? 0.28 : (isSelectedProvider ? 1.0 : (isHovered ? 0.96 : 0.72))
        activeIndicator.isHidden = !isSelectedProvider
        effectiveAppearance.performAsCurrentDrawingAppearance {
            activeIndicator.layer?.backgroundColor = AppAppearanceSettings.accentColor.cgColor
            if isHovered && !isDisabled {
                hoverPill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            } else {
                hoverPill.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

// MARK: - Model Row Cell

@MainActor
private final class AgentModelPickerRowCell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentModelPickerRowCell")

    private let bgView = FlippedContainerView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let favoriteButton = NSButton(title: "", target: nil, action: nil)
    var onFavorite: (() -> Void)?
    @objc private func toggleFavorite() { onFavorite?() }

    private let shortcutBadge = FlippedContainerView()
    private let shortcutLabel = NSTextField(labelWithString: "")
    private var isActiveRow = false
    private var isHighlightedRow = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bgView.wantsLayer = true
        bgView.layer?.cornerRadius = 8
        addSubview(bgView)

        iconView.unregisterDraggedTypes()
        iconView.imageScaling = .scaleProportionallyDown
        bgView.addSubview(iconView)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        bgView.addSubview(titleLabel)

        favoriteButton.isBordered = false
        favoriteButton.refusesFirstResponder = true
        favoriteButton.target = self
        favoriteButton.action = #selector(toggleFavorite)
        bgView.addSubview(favoriteButton)

        shortcutBadge.wantsLayer = true
        shortcutBadge.layer?.cornerRadius = 5
        shortcutBadge.layer?.borderWidth = 1
        bgView.addSubview(shortcutBadge)

        shortcutLabel.alignment = .center
        shortcutLabel.lineBreakMode = .byClipping
        shortcutBadge.addSubview(shortcutLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        isFavorite: Bool,
        provider: NativeAgentProviderDescriptor,
        model: NativeAgentModelInfo,
        shortcutIndex: Int?,
        isActive: Bool,
        isHighlighted: Bool
    ) {
        let action = isFavorite ? "Remove from favorites" : "Add to favorites"
        favoriteButton.image = NSImage(systemSymbolName: isFavorite ? "star.fill" : "star", accessibilityDescription: action)
        favoriteButton.toolTip = action
        favoriteButton.setAccessibilityLabel("\(action) · \(model.displayName)")
        favoriteButton.contentTintColor = isFavorite ? .systemYellow : .secondaryLabelColor
        isActiveRow = isActive
        isHighlightedRow = isHighlighted
        iconView.image = AgentProviderIconBadge.iconImage(for: provider, size: 18)

        let typography = NativeAgentFontSettings.currentTypography()
        let attributed = NSMutableAttributedString(string: model.displayName, attributes: [
            .font: typography.bodyFont(ofSize: 13.5, weight: isActive ? .semibold : .medium),
            .foregroundColor: SanttyColors.textPrimary,
        ])
        if let detail = model.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            attributed.append(NSAttributedString(string: "  \(detail)", attributes: [
                .font: typography.bodyFont(ofSize: 12, weight: .regular),
                .foregroundColor: SanttyColors.textTertiary,
            ]))
        }
        if isActive {
            attributed.append(NSAttributedString(string: "  ✓", attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: SanttyColors.textSecondary,
            ]))
        }
        titleLabel.attributedStringValue = attributed

        if let shortcutIndex {
            shortcutBadge.isHidden = false
            shortcutLabel.stringValue = "⌘\(shortcutIndex)"
            shortcutLabel.font = typography.codeFont(ofSize: 11, weight: .medium)
            shortcutLabel.textColor = SanttyColors.textTertiary
        } else {
            shortcutBadge.isHidden = true
            shortcutLabel.stringValue = ""
        }

        updateAppearance()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isHighlightedRow {
                bgView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
            } else if isActiveRow {
                bgView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.045).cgColor
            } else {
                bgView.layer?.backgroundColor = NSColor.clear.cgColor
            }
            shortcutBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            shortcutBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        }
    }

    override func layout() {
        super.layout()
        bgView.frame = NSRect(x: 2, y: 2, width: max(20, bounds.width - 4), height: max(26, bounds.height - 4))
        let h = bgView.bounds.height
        let iconSize: CGFloat = 18
        iconView.frame = NSRect(x: 10, y: floor((h - iconSize) / 2), width: iconSize, height: iconSize)

        let badgeW: CGFloat = 28
        let badgeH: CGFloat = 20
        let rightLimit: CGFloat
        if !shortcutBadge.isHidden {
            shortcutBadge.frame = NSRect(
                x: bgView.bounds.width - badgeW - 8,
                y: floor((h - badgeH) / 2),
                width: badgeW,
                height: badgeH
            )
            shortcutLabel.frame = NSRect(x: 0, y: floor((badgeH - 14) / 2), width: badgeW, height: 14)
            rightLimit = shortcutBadge.frame.minX - 8
        } else {
            shortcutBadge.frame = .zero
            rightLimit = bgView.bounds.width - 10
        }

        favoriteButton.frame = NSRect(x: rightLimit - 22, y: (h - 22) / 2, width: 22, height: 22)
        let textX = iconView.frame.maxX + 9
        let labelH: CGFloat = 19
        titleLabel.frame = NSRect(
            x: textX,
            y: floor((h - labelH) / 2),
            width: max(20, favoriteButton.frame.minX - 4 - textX),
            height: labelH
        )
    }
}

// MARK: - Right Column Thinking Level Row

@MainActor
private final class AgentThinkingLevelRowView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let checkLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private let isSelectedLevel: Bool

    var onClick: (() -> Void)?

    override var isFlipped: Bool { true }

    init(label: String, isSelected: Bool) {
        self.isSelectedLevel = isSelected
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7

        let typography = NativeAgentFontSettings.currentTypography()
        titleLabel.stringValue = label
        titleLabel.font = typography.bodyFont(ofSize: 13.5, weight: isSelected ? .medium : .regular)
        titleLabel.textColor = SanttyColors.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        checkLabel.stringValue = isSelected ? "✓" : ""
        checkLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        checkLabel.textColor = SanttyColors.textPrimary
        checkLabel.alignment = .right
        addSubview(checkLabel)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let h = bounds.height
        checkLabel.frame = NSRect(x: bounds.width - 26, y: floor((h - 18) / 2), width: 18, height: 18)
        titleLabel.frame = NSRect(x: 10, y: floor((h - 19) / 2), width: max(20, checkLabel.frame.minX - 14), height: 19)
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

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
            } else if isSelectedLevel {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.045).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

// MARK: - Action Button for Empty/Error State

@MainActor
private final class AgentPickerActionButton: NSView {
    private let label = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    var isPrimary = false { didSet { updateAppearance() } }
    var titleText: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            needsLayout = true
        }
    }
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }

    init(title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7

        let typography = NativeAgentFontSettings.currentTypography()
        label.stringValue = title
        label.font = typography.bodyFont(ofSize: 12, weight: .medium)
        label.textColor = SanttyColors.textPrimary
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func fittingWidth() -> CGFloat {
        max(68, ceil(label.attributedStringValue.size().width) + 24)
    }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 8, y: floor((bounds.height - 16) / 2), width: max(20, bounds.width - 16), height: 16)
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

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isPrimary {
                layer?.backgroundColor = AppAppearanceSettings.accentColor.withAlphaComponent(isHovered ? 0.36 : 0.24).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = AppAppearanceSettings.accentColor.withAlphaComponent(0.65).cgColor
            } else {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.12 : 0.06).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            }
        }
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
        providerID: NativeAgentProviderID? = nil,
        previousFirstResponder: NSResponder?,
        onSelect: @escaping (NativeAgentPermissionMode) -> Void,
        onClose: @escaping () -> Void = {}
    ) {
        self.pickerView = AgentPermissionPickerView(currentMode: currentMode, modes: availableModes, providerID: providerID)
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

    init(currentMode: NativeAgentPermissionMode, modes: [NativeAgentPermissionMode], providerID: NativeAgentProviderID?) {
        let resolvedModes = modes.isEmpty ? NativeAgentPermissionMode.standardWithoutAuto : modes
        self.modes = resolvedModes
        self.activeMode = currentMode
        self.selectedIndex = resolvedModes.firstIndex(of: currentMode) ?? 0
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: 288, height: max(88, 34 + CGFloat(resolvedModes.count) * 44 + 10))))
        wantsLayer = true

        let typography = NativeAgentFontSettings.currentTypography()
        titleLabel.font = typography.bodyFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = SanttyColors.textSecondary
        addSubview(titleLabel)

        hintLabel.font = typography.codeFont(ofSize: 10.5, weight: .regular)
        hintLabel.textColor = SanttyColors.textTertiary
        hintLabel.alignment = .right
        addSubview(hintLabel)

        for (idx, mode) in modes.enumerated() {
            let row = AgentPermissionRowView(mode: mode, isActive: mode == activeMode, providerID: providerID)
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

    init(mode: NativeAgentPermissionMode, isActive: Bool, providerID: NativeAgentProviderID?) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7

        let typography = NativeAgentFontSettings.currentTypography()
        titleLabel.stringValue = mode.displayName
        titleLabel.font = typography.bodyFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = SanttyColors.textPrimary
        addSubview(titleLabel)

        subtitleLabel.stringValue = mode.subtitle(for: providerID)
        subtitleLabel.font = typography.bodyFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = SanttyColors.textSecondary
        addSubview(subtitleLabel)

        checkLabel.stringValue = isActive ? "✓" : ""
        checkLabel.font = typography.bodyFont(ofSize: 12, weight: .semibold)
        checkLabel.textColor = SanttyColors.textPrimary
        checkLabel.alignment = .right
        addSubview(checkLabel)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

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
