import AppKit

// MARK: - File Checklist Row View

@MainActor
private final class GitCommitFileRowView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("GitCommitFileRow")

    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")

    var onToggle: ((Bool) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5

        checkbox.target = self
        checkbox.action = #selector(checkboxToggled)
        checkbox.controlSize = .small
        addSubview(checkbox)

        iconView.unregisterDraggedTypes()
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        nameLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
        nameLabel.textColor = ListPaneStyle.primaryTextColor
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        addSubview(nameLabel)

        pathLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        pathLabel.textColor = ListPaneStyle.tertiaryTextColor
        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.maximumNumberOfLines = 1
        addSubview(pathLabel)

        badgeLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        badgeLabel.alignment = .center
        badgeLabel.maximumNumberOfLines = 1
        addSubview(badgeLabel)

        statsLabel.alignment = .right
        statsLabel.lineBreakMode = .byClipping
        statsLabel.maximumNumberOfLines = 1
        addSubview(statsLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(file: GitChangedFile, isChecked: Bool, selectionLocked: Bool) {
        checkbox.state = isChecked ? .on : .off
        checkbox.isEnabled = !selectionLocked

        iconView.image = AgentFileIconRenderer.image(
            for: AgentFileIconKind.resolve(for: file.path),
            pointSize: 13
        )

        let nsPath = file.path as NSString
        let fileName = nsPath.lastPathComponent
        let parentDir = nsPath.deletingLastPathComponent
        nameLabel.stringValue = fileName.isEmpty ? file.path : fileName

        if file.kind == .renamed, let previous = file.previousPath, !previous.isEmpty {
            let prevName = (previous as NSString).lastPathComponent
            pathLabel.stringValue = parentDir.isEmpty ? "← \(prevName)" : "\(parentDir) ← \(prevName)"
            pathLabel.isHidden = false
        } else if !parentDir.isEmpty {
            pathLabel.stringValue = parentDir
            pathLabel.isHidden = false
        } else {
            pathLabel.stringValue = ""
            pathLabel.isHidden = true
        }

        let scheme = MarkdownColorScheme.current
        badgeLabel.stringValue = file.shortBadge
        badgeLabel.textColor = Self.badgeColor(for: file, scheme: scheme)

        if file.isBinary {
            statsLabel.attributedStringValue = NSAttributedString(
                string: "BIN",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .medium),
                    .foregroundColor: ListPaneStyle.tertiaryTextColor,
                ]
            )
        } else if file.addedLines > 0 || file.removedLines > 0 {
            statsLabel.attributedStringValue = AgentDiffViewerView.attributedStats(
                AgentDiffStats(added: file.addedLines, removed: file.removedLines),
                fontSize: 10,
                typography: .default,
                scheme: scheme
            )
        } else {
            statsLabel.stringValue = ""
        }

        toolTip = file.path
        needsLayout = true
    }

    private static func badgeColor(for file: GitChangedFile, scheme: MarkdownColorScheme) -> NSColor {
        if file.isUnmerged { return .systemOrange }
        if file.isUntracked { return scheme.diffAddedText }
        switch file.kind {
        case .added: return scheme.diffAddedText
        case .modified: return ListPaneStyle.secondaryTextColor
        case .deleted: return scheme.diffRemovedText
        case .renamed: return scheme.link
        }
    }

    @objc private func checkboxToggled() {
        onToggle?(checkbox.state == .on)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        checkbox.frame = NSRect(x: 6, y: floor((h - 16) / 2), width: 18, height: 16)
        iconView.frame = NSRect(x: checkbox.frame.maxX + 4, y: floor((h - 14) / 2), width: 14, height: 14)

        let statsSize = statsLabel.attributedStringValue.size()
        let statsW = statsSize.width > 0 ? ceil(statsSize.width) + 4 : 0
        let statsH: CGFloat = 14
        statsLabel.frame = NSRect(
            x: max(iconView.frame.maxX + 6, bounds.width - 8 - statsW),
            y: floor((h - statsH) / 2),
            width: statsW,
            height: statsH
        )

        let badgeW: CGFloat = 16
        let badgeRight = statsW > 0 ? statsLabel.frame.minX - 6 : bounds.width - 8
        badgeLabel.frame = NSRect(
            x: max(iconView.frame.maxX + 6, badgeRight - badgeW),
            y: floor((h - 14) / 2),
            width: badgeW,
            height: 14
        )

        let textX = iconView.frame.maxX + 6
        let textMaxW = max(0, badgeLabel.frame.minX - 6 - textX)
        if pathLabel.isHidden {
            nameLabel.frame = NSRect(x: textX, y: floor((h - 16) / 2), width: textMaxW, height: 16)
            pathLabel.frame = .zero
        } else {
            let nameW = min(textMaxW, ceil(nameLabel.attributedStringValue.size().width) + 4)
            nameLabel.frame = NSRect(x: textX, y: floor((h - 16) / 2), width: nameW, height: 16)
            let pathX = nameLabel.frame.maxX + 6
            let pathW = max(0, badgeLabel.frame.minX - 6 - pathX)
            pathLabel.frame = NSRect(x: pathX, y: floor((h - 14) / 2) + 1, width: pathW, height: 14)
        }
    }
}

// MARK: - Commit Message Editor View

@MainActor
private final class GitCommitMessageTextView: NSTextView {
    var onSubmitShortcut: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, event.keyCode == 36 || event.keyCode == 76 { // ⌘Return / ⌘Enter
            onSubmitShortcut?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Main Popover View Controller

@MainActor
final class GitCommitPopoverViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate {
    enum FileScope: Equatable {
        case allChanges
        case thisTurn
    }

    private let sessionService: any AgentSessionService
    private let workingDirectory: String
    private let threadID: UUID?
    private let preferredProviderID: NativeAgentProviderID?
    private let isRemote: Bool
    private let turnFilePaths: Set<String>
    private let settingsStore: GitWritingSettingsStore
    private let onActionCompleted: (GitStackedActionResult) -> Void
    private let onStatusUpdated: (GitWorkingTreeStatus) -> Void
    private let onDismiss: () -> Void

    private(set) var status: GitWorkingTreeStatus
    private(set) var activeScope: FileScope
    private var checkedPaths = Set<String>()
    private var selectedStyleMode: GitWritingStyleMode
    private var selectedAction: GitStackedAction
    private var activeActionID: String?
    private var activeTask: Task<Void, Never>?
    private var isGenerating = false
    private var isRunningAction = false
    private var lastResultURL: URL?

    // UI Controls
    private let rootView = FlippedRootView()
    private let branchIconView = NSImageView()
    private let branchLabel = NSTextField(labelWithString: "")
    private let aheadBehindLabel = NSTextField(labelWithString: "")
    private let refreshButton = NSButton(title: "", target: nil, action: nil)
    private let headerDivider = NSView()

    private let warningBanner = NSView()
    private let warningLabel = NSTextField(wrappingLabelWithString: "")

    private let scopeControl = NSSegmentedControl(labels: ["All Changes", "This Turn"], trackingMode: .selectOne, target: nil, action: nil)
    private let selectAllCheckbox = NSButton(checkboxWithTitle: "Select all", target: nil, action: nil)
    private let filesHeaderCountLabel = NSTextField(labelWithString: "")
    private let filesScrollView = NSScrollView()
    private let filesTableView = NSTableView()
    private let emptyFilesLabel = NSTextField(labelWithString: "Working tree clean")

    private let messageHeaderLabel = NSTextField(labelWithString: "Commit Message")
    private let stylePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let generateButton = NSButton(title: "Generate", target: nil, action: nil)
    private let messageContainer = NSView()
    private let messageScrollView = NSScrollView()
    private let messageTextView = GitCommitMessageTextView()
    private let messagePlaceholderLabel = NSTextField(labelWithString: "Leave blank to auto-generate, or write a commit message…")
    private let subjectCounterLabel = NSTextField(labelWithString: "0 / 72")

    private let featureBranchCheckbox = NSButton(checkboxWithTitle: "Create new feature branch", target: nil, action: nil)
    private let branchNameField = NSTextField()

    private let progressContainer = NSView()
    private let progressSpinner = NSProgressIndicator()
    private let progressStatusLabel = NSTextField(labelWithString: "")
    private let hookOutputLabel = NSTextField(labelWithString: "")
    private let cancelActionButton = NSButton(title: "Cancel", target: nil, action: nil)

    private let resultBanner = NSView()
    private let resultTitleLabel = NSTextField(labelWithString: "")
    private let resultDetailLabel = NSTextField(wrappingLabelWithString: "")
    private let openPRButton = NSButton(title: "Open PR", target: nil, action: nil)

    private let footerDivider = NSView()
    private let actionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let submitButton = NSButton(title: "Commit", target: nil, action: nil)

    private static let popoverWidth: CGFloat = 460
    private static let popoverHeight: CGFloat = 530

    // Testable accessors
    var displayedFiles: [GitChangedFile] {
        switch activeScope {
        case .allChanges:
            return status.files
        case .thisTurn:
            return status.files.filter { turnFilePaths.contains($0.path) }
        }
    }

    var selectedFilePaths: [String] {
        displayedFiles.map(\.path).filter { checkedPaths.contains($0) }
    }

    var commitMessageText: String {
        get { messageTextView.string }
        set {
            messageTextView.string = newValue
            updateMessageMetrics()
        }
    }

    var isShowingTurnScopeToggle: Bool { !scopeControl.isHidden }

    var isFeatureBranchEnabled: Bool {
        get { featureBranchCheckbox.state == .on }
        set {
            featureBranchCheckbox.state = newValue ? .on : .off
            updateBranchInputVisibility()
        }
    }

    init(
        sessionService: any AgentSessionService,
        workingDirectory: String,
        initialStatus: GitWorkingTreeStatus,
        threadID: UUID?,
        preferredProviderID: NativeAgentProviderID?,
        isRemote: Bool,
        turnFilePaths: [String] = [],
        settingsStore: GitWritingSettingsStore = .shared,
        onStatusUpdated: @escaping (GitWorkingTreeStatus) -> Void = { _ in },
        onActionCompleted: @escaping (GitStackedActionResult) -> Void = { _ in },
        onDismiss: @escaping () -> Void = {}
    ) {
        self.sessionService = sessionService
        self.workingDirectory = workingDirectory
        self.status = initialStatus
        self.threadID = threadID
        self.preferredProviderID = preferredProviderID
        self.isRemote = isRemote
        let turnSet = Set(turnFilePaths)
        self.turnFilePaths = turnSet
        self.settingsStore = settingsStore
        self.onStatusUpdated = onStatusUpdated
        self.onActionCompleted = onActionCompleted
        self.onDismiss = onDismiss

        let hasTurnMatch = !turnSet.isEmpty && initialStatus.files.contains(where: { turnSet.contains($0.path) })
        self.activeScope = hasTurnMatch ? .thisTurn : .allChanges
        self.selectedStyleMode = settingsStore.styleMode
        self.selectedAction = settingsStore.defaultAction
        super.init(nibName: nil, bundle: nil)

        resetCheckedPathsForCurrentScope()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        rootView.frame = NSRect(x: 0, y: 0, width: Self.popoverWidth, height: Self.popoverHeight)
        rootView.onLayout = { [weak self] in self?.layoutSubviews() }
        rootView.onAppearanceChanged = { [weak self] in self?.updateAppearance() }
        rootView.installPopoverBackground()
        self.view = rootView
        configureSubviews()
        applyStatusToUI()
        updateAppearance()
        layoutSubviews()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        refreshStatus()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if !isRunningAction {
            activeTask?.cancel()
            activeTask = nil
        }
    }

    // MARK: - Subview Setup

    private func configureSubviews() {
        branchIconView.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Git branch")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        branchIconView.contentTintColor = ListPaneStyle.secondaryTextColor
        rootView.addSubview(branchIconView)

        branchLabel.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        branchLabel.textColor = ListPaneStyle.primaryTextColor
        branchLabel.lineBreakMode = .byTruncatingMiddle
        branchLabel.maximumNumberOfLines = 1
        rootView.addSubview(branchLabel)

        aheadBehindLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        aheadBehindLabel.textColor = ListPaneStyle.secondaryTextColor
        aheadBehindLabel.maximumNumberOfLines = 1
        rootView.addSubview(aheadBehindLabel)

        refreshButton.isBordered = false
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh Git status")?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        refreshButton.contentTintColor = ListPaneStyle.secondaryTextColor
        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)
        refreshButton.toolTip = "Refresh Git status"
        rootView.addSubview(refreshButton)

        headerDivider.wantsLayer = true
        rootView.addSubview(headerDivider)

        warningBanner.wantsLayer = true
        warningBanner.layer?.cornerRadius = 6
        warningBanner.isHidden = true
        warningLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        warningLabel.textColor = .systemOrange
        warningLabel.maximumNumberOfLines = 2
        warningBanner.addSubview(warningLabel)
        rootView.addSubview(warningBanner)

        scopeControl.controlSize = .small
        scopeControl.segmentStyle = .rounded
        scopeControl.target = self
        scopeControl.action = #selector(scopeChanged)
        scopeControl.isHidden = turnFilePaths.isEmpty
        rootView.addSubview(scopeControl)

        selectAllCheckbox.controlSize = .small
        selectAllCheckbox.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        selectAllCheckbox.target = self
        selectAllCheckbox.action = #selector(selectAllToggled)
        rootView.addSubview(selectAllCheckbox)

        filesHeaderCountLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        filesHeaderCountLabel.textColor = ListPaneStyle.secondaryTextColor
        filesHeaderCountLabel.alignment = .right
        rootView.addSubview(filesHeaderCountLabel)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("gitFiles"))
        col.resizingMask = .autoresizingMask
        filesTableView.addTableColumn(col)
        filesTableView.headerView = nil
        filesTableView.style = .plain
        filesTableView.backgroundColor = .clear
        filesTableView.selectionHighlightStyle = .none
        filesTableView.intercellSpacing = NSSize(width: 0, height: 1)
        filesTableView.focusRingType = .none
        filesTableView.dataSource = self
        filesTableView.delegate = self

        filesScrollView.drawsBackground = false
        filesScrollView.contentView.drawsBackground = false
        filesScrollView.borderType = .noBorder
        filesScrollView.hasVerticalScroller = true
        filesScrollView.autohidesScrollers = true
        filesScrollView.scrollerStyle = .overlay
        filesScrollView.documentView = filesTableView
        filesScrollView.wantsLayer = true
        filesScrollView.layer?.cornerRadius = 7
        rootView.addSubview(filesScrollView)

        emptyFilesLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        emptyFilesLabel.textColor = ListPaneStyle.tertiaryTextColor
        emptyFilesLabel.alignment = .center
        emptyFilesLabel.isHidden = true
        rootView.addSubview(emptyFilesLabel)

        messageHeaderLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        messageHeaderLabel.textColor = ListPaneStyle.secondaryTextColor
        rootView.addSubview(messageHeaderLabel)

        stylePopup.controlSize = .small
        stylePopup.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        for mode in GitWritingStyleMode.allCases {
            stylePopup.addItem(withTitle: mode.shortLabel)
            stylePopup.lastItem?.representedObject = mode.rawValue
        }
        if let idx = GitWritingStyleMode.allCases.firstIndex(of: selectedStyleMode) {
            stylePopup.selectItem(at: idx)
        }
        stylePopup.target = self
        stylePopup.action = #selector(styleModeChanged)
        rootView.addSubview(stylePopup)

        generateButton.bezelStyle = .rounded
        generateButton.controlSize = .small
        generateButton.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Generate commit message")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        generateButton.imagePosition = .imageLeading
        generateButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        generateButton.target = self
        generateButton.action = #selector(generateTapped)
        generateButton.toolTip = "Generate commit message preview from selected changes"
        rootView.addSubview(generateButton)

        messageContainer.wantsLayer = true
        messageContainer.layer?.cornerRadius = 7
        messageContainer.layer?.borderWidth = 1
        rootView.addSubview(messageContainer)

        messageTextView.isRichText = false
        messageTextView.allowsUndo = true
        messageTextView.isAutomaticQuoteSubstitutionEnabled = false
        messageTextView.isAutomaticDashSubstitutionEnabled = false
        messageTextView.isAutomaticTextReplacementEnabled = false
        messageTextView.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        messageTextView.textColor = ListPaneStyle.primaryTextColor
        messageTextView.insertionPointColor = ListPaneStyle.primaryTextColor
        messageTextView.drawsBackground = false
        messageTextView.textContainerInset = NSSize(width: 6, height: 6)
        messageTextView.delegate = self
        messageTextView.onSubmitShortcut = { [weak self] in self?.submitTapped() }
        messageTextView.isVerticallyResizable = true
        messageTextView.isHorizontallyResizable = false
        messageTextView.autoresizingMask = [.width]
        messageTextView.textContainer?.widthTracksTextView = true

        messageScrollView.drawsBackground = false
        messageScrollView.contentView.drawsBackground = false
        messageScrollView.borderType = .noBorder
        messageScrollView.hasVerticalScroller = true
        messageScrollView.autohidesScrollers = true
        messageScrollView.documentView = messageTextView
        messageContainer.addSubview(messageScrollView)

        messagePlaceholderLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        messagePlaceholderLabel.textColor = ListPaneStyle.tertiaryTextColor
        messagePlaceholderLabel.lineBreakMode = .byTruncatingTail
        messageContainer.addSubview(messagePlaceholderLabel)

        subjectCounterLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        subjectCounterLabel.textColor = ListPaneStyle.tertiaryTextColor
        subjectCounterLabel.alignment = .right
        messageContainer.addSubview(subjectCounterLabel)

        featureBranchCheckbox.controlSize = .small
        featureBranchCheckbox.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        featureBranchCheckbox.target = self
        featureBranchCheckbox.action = #selector(featureBranchToggled)
        rootView.addSubview(featureBranchCheckbox)

        branchNameField.controlSize = .small
        branchNameField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        branchNameField.placeholderString = "Auto-generated branch name (optional)"
        branchNameField.isHidden = true
        rootView.addSubview(branchNameField)

        progressContainer.wantsLayer = true
        progressContainer.layer?.cornerRadius = 6
        progressContainer.isHidden = true
        progressSpinner.style = .spinning
        progressSpinner.controlSize = .small
        progressContainer.addSubview(progressSpinner)
        progressStatusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        progressStatusLabel.textColor = ListPaneStyle.primaryTextColor
        progressStatusLabel.lineBreakMode = .byTruncatingTail
        progressContainer.addSubview(progressStatusLabel)
        hookOutputLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        hookOutputLabel.textColor = ListPaneStyle.secondaryTextColor
        hookOutputLabel.lineBreakMode = .byTruncatingHead
        progressContainer.addSubview(hookOutputLabel)
        cancelActionButton.bezelStyle = .rounded
        cancelActionButton.controlSize = .small
        cancelActionButton.target = self
        cancelActionButton.action = #selector(cancelTapped)
        progressContainer.addSubview(cancelActionButton)
        rootView.addSubview(progressContainer)

        resultBanner.wantsLayer = true
        resultBanner.layer?.cornerRadius = 6
        resultBanner.isHidden = true
        resultTitleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        resultTitleLabel.lineBreakMode = .byTruncatingTail
        resultBanner.addSubview(resultTitleLabel)
        resultDetailLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        resultDetailLabel.textColor = ListPaneStyle.secondaryTextColor
        resultDetailLabel.maximumNumberOfLines = 2
        resultBanner.addSubview(resultDetailLabel)
        openPRButton.bezelStyle = .rounded
        openPRButton.controlSize = .small
        openPRButton.target = self
        openPRButton.action = #selector(openPRTapped)
        openPRButton.isHidden = true
        resultBanner.addSubview(openPRButton)
        rootView.addSubview(resultBanner)

        footerDivider.wantsLayer = true
        rootView.addSubview(footerDivider)

        actionPopup.controlSize = .regular
        actionPopup.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        for action in GitStackedAction.allCases {
            actionPopup.addItem(withTitle: action.displayTitle)
            actionPopup.lastItem?.representedObject = action.rawValue
        }
        if let idx = GitStackedAction.allCases.firstIndex(of: selectedAction) {
            actionPopup.selectItem(at: idx)
        }
        actionPopup.target = self
        actionPopup.action = #selector(actionChanged)
        rootView.addSubview(actionPopup)

        submitButton.bezelStyle = .rounded
        submitButton.keyEquivalent = "\r"
        submitButton.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        submitButton.target = self
        submitButton.action = #selector(submitTapped)
        rootView.addSubview(submitButton)
    }

    // MARK: - Actions

    func refreshStatus() {
        let service = sessionService
        let cwd = workingDirectory
        Task { [weak self] in
            guard let next = try? await service.gitStatus(workingDirectory: cwd, includeRemotePRLookup: false) else {
                return
            }
            guard let self else { return }
            self.status = next
            self.reconcileCheckedPathsAfterRefresh()
            self.applyStatusToUI()
            self.onStatusUpdated(next)
        }
    }

    func applyScope(_ scope: FileScope) {
        activeScope = scope
        resetCheckedPathsForCurrentScope()
        applyStatusToUI()
    }

    @objc private func refreshTapped() {
        refreshStatus()
    }

    @objc private func scopeChanged() {
        applyScope(scopeControl.selectedSegment == 1 ? .thisTurn : .allChanges)
    }

    @objc private func selectAllToggled() {
        let files = displayedFiles
        if selectAllCheckbox.state == .on {
            for file in files { checkedPaths.insert(file.path) }
        } else {
            for file in files { checkedPaths.remove(file.path) }
        }
        filesTableView.reloadData()
        updateSelectionSummaryAndButtons()
    }

    @objc private func styleModeChanged() {
        if let raw = stylePopup.selectedItem?.representedObject as? String,
           let mode = GitWritingStyleMode(rawValue: raw) {
            selectedStyleMode = mode
        }
    }

    @objc private func featureBranchToggled() {
        updateBranchInputVisibility()
        updateSelectionSummaryAndButtons()
    }

    @objc private func actionChanged() {
        if let raw = actionPopup.selectedItem?.representedObject as? String,
           let action = GitStackedAction(rawValue: raw) {
            selectedAction = action
            settingsStore.defaultAction = action
            updateSelectionSummaryAndButtons()
        }
    }

    @objc private func generateTapped() {
        triggerGenerate()
    }

    func triggerGenerate() {
        guard !isGenerating && !isRunningAction else { return }
        let filePathsForRequest = effectiveFilePathsForSubmission()
        let includeBranch = featureBranchCheckbox.state == .on
        let writingSettings = settingsStore.makeWritingSettings(
            styleOverride: selectedStyleMode,
            isRemote: isRemote
        )

        isGenerating = true
        hideResultBanner()
        showProgress(label: includeBranch ? "Generating message & branch…" : "Generating commit message…", output: nil)
        updateSelectionSummaryAndButtons()

        let service = sessionService
        let cwd = workingDirectory
        let preferred = preferredProviderID

        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let suggestion = try await service.gitGenerateCommitMessage(
                    GitGenerateCommitRequest(
                        workingDirectory: cwd,
                        filePaths: filePathsForRequest,
                        includeBranch: includeBranch,
                        settings: writingSettings,
                        preferredProviderID: preferred
                    )
                )
                guard !Task.isCancelled else { return }
                self.isGenerating = false
                self.hideProgress()
                self.commitMessageText = suggestion.commitMessage
                if includeBranch, let suggestedBranch = suggestion.branch, !suggestedBranch.isEmpty {
                    self.branchNameField.stringValue = suggestedBranch
                }
                self.showBanner(
                    title: "Generated via \(suggestion.writerUsed)",
                    detail: "Review or edit before committing.",
                    isError: false,
                    prURL: nil
                )
                self.updateSelectionSummaryAndButtons()
            } catch {
                guard !Task.isCancelled else { return }
                self.isGenerating = false
                self.hideProgress()
                self.showBanner(
                    title: "Generation failed",
                    detail: error.localizedDescription,
                    isError: true,
                    prURL: nil
                )
                self.updateSelectionSummaryAndButtons()
            }
        }
    }

    @objc private func submitTapped() {
        triggerRunAction()
    }

    func triggerRunAction() {
        guard !isGenerating && !isRunningAction else { return }
        let action = selectedAction
        let filePathsForRequest = effectiveFilePathsForSubmission()
        let rawMessage = messageTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let wantsBranch = featureBranchCheckbox.state == .on
        let customBranch = branchNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let writingSettings = settingsStore.makeWritingSettings(
            styleOverride: selectedStyleMode,
            isRemote: isRemote
        )

        let actionID = UUID().uuidString
        activeActionID = actionID
        isRunningAction = true
        hideResultBanner()
        showProgress(label: "Starting \(action.displayTitle)…", output: nil)
        updateSelectionSummaryAndButtons()

        let service = sessionService
        let cwd = workingDirectory
        let expectedBranch = status.branch
        let threadID = self.threadID
        let preferred = preferredProviderID

        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let request = GitRunStackedActionRequest(
                    actionID: actionID,
                    workingDirectory: cwd,
                    action: action,
                    commitMessage: rawMessage.isEmpty ? nil : rawMessage,
                    filePaths: filePathsForRequest,
                    featureBranch: wantsBranch,
                    customBranchName: wantsBranch && !customBranch.isEmpty ? customBranch : nil,
                    expectedBranch: expectedBranch,
                    threadID: threadID,
                    settings: writingSettings,
                    preferredProviderID: preferred
                )
                let result = try await service.gitRunStackedAction(request) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handleProgressEvent(event)
                    }
                }
                self.isRunningAction = false
                self.activeActionID = nil
                self.hideProgress()
                self.commitMessageText = ""
                if wantsBranch {
                    self.featureBranchCheckbox.state = .off
                    self.branchNameField.stringValue = ""
                    self.updateBranchInputVisibility()
                }
                let prURL = result.pr.url.flatMap(URL.init(string:))
                self.showBanner(
                    title: result.summaryTitle,
                    detail: result.summaryDetail,
                    isError: false,
                    prURL: prURL
                )
                self.onActionCompleted(result)
                self.refreshStatus()
                self.updateSelectionSummaryAndButtons()
            } catch {
                self.isRunningAction = false
                self.activeActionID = nil
                self.hideProgress()
                self.showBanner(
                    title: "\(action.displayTitle) failed",
                    detail: error.localizedDescription,
                    isError: true,
                    prURL: nil
                )
                self.refreshStatus()
                self.updateSelectionSummaryAndButtons()
            }
        }
    }

    @objc private func cancelTapped() {
        activeTask?.cancel()
        if let actionID = activeActionID {
            let service = sessionService
            Task { try? await service.gitCancelAction(actionID: actionID) }
        }
        isGenerating = false
        isRunningAction = false
        activeActionID = nil
        hideProgress()
        updateSelectionSummaryAndButtons()
    }

    @objc private func openPRTapped() {
        guard let url = lastResultURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - State & Presentation Updates

    private func handleProgressEvent(_ event: GitActionProgressEvent) {
        switch event.kind {
        case .phaseStarted:
            if let label = event.label {
                showProgress(label: label, output: hookOutputLabel.stringValue.isEmpty ? nil : hookOutputLabel.stringValue)
            }
        case .hookOutput:
            if let line = event.outputLine, !line.isEmpty {
                hookOutputLabel.stringValue = line
                hookOutputLabel.isHidden = false
                rootView.needsLayout = true
            }
        default:
            break
        }
    }

    private func resetCheckedPathsForCurrentScope() {
        checkedPaths = Set(displayedFiles.map(\.path))
    }

    private func reconcileCheckedPathsAfterRefresh() {
        let validPaths = Set(status.files.map(\.path))
        checkedPaths = checkedPaths.intersection(validPaths)
        if checkedPaths.isEmpty && !displayedFiles.isEmpty {
            checkedPaths = Set(displayedFiles.map(\.path))
        }
    }

    private func effectiveFilePathsForSubmission() -> [String]? {
        // When an operation (merge/cherry-pick/revert) is in progress, always commit all files.
        if status.inProgressOperation != nil {
            return nil
        }
        let allPaths = Set(status.files.map(\.path))
        let selected = selectedFilePaths
        if selected.count == allPaths.count && Set(selected) == allPaths {
            return nil
        }
        return selected
    }

    private func applyStatusToUI() {
        if let branch = status.branch {
            branchLabel.stringValue = branch
        } else if status.isDetachedHead {
            branchLabel.stringValue = "(detached HEAD)"
        } else {
            branchLabel.stringValue = "(no repository)"
        }

        var abParts: [String] = []
        if status.aheadCount > 0 { abParts.append("↑\(status.aheadCount)") }
        if status.behindCount > 0 { abParts.append("↓\(status.behindCount)") }
        aheadBehindLabel.stringValue = abParts.joined(separator: " ")
        aheadBehindLabel.isHidden = abParts.isEmpty

        if status.hasMergeConflicts {
            warningBanner.isHidden = false
            warningLabel.stringValue = "Unresolved merge conflicts detected. Resolve conflict markers before committing."
        } else if let op = status.inProgressOperation {
            warningBanner.isHidden = false
            warningLabel.stringValue = "A \(op.displayName) is in progress. Partial file selection is disabled until completed."
        } else {
            warningBanner.isHidden = true
        }

        if !turnFilePaths.isEmpty {
            let turnCount = status.files.filter { turnFilePaths.contains($0.path) }.count
            scopeControl.setLabel("All (\(status.files.count))", forSegment: 0)
            scopeControl.setLabel("This Turn (\(turnCount))", forSegment: 1)
            scopeControl.selectedSegment = activeScope == .thisTurn ? 1 : 0
            scopeControl.isHidden = false
        } else {
            scopeControl.isHidden = true
        }

        let files = displayedFiles
        emptyFilesLabel.isHidden = !files.isEmpty
        filesTableView.reloadData()
        updateMessageMetrics()
        updateBranchInputVisibility()
        updateSelectionSummaryAndButtons()
        rootView.needsLayout = true
    }

    private func updateSelectionSummaryAndButtons() {
        let files = displayedFiles
        let selectedCount = selectedFilePaths.count
        let selectionLocked = status.inProgressOperation != nil

        selectAllCheckbox.isEnabled = !files.isEmpty && !selectionLocked && !isRunningAction
        if files.isEmpty || selectedCount == 0 {
            selectAllCheckbox.state = .off
        } else if selectedCount == files.count {
            selectAllCheckbox.state = .on
        } else {
            selectAllCheckbox.state = .mixed
        }

        if selectionLocked {
            filesHeaderCountLabel.stringValue = "\(files.count) files (all required)"
        } else {
            filesHeaderCountLabel.stringValue = "\(selectedCount) of \(files.count) selected"
        }

        let busy = isGenerating || isRunningAction
        let hasCommitSelection = selectedCount > 0 || status.inProgressOperation == .merge
        let canProceedWithoutChanges = selectedAction.includesPush && (status.aheadCount > 0 || status.upstreamRef == nil) && !status.isUnbornHead

        generateButton.isEnabled = !busy && hasCommitSelection && !status.hasMergeConflicts
        stylePopup.isEnabled = !busy
        actionPopup.isEnabled = !busy
        featureBranchCheckbox.isEnabled = !busy
        branchNameField.isEnabled = !busy
        refreshButton.isEnabled = !busy

        let canSubmit = !busy && !status.hasMergeConflicts && (hasCommitSelection || canProceedWithoutChanges)
        submitButton.isEnabled = canSubmit
        submitButton.title = submitButtonTitle(for: selectedAction)
    }

    private func submitButtonTitle(for action: GitStackedAction) -> String {
        switch action {
        case .commit: "Commit"
        case .commitPush: "Commit & Push"
        case .commitPushPR: "Commit & PR"
        }
    }

    private func updateMessageMetrics() {
        let text = messageTextView.string
        messagePlaceholderLabel.isHidden = !text.isEmpty
        let firstLine = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? ""
        let count = firstLine.count
        subjectCounterLabel.stringValue = "\(count) / 72"
        subjectCounterLabel.textColor = count > 72 ? .systemOrange : ListPaneStyle.tertiaryTextColor
    }

    private func updateBranchInputVisibility() {
        let show = featureBranchCheckbox.state == .on
        branchNameField.isHidden = !show
        rootView.needsLayout = true
    }

    private func showProgress(label: String, output: String?) {
        progressContainer.isHidden = false
        progressStatusLabel.stringValue = label
        hookOutputLabel.stringValue = output ?? ""
        hookOutputLabel.isHidden = (output?.isEmpty ?? true)
        progressSpinner.startAnimation(nil)
        rootView.needsLayout = true
    }

    private func hideProgress() {
        progressSpinner.stopAnimation(nil)
        progressContainer.isHidden = true
        hookOutputLabel.stringValue = ""
        rootView.needsLayout = true
    }

    private func showBanner(title: String, detail: String?, isError: Bool, prURL: URL?) {
        lastResultURL = prURL
        resultBanner.isHidden = false
        resultTitleLabel.stringValue = title
        resultTitleLabel.textColor = isError ? .systemRed : .systemGreen
        resultDetailLabel.stringValue = detail ?? ""
        resultDetailLabel.isHidden = (detail?.isEmpty ?? true)
        openPRButton.isHidden = prURL == nil
        updateAppearance()
        rootView.needsLayout = true
    }

    private func hideResultBanner() {
        lastResultURL = nil
        resultBanner.isHidden = true
        openPRButton.isHidden = true
        rootView.needsLayout = true
    }

    // MARK: - Appearance & Layout

    private func updateAppearance() {
        rootView.effectiveAppearance.performAsCurrentDrawingAppearance {
            headerDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            footerDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            filesScrollView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
            messageContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.045).cgColor
            messageContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
            warningBanner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.14).cgColor
            progressContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            let isError = resultTitleLabel.textColor == .systemRed
            resultBanner.layer?.backgroundColor = (isError ? NSColor.systemRed : NSColor.systemGreen)
                .withAlphaComponent(0.12).cgColor
        }
    }

    private func layoutSubviews() {
        let w = rootView.bounds.width
        let h = rootView.bounds.height
        let pad: CGFloat = 14
        let contentW = max(200, w - pad * 2)

        // Header
        let headerH: CGFloat = 38
        branchIconView.frame = NSRect(x: pad, y: floor((headerH - 14) / 2), width: 14, height: 14)
        refreshButton.frame = NSRect(x: w - pad - 24, y: floor((headerH - 24) / 2), width: 24, height: 24)
        let abSize = aheadBehindLabel.attributedStringValue.size()
        let abW = aheadBehindLabel.isHidden ? 0 : ceil(abSize.width) + 6
        aheadBehindLabel.frame = NSRect(
            x: refreshButton.frame.minX - 6 - abW,
            y: floor((headerH - 16) / 2),
            width: abW,
            height: 16
        )
        let branchX = branchIconView.frame.maxX + 6
        let branchRight = (abW > 0 ? aheadBehindLabel.frame.minX : refreshButton.frame.minX) - 6
        branchLabel.frame = NSRect(x: branchX, y: floor((headerH - 18) / 2), width: max(40, branchRight - branchX), height: 18)
        headerDivider.frame = NSRect(x: 0, y: headerH, width: w, height: 1)

        var y = headerH + 10

        // Warning banner
        if !warningBanner.isHidden {
            let bannerH: CGFloat = 36
            warningBanner.frame = NSRect(x: pad, y: y, width: contentW, height: bannerH)
            warningLabel.frame = NSRect(x: 10, y: 6, width: contentW - 20, height: bannerH - 12)
            y += bannerH + 8
        } else {
            warningBanner.frame = .zero
        }

        // Scope + Select All row
        if !scopeControl.isHidden {
            scopeControl.sizeToFit()
            scopeControl.frame = NSRect(x: pad, y: y, width: min(contentW, max(170, scopeControl.frame.width)), height: 22)
            y += 28
        } else {
            scopeControl.frame = .zero
        }

        selectAllCheckbox.frame = NSRect(x: pad, y: y, width: 120, height: 18)
        filesHeaderCountLabel.frame = NSRect(x: pad + 124, y: y + 1, width: contentW - 124, height: 16)
        y += 22

        // Calculate bottom stack height so files list takes remaining space cleanly
        let footerH: CGFloat = 46
        let branchSectionH: CGFloat = featureBranchCheckbox.state == .on ? 50 : 22
        let messageSectionH: CGFloat = 114
        let progressH: CGFloat = progressContainer.isHidden ? 0 : (hookOutputLabel.isHidden ? 34 : 50) + 8
        let resultH: CGFloat = resultBanner.isHidden ? 0 : (resultDetailLabel.isHidden ? 30 : 48) + 8

        let reservedBottom = footerH + 1 + 10 + branchSectionH + 10 + messageSectionH + 10 + progressH + resultH
        let filesH = max(92, min(190, h - y - reservedBottom))

        filesScrollView.frame = NSRect(x: pad, y: y, width: contentW, height: filesH)
        if let col = filesTableView.tableColumns.first {
            col.width = max(100, filesScrollView.contentSize.width)
        }
        emptyFilesLabel.frame = NSRect(x: pad, y: y + floor((filesH - 18) / 2), width: contentW, height: 18)
        y += filesH + 10

        // Commit message header (Label + Style Picker + Generate button)
        let genW: CGFloat = 92
        generateButton.frame = NSRect(x: w - pad - genW, y: y, width: genW, height: 22)
        let styleW: CGFloat = 110
        stylePopup.frame = NSRect(x: generateButton.frame.minX - 6 - styleW, y: y, width: styleW, height: 22)
        messageHeaderLabel.frame = NSRect(x: pad, y: y + 3, width: max(80, stylePopup.frame.minX - 8 - pad), height: 16)
        y += 26

        // Commit message box
        let boxH: CGFloat = 88
        messageContainer.frame = NSRect(x: pad, y: y, width: contentW, height: boxH)
        messageScrollView.frame = NSRect(x: 2, y: 2, width: contentW - 4, height: boxH - 20)
        messageTextView.minSize = NSSize(width: 0, height: boxH - 20)
        messagePlaceholderLabel.frame = NSRect(x: 10, y: 8, width: contentW - 20, height: 16)
        subjectCounterLabel.frame = NSRect(x: contentW - 70, y: boxH - 18, width: 62, height: 14)
        y += boxH + 10

        // Feature branch toggle + optional name input
        featureBranchCheckbox.frame = NSRect(x: pad, y: y, width: contentW, height: 18)
        y += 22
        if !branchNameField.isHidden {
            branchNameField.frame = NSRect(x: pad + 18, y: y + 2, width: contentW - 18, height: 22)
            y += 28
        } else {
            branchNameField.frame = .zero
        }
        y += 8

        // Progress banner
        if !progressContainer.isHidden {
            let pH: CGFloat = hookOutputLabel.isHidden ? 34 : 50
            progressContainer.frame = NSRect(x: pad, y: y, width: contentW, height: pH)
            progressSpinner.frame = NSRect(x: 10, y: 9, width: 16, height: 16)
            cancelActionButton.frame = NSRect(x: contentW - 68, y: 6, width: 60, height: 22)
            progressStatusLabel.frame = NSRect(x: 32, y: 8, width: max(40, cancelActionButton.frame.minX - 38), height: 16)
            if !hookOutputLabel.isHidden {
                hookOutputLabel.frame = NSRect(x: 32, y: 28, width: contentW - 42, height: 14)
            }
            y += pH + 8
        } else {
            progressContainer.frame = .zero
        }

        // Result banner
        if !resultBanner.isHidden {
            let rH: CGFloat = resultDetailLabel.isHidden ? 30 : 48
            resultBanner.frame = NSRect(x: pad, y: y, width: contentW, height: rH)
            let prBtnW: CGFloat = openPRButton.isHidden ? 0 : 72
            if !openPRButton.isHidden {
                openPRButton.frame = NSRect(x: contentW - prBtnW - 8, y: floor((rH - 22) / 2), width: prBtnW, height: 22)
            }
            let textW = max(40, contentW - 20 - (prBtnW > 0 ? prBtnW + 8 : 0))
            resultTitleLabel.frame = NSRect(x: 10, y: 6, width: textW, height: 16)
            if !resultDetailLabel.isHidden {
                resultDetailLabel.frame = NSRect(x: 10, y: 24, width: textW, height: 20)
            }
        } else {
            resultBanner.frame = .zero
        }

        // Footer
        let footerY = h - footerH
        footerDivider.frame = NSRect(x: 0, y: footerY, width: w, height: 1)
        let submitW: CGFloat = 118
        submitButton.frame = NSRect(x: w - pad - submitW, y: footerY + 10, width: submitW, height: 26)
        actionPopup.frame = NSRect(x: pad, y: footerY + 10, width: max(140, submitButton.frame.minX - 10 - pad), height: 26)
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedFiles.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        26
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let files = displayedFiles
        guard files.indices.contains(row) else { return nil }
        let file = files[row]
        let cell = (tableView.makeView(withIdentifier: GitCommitFileRowView.reuseID, owner: self) as? GitCommitFileRowView)
            ?? GitCommitFileRowView()
        cell.identifier = GitCommitFileRowView.reuseID
        cell.configure(
            file: file,
            isChecked: checkedPaths.contains(file.path),
            selectionLocked: status.inProgressOperation != nil
        )
        cell.onToggle = { [weak self] isChecked in
            guard let self else { return }
            if isChecked {
                self.checkedPaths.insert(file.path)
            } else {
                self.checkedPaths.remove(file.path)
            }
            self.updateSelectionSummaryAndButtons()
        }
        return cell
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        updateMessageMetrics()
    }
}

@MainActor
private final class FlippedRootView: NSView {
    var onLayout: (() -> Void)?
    var onAppearanceChanged: (() -> Void)?

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
    }
}

// MARK: - Popover Controller Wrapper

@MainActor
final class GitCommitPopoverController: NSObject, NSPopoverDelegate {
    let popover = NSPopover()
    let viewController: GitCommitPopoverViewController
    var onClose: (() -> Void)?

    var isShown: Bool { popover.isShown }

    init(
        sessionService: any AgentSessionService,
        workingDirectory: String,
        initialStatus: GitWorkingTreeStatus,
        threadID: UUID?,
        preferredProviderID: NativeAgentProviderID?,
        isRemote: Bool,
        turnFilePaths: [String] = [],
        settingsStore: GitWritingSettingsStore = .shared,
        onStatusUpdated: @escaping (GitWorkingTreeStatus) -> Void = { _ in },
        onActionCompleted: @escaping (GitStackedActionResult) -> Void = { _ in },
        onClose: (() -> Void)? = nil
    ) {
        self.onClose = onClose
        var closeRef: (() -> Void)?
        self.viewController = GitCommitPopoverViewController(
            sessionService: sessionService,
            workingDirectory: workingDirectory,
            initialStatus: initialStatus,
            threadID: threadID,
            preferredProviderID: preferredProviderID,
            isRemote: isRemote,
            turnFilePaths: turnFilePaths,
            settingsStore: settingsStore,
            onStatusUpdated: onStatusUpdated,
            onActionCompleted: onActionCompleted,
            onDismiss: { closeRef?() }
        )
        super.init()
        closeRef = { [weak self] in self?.close() }

        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = viewController
        popover.delegate = self
    }

    func show(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge = .maxY) {
        popover.show(relativeTo: positioningRect, of: positioningView, preferredEdge: preferredEdge)
    }

    func close() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        onClose?()
    }
}
