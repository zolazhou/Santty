import AppKit

// MARK: - Sidebar Folder Tree Model (Lazygit-style)

enum AgentReviewSidebarRow: Equatable {
    case folder(path: String, displayName: String, depth: Int, isCollapsed: Bool, fileCount: Int)
    case file(fileIndex: Int, file: AgentTurnFileChange, displayName: String, depth: Int)
}

enum AgentReviewFileTree {
    private final class DirNode {
        var name: String
        var displayName: String
        var fullPath: String
        var dirs: [String: DirNode] = [:]
        var files: [(fileIndex: Int, file: AgentTurnFileChange, name: String)] = []

        init(name: String, fullPath: String) {
            self.name = name
            self.displayName = name
            self.fullPath = fullPath
        }

        var totalFileCount: Int {
            files.count + dirs.values.reduce(0) { $0 + $1.totalFileCount }
        }
    }

    static func normalizedComponents(for path: String) -> [String] {
        path.split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }
    }

    static func ancestorFolderPaths(for filePath: String) -> [String] {
        let components = normalizedComponents(for: filePath)
        guard components.count > 1 else { return [] }
        var result: [String] = []
        var prefix = ""
        for segment in components.dropLast() {
            prefix = prefix.isEmpty ? segment : "\(prefix)/\(segment)"
            result.append(prefix)
        }
        return result
    }

    static func matchesFilter(_ file: AgentTurnFileChange, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let terms = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return true }
        let searchable: String
        if let previous = file.previousPath, !previous.isEmpty {
            searchable = "\(file.path) \(previous)"
        } else {
            searchable = file.path
        }
        return terms.allSatisfy { searchable.localizedCaseInsensitiveContains($0) }
    }

    static func buildRows(
        files: [AgentTurnFileChange],
        filterQuery: String = "",
        collapsedFolderPaths: Set<String> = []
    ) -> [AgentReviewSidebarRow] {
        let isFiltering = !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let root = DirNode(name: "", fullPath: "")

        for (index, file) in files.enumerated() {
            guard matchesFilter(file, query: filterQuery) else { continue }
            let components = normalizedComponents(for: file.path)
            guard let fileName = components.last else {
                root.files.append((index, file, file.path))
                continue
            }
            var cursor = root
            var runningPath = ""
            for dirSegment in components.dropLast() {
                runningPath = runningPath.isEmpty ? dirSegment : "\(runningPath)/\(dirSegment)"
                if let existing = cursor.dirs[dirSegment] {
                    cursor = existing
                } else {
                    let created = DirNode(name: dirSegment, fullPath: runningPath)
                    cursor.dirs[dirSegment] = created
                    cursor = created
                }
            }
            cursor.files.append((index, file, fileName))
        }

        // Compress single-child folder chains (like lazygit's `docs/plans`)
        func compress(_ node: DirNode) {
            for child in node.dirs.values {
                while child.files.isEmpty && child.dirs.count == 1,
                      let onlySub = child.dirs.values.first {
                    child.displayName = "\(child.displayName)/\(onlySub.displayName)"
                    child.fullPath = onlySub.fullPath
                    child.dirs = onlySub.dirs
                    child.files = onlySub.files
                }
                compress(child)
            }
        }
        compress(root)

        var rows: [AgentReviewSidebarRow] = []

        func emitChildren(of node: DirNode, depth: Int) {
            // Files in this directory first (alphabetical), then subdirectories (alphabetical),
            // matching lazygit so root-level files stay visually grouped under their parent folder.
            let sortedFiles = node.files.sorted { lhs, rhs in
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.fileIndex < rhs.fileIndex
            }
            for item in sortedFiles {
                rows.append(.file(
                    fileIndex: item.fileIndex,
                    file: item.file,
                    displayName: item.name,
                    depth: depth
                ))
            }

            let sortedDirs = node.dirs.values.sorted { lhs, rhs in
                let cmp = lhs.displayName.localizedStandardCompare(rhs.displayName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.fullPath < rhs.fullPath
            }
            for dir in sortedDirs {
                let collapsed = !isFiltering && collapsedFolderPaths.contains(dir.fullPath)
                rows.append(.folder(
                    path: dir.fullPath,
                    displayName: dir.displayName,
                    depth: depth,
                    isCollapsed: collapsed,
                    fileCount: dir.totalFileCount
                ))
                if !collapsed {
                    emitChildren(of: dir, depth: depth + 1)
                }
            }
        }

        emitChildren(of: root, depth: 0)
        return rows
    }
}

// MARK: - Review Panel Window (Fullscreen Child Overlay like Image Preview)

@MainActor
private final class AgentTurnDiffReviewPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentView: NSView, initialRect: NSRect) {
        super.init(
            contentRect: initialRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        self.contentView = contentView
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true {
            return
        }
        super.sendEvent(event)
    }
}

// MARK: - Top Header Bar View

@MainActor
private final class AgentReviewHeaderBarView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

// MARK: - Filter Clear Control (Non-NSButton so top-bar button queries remain exact)

@MainActor
private final class AgentReviewFilterClearView: NSView {
    private let iconView = NSImageView()
    var onClear: (() -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.unregisterDraggedTypes()
        iconView.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear filter")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = SanttyColors.textTertiary
        addSubview(iconView)
        toolTip = "Clear filter (Esc)"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        iconView.frame = bounds
    }

    override func mouseDown(with event: NSEvent) {
        iconView.contentTintColor = SanttyColors.textPrimary
    }

    override func mouseUp(with event: NSEvent) {
        iconView.contentTintColor = SanttyColors.textTertiary
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClear?()
        }
    }
}

// MARK: - Draggable Sidebar Resize Handle

@MainActor
private final class AgentReviewSidebarResizeHandleView: NSView {
    private let dividerLine = NSView()
    private var isHovered = false
    private var isDragging = false
    private var dragStartWindowX: CGFloat = 0

    var onDragBegan: (() -> Void)?
    var onDragDelta: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        dividerLine.wantsLayer = true
        addSubview(dividerLine)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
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
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        isDragging = true
        dragStartWindowX = event.locationInWindow.x
        NSCursor.resizeLeftRight.set()
        updateAppearance()
        onDragBegan?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let deltaX = event.locationInWindow.x - dragStartWindowX
        onDragDelta?(deltaX)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        window?.invalidateCursorRects(for: self)
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isDragging {
                dividerLine.layer?.backgroundColor = AppAppearanceSettings.accentColor.withAlphaComponent(0.85).cgColor
            } else if isHovered {
                dividerLine.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.28).cgColor
            } else {
                dividerLine.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
            }
        }
    }

    override func layout() {
        super.layout()
        let lineW: CGFloat = (isDragging || isHovered) ? 2 : 1
        let lineX = floor((bounds.width - lineW) / 2)
        dividerLine.frame = NSRect(x: lineX, y: 0, width: lineW, height: bounds.height)
    }
}

// MARK: - Tree Indentation Guide Helper

private enum AgentReviewTreeMetrics {
    static let leadingPad: CGFloat = 8
    static let indentPerLevel: CGFloat = 14

    static func drawIndentGuides(depth: Int, in bounds: NSRect) {
        guard depth > 0 else { return }
        NSColor.white.withAlphaComponent(0.06).setFill()
        for level in 0..<depth {
            let x = leadingPad + CGFloat(level) * indentPerLevel + 5
            NSRect(x: x, y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
        }
    }
}

// MARK: - Sidebar Folder Row Cell

@MainActor
private final class AgentReviewFolderCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentReviewFolderCell")

    private let chevronView = NSImageView()
    private let folderIconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")

    private var depth: Int = 0
    private var isCollapsedFolder = false
    private var isHovered = false
    private var typography: AgentPaneTypography = .default

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6

        chevronView.unregisterDraggedTypes()
        chevronView.imageScaling = .scaleProportionallyDown
        addSubview(chevronView)

        folderIconView.unregisterDraggedTypes()
        folderIconView.imageScaling = .scaleProportionallyDown
        addSubview(folderIconView)

        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        addSubview(nameLabel)

        countLabel.alignment = .right
        countLabel.maximumNumberOfLines = 1
        addSubview(countLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    func configure(
        path: String,
        displayName: String,
        depth: Int,
        isCollapsed: Bool,
        fileCount: Int,
        typography: AgentPaneTypography
    ) {
        self.depth = depth
        self.isCollapsedFolder = isCollapsed
        self.typography = typography
        let scheme = MarkdownColorScheme.current

        let chevronSymbol = isCollapsed ? "chevron.right" : "chevron.down"
        chevronView.image = NSImage(systemSymbolName: chevronSymbol, accessibilityDescription: isCollapsed ? "Collapsed folder" : "Expanded folder")?
            .withSymbolConfiguration(.init(pointSize: 8.5, weight: .semibold))
        chevronView.contentTintColor = SanttyColors.textTertiary

        let folderSymbol = isCollapsed ? "folder" : "folder.fill"
        folderIconView.image = NSImage(systemSymbolName: folderSymbol, accessibilityDescription: "Folder")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        folderIconView.contentTintColor = SanttyColors.textSecondary

        nameLabel.font = typography.codeFont(ofSize: max(10.5, typography.codeHeaderFontSize), weight: .medium)
        nameLabel.textColor = scheme.primaryText.withAlphaComponent(0.76)
        nameLabel.stringValue = displayName

        countLabel.font = typography.monospacedDigitFont(ofSize: max(9.5, typography.codeHeaderFontSize - 1), weight: .regular)
        countLabel.textColor = SanttyColors.textTertiary
        countLabel.stringValue = isCollapsed ? "\(fileCount)" : ""
        countLabel.isHidden = !isCollapsed

        toolTip = path
        updateAppearance()
        needsDisplay = true
        needsLayout = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        AgentReviewTreeMetrics.drawIndentGuides(depth: depth, in: bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered
                ? NSColor.white.withAlphaComponent(0.05).cgColor
                : NSColor.clear.cgColor
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let baseX = AgentReviewTreeMetrics.leadingPad + CGFloat(depth) * AgentReviewTreeMetrics.indentPerLevel

        let chevronSize: CGFloat = 10
        chevronView.frame = NSRect(x: baseX, y: floor((h - chevronSize) / 2), width: chevronSize, height: chevronSize)

        let folderSize: CGFloat = 13
        folderIconView.frame = NSRect(x: chevronView.frame.maxX + 3, y: floor((h - folderSize) / 2), width: folderSize, height: folderSize)

        let trailingLimit: CGFloat
        if !countLabel.isHidden {
            let countSize = countLabel.attributedStringValue.size()
            let countW = ceil(countSize.width) + 4
            let countH = max(13, ceil(countSize.height) + 2)
            countLabel.frame = NSRect(
                x: max(folderIconView.frame.maxX + 6, bounds.width - 8 - countW),
                y: floor((h - countH) / 2),
                width: countW,
                height: countH
            )
            trailingLimit = countLabel.frame.minX - 6
        } else {
            countLabel.frame = .zero
            trailingLimit = bounds.width - 8
        }

        let nameX = folderIconView.frame.maxX + 5
        let nameH = max(15, ceil(nameLabel.attributedStringValue.size().height) + 2)
        nameLabel.frame = NSRect(
            x: nameX,
            y: floor((h - nameH) / 2),
            width: max(20, trailingLimit - nameX),
            height: nameH
        )
    }

    static func rowHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(24, ceil(25 * typography.chromeScale))
    }
}

// MARK: - Sidebar File Row Cell (Lazygit-style Compact Tree Leaf)

@MainActor
private final class AgentReviewFileListCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentReviewFileListCell")

    private let selectionAccentView = NSView()
    private let kindLabel = NSTextField(labelWithString: "")
    private let fileIconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")

    private var depth: Int = 0
    private var isSelectedRow = false
    private var isHovered = false
    private var typography: AgentPaneTypography = .default

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6

        selectionAccentView.wantsLayer = true
        selectionAccentView.layer?.cornerRadius = 1.5
        selectionAccentView.isHidden = true
        addSubview(selectionAccentView)

        kindLabel.alignment = .center
        kindLabel.maximumNumberOfLines = 1
        addSubview(kindLabel)

        fileIconView.unregisterDraggedTypes()
        fileIconView.imageScaling = .scaleProportionallyDown
        addSubview(fileIconView)

        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        addSubview(nameLabel)

        statsLabel.alignment = .right
        statsLabel.lineBreakMode = .byClipping
        statsLabel.maximumNumberOfLines = 1
        addSubview(statsLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    func configure(
        file: AgentTurnFileChange,
        displayName: String,
        depth: Int,
        isSelected: Bool,
        typography: AgentPaneTypography
    ) {
        self.depth = depth
        self.isSelectedRow = isSelected
        self.typography = typography
        let scheme = MarkdownColorScheme.current

        kindLabel.font = typography.codeFont(ofSize: max(9.5, typography.codeHeaderFontSize - 0.5), weight: .semibold)
        kindLabel.stringValue = file.kind.shortBadge
        kindLabel.textColor = Self.kindColor(file.kind, scheme: scheme)

        let iconSize = max(12, ceil(typography.codeHeaderFontSize * 1.15))
        fileIconView.image = AgentFileIconRenderer.image(
            for: AgentFileIconKind.resolve(for: file.path),
            pointSize: iconSize
        )

        nameLabel.font = typography.codeFont(ofSize: max(11, typography.codeHeaderFontSize), weight: isSelected ? .semibold : .medium)
        nameLabel.textColor = isSelected ? scheme.primaryText : scheme.primaryText.withAlphaComponent(0.88)
        nameLabel.stringValue = displayName.isEmpty ? file.path : displayName

        if file.isBinary {
            statsLabel.attributedStringValue = NSAttributedString(
                string: "BIN",
                attributes: [
                    .font: typography.codeFont(ofSize: max(9.5, typography.codeHeaderFontSize - 0.8), weight: .medium),
                    .foregroundColor: SanttyColors.textTertiary,
                ]
            )
        } else {
            statsLabel.attributedStringValue = AgentDiffViewerView.attributedStats(
                file.stats,
                fontSize: max(9.5, typography.codeHeaderFontSize - 0.8),
                typography: typography,
                scheme: scheme
            )
        }

        selectionAccentView.isHidden = !isSelected
        if file.kind == .renamed, let prev = file.previousPath, !prev.isEmpty {
            toolTip = "\(prev) → \(file.path)"
        } else {
            toolTip = file.path
        }
        updateAppearance()
        needsDisplay = true
        needsLayout = true
    }

    private static func kindColor(_ kind: AgentTurnFileChangeKind, scheme: MarkdownColorScheme) -> NSColor {
        switch kind {
        case .added: scheme.diffAddedText
        case .modified: NSColor(srgbRed: 0.90, green: 0.72, blue: 0.36, alpha: 0.92)
        case .deleted: scheme.diffRemovedText
        case .renamed: scheme.link
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        AgentReviewTreeMetrics.drawIndentGuides(depth: depth, in: bounds)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedRow {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
            selectionAccentView.layer?.backgroundColor = AppAppearanceSettings.accentColor.cgColor
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        selectionAccentView.frame = NSRect(x: 2, y: 5, width: 3, height: max(12, h - 10))

        let baseX = AgentReviewTreeMetrics.leadingPad
            + CGFloat(depth) * AgentReviewTreeMetrics.indentPerLevel
            + (depth > 0 ? 4 : 2)

        let kindW: CGFloat = 13
        let kindH: CGFloat = 15
        kindLabel.frame = NSRect(x: baseX, y: floor((h - kindH) / 2), width: kindW, height: kindH)

        let iconSize = max(12, ceil(typography.codeHeaderFontSize * 1.15))
        fileIconView.frame = NSRect(x: kindLabel.frame.maxX + 4, y: floor((h - iconSize) / 2), width: iconSize, height: iconSize)

        let nameX = fileIconView.frame.maxX + 5
        let statsSize = statsLabel.attributedStringValue.size()
        let rawStatsW = statsSize.width > 0 ? ceil(statsSize.width) + 4 : 0
        let showStats = rawStatsW > 0 && (bounds.width - nameX - rawStatsW - 14) >= 56
        let statsH = max(13, ceil(statsSize.height) + 2)

        let trailingLimit: CGFloat
        if showStats {
            statsLabel.isHidden = false
            statsLabel.frame = NSRect(
                x: bounds.width - 8 - rawStatsW,
                y: floor((h - statsH) / 2),
                width: rawStatsW,
                height: statsH
            )
            trailingLimit = statsLabel.frame.minX - 6
        } else {
            statsLabel.isHidden = true
            statsLabel.frame = .zero
            trailingLimit = bounds.width - 8
        }

        let nameH = max(15, ceil(nameLabel.attributedStringValue.size().height) + 2)
        nameLabel.frame = NSRect(
            x: nameX,
            y: floor((h - nameH) / 2),
            width: max(20, trailingLimit - nameX),
            height: nameH
        )
    }

    static func rowHeight(for typography: AgentPaneTypography) -> CGFloat {
        max(26, ceil(27 * typography.chromeScale))
    }
}

// MARK: - Review Panel Content View

@MainActor
final class AgentTurnDiffReviewContentView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private static let minSidebarWidth: CGFloat = 180
    private static let minDetailWidth: CGFloat = 320
    private static var rememberedSidebarWidth: CGFloat?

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
    private let filterContainerView = FlippedContainerView()
    private let filterIconView = NSImageView()
    private let filterTextField = NSTextField()
    private let filterClearView = AgentReviewFilterClearView()
    private let sidebarScrollView = NSScrollView()
    private let sidebarTableView = NSTableView()
    private let sidebarEmptyFilterLabel = NSTextField(labelWithString: "No matching files")
    private let sidebarResizeHandle = AgentReviewSidebarResizeHandleView()

    private let diffViewer = AgentDiffViewerView(presentationStyle: .reviewPane)
    private let emptyDiffContainer = FlippedContainerView()
    private let emptyDiffIconView = NSImageView()
    private let emptyDiffTitleLabel = NSTextField(labelWithString: "")
    private let emptyDiffDetailLabel = NSTextField(wrappingLabelWithString: "")

    private let summary: AgentTurnChangesSummary
    private var typography: AgentPaneTypography
    private(set) var selectedFileIndex: Int = 0
    private(set) var sidebarRows: [AgentReviewSidebarRow] = []
    private(set) var filterQuery: String = ""
    private var collapsedFolderPaths: Set<String> = []
    private var customSidebarWidth: CGFloat?
    private var dragStartSidebarWidth: CGFloat = 260
    private var renderedFileIndex: Int?
    private var copyResetWorkItem: DispatchWorkItem?

    var onClose: (() -> Void)?
    var onOpenFile: ((AgentTurnFileChange) -> Void)? {
        didSet {
            updateOpenFileButtonVisibility()
            needsLayout = true
        }
    }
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
    var currentSidebarWidth: CGFloat { resolvedSidebarWidth(forTotalWidth: bounds.width) }
    var diffVerticalScrollOffset: CGFloat { diffViewer.verticalScrollOffset }

    var isFilterFocused: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === filterTextField { return true }
        if let textView = responder as? NSTextView, textView.delegate === filterTextField {
            return true
        }
        return false
    }

    var isFilterComposingIME: Bool {
        guard let textView = window?.firstResponder as? NSTextView,
              textView.delegate === filterTextField else {
            return false
        }
        return textView.hasMarkedText()
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    init(
        summary: AgentTurnChangesSummary,
        initialFileIndex: Int,
        typography: AgentPaneTypography
    ) {
        self.summary = summary
        self.typography = typography
        self.customSidebarWidth = Self.rememberedSidebarWidth
        let clamped = summary.files.isEmpty ? 0 : min(max(0, initialFileIndex), summary.files.count - 1)
        self.selectedFileIndex = clamped
        super.init(frame: NSRect(x: 0, y: 0, width: 1020, height: 680))

        wantsLayer = true
        layer?.cornerRadius = 0
        layer?.masksToBounds = true

        configureSubviews()
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateAppearance),
            name: AppAppearanceSettings.didChangeNotification, object: nil
        )
        rebuildSidebarRows()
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
        titleIconView.contentTintColor = SanttyColors.textSecondary
        topBar.addSubview(titleIconView)

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = SanttyColors.textPrimary
        titleLabel.maximumNumberOfLines = 1
        topBar.addSubview(titleLabel)

        fileCountLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        fileCountLabel.textColor = SanttyColors.textSecondary
        fileCountLabel.maximumNumberOfLines = 1
        topBar.addSubview(fileCountLabel)

        totalStatsLabel.lineBreakMode = .byClipping
        totalStatsLabel.maximumNumberOfLines = 1
        topBar.addSubview(totalStatsLabel)

        configureActionButton(openFileButton, action: #selector(openFileTapped))
        openFileButton.toolTip = "Open File (↵)"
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
        closeButton.contentTintColor = SanttyColors.textSecondary
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.toolTip = "Close (Esc)"
        topBar.addSubview(closeButton)

        sidebarBackgroundView.wantsLayer = true
        addSubview(sidebarBackgroundView)

        // Sidebar filter bar (above file list)
        filterContainerView.wantsLayer = true
        filterContainerView.layer?.cornerRadius = 7
        addSubview(filterContainerView)

        filterIconView.unregisterDraggedTypes()
        filterIconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Filter files")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        filterIconView.imageScaling = .scaleProportionallyDown
        filterIconView.contentTintColor = SanttyColors.textTertiary
        filterContainerView.addSubview(filterIconView)

        filterTextField.isBordered = false
        filterTextField.drawsBackground = false
        filterTextField.focusRingType = .none
        filterTextField.textColor = SanttyColors.textPrimary
        filterTextField.placeholderString = "Filter files… (/)"
        filterTextField.lineBreakMode = .byClipping
        filterTextField.usesSingleLineMode = true
        filterTextField.cell?.isScrollable = true
        filterTextField.delegate = self
        filterContainerView.addSubview(filterTextField)

        filterClearView.isHidden = true
        filterClearView.onClear = { [weak self] in
            self?.setFilterQuery("")
            self?.unfocusFilterField()
        }
        filterContainerView.addSubview(filterClearView)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("reviewFiles"))
        column.resizingMask = .autoresizingMask
        sidebarTableView.addTableColumn(column)
        sidebarTableView.headerView = nil
        sidebarTableView.style = .plain
        sidebarTableView.backgroundColor = .clear
        sidebarTableView.selectionHighlightStyle = .none
        sidebarTableView.intercellSpacing = NSSize(width: 0, height: 1)
        sidebarTableView.focusRingType = .none
        sidebarTableView.dataSource = self
        sidebarTableView.delegate = self
        sidebarTableView.target = self
        sidebarTableView.action = #selector(sidebarTableClicked)
        sidebarTableView.doubleAction = #selector(sidebarTableDoubleClicked)

        sidebarScrollView.drawsBackground = false
        sidebarScrollView.contentView.drawsBackground = false
        sidebarScrollView.borderType = .noBorder
        sidebarScrollView.hasVerticalScroller = true
        sidebarScrollView.hasHorizontalScroller = false
        sidebarScrollView.autohidesScrollers = true
        sidebarScrollView.scrollerStyle = .overlay
        sidebarScrollView.documentView = sidebarTableView
        addSubview(sidebarScrollView)

        sidebarEmptyFilterLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        sidebarEmptyFilterLabel.textColor = SanttyColors.textTertiary
        sidebarEmptyFilterLabel.alignment = .center
        sidebarEmptyFilterLabel.isHidden = true
        addSubview(sidebarEmptyFilterLabel)

        addSubview(diffViewer)

        emptyDiffContainer.isHidden = true
        addSubview(emptyDiffContainer)

        emptyDiffIconView.unregisterDraggedTypes()
        emptyDiffIconView.imageScaling = .scaleProportionallyUpOrDown
        emptyDiffContainer.addSubview(emptyDiffIconView)

        emptyDiffTitleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        emptyDiffTitleLabel.textColor = SanttyColors.textPrimary
        emptyDiffTitleLabel.alignment = .center
        emptyDiffTitleLabel.lineBreakMode = .byTruncatingMiddle
        emptyDiffContainer.addSubview(emptyDiffTitleLabel)

        emptyDiffDetailLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptyDiffDetailLabel.textColor = SanttyColors.textSecondary
        emptyDiffDetailLabel.alignment = .center
        emptyDiffContainer.addSubview(emptyDiffDetailLabel)

        // Add resize handle last so its 8pt hit rect sits cleanly above sidebar & detail edges.
        sidebarResizeHandle.onDragBegan = { [weak self] in
            guard let self else { return }
            self.dragStartSidebarWidth = self.currentSidebarWidth
        }
        sidebarResizeHandle.onDragDelta = { [weak self] deltaX in
            guard let self else { return }
            let next = self.dragStartSidebarWidth + deltaX
            self.setSidebarWidth(next, persist: true)
        }
        sidebarResizeHandle.onDoubleClick = { [weak self] in
            guard let self else { return }
            self.customSidebarWidth = nil
            Self.rememberedSidebarWidth = nil
            self.needsLayout = true
            self.layoutSubtreeIfNeeded()
        }
        addSubview(sidebarResizeHandle)
    }

    private func configureActionButton(_ button: NSButton, action: Selector) {
        button.isBordered = false
        button.refusesFirstResponder = true
        button.wantsLayer = true
        button.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        button.contentTintColor = SanttyColors.textPrimary
        button.target = self
        button.action = action
    }

    // MARK: - Sidebar Width Resizing

    private func defaultSidebarWidth(forTotalWidth totalWidth: CGFloat) -> CGFloat {
        min(300, max(220, floor(totalWidth * 0.24)))
    }

    private func resolvedSidebarWidth(forTotalWidth totalWidth: CGFloat) -> CGFloat {
        let maxW = max(
            Self.minSidebarWidth,
            min(floor(totalWidth * 0.55), totalWidth - Self.minDetailWidth)
        )
        let desired = customSidebarWidth ?? defaultSidebarWidth(forTotalWidth: totalWidth)
        return min(maxW, max(Self.minSidebarWidth, floor(desired)))
    }

    func setSidebarWidth(_ width: CGFloat, persist: Bool = false) {
        let maxW = max(
            Self.minSidebarWidth,
            min(floor(bounds.width * 0.55), bounds.width - Self.minDetailWidth)
        )
        let clamped = min(maxW, max(Self.minSidebarWidth, floor(width)))
        customSidebarWidth = clamped
        if persist {
            Self.rememberedSidebarWidth = clamped
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    // MARK: - Tree & Filter Management

    private var visibleFileIndices: [Int] {
        sidebarRows.compactMap { row in
            if case let .file(index, _, _, _) = row {
                return index
            }
            return nil
        }
    }

    private func tableRowIndex(forFileIndex fileIndex: Int) -> Int? {
        sidebarRows.firstIndex { row in
            if case let .file(index, _, _, _) = row {
                return index == fileIndex
            }
            return false
        }
    }

    private func rebuildSidebarRows() {
        sidebarRows = AgentReviewFileTree.buildRows(
            files: summary.files,
            filterQuery: filterQuery,
            collapsedFolderPaths: collapsedFolderPaths
        )
        let hasActiveFilter = !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        filterClearView.isHidden = filterQuery.isEmpty
        sidebarEmptyFilterLabel.isHidden = !(hasActiveFilter && sidebarRows.isEmpty)
        sidebarTableView.reloadData()
        updateHeaderSummary()
        needsLayout = true
    }

    func setFilterQuery(_ query: String) {
        guard filterQuery != query else { return }
        filterQuery = query
        if filterTextField.stringValue != query {
            filterTextField.stringValue = query
        }
        rebuildSidebarRows()

        let visibleFiles = visibleFileIndices
        if visibleFiles.isEmpty {
            renderedFileIndex = nil
            renderEmptyFilterState()
        } else if !visibleFiles.contains(selectedFileIndex), let first = visibleFiles.first {
            selectFile(at: first)
        } else {
            syncSidebarSelectionRow()
            renderSelectedFile(resetScroll: false)
        }
    }

    func focusFilterField() {
        window?.makeFirstResponder(filterTextField)
        filterTextField.currentEditor()?.selectAll(nil)
        updateFilterFieldFocusAppearance()
    }

    func unfocusFilterField() {
        if isFilterFocused {
            window?.makeFirstResponder(self)
        }
        updateFilterFieldFocusAppearance()
    }

    func toggleFolder(path: String) {
        if collapsedFolderPaths.contains(path) {
            collapsedFolderPaths.remove(path)
        } else {
            collapsedFolderPaths.insert(path)
        }
        rebuildSidebarRows()
        syncSidebarSelectionRow()
    }

    private func updateHeaderSummary() {
        titleLabel.font = typography.bodyFont(ofSize: typography.chromeScaled(13), weight: .semibold)
        fileCountLabel.font = typography.bodyFont(ofSize: typography.chromeScaled(12), weight: .regular)
        filterTextField.font = typography.bodyFont(ofSize: typography.chromeScaled(12), weight: .regular)
        sidebarEmptyFilterLabel.font = typography.bodyFont(ofSize: typography.chromeScaled(12), weight: .regular)
        emptyDiffTitleLabel.font = typography.bodyFont(ofSize: typography.scaled(14), weight: .semibold)
        emptyDiffDetailLabel.font = typography.bodyFont(ofSize: typography.scaled(12), weight: .regular)
        openFileButton.font = typography.bodyFont(ofSize: typography.chromeScaled(11.5), weight: .medium)
        copyAllButton.font = typography.bodyFont(ofSize: typography.chromeScaled(11.5), weight: .medium)
        commitButton.font = typography.bodyFont(ofSize: typography.chromeScaled(11.5), weight: .medium)

        let total = summary.fileCount
        let isFiltering = !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isFiltering {
            let matched = visibleFileIndices.count
            fileCountLabel.stringValue = "·  \(matched) / \(total) files"
        } else {
            fileCountLabel.stringValue = total == 1 ? "·  1 file" : "·  \(total) files"
        }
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
        if !sidebarRows.isEmpty {
            sidebarTableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<sidebarRows.count))
        }
        renderSelectedFile(resetScroll: false)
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
        let didChangeFile = renderedFileIndex != clamped
        selectedFileIndex = clamped

        // Expand any collapsed ancestor folders so the selected file is visible in the tree.
        let ancestors = AgentReviewFileTree.ancestorFolderPaths(for: summary.files[clamped].path)
        var expandedAny = false
        for ancestor in ancestors where collapsedFolderPaths.remove(ancestor) != nil {
            expandedAny = true
        }
        if expandedAny {
            rebuildSidebarRows()
        } else {
            sidebarTableView.reloadData()
        }

        syncSidebarSelectionRow()
        renderSelectedFile(resetScroll: didChangeFile)
        needsLayout = true
    }

    private func syncSidebarSelectionRow() {
        if let rowIndex = tableRowIndex(forFileIndex: selectedFileIndex) {
            sidebarTableView.selectRowIndexes(IndexSet(integer: rowIndex), byExtendingSelection: false)
            sidebarTableView.scrollRowToVisible(rowIndex)
        } else {
            sidebarTableView.deselectAll(nil)
        }
    }

    func stepSelection(by delta: Int) {
        let visibleFiles = visibleFileIndices
        guard !visibleFiles.isEmpty else { return }
        if let currentPos = visibleFiles.firstIndex(of: selectedFileIndex) {
            let count = visibleFiles.count
            let nextPos = ((currentPos + delta) % count + count) % count
            selectFile(at: visibleFiles[nextPos])
        } else {
            let fallback = delta >= 0 ? visibleFiles[0] : visibleFiles[visibleFiles.count - 1]
            selectFile(at: fallback)
        }
    }

    func scrollCurrentFile(byLines lineDelta: CGFloat) {
        guard !diffViewer.isHidden else { return }
        diffViewer.scrollVertically(byLines: lineDelta)
    }

    @discardableResult
    func openSelectedFile() -> Bool {
        guard summary.files.indices.contains(selectedFileIndex) else { return false }
        let isFiltering = !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isFiltering, !visibleFileIndices.contains(selectedFileIndex) {
            return false
        }
        let file = summary.files[selectedFileIndex]
        guard file.kind != .deleted, let onOpenFile else { return false }
        onOpenFile(file)
        return true
    }

    private func updateOpenFileButtonVisibility() {
        guard summary.files.indices.contains(selectedFileIndex) else {
            openFileButton.isHidden = true
            return
        }
        let isFiltering = !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isFiltering, !visibleFileIndices.contains(selectedFileIndex) {
            openFileButton.isHidden = true
            return
        }
        let file = summary.files[selectedFileIndex]
        openFileButton.isHidden = (file.kind == .deleted) || onOpenFile == nil
    }

    private func renderEmptyFilterState() {
        diffViewer.isHidden = true
        emptyDiffContainer.isHidden = false
        emptyDiffIconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "No matching files")?
            .withSymbolConfiguration(.init(pointSize: 28, weight: .regular))
        emptyDiffIconView.contentTintColor = SanttyColors.textTertiary
        emptyDiffTitleLabel.stringValue = "No matching files"
        emptyDiffDetailLabel.stringValue = "Try a different filter or press Esc to clear."
        openFileButton.isHidden = true
        needsLayout = true
    }

    private func renderSelectedFile(resetScroll: Bool) {
        guard summary.files.indices.contains(selectedFileIndex) else { return }
        let file = summary.files[selectedFileIndex]
        renderedFileIndex = selectedFileIndex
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
        if resetScroll {
            diffViewer.scrollToTop()
        }
    }

    private func showPlaceholder(for file: AgentTurnFileChange, detail: String) {
        diffViewer.isHidden = true
        emptyDiffContainer.isHidden = false
        emptyDiffIconView.contentTintColor = nil
        emptyDiffIconView.image = AgentFileIconRenderer.image(
            for: AgentFileIconKind.resolve(for: file.path),
            pointSize: 32
        )
        emptyDiffTitleLabel.stringValue = file.path
        emptyDiffDetailLabel.stringValue = detail
    }

    @objc private func openFileTapped() {
        openSelectedFile()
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

    @objc private func sidebarTableClicked() {
        let clickedRow = sidebarTableView.clickedRow
        guard sidebarRows.indices.contains(clickedRow) else { return }
        switch sidebarRows[clickedRow] {
        case let .folder(path, _, _, _, _):
            toggleFolder(path: path)
            unfocusFilterField()
        case let .file(fileIndex, _, _, _):
            selectFile(at: fileIndex)
            unfocusFilterField()
        }
    }

    @objc private func sidebarTableDoubleClicked() {
        let clickedRow = sidebarTableView.clickedRow
        guard sidebarRows.indices.contains(clickedRow) else { return }
        if case let .file(fileIndex, _, _, _) = sidebarRows[clickedRow] {
            selectFile(at: fileIndex)
            openSelectedFile()
        }
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        updateFilterFieldFocusAppearance()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        updateFilterFieldFocusAppearance()
    }

    func controlTextDidChange(_ obj: Notification) {
        setFilterQuery(filterTextField.stringValue)
    }

    // MARK: - Appearance & Layout

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateFilterFieldFocusAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let focused = isFilterFocused
            filterContainerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(focused ? 0.08 : 0.05).cgColor
            filterContainerView.layer?.borderWidth = 1
            filterContainerView.layer?.borderColor = focused
                ? AppAppearanceSettings.accentColor.withAlphaComponent(0.6).cgColor
                : NSColor.white.withAlphaComponent(0.10).cgColor
        }
    }

    @objc private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = 0
            layer?.borderColor = nil
            darkTintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.90).cgColor
            topBar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.03).cgColor
            topDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.09).cgColor
            sidebarBackgroundView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.025).cgColor
            sidebarResizeHandle.updateAppearance()

            for button in topBarButtons + diffViewer.reviewButtons {
                button.updateGlassBezel()
                button.layer?.backgroundColor = button.isBordered ? nil : NSColor.white.withAlphaComponent(0.07).cgColor
                button.layer?.borderWidth = button.isBordered ? 0 : 1
                button.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            }
        }
        updateFilterFieldFocusAppearance()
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
        var rightCursor = bounds.width - 14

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
        titleIconView.frame = NSRect(x: 16, y: floor((headerH - iconSize) / 2), width: iconSize, height: iconSize)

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
        let sidebarW = resolvedSidebarWidth(forTotalWidth: bounds.width)

        sidebarBackgroundView.frame = NSRect(x: 0, y: bodyY, width: sidebarW, height: bodyH)

        // Filter bar at top of sidebar
        let filterMarginX: CGFloat = 8
        let filterTopY = bodyY + 8
        let filterH: CGFloat = max(28, ceil(28 * typography.chromeScale))
        filterContainerView.frame = NSRect(
            x: filterMarginX,
            y: filterTopY,
            width: max(80, sidebarW - filterMarginX * 2),
            height: filterH
        )
        let searchIconSize: CGFloat = 12
        filterIconView.frame = NSRect(
            x: 8,
            y: floor((filterH - searchIconSize) / 2),
            width: searchIconSize,
            height: searchIconSize
        )
        let clearSize: CGFloat = 14
        let clearRightPad: CGFloat = 7
        filterClearView.frame = NSRect(
            x: filterContainerView.bounds.width - clearSize - clearRightPad,
            y: floor((filterH - clearSize) / 2),
            width: clearSize,
            height: clearSize
        )
        let fieldX = filterIconView.frame.maxX + 6
        let fieldRight = filterClearView.isHidden ? (filterContainerView.bounds.width - 8) : (filterClearView.frame.minX - 4)
        let fieldH = max(17, ceil(filterTextField.font?.ascender ?? 12) + ceil(abs(filterTextField.font?.descender ?? 3)) + 3)
        filterTextField.frame = NSRect(
            x: fieldX,
            y: floor((filterH - fieldH) / 2),
            width: max(20, fieldRight - fieldX),
            height: fieldH
        )

        // Sidebar file tree list below filter bar
        let listY = filterContainerView.frame.maxY + 6
        let listH = max(40, bounds.height - listY - 6)
        sidebarScrollView.frame = NSRect(x: 6, y: listY, width: max(100, sidebarW - 12), height: listH)
        if let col = sidebarTableView.tableColumns.first {
            col.width = max(80, sidebarScrollView.contentSize.width)
        }
        sidebarEmptyFilterLabel.frame = NSRect(
            x: 12,
            y: listY + 24,
            width: max(40, sidebarW - 24),
            height: 20
        )

        // Draggable resize handle centered on the 1pt boundary at x = sidebarW
        let handleW: CGFloat = 8
        sidebarResizeHandle.frame = NSRect(x: sidebarW - floor(handleW / 2), y: bodyY, width: handleW, height: bodyH)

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
        sidebarRows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard sidebarRows.indices.contains(row) else {
            return AgentReviewFileListCellView.rowHeight(for: typography)
        }
        switch sidebarRows[row] {
        case .folder:
            return AgentReviewFolderCellView.rowHeight(for: typography)
        case .file:
            return AgentReviewFileListCellView.rowHeight(for: typography)
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard sidebarRows.indices.contains(row) else { return false }
        if case .file = sidebarRows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard sidebarRows.indices.contains(row) else { return nil }
        switch sidebarRows[row] {
        case let .folder(path, displayName, depth, isCollapsed, fileCount):
            let cell = (tableView.makeView(withIdentifier: AgentReviewFolderCellView.reuseID, owner: self) as? AgentReviewFolderCellView)
                ?? AgentReviewFolderCellView()
            cell.identifier = AgentReviewFolderCellView.reuseID
            cell.configure(
                path: path,
                displayName: displayName,
                depth: depth,
                isCollapsed: isCollapsed,
                fileCount: fileCount,
                typography: typography
            )
            return cell

        case let .file(fileIndex, file, displayName, depth):
            let cell = (tableView.makeView(withIdentifier: AgentReviewFileListCellView.reuseID, owner: self) as? AgentReviewFileListCellView)
                ?? AgentReviewFileListCellView()
            cell.identifier = AgentReviewFileListCellView.reuseID
            cell.configure(
                file: file,
                displayName: displayName,
                depth: depth,
                isSelected: fileIndex == selectedFileIndex,
                typography: typography
            )
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = sidebarTableView.selectedRow
        guard sidebarRows.indices.contains(row),
              case let .file(fileIndex, _, _, _) = sidebarRows[row],
              fileIndex != selectedFileIndex else {
            return
        }
        selectFile(at: fileIndex)
    }
}

// MARK: - Controller

/// Presents a fullscreen multi-file Diff Review overlay (like the image viewer) for a completed Native Agent turn.
/// Supports lazygit-style folder tree sidebar with filtering & drag resizing, keyboard navigation
/// (`j`/`k`/`↑`/`↓` switch files, `Shift+J`/`K` scroll diff, `Enter` open file, `/` filter),
/// zoom (`⌘+`/`⌘-`/`⌘0`), patch copying, and clean `Esc`/`⌘W` dismissal restoring focus to the Composer.
@MainActor
final class AgentTurnDiffReviewController: NSObject, NSWindowDelegate {
    private static let shiftScrollLineStep: CGFloat = 5
    private static let halfPageScrollLineStep: CGFloat = 14
    private static let pageScrollLineStep: CGFloat = 18

    private let panel: AgentTurnDiffReviewPanel
    let contentView: AgentTurnDiffReviewContentView
    private weak var parentWindow: NSWindow?
    private weak var previousFirstResponder: NSResponder?
    private var windowObservers: [NSObjectProtocol] = []
    private var isClosing = false

    let summary: AgentTurnChangesSummary
    var onClose: (() -> Void)?

    var isShown: Bool { panel.isVisible }
    var selectedFileIndex: Int { contentView.selectedFileIndex }
    var panelFrameForTesting: NSRect { panel.frame }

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
        let initialRect = NSRect(x: 0, y: 0, width: 1020, height: 680)
        self.panel = AgentTurnDiffReviewPanel(
            contentView: contentView,
            initialRect: initialRect
        )
        super.init()

        panel.delegate = self
        panel.onKeyDown = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
        contentView.onClose = { [weak self] in
            self?.close(restoreFocus: true)
        }
        if let onOpenFile {
            contentView.onOpenFile = { [weak self] file in
                onOpenFile(file)
                self?.close(restoreFocus: false)
            }
        }
        contentView.onCommit = onCommit
    }

    func show(in parentWindow: NSWindow?) {
        let resolvedParent = parentWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        self.parentWindow = resolvedParent
        let frame = Self.preferredFrame(in: resolvedParent)

        panel.setFrame(frame, display: false)
        contentView.frame = NSRect(origin: .zero, size: frame.size)
        contentView.autoresizingMask = [.width, .height]
        contentView.needsLayout = true
        contentView.layoutSubtreeIfNeeded()

        isClosing = false
        if let resolvedParent {
            panel.level = resolvedParent.level
            if resolvedParent.isVisible {
                resolvedParent.addChildWindow(panel, ordered: .above)
            }
            panel.setFrame(resolvedParent.frame, display: true)
            installWindowObservers(for: resolvedParent)
            panel.alphaValue = 0
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(contentView)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = 1
            }
        } else {
            panel.level = .floating
            panel.alphaValue = 1
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(contentView)
        }
    }

    func selectFile(at index: Int) {
        contentView.selectFile(at: index)
    }

    func stepSelection(by delta: Int) {
        contentView.stepSelection(by: delta)
    }

    func scrollCurrentFile(byLines lineDelta: CGFloat) {
        contentView.scrollCurrentFile(byLines: lineDelta)
    }

    @discardableResult
    func openSelectedFile() -> Bool {
        contentView.openSelectedFile()
    }

    func setFilterQuery(_ query: String) {
        contentView.setFilterQuery(query)
    }

    func zoom(by delta: CGFloat?) {
        contentView.applyTypography(contentView.currentTypography.zoomed(by: delta))
    }

    func close(restoreFocus: Bool = true) {
        guard !isClosing else { return }
        isClosing = true
        removeWindowObservers()

        let targetWindow = parentWindow
        let targetResponder = previousFirstResponder
        let closeCallback = onClose
        onClose = nil

        if panel.isVisible || panel.parent != nil {
            panel.delegate = nil
            panel.onKeyDown = nil
            targetWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
        }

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
        let loweredChar = event.charactersIgnoringModifiers?.lowercased()

        // Global shortcuts that work regardless of filter focus
        if mods == .command, loweredChar == "w" {
            close(restoreFocus: true)
            return true
        }
        if mods == .command, loweredChar == "f" {
            contentView.focusFilterField()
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

        // When typing inside the sidebar filter box, let normal text input pass through.
        if contentView.isFilterFocused {
            if event.keyCode == 53 { // Escape
                if contentView.isFilterComposingIME { return false }
                if !contentView.filterQuery.isEmpty {
                    contentView.setFilterQuery("")
                }
                contentView.unfocusFilterField()
                return true
            }
            if mods.isEmpty, event.keyCode == 36 || event.keyCode == 76 { // Return / Numpad Enter
                if contentView.isFilterComposingIME { return false }
                contentView.unfocusFilterField()
                return true
            }
            if mods.isEmpty, event.keyCode == 126 { // Up arrow
                stepSelection(by: -1)
                return true
            }
            if mods.isEmpty, event.keyCode == 125 { // Down arrow
                stepSelection(by: 1)
                return true
            }
            return false
        }

        // Standard review navigation mode (lazygit-style)
        if event.keyCode == 53 { // Escape
            if !contentView.filterQuery.isEmpty {
                contentView.setFilterQuery("")
                return true
            }
            close(restoreFocus: true)
            return true
        }

        if mods == .shift {
            switch loweredChar {
            case "j":
                scrollCurrentFile(byLines: Self.shiftScrollLineStep)
                return true
            case "k":
                scrollCurrentFile(byLines: -Self.shiftScrollLineStep)
                return true
            default:
                break
            }
        }

        if mods == .control {
            switch loweredChar {
            case "d":
                scrollCurrentFile(byLines: Self.halfPageScrollLineStep)
                return true
            case "u":
                scrollCurrentFile(byLines: -Self.halfPageScrollLineStep)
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
            case 36, 76: // Return / Numpad Enter
                openSelectedFile()
                return true
            case 116: // Page Up
                scrollCurrentFile(byLines: -Self.pageScrollLineStep)
                return true
            case 121: // Page Down
                scrollCurrentFile(byLines: Self.pageScrollLineStep)
                return true
            default:
                break
            }
            switch loweredChar {
            case "j", "]":
                stepSelection(by: 1)
                return true
            case "k", "[":
                stepSelection(by: -1)
                return true
            case "/":
                contentView.focusFilterField()
                return true
            default:
                break
            }
        }

        return false
    }

    private func installWindowObservers(for targetWindow: NSWindow) {
        removeWindowObservers()
        let nc = NotificationCenter.default
        let resizeObs = nc.addObserver(forName: NSWindow.didResizeNotification, object: targetWindow, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let target = self.parentWindow else { return }
                self.panel.setFrame(target.frame, display: true)
            }
        }
        let moveObs = nc.addObserver(forName: NSWindow.didMoveNotification, object: targetWindow, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let target = self.parentWindow else { return }
                self.panel.setFrame(target.frame, display: true)
            }
        }
        let closeObs = nc.addObserver(forName: NSWindow.willCloseNotification, object: targetWindow, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.close(restoreFocus: false)
            }
        }
        windowObservers = [resizeObs, moveObs, closeObs]
    }

    private func removeWindowObservers() {
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowObservers.removeAll()
    }

    private static func preferredFrame(in parentWindow: NSWindow?) -> NSRect {
        if let parentWindow {
            return parentWindow.frame
        }
        return NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    }
}
