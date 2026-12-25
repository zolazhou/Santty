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

    static func detect(
        in text: String,
        cursorUTF16Location: Int,
        editedRange: NSRange? = nil,
        slashTrigger: ComposerSlashPaletteTrigger = .atStart
    ) -> AgentComposerTrigger? {
        let ns = text as NSString
        // Only scan the current insertion. Continuing a literal after Escape must not reopen the palette.
        let edit = editedRange ?? NSRange(location: 0, length: ns.length)
        let caret = min(cursorUTF16Location, NSMaxRange(edit), ns.length)
        guard edit.location >= 0, caret > edit.location else { return nil }
        let inserted = NSRange(location: edit.location, length: caret - edit.location)
        let separator = ns.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards, range: inserted)
        let start = separator.location == NSNotFound ? edit.location : NSMaxRange(separator)
        guard start < caret else { return nil }

        // A newly typed trigger wins over any earlier one, including the @ in a file path.
        let allowsSlashAtLast = switch slashTrigger {
        case .anywhere: true
        case .atStart: caret == 1
        case .manual: false
        }
        let lastTriggers = allowsSlashAtLast ? CharacterSet(charactersIn: "/@$") : CharacterSet(charactersIn: "@$")
        let wordTriggers = slashTrigger == .anywhere ? CharacterSet(charactersIn: "/@$") : CharacterSet(charactersIn: "@$")
        let last = NSRange(location: caret - 1, length: 1)
        let word = NSRange(location: start, length: caret - start)
        let marker: NSRange
        if ns.rangeOfCharacter(from: lastTriggers, range: last).location != NSNotFound {
            marker = last
        } else if slashTrigger == .atStart, start == 0, ns.character(at: 0) == 0x2F {
            marker = NSRange(location: 0, length: 1)
        } else {
            marker = ns.rangeOfCharacter(from: wordTriggers, range: word)
        }
        guard marker.location != NSNotFound else { return nil }
        let range = NSRange(location: marker.location, length: caret - marker.location)
        let query = ns.substring(with: NSRange(location: NSMaxRange(marker), length: range.length - 1))
        switch ns.substring(with: marker) {
        case "@":
            if marker.location != start, query.contains(".") { return nil }
            return .fileMention(tokenRange: range, query: query)
        case "$": return .skillCommand(tokenRange: range, query: query)
        default:
            guard !query.contains("/") else { return nil }
            return .slashCommand(tokenRange: range, query: query)
        }
    }
}

struct AgentCompletionItem: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case insertText(String)
        case builtInSessionsPicker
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
    var onWillCollapse: (() -> Void)?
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
        if !items.isEmpty, isShown, self.items == items {
            return
        }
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
        if wasShown {
            onWillCollapse?()
        }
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
                .font: typography.bodyFont(ofSize: typography.completionFontSize, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.95),
            ]
        )
        if let subtitle = item.subtitle, !subtitle.isEmpty {
            combined.append(NSAttributedString(
                string: "   \(subtitle)",
                attributes: [
                    .font: typography.bodyFont(ofSize: typography.completionFontSize, weight: .regular),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.55),
                ]
            ))
        }
        textLabel.attributedStringValue = combined

        if let badge = item.badge, !badge.isEmpty {
            badgeContainerView.isHidden = false
            badgeLabel.font = typography.bodyFont(ofSize: typography.chromeScaled(10.5), weight: .semibold)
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
