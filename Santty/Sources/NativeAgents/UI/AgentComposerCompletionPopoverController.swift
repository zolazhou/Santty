import AppKit
import Foundation

/// Active inline trigger parsed from the Composer's text and caret position.
enum AgentComposerTrigger: Equatable, Sendable {
    case fileMention(tokenRange: NSRange, query: String)
    case slashCommand(tokenRange: NSRange, query: String)
    case skillCommand(tokenRange: NSRange, query: String)

    var tokenRange: NSRange {
        switch self {
        case let .fileMention(range, _): range
        case let .slashCommand(range, _): range
        case let .skillCommand(range, _): range
        }
    }

    static func detect(in text: String, cursorUTF16Location: Int) -> AgentComposerTrigger? {
        let ns = text as NSString
        let clampedCursor = max(0, min(cursorUTF16Location, ns.length))
        guard clampedCursor > 0 else { return nil }
        let prefix = ns.substring(to: clampedCursor)

        // `/` Slash command: only when at the very start of the prompt without whitespace.
        if prefix.hasPrefix("/"), !prefix.contains(where: \.isWhitespace) {
            let query = String(prefix.dropFirst())
            return .slashCommand(tokenRange: NSRange(location: 0, length: clampedCursor), query: query)
        }

        // `$` Skill prefix: only when at the very start of the prompt without whitespace.
        if prefix.hasPrefix("$"), !prefix.contains(where: \.isWhitespace) {
            let query = String(prefix.dropFirst())
            return .skillCommand(tokenRange: NSRange(location: 0, length: clampedCursor), query: query)
        }

        // `@` File mention: `@` at index 0 or immediately after whitespace, with no whitespace after it.
        var scan = clampedCursor
        while scan > 0 {
            let scalar = ns.character(at: scan - 1)
            if scalar == 32 || scalar == 9 || scalar == 10 || scalar == 13 {
                break
            }
            scan -= 1
        }
        guard scan < clampedCursor, ns.character(at: scan) == 64 else { // '@'
            return nil
        }
        let tokenRange = NSRange(location: scan, length: clampedCursor - scan)
        let query = ns.substring(with: NSRange(location: scan + 1, length: clampedCursor - scan - 1))
        return .fileMention(tokenRange: tokenRange, query: query)
    }
}

struct AgentCompletionItem: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case insertText(String)
        case builtInSessionsPicker
        case builtInAgentPicker
        case builtInNewSession
        case builtInModelPicker
        case builtInPermissionPicker
        case builtInStopTurn
    }

    let id: String
    let title: String
    let subtitle: String?
    let symbolName: String
    let badge: String?
    let isSkill: Bool
    let action: Action

    init(
        id: String,
        title: String,
        subtitle: String?,
        symbolName: String,
        badge: String? = nil,
        isSkill: Bool = false,
        action: Action
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.badge = badge
        self.isSkill = isSkill
        self.action = action
    }
}

/// Fast off-MainActor local directory indexer for `@` file mentions (skips build & VCS directories).
actor WorkspaceFileIndex {
    private static let skippedDirectoryNames: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "Derived", "DerivedData",
        "Pods", "target", ".venv", "__pycache__", ".swiftpm", "dist", ".next",
    ]

    private var cachedDirectory: String?
    private var cachedFiles: [String] = []
    private var cachedAt: Date?

    func search(in directory: String, query: String, limit: Int = 20) async -> [String] {
        let files = await loadFiles(in: directory)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return Array(files.prefix(limit))
        }
        let lowerQuery = trimmed.lowercased()
        var scored: [(rank: Int, path: String)] = []
        scored.reserveCapacity(min(files.count, 128))

        for path in files {
            let lowerPath = path.lowercased()
            let fileName = (path as NSString).lastPathComponent.lowercased()
            if fileName == lowerQuery {
                scored.append((0, path))
            } else if fileName.hasPrefix(lowerQuery) {
                scored.append((1, path))
            } else if fileName.contains(lowerQuery) {
                scored.append((2, path))
            } else if lowerPath.contains(lowerQuery) {
                scored.append((3, path))
            } else if fuzzySubsequenceMatch(query: lowerQuery, in: lowerPath) {
                scored.append((4, path))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.path.count != rhs.path.count { return lhs.path.count < rhs.path.count }
            return lhs.path < rhs.path
        }
        return Array(scored.prefix(limit).map(\.path))
    }

    func invalidate() {
        cachedDirectory = nil
        cachedFiles = []
        cachedAt = nil
    }

    private func loadFiles(in directory: String) async -> [String] {
        if cachedDirectory == directory,
           let cachedAt,
           Date().timeIntervalSince(cachedAt) < 30,
           !cachedFiles.isEmpty {
            return cachedFiles
        }

        let scanned = await Task.detached(priority: .utility) { () -> [String] in
            Self.scanDirectory(directory, maxFiles: 4_000, maxDepth: 7)
        }.value
        cachedDirectory = directory
        cachedFiles = scanned
        cachedAt = Date()
        return scanned
    }

    private static func scanDirectory(_ directory: String, maxFiles: Int, maxDepth: Int) -> [String] {
        let rootURL = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var results: [String] = []
        results.reserveCapacity(256)

        for case let fileURL as URL in enumerator {
            if results.count >= maxFiles { break }
            let name = fileURL.lastPathComponent
            let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                if skippedDirectoryNames.contains(name) || enumerator.level >= maxDepth {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            if fullPath.hasPrefix(rootPrefix) {
                results.append(String(fullPath.dropFirst(rootPrefix.count)))
            }
        }
        return results.sorted()
    }

    private func fuzzySubsequenceMatch(query: String, in text: String) -> Bool {
        var idx = text.startIndex
        for ch in query {
            guard let found = text[idx...].firstIndex(of: ch) else { return false }
            idx = text.index(after: found)
        }
        return true
    }
}

@MainActor
private final class NonFocusingCompletionTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
}

/// Inline Composer-width completion list supporting both standalone floating presentation
/// and embedded rendering inside `AgentComposerView`'s darker outer frosted-glass shell.
/// Never steals first responder from the Composer's text view.
@MainActor
final class AgentComposerCompletionPanelView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    enum PresentationMode: Equatable {
        case standalone
        case embedded
    }

    let presentationMode: PresentationMode
    private let scrollView = NSScrollView()
    private let tableView = NonFocusingCompletionTableView()
    private(set) var items: [AgentCompletionItem] = []
    private var selectedIndex = 0
    private var trackingArea: NSTrackingArea?
    private(set) var typography: AgentPaneTypography = .default

    var onSelect: ((AgentCompletionItem) -> Void)?
    var onLayoutNeeded: (() -> Void)?

    override var isFlipped: Bool { true }

    var isShown: Bool { !isHidden && !items.isEmpty }

    var selectedItem: AgentCompletionItem? {
        guard items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    var preferredHeight: CGFloat {
        guard !items.isEmpty else { return 0 }
        let visible = min(8, items.count)
        return CGFloat(visible) * tableView.rowHeight + 12
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        tableView.rowHeight = ceil(32 * typography.chromeScale)
        if !items.isEmpty {
            tableView.reloadData()
            needsLayout = true
            onLayoutNeeded?()
        }
    }

    init(frame frameRect: NSRect = .zero, presentationMode: PresentationMode = .standalone) {
        self.presentationMode = presentationMode
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = presentationMode == .embedded ? 0 : 14
        layer?.masksToBounds = presentationMode != .embedded
        isHidden = true

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("completion"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = 32
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView
        addSubview(scrollView)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(items: [AgentCompletionItem]) {
        self.items = items
        guard !items.isEmpty else {
            close()
            return
        }
        selectedIndex = 0
        isHidden = false
        tableView.reloadData()
        tableView.scrollRowToVisible(0)
        needsLayout = true
        onLayoutNeeded?()
    }

    func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + items.count) % items.count
        tableView.reloadData()
        tableView.scrollRowToVisible(selectedIndex)
    }

    func acceptCurrent() -> Bool {
        guard isShown, let item = selectedItem else { return false }
        onSelect?(item)
        return true
    }

    func close() {
        let wasShown = isShown
        items = []
        selectedIndex = 0
        isHidden = true
        tableView.reloadData()
        if wasShown {
            onLayoutNeeded?()
        }
    }

    @objc private func rowClicked() {
        let clicked = tableView.clickedRow
        guard items.indices.contains(clicked) else { return }
        selectedIndex = clicked
        onSelect?(items[clicked])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pointInTable = tableView.convert(event.locationInWindow, from: nil)
        let hoveredRow = tableView.row(at: pointInTable)
        if items.indices.contains(hoveredRow), hoveredRow != selectedIndex {
            selectedIndex = hoveredRow
            tableView.reloadData()
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = NSRect(x: 0, y: 6, width: bounds.width, height: max(0, bounds.height - 12))
        tableView.tableColumns.first?.width = scrollView.contentSize.width
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if presentationMode == .embedded {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
            } else {
                layer?.backgroundColor = NSColor(srgbRed: 0.085, green: 0.088, blue: 0.095, alpha: 0.97).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let item = items[row]
        let cell = (tableView.makeView(withIdentifier: AgentCompletionRowCell.reuseID, owner: self) as? AgentCompletionRowCell)
            ?? AgentCompletionRowCell()
        cell.identifier = AgentCompletionRowCell.reuseID
        cell.configure(item: item, isSelected: row == selectedIndex, typography: typography)
        return cell
    }
}

@MainActor
private final class AgentCompletionRowCell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentCompletionRowCell")

    private let bgView = FlippedContainerView()
    private let iconView = NSImageView()
    private let textLabel = NSTextField(labelWithString: "")
    private let badgeContainerView = FlippedContainerView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private var isSelectedRow = false
    private var isSkillItem = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bgView.wantsLayer = true
        bgView.layer?.cornerRadius = 8
        addSubview(bgView)

        iconView.unregisterDraggedTypes()
        iconView.imageScaling = .scaleProportionallyDown
        bgView.addSubview(iconView)

        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.maximumNumberOfLines = 1
        bgView.addSubview(textLabel)

        badgeContainerView.wantsLayer = true
        badgeContainerView.layer?.cornerRadius = 9
        badgeContainerView.layer?.borderWidth = 1
        badgeContainerView.isHidden = true
        bgView.addSubview(badgeContainerView)

        badgeLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        badgeLabel.alignment = .center
        badgeLabel.lineBreakMode = .byClipping
        badgeContainerView.addSubview(badgeLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    private func applyLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bgView.layer?.backgroundColor = (isSelectedRow
                ? NSColor.white.withAlphaComponent(0.085)
                : NSColor.clear).cgColor
            badgeContainerView.layer?.backgroundColor = NSColor(srgbRed: 0.54, green: 0.36, blue: 0.96, alpha: 0.20).cgColor
            badgeContainerView.layer?.borderColor = NSColor(srgbRed: 0.76, green: 0.60, blue: 1.0, alpha: 0.38).cgColor
        }
    }

    func configure(item: AgentCompletionItem, isSelected: Bool, typography: AgentPaneTypography = .default) {
        isSelectedRow = isSelected
        isSkillItem = item.isSkill

        iconView.image = NSImage(systemSymbolName: item.symbolName, accessibilityDescription: nil)
        if item.isSkill {
            iconView.contentTintColor = isSelected
                ? NSColor(srgbRed: 0.85, green: 0.72, blue: 1.0, alpha: 0.98)
                : NSColor(srgbRed: 0.78, green: 0.64, blue: 1.0, alpha: 0.88)
        } else {
            iconView.contentTintColor = isSelected
                ? NSColor.white.withAlphaComponent(0.92)
                : NSColor.white.withAlphaComponent(0.68)
        }

        let combined = NSMutableAttributedString(
            string: item.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: typography.completionFontSize, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.95),
            ]
        )
        if let subtitle = item.subtitle, !subtitle.isEmpty {
            combined.append(NSAttributedString(
                string: "   \(subtitle)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: typography.completionFontSize, weight: .regular),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.55),
                ]
            ))
        }
        textLabel.attributedStringValue = combined

        if let badge = item.badge, !badge.isEmpty {
            badgeContainerView.isHidden = false
            badgeLabel.stringValue = badge
            badgeLabel.textColor = NSColor(srgbRed: 0.85, green: 0.74, blue: 1.0, alpha: 0.96)
        } else {
            badgeContainerView.isHidden = true
            badgeLabel.stringValue = ""
        }

        applyLayerColors()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        bgView.frame = bounds.insetBy(dx: 6, dy: 1)
        iconView.frame = NSRect(x: 10, y: floor((bgView.bounds.height - 14) / 2), width: 14, height: 14)
        let textX: CGFloat = 32
        let labelH = max(18, ceil(textLabel.attributedStringValue.size().height) + 2)
        var rightPadding: CGFloat = 10
        if !badgeContainerView.isHidden {
            badgeLabel.sizeToFit()
            let badgeW = ceil(badgeLabel.frame.width) + 14
            let badgeH: CGFloat = 18
            let badgeX = max(textX + 48, bgView.bounds.width - badgeW - 10)
            badgeContainerView.frame = NSRect(
                x: badgeX,
                y: floor((bgView.bounds.height - badgeH) / 2),
                width: badgeW,
                height: badgeH
            )
            let innerH = ceil(badgeLabel.frame.height)
            badgeLabel.frame = NSRect(
                x: 7,
                y: floor((badgeH - innerH) / 2),
                width: badgeW - 14,
                height: innerH
            )
            rightPadding = badgeW + 20
        }
        textLabel.frame = NSRect(
            x: textX,
            y: floor((bgView.bounds.height - labelH) / 2),
            width: max(40, bgView.bounds.width - textX - rightPadding),
            height: labelH
        )
    }
}
