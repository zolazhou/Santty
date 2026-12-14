import AppKit

/// Lightweight outline entry for a single `AgentTurn` displayed in the left-edge minimap rail.
struct AgentTurnOutlineItem: Equatable, Sendable {
    let turnID: String
    let title: String
    let summary: String?
    let rowRange: Range<Int>
}

/// Pure, zero-LLM extractor producing a concise title (user prompt) and plain-text summary
/// (final assistant reply or live/status fallback) for each `AgentTurn`.
enum AgentTurnSummaryExtractor {
    static let maxTitleCharacters = 160
    static let maxSummaryCharacters = 280
    private static let maxRawScanCharacters = 2_048

    static func extractTitleAndSummary(for turn: AgentTurn, index: Int) -> (title: String, summary: String?) {
        let title = extractTitle(for: turn, index: index)
        let summary = extractSummary(for: turn)
        return (title, summary)
    }

    static func extractTitle(for turn: AgentTurn, index: Int) -> String {
        let displayText: String
        let displayImages: [String]
        if !turn.userImages.isEmpty {
            displayText = turn.userText
            displayImages = turn.userImages
        } else if turn.userText.contains("@") {
            let extracted = AgentUserImageExtractor.extract(from: turn.userText)
            displayText = extracted.cleanedText
            displayImages = extracted.imagePaths
        } else {
            displayText = turn.userText
            displayImages = []
        }

        let collapsed = collapseWhitespace(
            String(displayText.prefix(maxRawScanCharacters)),
            maxChars: maxTitleCharacters
        )
        if !collapsed.isEmpty {
            return collapsed
        }

        if !displayImages.isEmpty {
            if displayImages.count == 1 {
                let name = (displayImages[0] as NSString).lastPathComponent
                return name.isEmpty ? "[Image]" : collapseWhitespace(name, maxChars: maxTitleCharacters)
            }
            return "[\(displayImages.count) images]"
        }

        return "Turn \(index + 1)"
    }

    static func extractSummary(for turn: AgentTurn) -> String? {
        for item in turn.items.reversed() {
            if case let .assistantText(_, text, _) = item {
                let cleaned = stripMarkdownToPlainText(text, maxChars: maxSummaryCharacters)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }

        switch turn.status {
        case .waitingApproval:
            return "Waiting for approval…"
        case .running:
            return AgentToolCallPresentation.liveActivitySummary(for: turn) ?? "Working…"
        case let .failed(reason):
            let cleaned = collapseWhitespace(reason, maxChars: maxSummaryCharacters)
            return cleaned.isEmpty ? "Failed" : "✕ \(cleaned)"
        case .completed(.cancelled):
            if let changes = formattedChangesSummary(turn.changesSummary) {
                return changes
            }
            return "Interrupted"
        case .completed:
            if let changes = formattedChangesSummary(turn.changesSummary) {
                return changes
            }
            for item in turn.items.reversed() {
                switch item {
                case let .error(_, text):
                    let cleaned = collapseWhitespace(text, maxChars: maxSummaryCharacters)
                    if !cleaned.isEmpty { return "✕ \(cleaned)" }
                case let .notice(_, text):
                    let cleaned = collapseWhitespace(text, maxChars: maxSummaryCharacters)
                    if !cleaned.isEmpty { return cleaned }
                default:
                    continue
                }
            }
            return nil
        }
    }

    private static func formattedChangesSummary(_ summary: AgentTurnChangesSummary?) -> String? {
        guard let summary, !summary.isEmpty else { return nil }
        let fileWord = summary.fileCount == 1 ? "file" : "files"
        var parts = ["Modified \(summary.fileCount) \(fileWord)"]
        if summary.totalAddedLines > 0 || summary.totalRemovedLines > 0 {
            parts.append("(+\(summary.totalAddedLines) -\(summary.totalRemovedLines))")
        }
        return parts.joined(separator: " ")
    }

    static func stripMarkdownToPlainText(_ raw: String, maxChars: Int = maxSummaryCharacters) -> String {
        let bounded = String(raw.prefix(maxRawScanCharacters))
        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(16)
        var collectedChars = 0

        for rawLine in bounded.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // Skip fenced code block markers (` ```lang `, `~~~`).
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                continue
            }

            // Skip horizontal rules (`---`, `***`, `___`).
            if isHorizontalRule(line) {
                continue
            }

            // Strip leading blockquote markers (`> `).
            while line.hasPrefix(">") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty { continue }

            // Strip ATX heading markers (`# `, `## `, ...).
            if line.hasPrefix("#") {
                let hashes = line.prefix(while: { $0 == "#" })
                if hashes.count <= 6 {
                    let rest = line.dropFirst(hashes.count)
                    if rest.isEmpty || rest.first == " " || rest.first == "\t" {
                        line = rest.trimmingCharacters(in: .whitespaces)
                    }
                }
            }

            // Strip list item / task checkbox prefixes.
            line = stripListPrefix(line)
            if line.isEmpty { continue }

            // Strip inline markdown constructs (links, images, inline code, emphasis).
            line = stripInlineMarkdown(line)
            let normalized = collapseWhitespace(line, maxChars: maxChars)
            if normalized.isEmpty { continue }

            cleanedLines.append(normalized)
            collectedChars += normalized.count + 1
            if collectedChars >= maxChars + 32 {
                break
            }
        }

        return collapseWhitespace(cleanedLines.joined(separator: " "), maxChars: maxChars)
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func stripListPrefix(_ line: String) -> String {
        var result = line
        if result.hasPrefix("- ") || result.hasPrefix("* ") || result.hasPrefix("+ ") {
            result = String(result.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        } else {
            let digits = result.prefix(while: \.isNumber)
            if !digits.isEmpty, digits.count <= 4 {
                let afterDigits = result.dropFirst(digits.count)
                if afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") {
                    result = String(afterDigits.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                }
            }
        }

        if result.hasPrefix("[ ] ") || result.hasPrefix("[x] ") || result.hasPrefix("[X] ") {
            result = String(result.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private static func stripInlineMarkdown(_ line: String) -> String {
        // 1. Replace markdown links `[label](url)` and images `![alt](url)` with their visible text.
        var output = ""
        output.reserveCapacity(line.count)
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let isImage = chars[i] == "!" && i + 1 < chars.count && chars[i + 1] == "["
            if isImage || chars[i] == "[" {
                let openBracket = isImage ? i + 1 : i
                if let closeBracket = findMatching(chars, start: openBracket + 1, target: "]"),
                   closeBracket + 1 < chars.count,
                   chars[closeBracket + 1] == "(",
                   let closeParen = findMatching(chars, start: closeBracket + 2, target: ")") {
                    let label = String(chars[(openBracket + 1)..<closeBracket])
                    output.append(label)
                    i = closeParen + 1
                    continue
                }
            }
            output.append(chars[i])
            i += 1
        }

        // 2. Remove backticks and double-character emphasis markers (`**`, `__`, `~~`).
        output = output
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "~~", with: "")

        // 3. Remove paired single-character emphasis (`*word*` / `_word_`) without corrupting
        //    identifiers like `foo_bar_baz` or arithmetic like `2 * 3`.
        output = stripPairedDelimiter(output, delimiter: "*", requireBoundary: false)
        output = stripPairedDelimiter(output, delimiter: "_", requireBoundary: true)
        return output
    }

    private static func findMatching(_ chars: [Character], start: Int, target: Character) -> Int? {
        var idx = start
        while idx < chars.count {
            if chars[idx] == target { return idx }
            idx += 1
        }
        return nil
    }

    private static func stripPairedDelimiter(
        _ input: String,
        delimiter: Character,
        requireBoundary: Bool
    ) -> String {
        guard input.contains(delimiter) else { return input }
        let chars = Array(input)
        var result = ""
        result.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if chars[i] == delimiter {
                let prevIsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
                let nextExists = i + 1 < chars.count && !chars[i + 1].isWhitespace && chars[i + 1] != delimiter
                if (!requireBoundary || !prevIsWord), nextExists {
                    var j = i + 1
                    var matchedClose: Int?
                    while j < chars.count {
                        if chars[j] == delimiter {
                            let beforeCloseIsSpace = chars[j - 1].isWhitespace
                            let afterCloseIsWord = j + 1 < chars.count && (chars[j + 1].isLetter || chars[j + 1].isNumber)
                            if !beforeCloseIsSpace && (!requireBoundary || !afterCloseIsWord) {
                                matchedClose = j
                                break
                            }
                        }
                        j += 1
                    }
                    if let close = matchedClose {
                        result.append(contentsOf: chars[(i + 1)..<close])
                        i = close + 1
                        continue
                    }
                }
            }
            result.append(chars[i])
            i += 1
        }
        return result
    }

    private static func collapseWhitespace(_ text: String, maxChars: Int) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > maxChars else { return collapsed }
        return String(collapsed.prefix(maxChars)) + "…"
    }
}

// MARK: - Left-Edge Turn Minimap Rail

/// Minimalist left-edge rail rendering one horizontal rounded bar per `AgentTurn`.
/// Idle bars stay subtle and compact; the active viewport turn and hovered bar extend slightly
/// to the right in monochrome light gray/white. Never steals first responder.
@MainActor
final class AgentTurnMinimapRailView: NSView {
    static let railWidth: CGFloat = 28
    static let barLeadingX: CGFloat = 8
    static let minimumPaneWidth: CGFloat = 320
    static let defaultPitch: CGFloat = 9
    static let minimumPitch: CGFloat = 5
    static let idleBarWidth: CGFloat = 10
    static let activeBarWidth: CGFloat = 15
    static let hoveredBarWidth: CGFloat = 18
    static let idleBarHeight: CGFloat = 2
    static let hoveredBarHeight: CGFloat = 2.5

    private var items: [AgentTurnOutlineItem] = []
    private var barLayers: [CALayer] = []
    private var trackingArea: NSTrackingArea?
    private var interactiveBandRect: NSRect = .zero
    private var currentPitch: CGFloat = defaultPitch
    private var firstBarCenterY: CGFloat = 0
    private weak var observedWindow: NSWindow?

    private(set) var activeIndex: Int?
    private(set) var hoveredIndex: Int?

    var onHoverIndexChange: ((Int?) -> Void)?
    var onSelectTurn: ((String) -> Void)?
    var onScrollWheel: ((NSEvent) -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override var isHidden: Bool {
        didSet {
            guard oldValue != isHidden else { return }
            if isHidden {
                clearHover()
                updateTrackingAreas()
            } else {
                layoutBars(animated: false)
                updateTrackingAreas()
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func update(items: [AgentTurnOutlineItem], activeIndex: Int?) {
        let countChanged = self.items.count != items.count
        let clampedActive = activeIndex.flatMap { items.indices.contains($0) ? $0 : nil }
        let clampedHovered = hoveredIndex.flatMap { items.indices.contains($0) ? $0 : nil }

        let activeChanged = self.activeIndex != clampedActive
        let hoverChanged = self.hoveredIndex != clampedHovered

        self.items = items
        self.activeIndex = clampedActive
        if hoverChanged {
            self.hoveredIndex = clampedHovered
            onHoverIndexChange?(clampedHovered)
        }

        if countChanged {
            syncBarLayerCount()
            layoutBars(animated: false)
            updateTrackingAreas()
        } else if activeChanged || hoverChanged {
            layoutBars(animated: true)
        }
    }

    func setActiveIndex(_ index: Int?) {
        let clamped = index.flatMap { items.indices.contains($0) ? $0 : nil }
        guard activeIndex != clamped else { return }
        activeIndex = clamped
        layoutBars(animated: true)
    }

    func clearHover() {
        setHoveredIndex(nil)
    }

    func setHoveredIndexForTesting(_ index: Int?) {
        let clamped = index.flatMap { items.indices.contains($0) ? $0 : nil }
        setHoveredIndex(clamped)
    }

    func barCenterY(at index: Int) -> CGFloat? {
        guard items.indices.contains(index) else { return nil }
        return firstBarCenterY + CGFloat(index) * currentPitch
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observedWindow {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didResignKeyNotification,
                object: observedWindow
            )
            self.observedWindow = nil
        }
        if let window {
            observedWindow = window
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(hostWindowDidResignKey),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
        } else {
            clearHover()
        }
    }

    @objc private func hostWindowDidResignKey() {
        clearHover()
    }

    override func viewDidHide() {
        super.viewDidHide()
        clearHover()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layoutBars(animated: false)
    }

    override func layout() {
        super.layout()
        layoutBars(animated: false)
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        guard !isHidden, !interactiveBandRect.isEmpty else { return }
        let area = NSTrackingArea(
            rect: interactiveBandRect,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard !isHidden, !interactiveBandRect.isEmpty else { return }
        addCursorRect(interactiveBandRect, cursor: .pointingHand)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, items.count >= 2 else { return nil }
        let local = convert(point, from: superview)
        return interactiveBandRect.contains(local) ? self : nil
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(for: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        setHoveredIndex(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard let index = barIndex(at: local) ?? hoveredIndex, items.indices.contains(index) else {
            return
        }
        onSelectTurn?(items[index].turnID)
    }

    override func scrollWheel(with event: NSEvent) {
        if let onScrollWheel {
            onScrollWheel(event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    private func updateHover(for event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        setHoveredIndex(barIndex(at: local))
    }

    private func setHoveredIndex(_ next: Int?) {
        guard hoveredIndex != next else { return }
        hoveredIndex = next
        layoutBars(animated: true)
        onHoverIndexChange?(next)
    }

    private func barIndex(at localPoint: NSPoint) -> Int? {
        guard !items.isEmpty, interactiveBandRect.contains(localPoint), currentPitch > 0 else {
            return nil
        }
        let raw = Int(((localPoint.y - firstBarCenterY) / currentPitch).rounded())
        return min(items.count - 1, max(0, raw))
    }

    private func syncBarLayerCount() {
        guard let rootLayer = layer else { return }
        while barLayers.count > items.count {
            barLayers.removeLast().removeFromSuperlayer()
        }
        while barLayers.count < items.count {
            let bar = CALayer()
            bar.masksToBounds = true
            rootLayer.addSublayer(bar)
            barLayers.append(bar)
        }
    }

    private func layoutBars(animated: Bool) {
        let count = items.count
        guard count > 0, bounds.height > 8 else {
            interactiveBandRect = .zero
            return
        }

        let maxStackHeight = max(24, floor(bounds.height * 0.72))
        if count == 1 {
            currentPitch = Self.defaultPitch
        } else {
            let naturalSpan = CGFloat(count - 1) * Self.defaultPitch
            if naturalSpan <= maxStackHeight {
                currentPitch = Self.defaultPitch
            } else {
                currentPitch = max(Self.minimumPitch, floor(maxStackHeight / CGFloat(count - 1)))
            }
        }

        let span = CGFloat(max(0, count - 1)) * currentPitch
        if span <= maxStackHeight {
            firstBarCenterY = floor((bounds.height - span) / 2)
        } else {
            // Very long thread: keep the active turn anchored near vertical center so
            // bars stay stationary under the pointer while hovering.
            let anchorIndex = activeIndex ?? (count - 1)
            let desiredCenterY = bounds.height * 0.5
            let rawOrigin = desiredCenterY - CGFloat(anchorIndex) * currentPitch
            let topLimit: CGFloat = 12
            let bottomLimit = bounds.height - 12 - span
            firstBarCenterY = min(topLimit, max(bottomLimit, floor(rawOrigin)))
        }

        let visibleFirstY = max(0, firstBarCenterY - 12)
        let visibleLastY = min(bounds.height, firstBarCenterY + span + 12)
        interactiveBandRect = NSRect(
            x: 0,
            y: visibleFirstY,
            width: bounds.width,
            height: max(0, visibleLastY - visibleFirstY)
        )

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let idleColor = NSColor.white.withAlphaComponent(0.30).cgColor
            let activeColor = NSColor.white.withAlphaComponent(0.68).cgColor
            let hoveredColor = NSColor.white.withAlphaComponent(0.94).cgColor

            CATransaction.begin()
            if animated {
                CATransaction.setAnimationDuration(0.12)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
            } else {
                CATransaction.setDisableActions(true)
            }

            for index in 0..<count {
                let layer = barLayers[index]
                let isHovered = hoveredIndex == index
                let isActive = activeIndex == index
                let barWidth: CGFloat
                let barHeight: CGFloat
                let color: CGColor

                if isHovered {
                    barWidth = Self.hoveredBarWidth
                    barHeight = Self.hoveredBarHeight
                    color = hoveredColor
                } else if isActive {
                    barWidth = Self.activeBarWidth
                    barHeight = Self.idleBarHeight
                    color = activeColor
                } else {
                    barWidth = Self.idleBarWidth
                    barHeight = Self.idleBarHeight
                    color = idleColor
                }

                let centerY = firstBarCenterY + CGFloat(index) * currentPitch
                layer.frame = NSRect(
                    x: Self.barLeadingX,
                    y: centerY - barHeight / 2,
                    width: barWidth,
                    height: barHeight
                )
                layer.cornerRadius = barHeight / 2
                layer.backgroundColor = color
            }

            CATransaction.commit()
        }
    }
}

// MARK: - Hover Preview Card

/// Non-interactive translucent hover card displaying a turn's prompt title and concise
/// multi-line assistant summary alongside the hovered left-edge bar.
@MainActor
final class AgentTurnPreviewCardView: NSView {
    private static let horizontalPadding: CGFloat = 14
    private static let verticalPadding: CGFloat = 12
    private static let titleSummaryGap: CGFloat = 6
    private static let cornerRadius: CGFloat = 12
    private static let maxCardWidth: CGFloat = 300
    private static let minCardWidth: CGFloat = 152

    private let surfaceContainer = NSView()
    private let glassView = NSVisualEffectView()
    private let tintView = NSView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")

    private var typography: AgentPaneTypography = .default
    private var isFloatingPane = false
    private(set) var currentItem: AgentTurnOutlineItem?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        surfaceContainer.wantsLayer = true
        surfaceContainer.layer?.cornerRadius = Self.cornerRadius
        surfaceContainer.layer?.masksToBounds = true
        addSubview(surfaceContainer)

        glassView.blendingMode = .withinWindow
        glassView.material = .popover
        glassView.state = .active
        surfaceContainer.addSubview(glassView)

        tintView.wantsLayer = true
        surfaceContainer.addSubview(tintView)

        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.drawsBackground = false
        titleLabel.isBordered = false
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.truncatesLastVisibleLine = true
        surfaceContainer.addSubview(titleLabel)

        summaryLabel.isEditable = false
        summaryLabel.isSelectable = false
        summaryLabel.drawsBackground = false
        summaryLabel.isBordered = false
        summaryLabel.maximumNumberOfLines = 3
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.cell?.truncatesLastVisibleLine = true
        surfaceContainer.addSubview(summaryLabel)

        isHidden = true
        alphaValue = 0
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func configure(item: AgentTurnOutlineItem, typography: AgentPaneTypography) {
        self.currentItem = item
        self.typography = typography

        let titleFont = typography.bodyFont(ofSize: typography.chromeScaled(13), weight: .semibold)
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.lineBreakMode = .byTruncatingTail
        titleStyle.lineSpacing = 1.5
        titleLabel.attributedStringValue = NSAttributedString(
            string: item.title,
            attributes: [
                .font: titleFont,
                .foregroundColor: ListPaneStyle.primaryTextColor,
                .paragraphStyle: titleStyle,
            ]
        )

        if let summary = item.summary, !summary.isEmpty {
            let bodyFont = typography.bodyFont(ofSize: typography.chromeScaled(12.5), weight: .regular)
            let bodyStyle = NSMutableParagraphStyle()
            bodyStyle.lineBreakMode = .byTruncatingTail
            bodyStyle.lineSpacing = 3
            summaryLabel.attributedStringValue = NSAttributedString(
                string: summary,
                attributes: [
                    .font: bodyFont,
                    .foregroundColor: ListPaneStyle.secondaryTextColor,
                    .paragraphStyle: bodyStyle,
                ]
            )
            summaryLabel.isHidden = false
        } else {
            summaryLabel.stringValue = ""
            summaryLabel.isHidden = true
        }

        needsLayout = true
    }

    func fittingSize(maxAvailableWidth: CGFloat) -> NSSize {
        guard currentItem != nil else { return .zero }
        let scaledMax = ceil(Self.maxCardWidth * typography.chromeScale)
        let maxW = max(120, min(scaledMax, floor(maxAvailableWidth)))
        let minW = min(maxW, ceil(Self.minCardWidth * typography.chromeScale))

        let titleSingleLineW = ceil(titleLabel.attributedStringValue.size().width)
        let summarySingleLineW = summaryLabel.isHidden ? 0 : ceil(summaryLabel.attributedStringValue.size().width)
        let naturalW = max(titleSingleLineW, summarySingleLineW) + Self.horizontalPadding * 2 + 2
        let width = min(maxW, max(minW, naturalW))
        let innerW = max(40, width - Self.horizontalPadding * 2)

        let titleH = measuredTextHeight(for: titleLabel, width: innerW, maxLines: 2, lineSpacing: 1.5)
        let summaryH: CGFloat
        if summaryLabel.isHidden {
            summaryH = 0
        } else {
            summaryH = measuredTextHeight(for: summaryLabel, width: innerW, maxLines: 3, lineSpacing: 3)
        }

        let contentH = titleH + (summaryH > 0 ? Self.titleSummaryGap + summaryH : 0)
        let height = ceil(Self.verticalPadding * 2 + contentH)
        return NSSize(width: width, height: height)
    }

    private func measuredTextHeight(
        for label: NSTextField,
        width: CGFloat,
        maxLines: Int,
        lineSpacing: CGFloat
    ) -> CGFloat {
        let attributed = label.attributedStringValue
        let font: NSFont
        if attributed.length > 0, let attrFont = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont {
            font = attrFont
        } else {
            font = NSFont.systemFont(ofSize: 13)
        }
        let singleLine = ceil(font.ascender - font.descender + font.leading)
        guard attributed.length > 0 else { return singleLine }
        let fitted = label.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height
        let maxHeight = ceil(singleLine * CGFloat(maxLines) + lineSpacing * CGFloat(max(0, maxLines - 1))) + 3
        return min(maxHeight, max(singleLine, ceil(fitted)))
    }

    override func layout() {
        super.layout()
        surfaceContainer.frame = bounds
        glassView.frame = surfaceContainer.bounds
        tintView.frame = surfaceContainer.bounds
        layer?.shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: Self.cornerRadius,
            cornerHeight: Self.cornerRadius,
            transform: nil
        )

        let innerW = max(40, bounds.width - Self.horizontalPadding * 2)
        let titleH = measuredTextHeight(for: titleLabel, width: innerW, maxLines: 2, lineSpacing: 1.5)
        titleLabel.frame = NSRect(
            x: Self.horizontalPadding,
            y: Self.verticalPadding,
            width: innerW,
            height: titleH
        )

        if !summaryLabel.isHidden {
            let summaryH = measuredTextHeight(for: summaryLabel, width: innerW, maxLines: 3, lineSpacing: 3)
            summaryLabel.frame = NSRect(
                x: Self.horizontalPadding,
                y: titleLabel.frame.maxY + Self.titleSummaryGap,
                width: innerW,
                height: summaryH
            )
        }
    }

    func updateAppearance(isFloating: Bool? = nil) {
        if let isFloating {
            isFloatingPane = isFloating
        }
        let glass = surfaceContainer.updateGlassBackground(cornerRadius: Self.cornerRadius) != nil
        glassView.isHidden = glass
        tintView.isHidden = glass

        let tintAlpha: CGFloat = 0.56
        effectiveAppearance.performAsCurrentDrawingAppearance {
            tintView.layer?.backgroundColor = NSColor(white: 0.14, alpha: tintAlpha).cgColor
            surfaceContainer.layer?.borderWidth = glass ? 0 : 1
            surfaceContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.42
            layer?.shadowRadius = 14
            layer?.shadowOffset = CGSize(width: 0, height: -4)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }
}
