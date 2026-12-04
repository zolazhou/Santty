import AppKit

/// Docked interactive approval card positioned directly above the Composer
/// (aligned to `AgentColumnMetrics.maxWidth`), featuring command preview,
/// numbered keyboard-selectable options (`1..N`), `Skip`, and `Submit ↵`.
@MainActor
final class AgentApprovalPanelView: NSView {
    private let cardView = FlippedContainerView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let queueBadgeLabel = NSTextField(labelWithString: "")
    private let detailBox = FlippedContainerView()
    private let detailTextView = SelectableDisplayTextView()
    private var optionRows: [AgentApprovalOptionRowView] = []
    private let skipButton = NSButton(title: "Skip", target: nil, action: nil)
    private let submitButton = NSButton(title: "Submit ↵", target: nil, action: nil)

    private(set) var currentRequest: AgentApprovalRequest?
    private(set) var selectedIndex: Int = 0
    private var queueCount: Int = 0

    var onDecision: ((String, AgentApprovalDecision) -> Void)?
    var onFocusRequest: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        configureSubviews()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureSubviews() {
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 14
        cardView.layer?.masksToBounds = true
        addSubview(cardView)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = ListPaneStyle.primaryTextColor
        cardView.addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = ListPaneStyle.primaryTextColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        cardView.addSubview(titleLabel)

        queueBadgeLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        queueBadgeLabel.textColor = ListPaneStyle.tertiaryTextColor
        queueBadgeLabel.alignment = .right
        cardView.addSubview(queueBadgeLabel)

        detailBox.wantsLayer = true
        detailBox.layer?.cornerRadius = 8
        detailBox.isHidden = true
        cardView.addSubview(detailBox)
        detailTextView.onFocusClick = { [weak self] in self?.onFocusRequest?() }
        detailBox.addSubview(detailTextView)

        skipButton.isBordered = false
        skipButton.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        skipButton.contentTintColor = ListPaneStyle.secondaryTextColor
        skipButton.toolTip = "Skip / Cancel (Esc)"
        skipButton.target = self
        skipButton.action = #selector(skipTapped)
        cardView.addSubview(skipButton)

        submitButton.isBordered = false
        submitButton.wantsLayer = true
        submitButton.layer?.cornerRadius = 14
        submitButton.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        submitButton.contentTintColor = .white
        submitButton.toolTip = "Submit selection (Return)"
        submitButton.target = self
        submitButton.action = #selector(submitTapped)
        cardView.addSubview(submitButton)
    }

    var hasPendingApproval: Bool {
        currentRequest != nil
    }

    func update(pendingApprovals: [AgentApprovalRequest]) {
        queueCount = pendingApprovals.count
        let next = pendingApprovals.first
        isHidden = (next == nil)

        guard let next else {
            currentRequest = nil
            clearOptionRows()
            return
        }

        let isNewRequest = currentRequest?.id != next.id
        currentRequest = next
        if isNewRequest {
            selectedIndex = 0
        } else if !next.options.isEmpty {
            selectedIndex = min(selectedIndex, next.options.count - 1)
        }

        iconView.image = NSImage(systemSymbolName: Self.symbolName(for: next.kind), accessibilityDescription: nil)
        titleLabel.stringValue = Self.formattedTitle(next.title)
        queueBadgeLabel.stringValue = queueCount > 1 ? "1 / \(queueCount)" : ""
        queueBadgeLabel.isHidden = queueCount <= 1

        if let detail = next.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            detailBox.isHidden = false
            detailTextView.textStorage?.setAttributedString(Self.attributedDetail(detail))
        } else {
            detailBox.isHidden = true
        }

        if isNewRequest || optionRows.count != next.options.count {
            rebuildOptionRows(options: next.options)
        }
        refreshRowHighlights()
        needsLayout = true
    }

    func moveSelection(by delta: Int) {
        guard let request = currentRequest, !request.options.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + request.options.count) % request.options.count
        refreshRowHighlights()
    }

    @discardableResult
    func selectOption(number: Int) -> Bool {
        guard let request = currentRequest else { return false }
        let idx = number - 1
        guard request.options.indices.contains(idx) else { return false }
        selectedIndex = idx
        refreshRowHighlights()
        return true
    }

    func submitSelected() {
        guard let request = currentRequest, request.options.indices.contains(selectedIndex) else { return }
        let chosen = request.options[selectedIndex]
        onDecision?(request.id, .selected(optionID: chosen.id))
    }

    func skip() {
        guard let request = currentRequest else { return }
        if let reject = request.options.first(where: { $0.kind == .rejectOnce || $0.kind == .rejectAlways }) {
            onDecision?(request.id, .selected(optionID: reject.id))
        } else {
            onDecision?(request.id, .cancelled)
        }
    }

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        guard let request = currentRequest else { return 0 }
        let col = AgentColumnMetrics.columnFrame(in: width)
        let innerW = max(120, col.width - 28)

        var height: CGFloat = 14 + 20 + 10 // top padding + header + gap
        if let detail = request.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            let textH = SelectableDisplayTextView.measureHeight(for: Self.attributedDetail(detail), width: max(40, innerW - 24))
            height += min(96, max(24, textH)) + 16 + 10
        }
        for option in request.options {
            height += AgentApprovalOptionRowView.requiredHeight(label: option.label, width: innerW) + 4
        }
        height += 38 + 10 // footer row + bottom margin
        return height
    }

    override func layout() {
        super.layout()
        guard let request = currentRequest else { return }
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        let cardH = max(80, bounds.height - 8)
        cardView.frame = NSRect(x: col.x, y: 2, width: col.width, height: cardH)

        let pad: CGFloat = 14
        let innerW = max(80, col.width - pad * 2)
        var y: CGFloat = 14

        iconView.frame = NSRect(x: pad, y: y + 1, width: 16, height: 16)
        let badgeW: CGFloat = queueBadgeLabel.isHidden ? 0 : 48
        if !queueBadgeLabel.isHidden {
            queueBadgeLabel.frame = NSRect(x: col.width - pad - badgeW, y: y + 2, width: badgeW, height: 16)
        }
        titleLabel.frame = NSRect(x: pad + 22, y: y, width: max(40, innerW - 22 - badgeW), height: 20)
        y += 30

        if !detailBox.isHidden, let detail = request.detail?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let textW = max(40, innerW - 24)
            let textH = min(96, max(22, SelectableDisplayTextView.measureHeight(for: Self.attributedDetail(detail), width: textW)))
            let boxH = textH + 16
            detailBox.frame = NSRect(x: pad, y: y, width: innerW, height: boxH)
            detailTextView.frame = NSRect(x: 12, y: 8, width: textW, height: textH)
            detailTextView.textContainer?.containerSize = NSSize(width: textW, height: .greatestFiniteMagnitude)
            y += boxH + 10
        }

        for (idx, row) in optionRows.enumerated() where request.options.indices.contains(idx) {
            let rowH = AgentApprovalOptionRowView.requiredHeight(label: request.options[idx].label, width: innerW)
            row.frame = NSRect(x: pad, y: y, width: innerW, height: rowH)
            y += rowH + 4
        }

        let footerY = max(y + 4, cardH - 38)
        let submitW: CGFloat = 86
        submitButton.frame = NSRect(x: col.width - pad - submitW, y: footerY, width: submitW, height: 28)
        skipButton.frame = NSRect(x: submitButton.frame.minX - 56, y: footerY + 3, width: 46, height: 22)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.keyCode == 126 || (mods == .control && ch == "p") {
            moveSelection(by: -1)
            return
        }
        if event.keyCode == 125 || (mods == .control && ch == "n") {
            moveSelection(by: 1)
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            submitSelected()
            return
        }
        if event.keyCode == 53 {
            skip()
            return
        }
        if mods.isEmpty, let num = Int(ch), selectOption(number: num) {
            return
        }
        super.keyDown(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.045).cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor

            detailBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
            detailBox.layer?.borderWidth = 1
            detailBox.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor

            submitButton.layer?.backgroundColor = AppAppearanceSettings.accentColor.cgColor
        }
        refreshRowHighlights()
    }

    private func clearOptionRows() {
        for row in optionRows { row.removeFromSuperview() }
        optionRows.removeAll()
    }

    private func rebuildOptionRows(options: [AgentApprovalOption]) {
        clearOptionRows()
        for (idx, option) in options.enumerated() {
            let row = AgentApprovalOptionRowView(number: idx + 1, label: option.label)
            row.onClick = { [weak self] in
                guard let self else { return }
                self.onFocusRequest?()
                if self.selectedIndex == idx {
                    self.submitSelected()
                } else {
                    self.selectedIndex = idx
                    self.refreshRowHighlights()
                }
            }
            cardView.addSubview(row)
            optionRows.append(row)
        }
    }

    private func refreshRowHighlights() {
        for (idx, row) in optionRows.enumerated() {
            row.isSelectedOption = (idx == selectedIndex)
        }
    }

    @objc private func skipTapped() {
        onFocusRequest?()
        skip()
    }

    @objc private func submitTapped() {
        onFocusRequest?()
        submitSelected()
    }

    private static func symbolName(for kind: AgentToolCallKind) -> String {
        switch kind {
        case .execute: "terminal"
        case .edit, .delete, .move: "pencil.line"
        case .read, .search: "doc.text.magnifyingglass"
        default: "checkmark.shield"
        }
    }

    private static func formattedTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("allow ") || trimmed.hasSuffix("?") {
            return trimmed
        }
        return "Allow \(trimmed)?"
    }

    private static func attributedDetail(_ detail: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return NSAttributedString(string: detail, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor(srgbRed: 0.90, green: 0.85, blue: 0.48, alpha: 1.0),
            .paragraphStyle: style,
        ])
    }
}

@MainActor
private final class AgentApprovalOptionRowView: NSView {
    private let keycapLabel = NSTextField(labelWithString: "")
    private let textLabel = NSTextField(wrappingLabelWithString: "")

    var onClick: (() -> Void)?
    var isSelectedOption = false { didSet { updateAppearance() } }

    override var isFlipped: Bool { true }

    init(number: Int, label: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8

        keycapLabel.stringValue = "\(number)"
        keycapLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        keycapLabel.alignment = .center
        keycapLabel.wantsLayer = true
        keycapLabel.layer?.cornerRadius = 5
        addSubview(keycapLabel)

        textLabel.stringValue = label
        textLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        textLabel.maximumNumberOfLines = 3
        textLabel.lineBreakMode = .byTruncatingTail
        addSubview(textLabel)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        keycapLabel.frame = NSRect(x: 10, y: 8, width: 20, height: 20)
        let textW = max(40, bounds.width - 46)
        textLabel.frame = NSRect(x: 38, y: 8, width: textW, height: max(18, bounds.height - 16))
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        textLabel.font = NSFont.systemFont(ofSize: 13, weight: isSelectedOption ? .medium : .regular)
        textLabel.textColor = isSelectedOption ? ListPaneStyle.primaryTextColor : ListPaneStyle.secondaryTextColor
        keycapLabel.textColor = isSelectedOption ? ListPaneStyle.primaryTextColor : ListPaneStyle.secondaryTextColor

        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isSelectedOption
                ? NSColor.white.withAlphaComponent(0.08)
                : NSColor.clear).cgColor
            layer?.borderWidth = isSelectedOption ? 1 : 0
            layer?.borderColor = isSelectedOption ? NSColor.white.withAlphaComponent(0.14).cgColor : nil
            keycapLabel.layer?.backgroundColor = NSColor.white.withAlphaComponent(isSelectedOption ? 0.14 : 0.08).cgColor
        }
    }

    static func requiredHeight(label: String, width: CGFloat) -> CGFloat {
        let textW = max(40, width - 46)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]
        let measured = SelectableDisplayTextView.measureHeight(for: NSAttributedString(string: label, attributes: attrs), width: textW)
        return max(36, min(68, measured) + 16)
    }
}
