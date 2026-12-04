import AppKit

/// Shared horizontal layout metrics so Timeline, Docked Approval Card, and Composer
/// share one calm, aligned reading column on wide panes.
enum AgentColumnMetrics {
    static let maxWidth: CGFloat = 780
    static let sidePadding: CGFloat = 16

    static func columnFrame(in containerWidth: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let available = max(140, containerWidth - sidePadding * 2)
        let width = min(maxWidth, available)
        let x = floor((containerWidth - width) / 2)
        return (x, width)
    }
}

/// Read-only selectable `NSTextView` optimized for displaying styled Markdown, code,
/// and tool outputs inside reusable `NSTableCellView`s without stealing scroll events.
@MainActor
final class SelectableDisplayTextView: NSTextView {
    var onFocusClick: (() -> Void)?

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    convenience init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configure() {
        isEditable = false
        isSelectable = true
        drawsBackground = false
        backgroundColor = .clear
        isRichText = true
        importsGraphics = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        linkTextAttributes = [
            .foregroundColor: AppAppearanceSettings.accentColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
    }

    override func mouseDown(with event: NSEvent) {
        onFocusClick?()
        super.mouseDown(with: event)
    }

    static func measureSize(for attributed: NSAttributedString, maxWidth: CGFloat) -> NSSize {
        guard maxWidth > 4, attributed.length > 0 else { return NSSize(width: 40, height: 18) }
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: maxWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        return NSSize(width: ceil(min(maxWidth, used.width)), height: ceil(used.height))
    }

    static func measureHeight(for attributed: NSAttributedString, width: CGFloat) -> CGFloat {
        measureSize(for: attributed, maxWidth: width).height
    }
}

// MARK: - User Message Cell (Right-Aligned Dark Pill)

@MainActor
final class AgentUserMessageCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentUserMessageCell")

    private let bubbleView = FlippedContainerView()
    private let textView = SelectableDisplayTextView()
    private var currentText = ""
    var onFocusClick: (() -> Void)? { didSet { textView.onFocusClick = onFocusClick } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bubbleView.wantsLayer = true
        bubbleView.layer?.cornerRadius = 16
        addSubview(bubbleView)
        bubbleView.addSubview(textView)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(text: String) {
        currentText = text
        textView.textStorage?.setAttributedString(Self.attributedText(text))
        updateColors()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        let maxBubbleW = max(80, floor(col.width * 0.78))
        let hPad: CGFloat = 15
        let vPad: CGFloat = 9
        let measured = SelectableDisplayTextView.measureSize(
            for: Self.attributedText(currentText),
            maxWidth: max(40, maxBubbleW - hPad * 2)
        )
        let bubbleW = min(maxBubbleW, max(44, measured.width + hPad * 2))
        let bubbleH = max(34, bounds.height - 14)
        let bubbleX = col.x + col.width - bubbleW

        bubbleView.frame = NSRect(x: bubbleX, y: 8, width: bubbleW, height: bubbleH)
        textView.frame = NSRect(x: hPad, y: vPad, width: max(12, bubbleW - hPad * 2), height: max(14, bubbleH - vPad * 2))
        textView.textContainer?.containerSize = NSSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bubbleView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            bubbleView.layer?.borderWidth = 1
            bubbleView.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        }
    }

    static func attributedText(_ text: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.94),
            .paragraphStyle: style,
        ])
    }

    static func requiredHeight(text: String, width: CGFloat) -> CGFloat {
        let col = AgentColumnMetrics.columnFrame(in: width)
        let maxBubbleW = max(80, floor(col.width * 0.78))
        let textHeight = SelectableDisplayTextView.measureHeight(for: attributedText(text), width: max(40, maxBubbleW - 30))
        return max(48, textHeight + 18 + 14)
    }
}

// MARK: - Markdown Prose Cell

@MainActor
final class AgentMarkdownCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentMarkdownCell")

    private let textView = SelectableDisplayTextView()
    var onFocusClick: (() -> Void)? { didSet { textView.onFocusClick = onFocusClick } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(source: String, isFinal: Bool) {
        let attributed = MarkdownAttributedRenderer.shared.renderProse(source, cacheable: isFinal)
        textView.textStorage?.setAttributedString(attributed)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        textView.frame = NSRect(x: col.x, y: 4, width: col.width, height: max(12, bounds.height - 8))
        textView.textContainer?.containerSize = NSSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
    }

    static func requiredHeight(source: String, isFinal: Bool, width: CGFloat) -> CGFloat {
        let col = AgentColumnMetrics.columnFrame(in: width)
        let attributed = MarkdownAttributedRenderer.shared.renderProse(source, cacheable: isFinal)
        let textHeight = SelectableDisplayTextView.measureHeight(for: attributed, width: col.width)
        return max(24, textHeight + 10)
    }
}

// MARK: - Code Block Cell

@MainActor
final class AgentCodeBlockCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentCodeBlockCell")

    private let cardView = FlippedContainerView()
    private let headerBar = FlippedContainerView()
    private let languageLabel = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let codeScrollView = NSScrollView()
    private let codeTextView = SelectableDisplayTextView()
    private var rawCode = ""

    var onFocusClick: (() -> Void)? { didSet { codeTextView.onFocusClick = onFocusClick } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        cardView.layer?.masksToBounds = true
        addSubview(cardView)

        headerBar.wantsLayer = true
        cardView.addSubview(headerBar)

        languageLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        languageLabel.textColor = ListPaneStyle.secondaryTextColor
        headerBar.addSubview(languageLabel)

        copyButton.isBordered = false
        copyButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        copyButton.contentTintColor = ListPaneStyle.secondaryTextColor
        copyButton.target = self
        copyButton.action = #selector(copyCode)
        headerBar.addSubview(copyButton)

        codeScrollView.drawsBackground = false
        codeScrollView.contentView.drawsBackground = false
        codeScrollView.borderType = .noBorder
        codeScrollView.hasHorizontalScroller = true
        codeScrollView.hasVerticalScroller = false
        codeScrollView.autohidesScrollers = true
        codeTextView.isHorizontallyResizable = true
        codeTextView.isVerticallyResizable = true
        codeTextView.textContainer?.widthTracksTextView = false
        codeTextView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        codeScrollView.documentView = codeTextView
        cardView.addSubview(codeScrollView)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(language: String?, code: String) {
        rawCode = code
        languageLabel.stringValue = (language?.isEmpty == false ? language! : "code").lowercased()
        copyButton.title = "Copy"
        let highlighted = LightweightCodeHighlighter.highlight(code, language: language, fontSize: 12)
        codeTextView.textStorage?.setAttributedString(highlighted)
        needsLayout = true
    }

    @objc private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawCode, forType: .string)
        copyButton.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.title = "Copy"
        }
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        let cardHeight = max(48, bounds.height - 10)
        cardView.frame = NSRect(x: col.x, y: 5, width: col.width, height: cardHeight)
        headerBar.frame = NSRect(x: 0, y: 0, width: col.width, height: 26)
        languageLabel.frame = NSRect(x: 12, y: 5, width: max(20, col.width - 80), height: 16)
        copyButton.frame = NSRect(x: col.width - 62, y: 3, width: 54, height: 20)

        let scrollFrame = NSRect(x: 12, y: 32, width: max(20, col.width - 24), height: max(12, cardHeight - 40))
        codeScrollView.frame = scrollFrame
        if let layoutManager = codeTextView.layoutManager, let container = codeTextView.textContainer {
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            codeTextView.frame = NSRect(
                x: 0,
                y: 0,
                width: max(scrollFrame.width, ceil(used.width) + 8),
                height: max(scrollFrame.height, ceil(used.height))
            )
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.38).cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.09).cgColor
            headerBar.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
        }
    }

    static func requiredHeight(code: String) -> CGFloat {
        let lineCount = max(1, code.split(separator: "\n", omittingEmptySubsequences: false).count)
        let codeHeight = CGFloat(lineCount) * 18.0
        return min(520, codeHeight + 26 + 18 + 10)
    }
}

// MARK: - Thinking Collapsible Cell (Whisper-Quiet Minimal Row)

@MainActor
final class AgentThinkingCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentThinkingCell")

    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private let textView = SelectableDisplayTextView()
    var onToggle: (() -> Void)?
    var onFocusClick: (() -> Void)? { didSet { textView.onFocusClick = onFocusClick } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        headerButton.isBordered = false
        headerButton.alignment = .left
        headerButton.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        headerButton.contentTintColor = ListPaneStyle.secondaryTextColor
        headerButton.target = self
        headerButton.action = #selector(toggleExpanded)
        addSubview(headerButton)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(text: String, isStreaming: Bool, isExpanded: Bool) {
        let chevron = isExpanded ? "⌄" : "›"
        let title = isStreaming ? "Thinking…" : "Thought"
        headerButton.title = "\(title)  \(chevron)"
        textView.isHidden = !isExpanded
        if isExpanded {
            textView.textStorage?.setAttributedString(Self.attributedThinking(text))
        }
        needsLayout = true
    }

    @objc private func toggleExpanded() {
        onFocusClick?()
        onToggle?()
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        headerButton.frame = NSRect(x: col.x, y: 2, width: col.width, height: 22)
        if !textView.isHidden {
            textView.frame = NSRect(x: col.x + 14, y: 26, width: max(20, col.width - 14), height: max(12, bounds.height - 30))
            textView.textContainer?.containerSize = NSSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
        }
    }

    private static func attributedThinking(_ text: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: ListPaneStyle.secondaryTextColor,
            .paragraphStyle: style,
        ])
    }

    static func requiredHeight(text: String, isExpanded: Bool, width: CGFloat) -> CGFloat {
        guard isExpanded else { return 26 }
        let col = AgentColumnMetrics.columnFrame(in: width)
        let body = SelectableDisplayTextView.measureHeight(for: attributedThinking(text), width: max(40, col.width - 14))
        return 30 + min(360, body + 6)
    }
}

// MARK: - Minimal Activity / Tool Call Row (Matches Calm Indented Reference UI)

@MainActor
final class AgentToolCallCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentToolCallCell")

    private let headerButton = NSButton(title: "", target: nil, action: nil)
    private let detailCard = FlippedContainerView()
    private let detailView = SelectableDisplayTextView()

    var onToggle: (() -> Void)?
    var onFocusClick: (() -> Void)? { didSet { detailView.onFocusClick = onFocusClick } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        headerButton.isBordered = false
        headerButton.alignment = .left
        headerButton.lineBreakMode = .byTruncatingTail
        headerButton.target = self
        headerButton.action = #selector(toggleExpanded)
        addSubview(headerButton)

        detailCard.wantsLayer = true
        detailCard.layer?.cornerRadius = 8
        detailCard.isHidden = true
        addSubview(detailCard)
        detailCard.addSubview(detailView)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(call: AgentToolCallSnapshot, isExpanded: Bool) {
        headerButton.attributedTitle = Self.headerAttributedTitle(for: call, isExpanded: isExpanded)
        detailCard.isHidden = !isExpanded
        if isExpanded {
            detailView.textStorage?.setAttributedString(Self.detailAttributedString(for: call))
        }
        needsLayout = true
    }

    @objc private func toggleExpanded() {
        onFocusClick?()
        onToggle?()
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        let indent: CGFloat = 12
        headerButton.frame = NSRect(x: col.x + indent, y: 2, width: max(40, col.width - indent), height: 22)
        if !detailCard.isHidden {
            let cardX = col.x + indent
            let cardW = max(40, col.width - indent)
            let cardH = max(24, bounds.height - 32)
            detailCard.frame = NSRect(x: cardX, y: 28, width: cardW, height: cardH)
            detailView.frame = NSRect(x: 10, y: 8, width: max(20, cardW - 20), height: max(12, cardH - 16))
            detailView.textContainer?.containerSize = NSSize(width: detailView.bounds.width, height: .greatestFiniteMagnitude)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            detailCard.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
            detailCard.layer?.borderWidth = 1
            detailCard.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
    }

    private static func headerAttributedTitle(for call: AgentToolCallSnapshot, isExpanded: Bool) -> NSAttributedString {
        let isRunning = call.status == .inProgress || call.status == .pending
        let textColor = isRunning ? NSColor.white.withAlphaComponent(0.76) : ListPaneStyle.secondaryTextColor
        let out = NSMutableAttributedString(string: call.title, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: textColor,
        ])

        switch call.status {
        case .inProgress:
            out.append(NSAttributedString(string: "  …", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: ListPaneStyle.tertiaryTextColor,
            ]))
        case .failed:
            out.append(NSAttributedString(string: "  · Failed", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.systemRed.withAlphaComponent(0.85),
            ]))
        case .pending, .completed:
            break
        }

        let hasDetails = call.rawInput != nil || call.outputText?.isEmpty == false || !call.diffs.isEmpty || !call.locations.isEmpty
        if hasDetails {
            out.append(NSAttributedString(string: isExpanded ? "  ⌄" : "  ›", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: ListPaneStyle.tertiaryTextColor,
            ]))
        }
        return out
    }

    private static func detailAttributedString(for call: AgentToolCallSnapshot) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: ListPaneStyle.secondaryTextColor,
        ]
        let monoAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: ListPaneStyle.primaryTextColor,
        ]

        if !call.locations.isEmpty {
            output.append(NSAttributedString(string: "Locations: ", attributes: labelAttrs))
            output.append(NSAttributedString(string: call.locations.joined(separator: ", ") + "\n", attributes: monoAttrs))
        }
        if let rawInput = call.rawInput {
            let formatted = rawInput.prettyPrintedString()
            if !formatted.isEmpty {
                output.append(NSAttributedString(string: "Input:\n", attributes: labelAttrs))
                output.append(NSAttributedString(string: String(formatted.prefix(2000)) + "\n", attributes: monoAttrs))
            }
        }
        for diff in call.diffs {
            output.append(NSAttributedString(string: "Diff \(diff.path):\n", attributes: labelAttrs))
            let diffBody = Self.renderUnifiedPreview(oldText: diff.oldText, newText: diff.newText)
            output.append(LightweightCodeHighlighter.highlight(diffBody, language: "diff", fontSize: 11.5))
            output.append(NSAttributedString(string: "\n"))
        }
        if let text = call.outputText, !text.isEmpty {
            output.append(NSAttributedString(string: "Output:\n", attributes: labelAttrs))
            output.append(NSAttributedString(string: String(text.prefix(4000)), attributes: monoAttrs))
        }
        if output.length == 0 {
            output.append(NSAttributedString(string: "No additional details.", attributes: labelAttrs))
        }
        return output
    }

    private static func renderUnifiedPreview(oldText: String?, newText: String) -> String {
        var lines: [String] = []
        if let oldText, !oldText.isEmpty {
            for line in oldText.split(separator: "\n", omittingEmptySubsequences: false).prefix(40) {
                lines.append("-\(line)")
            }
        }
        for line in newText.split(separator: "\n", omittingEmptySubsequences: false).prefix(40) {
            lines.append("+\(line)")
        }
        return lines.joined(separator: "\n")
    }

    static func requiredHeight(call: AgentToolCallSnapshot, isExpanded: Bool, width: CGFloat) -> CGFloat {
        guard isExpanded else { return 26 }
        let col = AgentColumnMetrics.columnFrame(in: width)
        let detailWidth = max(40, col.width - 12 - 20)
        let bodyHeight = SelectableDisplayTextView.measureHeight(for: detailAttributedString(for: call), width: detailWidth)
        return 34 + min(420, bodyHeight + 18)
    }
}

// MARK: - Resolved Approval Audit Line

@MainActor
final class AgentApprovalCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentApprovalCell")

    private let label = NSTextField(labelWithString: "")
    var onDecision: ((String, AgentApprovalDecision) -> Void)?
    var onFocusClick: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        label.textColor = ListPaneStyle.tertiaryTextColor
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(request: AgentApprovalRequest, resolution: AgentApprovalDecision?) {
        switch resolution {
        case let .selected(optionID):
            let name = request.options.first(where: { $0.id == optionID })?.label ?? optionID
            label.stringValue = "\(name) · \(request.title)"
        case .cancelled:
            label.stringValue = "Skipped · \(request.title)"
        case nil:
            label.stringValue = "Waiting for approval · \(request.title)"
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        label.frame = NSRect(x: col.x + 12, y: 3, width: max(20, col.width - 12), height: 18)
    }

    static func requiredHeight(request: AgentApprovalRequest, width: CGFloat) -> CGFloat {
        24
    }
}

// MARK: - Plan Cell & Quiet Status / Notice Cell

@MainActor
final class AgentPlanCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentPlanCell")

    private let cardView = FlippedContainerView()
    private let textView = SelectableDisplayTextView()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        addSubview(cardView)
        cardView.addSubview(textView)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(entries: [AgentPlanEntry]) {
        textView.textStorage?.setAttributedString(Self.attributedPlan(entries))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        cardView.frame = NSRect(x: col.x, y: 4, width: col.width, height: max(30, bounds.height - 8))
        textView.frame = NSRect(x: 12, y: 8, width: max(20, cardView.bounds.width - 24), height: max(12, cardView.bounds.height - 16))
        textView.textContainer?.containerSize = NSSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
    }

    private static func attributedPlan(_ entries: [AgentPlanEntry]) -> NSAttributedString {
        let out = NSMutableAttributedString(string: "Plan\n", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: ListPaneStyle.secondaryTextColor,
        ])
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        for entry in entries {
            let bullet: String
            let color: NSColor
            switch entry.status {
            case .pending: bullet = "○ "; color = ListPaneStyle.secondaryTextColor
            case .inProgress: bullet = "◐ "; color = NSColor.systemYellow
            case .completed: bullet = "● "; color = NSColor(srgbRed: 0.45, green: 0.85, blue: 0.56, alpha: 1.0)
            }
            out.append(NSAttributedString(string: bullet, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: color,
                .paragraphStyle: style,
            ]))
            out.append(NSAttributedString(string: "\(entry.content)\n", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: ListPaneStyle.primaryTextColor,
                .paragraphStyle: style,
            ]))
        }
        return out
    }

    static func requiredHeight(entries: [AgentPlanEntry], width: CGFloat) -> CGFloat {
        let col = AgentColumnMetrics.columnFrame(in: width)
        let h = SelectableDisplayTextView.measureHeight(for: attributedPlan(entries), width: max(40, col.width - 24))
        return max(40, h + 24)
    }
}

@MainActor
final class AgentNoticeCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentNoticeCell")

    private let label = NSTextField(wrappingLabelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(text: String, isError: Bool) {
        label.stringValue = text
        label.textColor = isError ? NSColor.systemRed : ListPaneStyle.secondaryTextColor
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        label.frame = NSRect(x: col.x + 12, y: 4, width: max(20, col.width - 12), height: max(16, bounds.height - 8))
    }

    static func requiredHeight(text: String, width: CGFloat) -> CGFloat {
        let col = AgentColumnMetrics.columnFrame(in: width)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5, weight: .regular)]
        let h = SelectableDisplayTextView.measureHeight(for: NSAttributedString(string: text, attributes: attrs), width: max(40, col.width - 12))
        return max(26, h + 8)
    }
}

// MARK: - Cross-Agent Handoff Divider Cell

@MainActor
final class AgentHandoffCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("AgentHandoffCell")

    private let leftLine = NSView()
    private let rightLine = NSView()
    private let pillView = FlippedContainerView()
    private let label = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        leftLine.wantsLayer = true
        addSubview(leftLine)

        rightLine.wantsLayer = true
        addSubview(rightLine)

        pillView.wantsLayer = true
        pillView.layer?.cornerRadius = 10
        addSubview(pillView)

        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.textColor = ListPaneStyle.secondaryTextColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        pillView.addSubview(label)

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(fromProvider: NativeAgentProviderID, toProvider: NativeAgentProviderID) {
        let fromName = NativeAgentSettingsStore.shared.descriptor(for: fromProvider)?.displayName ?? fromProvider.rawValue
        let toName = NativeAgentSettingsStore.shared.descriptor(for: toProvider)?.displayName ?? toProvider.rawValue
        label.stringValue = "Switched from \(fromName) to \(toName) · Context carried over"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        let midY = floor(bounds.height / 2)
        let textW = ceil(label.attributedStringValue.size().width)
        let pillW = min(col.width, max(120, textW + 22))
        let pillH: CGFloat = 20
        let pillX = col.x + floor((col.width - pillW) / 2)

        pillView.frame = NSRect(x: pillX, y: floor((bounds.height - pillH) / 2), width: pillW, height: pillH)
        label.frame = NSRect(x: 10, y: 2, width: max(20, pillW - 20), height: 15)

        let lineGap: CGFloat = 10
        let leftW = max(0, pillX - lineGap - col.x)
        leftLine.frame = NSRect(x: col.x, y: midY, width: leftW, height: 1)

        let rightX = pillView.frame.maxX + lineGap
        let rightW = max(0, col.x + col.width - rightX)
        rightLine.frame = NSRect(x: rightX, y: midY, width: rightW, height: 1)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let hairline = NSColor.white.withAlphaComponent(0.10).cgColor
            leftLine.layer?.backgroundColor = hairline
            rightLine.layer?.backgroundColor = hairline
            pillView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            pillView.layer?.borderWidth = 1
            pillView.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        }
    }

    static func requiredHeight() -> CGFloat {
        36
    }
}
