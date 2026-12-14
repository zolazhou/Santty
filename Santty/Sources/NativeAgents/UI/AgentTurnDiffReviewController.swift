import AppKit

// MARK: - Review Panel Window

@MainActor
private final class AgentTurnDiffReviewPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentView: NSView, initialSize: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.contentView = contentView
        minSize = NSSize(width: 680, height: 420)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .ignoresCycle]
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        toolbarStyle = .unified
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true {
            return
        }
        super.sendEvent(event)
    }
}

// MARK: - Draggable Top Bar Helper

@MainActor
private final class AgentReviewHeaderBarView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
}

// MARK: - Sidebar File List Row Cell

@MainActor
private final class AgentReviewFileListCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentReviewFileListCell")

    private let selectionAccentView = NSView()
    private let fileIconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let kindLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")

    private var isSelectedRow = false
    private var typography: AgentPaneTypography = .default

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7

        selectionAccentView.wantsLayer = true
        selectionAccentView.layer?.cornerRadius = 1.5
        selectionAccentView.isHidden = true
        addSubview(selectionAccentView)

        fileIconView.unregisterDraggedTypes()
        fileIconView.imageScaling = .scaleProportionallyDown
        addSubview(fileIconView)

        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        addSubview(nameLabel)

        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.maximumNumberOfLines = 1
        addSubview(pathLabel)

        kindLabel.alignment = .center
        kindLabel.maximumNumberOfLines = 1
        addSubview(kindLabel)

        statsLabel.alignment = .right
        statsLabel.lineBreakMode = .byClipping
        statsLabel.maximumNumberOfLines = 1
        addSubview(statsLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        file: AgentTurnFileChange,
        isSelected: Bool,
        typography: AgentPaneTypography
    ) {
        self.isSelectedRow = isSelected
        self.typography = typography
        let scheme = MarkdownColorScheme.current

        let iconSize = max(13, ceil(typography.codeHeaderFontSize * 1.2))
        fileIconView.image = AgentFileIconRenderer.image(
            for: AgentFileIconKind.resolve(for: file.path),
            pointSize: iconSize
        )

        let nsPath = file.path as NSString
        let fileName = nsPath.lastPathComponent
        let parentDir = nsPath.deletingLastPathComponent

        nameLabel.font = typography.codeFont(ofSize: max(11, typography.codeHeaderFontSize + 0.5), weight: isSelected ? .semibold : .medium)
        nameLabel.textColor = isSelected ? scheme.primaryText : scheme.primaryText.withAlphaComponent(0.88)
        nameLabel.stringValue = fileName.isEmpty ? file.path : fileName

        pathLabel.font = typography.codeFont(ofSize: max(9.5, typography.codeHeaderFontSize - 1), weight: .regular)
        pathLabel.textColor = ListPaneStyle.tertiaryTextColor
        if file.kind == .renamed, let previousPath = file.previousPath, !previousPath.isEmpty {
            let prevName = (previousPath as NSString).lastPathComponent
            pathLabel.stringValue = parentDir.isEmpty ? "← \(prevName)" : "\(parentDir) ← \(prevName)"
            pathLabel.isHidden = false
        } else if !parentDir.isEmpty {
            pathLabel.stringValue = parentDir
            pathLabel.isHidden = false
        } else {
            pathLabel.stringValue = ""
            pathLabel.isHidden = true
        }

        kindLabel.font = typography.codeFont(ofSize: max(9.5, typography.codeHeaderFontSize - 0.5), weight: .semibold)
        kindLabel.stringValue = file.kind.shortBadge
        kindLabel.textColor = Self.kindColor(file.kind, scheme: scheme)

        if file.isBinary {
            statsLabel.attributedStringValue = NSAttributedString(
                string: "BIN",
                attributes: [
                    .font: typography.codeFont(ofSize: max(9.5, typography.codeHeaderFontSize - 0.5), weight: .medium),
                    .foregroundColor: ListPaneStyle.tertiaryTextColor,
                ]
            )
        } else {
            statsLabel.attributedStringValue = AgentDiffViewerView.attributedStats(
                file.stats,
                fontSize: max(9.5, typography.codeHeaderFontSize - 0.5),
                typography: typography,
                scheme: scheme
            )
        }

        selectionAccentView.isHidden = !isSelected
        toolTip = file.path
        updateAppearance()
        needsLayout = true
    }

    private static func kindColor(_ kind: AgentTurnFileChangeKind, scheme: MarkdownColorScheme) -> NSColor {
        switch kind {
        case .added: scheme.diffAddedText
        case .modified: ListPaneStyle.secondaryTextColor
        case .deleted: scheme.diffRemovedText
        case .renamed: scheme.link
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isSelectedRow
                ? NSColor.white.withAlphaComponent(0.11).cgColor
                : NSColor.clear.cgColor
            selectionAccentView.layer?.backgroundColor = AppAppearanceSettings.accentColor.cgColor
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        selectionAccentView.frame = NSRect(x: 2, y: 7, width: 3, height: max(12, h - 14))

        let iconSize = max(13, ceil(typography.codeHeaderFontSize * 1.2))
        let hasSubtitle = !pathLabel.isHidden
        let topRowY: CGFloat = hasSubtitle ? 6 : floor((h - 18) / 2)

        fileIconView.frame = NSRect(x: 11, y: topRowY + 2, width: iconSize, height: iconSize)

        let kindW: CGFloat = 14
        let kindH: CGFloat = 15
        kindLabel.frame = NSRect(x: max(12, bounds.width - 8 - kindW), y: topRowY + 1, width: kindW, height: kindH)

        let nameX = fileIconView.frame.maxX + 7
        let nameW = max(20, kindLabel.frame.minX - nameX - 6)
        let nameH = max(15, ceil(nameLabel.attributedStringValue.size().height) + 2)
        nameLabel.frame = NSRect(x: nameX, y: topRowY, width: nameW, height: nameH)

        let statsSize = statsLabel.attributedStringValue.size()
        let statsW = statsSize.width > 0 ? ceil(statsSize.width) + 4 : 0
        let statsH = max(13, ceil(statsSize.height) + 2)

        if hasSubtitle {
            let subY = nameLabel.frame.maxY + 2
            statsLabel.frame = NSRect(
                x: max(nameX, bounds.width - 8 - statsW),
                y: subY,
                width: statsW,
                height: statsH
            )
            let pathW = max(0, (statsW > 0 ? statsLabel.frame.minX - 6 : bounds.width - 8) - nameX)
            let pathH = max(13, ceil(pathLabel.attributedStringValue.size().height) + 2)
            pathLabel.frame = NSRect(x: nameX, y: subY, width: pathW, height: pathH)
        } else {
            pathLabel.frame = .zero
            let subY = nameLabel.frame.maxY + 2
            statsLabel.frame = NSRect(
                x: nameX,
                y: min(subY, max(4, h - statsH - 4)),
                width: min(statsW, max(0, bounds.width - nameX - 8)),
                height: statsH
            )
        }
    }

    static func rowHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(44, ceil(44 * typography.chromeScale))
    }
}

// MARK: - Review Panel Content View

@MainActor
final class AgentTurnDiffReviewContentView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let vibrancyView = AppAppearanceDefaults.makeVibrancyView()
    private let darkTintView = NSView()
    private let topBar = AgentReviewHeaderBarView()
    private let topDivider = NSView()
    private let titleIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "Review Changes")
    private let fileCountLabel = NSTextField(labelWithString: "")
    private let totalStatsLabel = NSTextField(labelWithString: "")
    private let openFileButton = NSButton(title: "Open File", target: nil, action: nil)
    private let copyAllButton = NSButton(title: "Copy Patch", target: nil, action: nil)
    private let commitButton = NSButton(title: "Commit…", target: nil, action: nil)
    private let closeButton = NSButton(title: "", target: nil, action: nil)
    private var topBarButtons: [NSButton] { [openFileButton, copyAllButton, commitButton, closeButton] }

    private let sidebarBackgroundView = NSView()
    private let sidebarScrollView = NSScrollView()
    private let sidebarTableView = NSTableView()
    private let verticalDivider = NSView()

    private let diffViewer = AgentDiffViewerView(presentationStyle: .reviewPane)
    private let emptyDiffContainer = FlippedContainerView()
    private let emptyDiffIconView = NSImageView()
    private let emptyDiffTitleLabel = NSTextField(labelWithString: "")
    private let emptyDiffDetailLabel = NSTextField(wrappingLabelWithString: "")

    private let summary: AgentTurnChangesSummary
    private var typography: AgentPaneTypography
    private(set) var selectedFileIndex: Int = 0
    private var copyResetWorkItem: DispatchWorkItem?

    var onClose: (() -> Void)?
    var onOpenFile: ((AgentTurnFileChange) -> Void)?
    var onCommit: ((NSView) -> Void)? {
        didSet {
            commitButton.isHidden = onCommit == nil
            needsLayout = true
        }
    }

    var displayedDiffFileCount: Int { summary.files.count }
    var isEmptyPlaceholderVisible: Bool { !emptyDiffContainer.isHidden }
    var isDiffViewerVisible: Bool { !diffViewer.isHidden }
    var currentTypography: AgentPaneTypography { typography }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(
        summary: AgentTurnChangesSummary,
        initialFileIndex: Int,
        typography: AgentPaneTypography
    ) {
        self.summary = summary
        self.typography = typography
        let clamped = summary.files.isEmpty ? 0 : min(max(0, initialFileIndex), summary.files.count - 1)
        self.selectedFileIndex = clamped
        super.init(frame: NSRect(x: 0, y: 0, width: 1020, height: 680))

        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        configureSubviews()
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateAppearance),
            name: AppAppearanceSettings.didChangeNotification, object: nil
        )
        updateHeaderSummary()
        updateAppearance()
        selectFile(at: clamped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureSubviews() {
        vibrancyView.material = .popover
        vibrancyView.blendingMode = .behindWindow
        addSubview(vibrancyView)

        darkTintView.wantsLayer = true
        addSubview(darkTintView)

        topBar.wantsLayer = true
        addSubview(topBar)

        topDivider.wantsLayer = true
        addSubview(topDivider)

        titleIconView.unregisterDraggedTypes()
        titleIconView.image = NSImage(systemSymbolName: "doc.text.magnifyingglass", accessibilityDescription: "Review Changes")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        titleIconView.imageScaling = .scaleProportionallyDown
        titleIconView.contentTintColor = ListPaneStyle.secondaryTextColor
        topBar.addSubview(titleIconView)

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = ListPaneStyle.primaryTextColor
        titleLabel.maximumNumberOfLines = 1
        topBar.addSubview(titleLabel)

        fileCountLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        fileCountLabel.textColor = ListPaneStyle.secondaryTextColor
        fileCountLabel.maximumNumberOfLines = 1
        topBar.addSubview(fileCountLabel)

        totalStatsLabel.lineBreakMode = .byClipping
        totalStatsLabel.maximumNumberOfLines = 1
        topBar.addSubview(totalStatsLabel)

        configureActionButton(openFileButton, action: #selector(openFileTapped))
        topBar.addSubview(openFileButton)

        configureActionButton(copyAllButton, action: #selector(copyAllTapped))
        topBar.addSubview(copyAllButton)

        configureActionButton(commitButton, action: #selector(commitTapped))
        commitButton.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Commit changes")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        commitButton.imagePosition = .imageLeading
        commitButton.imageHugsTitle = true
        commitButton.isHidden = true
        topBar.addSubview(commitButton)

        closeButton.isBordered = false
        closeButton.refusesFirstResponder = true
        closeButton.wantsLayer = true
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close review")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.contentTintColor = ListPaneStyle.secondaryTextColor
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.toolTip = "Close (Esc)"
        topBar.addSubview(closeButton)

        sidebarBackgroundView.wantsLayer = true
        addSubview(sidebarBackgroundView)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("reviewFiles"))
        column.resizingMask = .autoresizingMask
        sidebarTableView.addTableColumn(column)
        sidebarTableView.headerView = nil
        sidebarTableView.style = .plain
        sidebarTableView.backgroundColor = .clear
        sidebarTableView.selectionHighlightStyle = .none
        sidebarTableView.intercellSpacing = NSSize(width: 0, height: 2)
        sidebarTableView.focusRingType = .none
        sidebarTableView.dataSource = self
        sidebarTableView.delegate = self

        sidebarScrollView.drawsBackground = false
        sidebarScrollView.contentView.drawsBackground = false
        sidebarScrollView.borderType = .noBorder
        sidebarScrollView.hasVerticalScroller = true
        sidebarScrollView.hasHorizontalScroller = false
        sidebarScrollView.autohidesScrollers = true
        sidebarScrollView.scrollerStyle = .overlay
        sidebarScrollView.documentView = sidebarTableView
        addSubview(sidebarScrollView)

        verticalDivider.wantsLayer = true
        addSubview(verticalDivider)

        addSubview(diffViewer)

        emptyDiffContainer.isHidden = true
        addSubview(emptyDiffContainer)

        emptyDiffIconView.unregisterDraggedTypes()
        emptyDiffIconView.imageScaling = .scaleProportionallyUpOrDown
        emptyDiffContainer.addSubview(emptyDiffIconView)

        emptyDiffTitleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        emptyDiffTitleLabel.textColor = ListPaneStyle.primaryTextColor
        emptyDiffTitleLabel.alignment = .center
        emptyDiffTitleLabel.lineBreakMode = .byTruncatingMiddle
        emptyDiffContainer.addSubview(emptyDiffTitleLabel)

        emptyDiffDetailLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptyDiffDetailLabel.textColor = ListPaneStyle.secondaryTextColor
        emptyDiffDetailLabel.alignment = .center
        emptyDiffContainer.addSubview(emptyDiffDetailLabel)
    }

    private func configureActionButton(_ button: NSButton, action: Selector) {
        button.isBordered = false
        button.refusesFirstResponder = true
        button.wantsLayer = true
        button.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        button.contentTintColor = ListPaneStyle.primaryTextColor
        button.target = self
        button.action = action
    }

    private func updateHeaderSummary() {
        titleLabel.font = typography.bodyFont(ofSize: typography.chromeScaled(13), weight: .semibold)
        fileCountLabel.font = typography.bodyFont(ofSize: typography.chromeScaled(12), weight: .regular)
        emptyDiffTitleLabel.font = typography.bodyFont(ofSize: typography.scaled(14), weight: .semibold)
        emptyDiffDetailLabel.font = typography.bodyFont(ofSize: typography.scaled(12), weight: .regular)
        openFileButton.font = typography.bodyFont(ofSize: typography.chromeScaled(11.5), weight: .medium)
        copyAllButton.font = typography.bodyFont(ofSize: typography.chromeScaled(11.5), weight: .medium)
        commitButton.font = typography.bodyFont(ofSize: typography.chromeScaled(11.5), weight: .medium)
        let count = summary.fileCount
        fileCountLabel.stringValue = count == 1 ? "·  1 file" : "·  \(count) files"
        totalStatsLabel.attributedStringValue = AgentDiffViewerView.attributedStats(
            summary.stats,
            fontSize: typography.chromeScaled(12),
            typography: typography,
            scheme: .current
        )
        copyAllButton.isHidden = summary.copyablePatch.isEmpty
    }

    func applyTypography(_ next: AgentPaneTypography) {
        guard typography != next else { return }
        typography = next
        updateHeaderSummary()
        sidebarTableView.reloadData()
        if !summary.files.isEmpty {
            sidebarTableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<summary.files.count))
        }
        renderSelectedFile()
        needsLayout = true
    }

    func selectFile(at index: Int) {
        guard !summary.files.isEmpty else {
            diffViewer.isHidden = true
            emptyDiffContainer.isHidden = false
            emptyDiffTitleLabel.stringValue = "No file changes"
            emptyDiffDetailLabel.stringValue = ""
            openFileButton.isHidden = true
            return
        }
        let clamped = min(max(0, index), summary.files.count - 1)
        selectedFileIndex = clamped
        sidebarTableView.selectRowIndexes(IndexSet(integer: clamped), byExtendingSelection: false)
        sidebarTableView.scrollRowToVisible(clamped)
        sidebarTableView.reloadData()
        renderSelectedFile()
        needsLayout = true
    }

    func stepSelection(by delta: Int) {
        guard !summary.files.isEmpty else { return }
        let next = (selectedFileIndex + delta + summary.files.count) % summary.files.count
        selectFile(at: next)
    }

    private func renderSelectedFile() {
        guard summary.files.indices.contains(selectedFileIndex) else { return }
        let file = summary.files[selectedFileIndex]
        openFileButton.isHidden = (file.kind == .deleted) || onOpenFile == nil

        if file.isBinary {
            showPlaceholder(
                for: file,
                detail: "Binary file \(file.kind.displayLabel.lowercased()). Diff preview is unavailable."
            )
            return
        }

        let doc = AgentDiffEngine.buildReviewDocument(from: [file.toAgentFileDiff()])
        if doc.isEmpty {
            let detail: String
            switch file.kind {
            case .added:
                detail = "Empty file added."
            case .deleted:
                detail = "Empty file deleted."
            case .renamed:
                if let prev = file.previousPath {
                    detail = "Renamed from \(prev) with no textual content changes."
                } else {
                    detail = "File renamed with no textual content changes."
                }
            case .modified:
                detail = "File metadata or mode changed without textual diff lines."
            }
            showPlaceholder(for: file, detail: detail)
            return
        }

        emptyDiffContainer.isHidden = true
        diffViewer.isHidden = false
        diffViewer.configure(document: doc, typography: typography)
    }

    private func showPlaceholder(for file: AgentTurnFileChange, detail: String) {
        diffViewer.isHidden = true
        emptyDiffContainer.isHidden = false
        emptyDiffIconView.image = AgentFileIconRenderer.image(
            for: AgentFileIconKind.resolve(for: file.path),
            pointSize: 32
        )
        emptyDiffTitleLabel.stringValue = file.path
        emptyDiffDetailLabel.stringValue = detail
    }

    @objc private func openFileTapped() {
        guard summary.files.indices.contains(selectedFileIndex) else { return }
        let file = summary.files[selectedFileIndex]
        guard file.kind != .deleted else { return }
        onOpenFile?(file)
    }

    @objc private func copyAllTapped() {
        let patch = summary.copyablePatch
        guard !patch.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(patch, forType: .string)
        copyAllButton.title = "Copied"
        needsLayout = true

        copyResetWorkItem?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            self?.copyAllButton.title = "Copy Patch"
            self?.needsLayout = true
        }
        copyResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: reset)
    }

    @objc private func commitTapped() {
        onCommit?(commitButton)
    }

    @objc private func closeTapped() {
        onClose?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    @objc private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor
            darkTintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
            topBar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.03).cgColor
            topDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
            sidebarBackgroundView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.02).cgColor
            verticalDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor

            for button in topBarButtons + diffViewer.reviewButtons {
                button.updateGlassBezel()
                button.layer?.backgroundColor = button.isBordered ? nil : NSColor.white.withAlphaComponent(0.07).cgColor
                button.layer?.borderWidth = button.isBordered ? 0 : 1
                button.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            }
        }
    }

    override func layout() {
        super.layout()
        vibrancyView.frame = bounds
        darkTintView.frame = bounds

        let headerH: CGFloat = 46
        topBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: headerH)
        topDivider.frame = NSRect(x: 0, y: headerH, width: bounds.width, height: 1)

        // Top bar right controls
        let btnH: CGFloat = 26
        for button in topBarButtons {
            button.layer?.cornerRadius = btnH / 2
        }
        let btnY = floor((headerH - btnH) / 2)
        var rightCursor = bounds.width - 12

        let closeW: CGFloat = 26
        rightCursor -= closeW
        closeButton.frame = NSRect(x: rightCursor, y: btnY, width: closeW, height: btnH)
        rightCursor -= 8

        if !commitButton.isHidden {
            let commitW = max(84, ceil(commitButton.attributedTitle.size().width) + 34)
            rightCursor -= commitW
            commitButton.frame = NSRect(x: rightCursor, y: btnY, width: commitW, height: btnH)
            rightCursor -= 8
        } else {
            commitButton.frame = .zero
        }

        if !copyAllButton.isHidden {
            let copyW = max(76, ceil(copyAllButton.attributedTitle.size().width) + 20)
            rightCursor -= copyW
            copyAllButton.frame = NSRect(x: rightCursor, y: btnY, width: copyW, height: btnH)
            rightCursor -= 8
        } else {
            copyAllButton.frame = .zero
        }

        if !openFileButton.isHidden {
            let openW = max(72, ceil(openFileButton.attributedTitle.size().width) + 20)
            rightCursor -= openW
            openFileButton.frame = NSRect(x: rightCursor, y: btnY, width: openW, height: btnH)
            rightCursor -= 10
        } else {
            openFileButton.frame = .zero
        }

        // Top bar left title + count + stats
        let iconSize: CGFloat = 15
        titleIconView.frame = NSRect(x: 14, y: floor((headerH - iconSize) / 2), width: iconSize, height: iconSize)

        let titleSize = titleLabel.attributedStringValue.size()
        let titleW = ceil(titleSize.width) + 2
        let titleH = max(16, ceil(titleSize.height) + 2)
        titleLabel.frame = NSRect(x: titleIconView.frame.maxX + 8, y: floor((headerH - titleH) / 2), width: titleW, height: titleH)

        let countSize = fileCountLabel.attributedStringValue.size()
        let countW = ceil(countSize.width) + 4
        let countH = max(15, ceil(countSize.height) + 2)
        fileCountLabel.frame = NSRect(x: titleLabel.frame.maxX + 8, y: floor((headerH - countH) / 2), width: countW, height: countH)

        let statsSize = totalStatsLabel.attributedStringValue.size()
        let statsW = ceil(statsSize.width) + 6
        let statsH = max(15, ceil(statsSize.height) + 2)
        let statsX = fileCountLabel.frame.maxX + 8
        let maxStatsW = max(0, rightCursor - statsX)
        totalStatsLabel.isHidden = statsW <= 6 || maxStatsW < 20
        totalStatsLabel.frame = NSRect(x: statsX, y: floor((headerH - statsH) / 2), width: min(statsW, maxStatsW), height: statsH)

        // Split body
        let bodyY = headerH + 1
        let bodyH = max(100, bounds.height - bodyY)
        let sidebarW = min(280, max(200, floor(bounds.width * 0.27)))

        sidebarBackgroundView.frame = NSRect(x: 0, y: bodyY, width: sidebarW, height: bodyH)
        sidebarScrollView.frame = NSRect(x: 6, y: bodyY + 6, width: max(120, sidebarW - 12), height: max(40, bodyH - 12))
        if let col = sidebarTableView.tableColumns.first {
            col.width = max(100, sidebarScrollView.contentSize.width)
        }

        verticalDivider.frame = NSRect(x: sidebarW, y: bodyY, width: 1, height: bodyH)

        let detailX = sidebarW + 1
        let detailW = max(200, bounds.width - detailX)
        let detailFrame = NSRect(x: detailX, y: bodyY, width: detailW, height: bodyH)
        diffViewer.frame = detailFrame
        emptyDiffContainer.frame = detailFrame

        let emptyW = min(420, max(180, detailW - 48))
        let emptyIcon: CGFloat = 32
        let emptyTitleH: CGFloat = 22
        let emptyDetailH: CGFloat = 44
        let totalEmptyH = emptyIcon + 10 + emptyTitleH + 6 + emptyDetailH
        let emptyStartY = max(24, floor((detailFrame.height - totalEmptyH) / 2))
        let emptyStartX = floor((detailFrame.width - emptyW) / 2)
        emptyDiffIconView.frame = NSRect(x: floor((detailFrame.width - emptyIcon) / 2), y: emptyStartY, width: emptyIcon, height: emptyIcon)
        emptyDiffTitleLabel.frame = NSRect(x: emptyStartX, y: emptyDiffIconView.frame.maxY + 10, width: emptyW, height: emptyTitleH)
        emptyDiffDetailLabel.frame = NSRect(x: emptyStartX, y: emptyDiffTitleLabel.frame.maxY + 6, width: emptyW, height: emptyDetailH)
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        summary.files.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        AgentReviewFileListCellView.rowHeight(for: typography)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard summary.files.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: AgentReviewFileListCellView.reuseID, owner: self) as? AgentReviewFileListCellView)
            ?? AgentReviewFileListCellView()
        cell.identifier = AgentReviewFileListCellView.reuseID
        cell.configure(
            file: summary.files[row],
            isSelected: row == selectedFileIndex,
            typography: typography
        )
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = sidebarTableView.selectedRow
        guard row >= 0, row < summary.files.count, row != selectedFileIndex else { return }
        selectedFileIndex = row
        sidebarTableView.reloadData()
        renderSelectedFile()
        needsLayout = true
    }
}

// MARK: - Controller

/// Presents a multi-file Diff Review floating panel for a completed Native Agent turn.
/// Supports keyboard navigation (`↑`/`↓`, `[`/`]`), zoom (`⌘+`/`⌘-`/`⌘0`), file opening,
/// patch copying, and clean `Esc`/`⌘W` dismissal restoring focus to the Composer.
@MainActor
final class AgentTurnDiffReviewController: NSObject, NSWindowDelegate {
    private let panel: AgentTurnDiffReviewPanel
    let contentView: AgentTurnDiffReviewContentView
    private weak var parentWindow: NSWindow?
    private weak var previousFirstResponder: NSResponder?
    private var isClosing = false

    let summary: AgentTurnChangesSummary
    var onClose: (() -> Void)?

    var isShown: Bool { panel.isVisible }
    var selectedFileIndex: Int { contentView.selectedFileIndex }

    init(
        summary: AgentTurnChangesSummary,
        initialFileIndex: Int = 0,
        typography: AgentPaneTypography = .default,
        previousFirstResponder: NSResponder?,
        onOpenFile: ((AgentTurnFileChange) -> Void)? = nil,
        onCommit: ((NSView) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.summary = summary
        self.previousFirstResponder = previousFirstResponder
        self.onClose = onClose
        self.contentView = AgentTurnDiffReviewContentView(
            summary: summary,
            initialFileIndex: initialFileIndex,
            typography: typography
        )
        self.panel = AgentTurnDiffReviewPanel(
            contentView: contentView,
            initialSize: NSSize(width: 1020, height: 680)
        )
        super.init()

        panel.delegate = self
        panel.onKeyDown = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
        contentView.onClose = { [weak self] in
            self?.close(restoreFocus: true)
        }
        contentView.onOpenFile = { [weak self] file in
            onOpenFile?(file)
            self?.close(restoreFocus: false)
        }
        contentView.onCommit = onCommit
    }

    func show(in parentWindow: NSWindow?) {
        self.parentWindow = parentWindow
        let frame = Self.preferredFrame(in: parentWindow)
        panel.setFrame(frame, display: false)
        contentView.needsLayout = true
        contentView.layoutSubtreeIfNeeded()

        isClosing = false
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(contentView)
    }

    func selectFile(at index: Int) {
        contentView.selectFile(at: index)
    }

    func stepSelection(by delta: Int) {
        contentView.stepSelection(by: delta)
    }

    func zoom(by delta: CGFloat?) {
        contentView.applyTypography(contentView.currentTypography.zoomed(by: delta))
    }

    func close(restoreFocus: Bool = true) {
        guard !isClosing else { return }
        isClosing = true

        if panel.isVisible {
            panel.delegate = nil
            panel.onKeyDown = nil
            panel.orderOut(nil)
        }

        let targetWindow = parentWindow
        let targetResponder = previousFirstResponder
        let closeCallback = onClose
        onClose = nil

        if restoreFocus, let targetWindow, targetWindow.isVisible {
            targetWindow.makeKeyAndOrderFront(nil)
            if let targetResponder {
                if targetWindow.firstResponder === targetResponder {
                    targetWindow.makeFirstResponder(nil)
                }
                targetWindow.makeFirstResponder(targetResponder)
            }
        }
        closeCallback?()
    }

    func windowWillClose(_ notification: Notification) {
        close(restoreFocus: true)
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])

        if event.keyCode == 53 { // Escape
            close(restoreFocus: true)
            return true
        }
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            close(restoreFocus: true)
            return true
        }
        if mods == .command || mods == [.command, .shift] {
            switch event.charactersIgnoringModifiers {
            case "=", "+":
                zoom(by: 1)
                return true
            case "-" where mods == .command:
                zoom(by: -1)
                return true
            case "0" where mods == .command:
                zoom(by: nil)
                return true
            default:
                break
            }
        }
        if mods.isEmpty {
            switch event.keyCode {
            case 126: // Up arrow
                stepSelection(by: -1)
                return true
            case 125: // Down arrow
                stepSelection(by: 1)
                return true
            default:
                break
            }
            switch event.charactersIgnoringModifiers {
            case "[":
                stepSelection(by: -1)
                return true
            case "]":
                stepSelection(by: 1)
                return true
            default:
                break
            }
        }
        return false
    }

    private static func preferredFrame(in parentWindow: NSWindow?) -> NSRect {
        let screenFrame = (parentWindow?.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let referenceFrame = parentWindow?.frame ?? screenFrame

        let width = min(
            min(1280, screenFrame.width - 32),
            max(760, floor(referenceFrame.width * 0.86))
        )
        let height = min(
            min(840, screenFrame.height - 40),
            max(500, floor(referenceFrame.height * 0.84))
        )
        let rawX = referenceFrame.midX - width / 2
        let rawY = referenceFrame.midY - height / 2
        let margin: CGFloat = 16
        let clampedX = min(max(screenFrame.minX + margin, rawX), max(screenFrame.minX + margin, screenFrame.maxX - width - margin))
        let clampedY = min(max(screenFrame.minY + margin, rawY), max(screenFrame.minY + margin, screenFrame.maxY - height - margin))
        return NSRect(x: floor(clampedX), y: floor(clampedY), width: floor(width), height: floor(height))
    }
}
