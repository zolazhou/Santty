import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers

enum AgentComposerFileDrop {
    static let draggedTypes: [NSPasteboard.PasteboardType] = [.fileURL]

    static func canReadFileURLs(from pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
    }

    static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        guard let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        var seen = Set<URL>()
        var result: [URL] = []
        for url in urls where url.isFileURL {
            let standardized = url.standardizedFileURL
            if seen.insert(standardized).inserted {
                result.append(standardized)
            }
        }
        return result
    }
}

/// Custom `NSTextView` with strict CJK/IME safety (`hasMarkedText()`) and full
/// keyboard-driven shortcuts for the Agent Chat Composer.
@MainActor
final class AgentComposerTextView: NSTextView {
    fileprivate lazy var markdown = AgentComposerMarkdown(editor: self)
    lazy var suggestions = ComposerSuggestions(editor: self)
    var onSubmit: (() -> Void)?
    var onTextHeightChange: (() -> Void)?
    var onFocusRequest: (() -> Void)?
    var onOpenModelPicker: (() -> Void)?
    var onOpenCommandPalette: (() -> Void)?
    var slashPaletteTrigger: () -> ComposerSlashPaletteTrigger = { ComposerSettings.shared.accessory.slashPaletteTrigger }
    var onCyclePermissionMode: (() -> Void)?
    var onOpenPermissionPicker: (() -> Void)?
    var onNewSession: (() -> Void)?
    var onCancelOrStop: (() -> Void)?
    var onApproveOnce: (() -> Void)?
    var onApproveAlways: (() -> Void)?
    var onRejectApproval: (() -> Void)?
    var hasPendingApproval: (() -> Bool)?
    var onApprovalKeyEvent: ((NSEvent) -> Bool)?
    var onApprovalMove: ((Int) -> Void)?
    var onApprovalSelectNumber: ((Int) -> Bool)?
    var onApprovalSubmit: (() -> Void)?
    var onApprovalSkip: (() -> Void)?
    var hasActiveCompletion: (() -> Bool)?
    var hasVisibleCommandPalette: (() -> Bool)?
    var onCommandPaletteDismiss: (() -> Void)?
    var onCompletionMove: ((Int) -> Void)?
    var onHistoryMove: ((Int) -> Bool)?
    fileprivate var historyCursor: (threadID: UUID, index: Int)?
    var onCompletionAccept: (() -> Bool)?
    var onCompletionDismiss: (() -> Void)?
    var onPaletteTrigger: ((AgentComposerTrigger) -> Void)?
    private var editedRange: NSRange?
    private var insertingPaletteResult = false
    var onScrollTimelinePage: ((CGFloat) -> Void)?
    var onJumpTimelineBottom: (() -> Void)?
    var onPerformFontKeyEquivalent: ((NSEvent) -> Bool)?
    var onFileDragActiveChange: ((Bool) -> Void)?
    var onFileDrop: (([URL]) -> Bool)?
    private var isHandlingFileDrag = false

    var placeholderText: String = "Ask anything…" {
        didSet { needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        onFocusRequest?()
        if let window {
            if !window.isKeyWindow {
                window.makeKeyAndOrderFront(nil)
            }
            if window.firstResponder !== self {
                window.makeFirstResponder(self)
            } else if inputContext !== NSTextInputContext.current {
                window.makeFirstResponder(nil)
                window.makeFirstResponder(self)
            }
        }
        if suggestions.click(event) { return }
        suggestions.dismiss()
        markdown.selectingWithMouse = true
        super.mouseDown(with: event)
        markdown.selectingWithMouse = false
        markdown.scheduleUpdate()
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { onFocusRequest?() }
        markdown.scheduleUpdate()
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        suggestions.dismiss()
        markdown.scheduleUpdate()
        return result
    }

    override func unmarkText() {
        super.unmarkText()
        markdown.scheduleUpdate()
    }

    private static let jpeg = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
    private static let pastedImages: AgentImageAttachmentStore = {
        // Remote sends can still be uploading after the composer clears its attachments.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-paste-\(UUID().uuidString)", isDirectory: true)
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in
            try? FileManager.default.removeItem(at: directory)
        }
        return AgentImageAttachmentStore(directory: directory)
    }()

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.png, Self.jpeg, .tiff, .fileURL] + super.readablePasteboardTypes
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard isEditable, let onFileDrop else {
            return super.readSelection(from: pasteboard, type: type)
        }
        if type == .fileURL {
            let urls = AgentComposerFileDrop.extractFileURLs(from: pasteboard)
            if !urls.isEmpty, urls.allSatisfy({ AgentMimeTypeResolver.detect(pathExtension: $0.pathExtension).isImage }) {
                return onFileDrop(urls)
            }
            if pasteboard.types?.contains(.string) == true {
                return super.readSelection(from: pasteboard, type: .string)
            }
        }
        guard type == .png || type == Self.jpeg || type == .tiff else {
            return super.readSelection(from: pasteboard, type: type)
        }
        guard let data = pasteboard.data(forType: type),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == type.rawValue,
              CGImageSourceGetCount(source) > 0 else { return false }

        let url: URL?
        if type == .tiff {
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            else { return false }
            url = Self.pastedImages.archiveImageData(png, filename: "paste.png")
        } else {
            url = Self.pastedImages.archiveImageData(data, filename: type == .png ? "paste.png" : "paste.jpg")
        }
        guard let url else { return false }
        return onFileDrop([url])
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onPerformFontKeyEquivalent?(event) == true {
            return true
        }
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        if KeybindingSettings.actions(matching: event).contains(.openComposerPalette) {
            onOpenCommandPalette?()
            return true
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // ⌘/ -> Open unified Agent + Model + Thinking Level popover
        if mods == .command, ch == "/" {
            onOpenModelPicker?()
            return true
        }
        // ⌘⇧L -> Open Permission Mode popover
        if mods == [.command, .shift], ch == "l" {
            onOpenPermissionPicker?()
            return true
        }
        // ⌘N -> Start new session (keeps locked Agent)
        if mods == .command, ch == "n" {
            onNewSession?()
            return true
        }
        // ⌘Y / ⌘⇧Y / ⌃X -> Quick keyboard approval decisions
        if mods == .command, ch == "y" {
            onApproveOnce?()
            return true
        }
        if mods == [.command, .shift], ch == "y" {
            onApproveAlways?()
            return true
        }
        if mods == .control, ch == "x" {
            onRejectApproval?()
            return true
        }
        // ⌘↓ -> Jump timeline to latest
        if mods == .command, event.keyCode == 125 {
            onJumpTimelineBottom?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])

        if !hasMarkedText() {
            let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

            // Escape -> Close the embedded command palette first when focus has returned to the input
            if event.keyCode == 53, mods.isEmpty, hasVisibleCommandPalette?() == true {
                onCommandPaletteDismiss?()
                return
            }

            let movement: Int? = if (event.keyCode == 126 && mods.isEmpty) || (mods == .control && ch == "p") {
                -1
            } else if (event.keyCode == 125 && mods.isEmpty) || (mods == .control && ch == "n") {
                1
            } else {
                nil
            }

            if hasActiveCompletion?() == true {
                if let movement {
                    onCompletionMove?(movement)
                    return
                }
                if (event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 48), mods.isEmpty {
                    if onCompletionAccept?() == true { return }
                }
                if event.keyCode == 53, mods.isEmpty {
                    onCompletionDismiss?()
                    return
                }
            }

            let approvalActive = hasPendingApproval?() == true && string.isEmpty

            if approvalActive {
                if let onApprovalKeyEvent, onApprovalKeyEvent(event) {
                    return
                }
                if let movement {
                    onApprovalMove?(movement)
                    return
                }
                if mods.isEmpty, let num = Int(ch), onApprovalSelectNumber?(num) == true {
                    return
                }
                if (event.keyCode == 36 || event.keyCode == 76), mods.isEmpty {
                    onApprovalSubmit?()
                    return
                }
                if event.keyCode == 53, mods.isEmpty {
                    onApprovalSkip?()
                    return
                }
            }

            if mods.isEmpty, event.keyCode == 48, suggestions.accept() { return }
            if mods.isEmpty, event.keyCode == 53, suggestions.dismiss() { return }
            if let movement, onHistoryMove?(movement) == true { return }

            // Return -> Send, Shift+Return -> Newline
            if event.keyCode == 36 || event.keyCode == 76 {
                if mods == .shift {
                    insertNewline(nil)
                    onTextHeightChange?()
                    return
                }
                if mods.isEmpty || mods == .command {
                    onSubmit?()
                    return
                }
            }
            // Shift+Tab -> Cycle Permission Mode
            if event.keyCode == 48, mods == .shift {
                onCyclePermissionMode?()
                return
            }
            // Escape -> Stop active turn
            if event.keyCode == 53, mods.isEmpty {
                onCancelOrStop?()
                return
            }
            // PageUp / PageDown -> Scroll Timeline without leaving Composer
            if event.keyCode == 116 {
                onScrollTimelinePage?(-0.85)
                return
            }
            if event.keyCode == 121 {
                onScrollTimelinePage?(0.85)
                return
            }
        }

        super.keyDown(with: event)
        onTextHeightChange?()
    }

    @objc fileprivate func recordEdit(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        historyCursor = nil
        editedRange = storage.editedRange
        suggestions.edited(storage)
    }

    func insertPaletteResult(_ text: String, replacing range: NSRange) {
        insertingPaletteResult = true
        defer { insertingPaletteResult = false }
        insertText(text, replacementRange: range)
    }

    func acceptWritingSuggestion(_ text: String, replacing range: NSRange) {
        breakUndoCoalescing()
        insertPaletteResult(text, replacing: range)
        breakUndoCoalescing()
        // Only insertions chain completions. Wait for a user edit before proofreading again.
        if range.length == 0 {
            suggestions.schedule(code: markdown.protectedRanges, checkGrammar: false)
        }
    }

    override func didChangeText() {
        let edit = editedRange
        editedRange = nil
        super.didChangeText()
        markdown.render()
        needsDisplay = true
        onTextHeightChange?()
        guard let edit, !insertingPaletteResult, !hasMarkedText(),
              undoManager?.isUndoing != true, undoManager?.isRedoing != true else { return }
        if let trigger = AgentComposerTrigger.detect(
            in: string,
            cursorUTF16Location: selectedRange().location,
            editedRange: edit,
            slashTrigger: slashPaletteTrigger()
        ) {
            onPaletteTrigger?(trigger)
        } else {
            suggestions.schedule(code: markdown.protectedRanges)
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if AgentComposerFileDrop.canReadFileURLs(from: sender.draggingPasteboard) {
            isHandlingFileDrag = true
            onFileDragActiveChange?(true)
            return .copy
        }
        isHandlingFileDrag = false
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if AgentComposerFileDrop.canReadFileURLs(from: sender.draggingPasteboard) {
            isHandlingFileDrag = true
            onFileDragActiveChange?(true)
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if isHandlingFileDrag {
            isHandlingFileDrag = false
            onFileDragActiveChange?(false)
            return
        }
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        if isHandlingFileDrag {
            isHandlingFileDrag = false
            onFileDragActiveChange?(false)
            return
        }
        super.draggingEnded(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if isHandlingFileDrag || AgentComposerFileDrop.canReadFileURLs(from: sender.draggingPasteboard) {
            return true
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = AgentComposerFileDrop.extractFileURLs(from: sender.draggingPasteboard)
        if isHandlingFileDrag || !urls.isEmpty {
            isHandlingFileDrag = false
            onFileDragActiveChange?(false)
            guard !urls.isEmpty else { return false }
            return onFileDrop?(urls) ?? false
        }
        return super.performDragOperation(sender)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        suggestions.draw()
        if string.isEmpty, !placeholderText.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 13.5),
                .foregroundColor: SanttyColors.textTertiary,
            ]
            let inset = textContainerInset
            let padding = textContainer?.lineFragmentPadding ?? 0
            NSAttributedString(string: placeholderText, attributes: attrs)
                .draw(at: NSPoint(x: inset.width + padding, y: inset.height))
        }
    }
}

/// Interactive pill button used in the Composer footer bar for Model+Reasoning and Permission Mode.
@MainActor
private final class AgentComposerPillControl: NSControl {
    private let leadingIconView = NSImageView()
    private let labelField = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var chromeScale: CGFloat = 1
    var isActivePopover = false { didSet { updateAppearance() } }
    var iconOnly = false {
        didSet {
            guard oldValue != iconOnly else { return }
            labelField.isHidden = iconOnly
            needsLayout = true
        }
    }
    var showsBackgroundWhenIdle = false { didSet { updateAppearance() } }
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11

        leadingIconView.unregisterDraggedTypes()
        leadingIconView.imageScaling = .scaleProportionallyDown
        leadingIconView.isHidden = true
        addSubview(leadingIconView)

        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        addSubview(labelField)

        chevronView.unregisterDraggedTypes()
        chevronView.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: nil)
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.contentTintColor = SanttyColors.textTertiary
        addSubview(chevronView)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        leadingImage: NSImage? = nil,
        leadingSymbol: String? = nil,
        attributedTitle: NSAttributedString,
        showsChevron: Bool = true,
        chromeScale: CGFloat = 1
    ) {
        let scaleChanged = self.chromeScale != chromeScale
        self.chromeScale = chromeScale
        if scaleChanged {
            layer?.cornerRadius = ceil(11 * chromeScale)
        }
        var didChange = scaleChanged
        if let leadingImage {
            if leadingIconView.image !== leadingImage {
                leadingIconView.image = leadingImage
                didChange = true
            }
            if leadingIconView.contentTintColor != nil {
                leadingIconView.contentTintColor = nil
            }
            if leadingIconView.isHidden {
                leadingIconView.isHidden = false
                didChange = true
            }
        } else if let leadingSymbol {
            let symbolImage = NSImage(systemSymbolName: leadingSymbol, accessibilityDescription: nil)
            if leadingIconView.image?.name() != symbolImage?.name() || leadingIconView.isHidden {
                leadingIconView.image = symbolImage
                didChange = true
            }
            leadingIconView.contentTintColor = SanttyColors.textSecondary
            if leadingIconView.isHidden {
                leadingIconView.isHidden = false
                didChange = true
            }
        } else {
            if leadingIconView.image != nil {
                leadingIconView.image = nil
                didChange = true
            }
            if !leadingIconView.isHidden {
                leadingIconView.isHidden = true
                didChange = true
            }
        }
        if labelField.attributedStringValue != attributedTitle {
            labelField.attributedStringValue = attributedTitle
            didChange = true
        }
        if chevronView.isHidden != !showsChevron {
            chevronView.isHidden = !showsChevron
            didChange = true
        }
        if didChange {
            needsLayout = true
        }
    }

    func fittingWidth(maxWidth: CGFloat) -> CGFloat {
        let iconW: CGFloat = leadingIconView.isHidden ? 0 : ceil(18 * chromeScale)
        let chevronW: CGFloat = chevronView.isHidden ? 0 : ceil(14 * chromeScale)
        let textW = ceil(labelField.attributedStringValue.size().width)
        return min(maxWidth, max(56, 10 + iconW + textW + 6 + chevronW + 8))
    }

    override func layout() {
        super.layout()
        let iconSize = ceil(13 * chromeScale)
        var x: CGFloat = iconOnly ? floor((bounds.width - iconSize) / 2) : 10
        if !leadingIconView.isHidden {
            leadingIconView.frame = NSRect(x: x, y: floor((bounds.height - iconSize) / 2), width: iconSize, height: iconSize)
            x += iconSize + 5
        }
        let chevronSize = ceil(10 * chromeScale)
        let chevronW: CGFloat = chevronView.isHidden ? 0 : chevronSize + 4
        let textW = max(10, bounds.width - x - chevronW - 10)
        let labelH = max(17, ceil(labelField.attributedStringValue.size().height) + 2)
        labelField.frame = NSRect(x: x, y: floor((bounds.height - labelH) / 2), width: textW, height: labelH)
        if !chevronView.isHidden {
            chevronView.frame = NSRect(x: bounds.width - chevronSize - 9, y: floor((bounds.height - chevronSize) / 2), width: chevronSize, height: chevronSize)
        }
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

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isActivePopover {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
            } else if showsBackgroundWhenIdle {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }
}

enum AgentContextUsageFormatter {
    struct DetailRow: Equatable {
        let label: String
        let value: String
    }

    struct PopoverContent: Equatable {
        let title: String
        let percentText: String?
        let summaryText: String?
        let fraction: Double?
        let rows: [DetailRow]
    }

    static func compactTokenCount(_ tokens: Int) -> String {
        let clamped = max(0, tokens)
        if clamped >= 1_000_000 {
            let value = Double(clamped) / 1_000_000.0
            let formatted = String(format: "%.1f", value)
            let clean = formatted.hasSuffix(".0") ? String(formatted.dropLast(2)) : formatted
            return "\(clean)M"
        }
        if clamped >= 100_000 {
            let roundedK = Int((Double(clamped) / 1_000.0).rounded())
            return "\(roundedK)k"
        }
        if clamped >= 1_000 {
            let value = Double(clamped) / 1_000.0
            let formatted = String(format: "%.1f", value)
            let clean = formatted.hasSuffix(".0") ? String(formatted.dropLast(2)) : formatted
            return "\(clean)k"
        }
        return "\(clamped)"
    }

    static func badgeText(for usage: AgentContextUsage) -> String {
        if let percent = usage.percent {
            return "\(percent)%"
        }
        return compactTokenCount(usage.usedTokens)
    }

    static func toolTipText(for usage: AgentContextUsage) -> String {
        let exactUsed = groupedInteger(usage.usedTokens)
        var lines: [String] = []
        if usage.contextWindow > 0 {
            let percent = usage.percent ?? 0
            let compactUsed = compactTokenCount(usage.usedTokens)
            let compactWindow = compactTokenCount(usage.contextWindow)
            let exactWindow = groupedInteger(usage.contextWindow)
            lines.append("Context: \(compactUsed) / \(compactWindow) (\(percent)%)")
            lines.append("\(exactUsed) / \(exactWindow) tokens")
        } else {
            lines.append("Context: \(exactUsed) tokens")
        }
        if let costUSD = usage.costUSD, costUSD > 0 {
            lines.append("Session cost: \(formattedUSD(costUSD))")
        }
        return lines.joined(separator: "\n")
    }

    static func popoverContent(for usage: AgentContextUsage) -> PopoverContent {
        let exactUsed = groupedInteger(usage.usedTokens)
        var rows: [DetailRow] = []
        let title: String
        let percentText: String?
        let summaryText: String?

        if usage.contextWindow > 0 {
            let percent = usage.percent ?? 0
            let compactUsed = compactTokenCount(usage.usedTokens)
            let compactWindow = compactTokenCount(usage.contextWindow)
            let exactWindow = groupedInteger(usage.contextWindow)
            let exactRemaining = groupedInteger(max(0, usage.contextWindow - usage.usedTokens))
            title = "Context Window"
            percentText = "\(percent)%"
            summaryText = "\(compactUsed) / \(compactWindow) tokens"
            rows.append(DetailRow(label: "Used", value: "\(exactUsed) tokens"))
            rows.append(DetailRow(label: "Limit", value: "\(exactWindow) tokens"))
            rows.append(DetailRow(label: "Remaining", value: "\(exactRemaining) tokens"))
        } else {
            title = "Context Usage"
            percentText = nil
            summaryText = nil
            rows.append(DetailRow(label: "Used", value: "\(exactUsed) tokens"))
        }

        if let costUSD = usage.costUSD, costUSD > 0 {
            rows.append(DetailRow(label: "Session cost", value: formattedUSD(costUSD)))
        }

        return PopoverContent(
            title: title,
            percentText: percentText,
            summaryText: summaryText,
            fraction: usage.fraction,
            rows: rows
        )
    }

    static func ringColor(for fraction: Double?) -> NSColor {
        guard let fraction else {
            return NSColor.white.withAlphaComponent(0.62)
        }
        if fraction >= 0.85 {
            return NSColor.systemRed
        }
        if fraction >= 0.70 {
            return NSColor.systemOrange
        }
        return NSColor.white.withAlphaComponent(0.62)
    }

    static func accentTextColor(for fraction: Double?) -> NSColor {
        guard let fraction else {
            return SanttyColors.textPrimary
        }
        if fraction >= 0.85 {
            return NSColor.systemRed
        }
        if fraction >= 0.70 {
            return NSColor.systemOrange
        }
        return SanttyColors.textPrimary
    }

    private static func groupedInteger(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: NSNumber(value: max(0, value))) ?? "\(max(0, value))"
    }

    private static func formattedUSD(_ amount: Double) -> String {
        if amount < 0.01 {
            return String(format: "$%.4f", amount)
        }
        return String(format: "$%.2f", amount)
    }
}

/// Circular ring drawn in CoreGraphics for crisp retina rendering of context window fill.
@MainActor
private final class AgentContextRingView: NSView {
    var fraction: Double = 0 {
        didSet {
            if abs(oldValue - fraction) > 0.0001 {
                needsDisplay = true
            }
        }
    }
    var strokeWidth: CGFloat = 1.6 {
        didSet {
            if abs(oldValue - strokeWidth) > 0.01 {
                needsDisplay = true
            }
        }
    }
    var progressColor: NSColor = NSColor.white.withAlphaComponent(0.62) {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let side = min(bounds.width, bounds.height)
        guard side > strokeWidth * 2 else { return }

        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = (side - strokeWidth) / 2

        ctx.saveGState()
        ctx.setLineWidth(strokeWidth)
        ctx.setLineCap(.round)

        // Subtle background track
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()

        // Active fill arc starting at 12 o'clock clockwise (y-down flipped coordinates: clockwise: false sweeps visually clockwise)
        let clamped = min(1.0, max(0.0, fraction))
        if clamped > 0 {
            let startAngle = -CGFloat.pi / 2
            let endAngle = startAngle + CGFloat(clamped) * .pi * 2
            ctx.setStrokeColor(progressColor.cgColor)
            ctx.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}

/// Interactive circular chart button placed to the right of the Composer model selector.
/// Clicking opens `AgentContextUsagePopoverController` with full context window details.
@MainActor
private final class AgentComposerContextUsageView: NSControl {
    private let ringView = AgentContextRingView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var chromeScale: CGFloat = 1
    private var currentUsage: AgentContextUsage?

    var isActivePopover = false { didSet { updateAppearance() } }
    var onPress: (() -> Void)?
    var ringFrame: NSRect { ringView.frame }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 13

        addSubview(ringView)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(usage: AgentContextUsage?, typography: AgentPaneTypography) {
        chromeScale = typography.chromeScale
        currentUsage = usage
        guard let usage, usage.hasMeaningfulData else {
            toolTip = nil
            ringView.isHidden = true
            return
        }

        let fraction = usage.fraction
        ringView.isHidden = false
        ringView.fraction = fraction ?? 0
        ringView.strokeWidth = max(1.6, 1.75 * chromeScale)
        ringView.progressColor = AgentContextUsageFormatter.ringColor(for: fraction)
        toolTip = AgentContextUsageFormatter.toolTipText(for: usage)
        needsLayout = true
    }

    func fittingWidth() -> CGFloat {
        guard currentUsage?.hasMeaningfulData == true else { return 0 }
        return ceil(26 * chromeScale)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
        let ringSize = ceil(14 * chromeScale)
        ringView.frame = NSRect(
            x: (bounds.width - ringSize) / 2,
            y: (bounds.height - ringSize) / 2,
            width: ringSize,
            height: ringSize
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
        onPress?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
        ringView.needsDisplay = true
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isActivePopover {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }
}

/// Floating details popover shown when clicking the Composer's context usage circle button.
@MainActor
final class AgentContextUsagePopoverController: NSObject {
    private var panelController: AgentFloatingPanelController?
    private let contentView: AgentContextUsagePopoverView

    init(
        usage: AgentContextUsage,
        typography: AgentPaneTypography = .default,
        previousFirstResponder: NSResponder?,
        onClose: @escaping () -> Void = {}
    ) {
        self.contentView = AgentContextUsagePopoverView(usage: usage, typography: typography)
        super.init()

        let controller = AgentFloatingPanelController(
            contentView: contentView,
            initialSize: contentView.preferredSize,
            previousFirstResponder: previousFirstResponder,
            onKeyDown: { [weak contentView] event in
                contentView?.handleKeyDown(event) ?? false
            },
            onClose: onClose
        )
        self.panelController = controller

        contentView.onCancel = { [weak self] in
            self?.panelController?.close(restoreFocus: true)
        }
    }

    var isShown: Bool { panelController?.isShown == true }
    var displayedContent: AgentContextUsageFormatter.PopoverContent { contentView.content }

    func show(relativeTo anchorView: NSView) {
        panelController?.show(
            placement: .aboveView(anchorView, alignment: .center),
            size: contentView.preferredSize,
            initialFirstResponder: { [weak contentView] in contentView }
        )
    }

    func update(usage: AgentContextUsage, typography: AgentPaneTypography? = nil) {
        contentView.update(usage: usage, typography: typography)
        panelController?.updateSize(contentView.preferredSize, keepBottomEdgePinned: true)
    }

    func close(restoreFocus: Bool = true) {
        panelController?.close(restoreFocus: restoreFocus)
    }
}

@MainActor
private final class AgentContextUsagePopoverView: NSView {
    private let ringView = AgentContextRingView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let percentLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let progressTrackView = NSView()
    private let progressFillView = NSView()
    private let dividerView = NSView()
    private var detailRowViews: [(label: NSTextField, value: NSTextField)] = []

    private var typography: AgentPaneTypography
    private(set) var content: AgentContextUsageFormatter.PopoverContent

    var onCancel: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var chromeScale: CGFloat { typography.chromeScale }

    var preferredSize: NSSize {
        let width = ceil(256 * chromeScale)
        let pad = ceil(12 * chromeScale)
        let headerH = ceil(20 * chromeScale)
        let hasProgressSection = content.summaryText != nil || content.fraction != nil
        let summaryBlockH: CGFloat = hasProgressSection
            ? (ceil(6 * chromeScale) + ceil(15 * chromeScale) + ceil(7 * chromeScale) + ceil(4 * chromeScale))
            : 0
        let dividerBlockH = ceil(10 * chromeScale) + 1 + ceil(8 * chromeScale)
        let rowH = ceil(18 * chromeScale)
        let rowGap = ceil(4 * chromeScale)
        let rowsH = content.rows.isEmpty
            ? 0
            : CGFloat(content.rows.count) * rowH + CGFloat(max(0, content.rows.count - 1)) * rowGap
        let totalH = pad + headerH + summaryBlockH + dividerBlockH + rowsH + pad
        return NSSize(width: width, height: ceil(totalH))
    }

    init(usage: AgentContextUsage, typography: AgentPaneTypography) {
        self.typography = typography
        self.content = AgentContextUsageFormatter.popoverContent(for: usage)
        super.init(frame: .zero)
        wantsLayer = true

        addSubview(ringView)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        addSubview(titleLabel)

        percentLabel.alignment = .right
        percentLabel.lineBreakMode = .byClipping
        percentLabel.maximumNumberOfLines = 1
        addSubview(percentLabel)

        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        addSubview(summaryLabel)

        progressTrackView.wantsLayer = true
        progressTrackView.layer?.masksToBounds = true
        addSubview(progressTrackView)

        progressFillView.wantsLayer = true
        progressTrackView.addSubview(progressFillView)

        dividerView.wantsLayer = true
        addSubview(dividerView)

        applyContent()
        frame = NSRect(origin: .zero, size: preferredSize)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(usage: AgentContextUsage, typography: AgentPaneTypography? = nil) {
        if let typography {
            self.typography = typography
        }
        self.content = AgentContextUsageFormatter.popoverContent(for: usage)
        applyContent()
        needsLayout = true
    }

    override func keyDown(with event: NSEvent) {
        if !handleKeyDown(event) {
            super.keyDown(with: event)
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 || event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49 {
            onCancel?()
            return true
        }
        return false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        ringView.needsDisplay = true
    }

    private func applyContent() {
        let fraction = content.fraction
        ringView.fraction = fraction ?? 0
        ringView.strokeWidth = max(1.8, 1.9 * chromeScale)
        ringView.progressColor = AgentContextUsageFormatter.ringColor(for: fraction)

        titleLabel.stringValue = content.title
        titleLabel.font = typography.bodyFont(ofSize: max(11, 12.5 * chromeScale), weight: .semibold)
        titleLabel.textColor = SanttyColors.textPrimary

        percentLabel.stringValue = content.percentText ?? ""
        percentLabel.isHidden = content.percentText == nil
        percentLabel.font = typography.monospacedDigitFont(ofSize: max(11, 12.5 * chromeScale), weight: .semibold)
        percentLabel.textColor = AgentContextUsageFormatter.accentTextColor(for: fraction)

        let hasProgressSection = content.summaryText != nil || fraction != nil
        summaryLabel.stringValue = content.summaryText ?? ""
        summaryLabel.isHidden = !hasProgressSection
        summaryLabel.font = typography.monospacedDigitFont(ofSize: max(10, 11.5 * chromeScale), weight: .regular)
        summaryLabel.textColor = SanttyColors.textSecondary

        progressTrackView.isHidden = !hasProgressSection

        for pair in detailRowViews {
            pair.label.removeFromSuperview()
            pair.value.removeFromSuperview()
        }
        let rowFontSize = max(10, 11.5 * chromeScale)
        let labelFont = typography.bodyFont(ofSize: rowFontSize, weight: .regular)
        let valueFont = typography.monospacedDigitFont(ofSize: rowFontSize, weight: .medium)
        detailRowViews = content.rows.map { row in
            let left = NSTextField(labelWithString: row.label)
            left.font = labelFont
            left.textColor = SanttyColors.textSecondary
            left.lineBreakMode = .byTruncatingTail
            left.maximumNumberOfLines = 1
            addSubview(left)

            let right = NSTextField(labelWithString: row.value)
            right.font = valueFont
            right.textColor = SanttyColors.textPrimary
            right.alignment = .right
            right.lineBreakMode = .byTruncatingHead
            right.maximumNumberOfLines = 1
            addSubview(right)

            return (label: left, value: right)
        }

        updateColors()
    }

    private func updateColors() {
        let fillColor: NSColor
        if let fraction = content.fraction, fraction >= 0.85 {
            fillColor = NSColor.systemRed
        } else if let fraction = content.fraction, fraction >= 0.70 {
            fillColor = NSColor.systemOrange
        } else {
            fillColor = NSColor.white.withAlphaComponent(0.72)
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            progressTrackView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            progressFillView.layer?.backgroundColor = fillColor.cgColor
            dividerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
    }

    override func layout() {
        super.layout()
        let pad = ceil(12 * chromeScale)
        let contentW = max(40, bounds.width - pad * 2)
        var y = pad

        // Header row: ring + title on left, percentage on right
        let headerH = ceil(20 * chromeScale)
        let ringSize = ceil(15 * chromeScale)
        ringView.frame = NSRect(
            x: pad,
            y: y + (headerH - ringSize) / 2,
            width: ringSize,
            height: ringSize
        )

        let percentW: CGFloat
        if percentLabel.isHidden {
            percentLabel.frame = .zero
            percentW = 0
        } else {
            percentW = ceil(percentLabel.attributedStringValue.size().width) + 6
            let percentH = max(16, ceil(percentLabel.attributedStringValue.size().height) + 2)
            percentLabel.frame = NSRect(
                x: bounds.width - pad - percentW,
                y: y + floor((headerH - percentH) / 2),
                width: percentW,
                height: percentH
            )
        }

        let titleX = ringView.frame.maxX + ceil(7 * chromeScale)
        let titleH = max(16, ceil(titleLabel.attributedStringValue.size().height) + 2)
        titleLabel.frame = NSRect(
            x: titleX,
            y: y + floor((headerH - titleH) / 2),
            width: max(20, bounds.width - pad - percentW - (percentW > 0 ? 6 : 0) - titleX),
            height: titleH
        )
        y += headerH

        // Compact summary + horizontal progress bar
        if !progressTrackView.isHidden {
            y += ceil(6 * chromeScale)
            let summaryH = ceil(15 * chromeScale)
            summaryLabel.frame = NSRect(x: pad, y: y, width: contentW, height: summaryH)
            y += summaryH + ceil(7 * chromeScale)

            let barH = ceil(4 * chromeScale)
            progressTrackView.layer?.cornerRadius = barH / 2
            progressTrackView.frame = NSRect(x: pad, y: y, width: contentW, height: barH)

            let clampedFraction = min(1.0, max(0.0, content.fraction ?? 0))
            let fillW = clampedFraction > 0 ? max(barH, contentW * CGFloat(clampedFraction)) : 0
            progressFillView.layer?.cornerRadius = barH / 2
            progressFillView.frame = NSRect(x: 0, y: 0, width: min(contentW, fillW), height: barH)
            y += barH
        } else {
            summaryLabel.frame = .zero
            progressTrackView.frame = .zero
            progressFillView.frame = .zero
        }

        // Hairline divider
        y += ceil(10 * chromeScale)
        dividerView.frame = NSRect(x: pad, y: y, width: contentW, height: 1)
        y += 1 + ceil(8 * chromeScale)

        // Key-value detail rows
        let rowH = ceil(18 * chromeScale)
        let rowGap = ceil(4 * chromeScale)
        for pair in detailRowViews {
            let valueW = min(contentW * 0.68, ceil(pair.value.attributedStringValue.size().width) + 6)
            let labelW = max(20, contentW - valueW - 8)
            pair.label.frame = NSRect(x: pad, y: y, width: labelW, height: rowH)
            pair.value.frame = NSRect(x: bounds.width - pad - valueW, y: y, width: valueW, height: rowH)
            y += rowH + rowGap
        }
    }
}

private extension AgentSubscriptionUsage.Window {
    var remainingPercent: Double { 100 - usedPercent }

    var remainingPercentText: String {
        if remainingPercent > 0 && remainingPercent < 1 { return "<1%" }
        if remainingPercent < 100 && remainingPercent > 99 { return ">99%" }
        return "\(Int(remainingPercent.rounded()))%"
    }
}

@MainActor
final class AgentSubscriptionUsageView: NSView {
    private let scroll = NSScrollView()
    private let rows = FlippedContainerView()
    private let refresh = NSButton(title: "", target: nil, action: nil)
    private let footer = NSTextField(labelWithString: "")
    private var usage: AgentSubscriptionUsage?
    private var typography = AgentPaneTypography.default
    var onRefresh: (() -> Void)?
    private(set) var preferredSize = NSSize.zero

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = rows
        addSubview(scroll)
        addSubview(footer)
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh remaining quota")
        refresh.isBordered = false
        refresh.contentTintColor = SanttyColors.textSecondary
        refresh.toolTip = "Refresh remaining quota"
        refresh.target = self
        refresh.action = #selector(refreshTapped)
        addSubview(refresh)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func refreshTapped() { onRefresh?() }

    func update(_ usage: AgentSubscriptionUsage, typography: AgentPaneTypography) {
        guard usage != self.usage || typography != self.typography else { return }
        self.usage = usage
        self.typography = typography
        rows.subviews = []
        let scale = typography.chromeScale
        let width = ceil(288 * scale)
        let pad = ceil(14 * scale)
        let inner = width - 2 * pad
        var y = pad
        func label(_ text: String, size: CGFloat = 12, color: NSColor = SanttyColors.textSecondary,
                   bold: Bool = false, right: Bool = false, reserve: CGFloat = 0) {
            let field = NSTextField(labelWithString: text)
            field.font = typography.bodyFont(ofSize: size * scale, weight: bold ? .semibold : .regular)
            field.textColor = color
            field.alignment = right ? .right : .left
            field.maximumNumberOfLines = 1
            field.lineBreakMode = .byTruncatingTail
            field.toolTip = text
            field.frame = NSRect(x: pad, y: y, width: inner - reserve * scale, height: ceil(19 * scale))
            rows.addSubview(field)
        }

        let plan = usage.plan.map { " · " + $0.replacingOccurrences(of: "_", with: " ").capitalized } ?? ""
        label("Remaining quota" + plan, size: 13, color: SanttyColors.textPrimary, bold: true)
        y += ceil(25 * scale)
        for window in usage.windows {
            let usedFraction = window.usedPercent / 100
            label("\(window.pool) · \(window.label)", color: SanttyColors.textPrimary, reserve: 57)
            label(window.remainingPercentText, color: AgentContextUsageFormatter.accentTextColor(for: usedFraction),
                  bold: true, right: true)
            y += ceil(20 * scale)
            for fill in [false, true] {
                let bar = NSBox()
                bar.boxType = .custom
                bar.borderWidth = 0
                bar.cornerRadius = 2 * scale
                bar.fillColor = fill ? AgentContextUsageFormatter.ringColor(for: usedFraction) : .white.withAlphaComponent(0.12)
                bar.frame = NSRect(x: pad, y: y, width: inner * (fill ? CGFloat(window.remainingPercent / 100) : 1), height: 4 * scale)
                rows.addSubview(bar)
            }
            y += ceil(9 * scale)
            if let date = window.resetsAt {
                label("Resets " + date.formatted(date: .abbreviated, time: .shortened), size: 11)
                y += ceil(17 * scale)
            }
            y += ceil(10 * scale)
        }
        rows.frame = NSRect(x: 0, y: 0, width: width, height: y)
        let height = min(420, y)
        scroll.frame = NSRect(x: 0, y: 0, width: width, height: height)
        footer.stringValue = "Updated " + usage.checkedAt.formatted(date: .abbreviated, time: .standard)
        footer.font = typography.bodyFont(ofSize: 11 * scale, weight: .regular)
        footer.textColor = SanttyColors.textSecondary
        footer.frame = NSRect(x: pad, y: height + 5 * scale, width: inner - 26 * scale, height: 18 * scale)
        refresh.frame = NSRect(x: width - pad - 24 * scale, y: height, width: 26 * scale, height: 26 * scale)
        preferredSize = NSSize(width: width, height: height + 34 * scale)
    }
}

@MainActor
final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

@MainActor
private final class AgentComposerDropCardView: NSView {
    var onFileDragActiveChange: ((Bool) -> Void)?
    var onFileDrop: (([URL]) -> Bool)?
    private var isHandlingFileDrag = false

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(AgentComposerFileDrop.draggedTypes)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard AgentComposerFileDrop.canReadFileURLs(from: sender.draggingPasteboard) else {
            return []
        }
        onFileDragActiveChange?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onFileDragActiveChange?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onFileDragActiveChange?(false)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        AgentComposerFileDrop.canReadFileURLs(from: sender.draggingPasteboard)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onFileDragActiveChange?(false)
        let urls = AgentComposerFileDrop.extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        return onFileDrop?(urls) ?? false
    }
}

/// Thumbnail / chip item displayed in the top dropped-files strip of the Composer.
@MainActor
private final class AgentComposerAttachmentItemView: NSView {
    let attachment: AgentPromptAttachment
    private let hasImagePreview: Bool
    private let cardView = FlippedContainerView()
    private let thumbnailLayerView = NSView()
    private let fileIconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let removeButton = NSButton(title: "", target: nil, action: nil)
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var typography: AgentPaneTypography = .default
    private var chromeScale: CGFloat { typography.chromeScale }
    var onRemove: (() -> Void)?
    var onPreview: (() -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(attachment: AgentPromptAttachment, typography: AgentPaneTypography = .default) {
        self.attachment = attachment
        self.typography = typography
        let previewCGImage = attachment.isImage ? Self.loadThumbnailCGImage(for: attachment.url) : nil
        self.hasImagePreview = previewCGImage != nil
        super.init(frame: .zero)
        wantsLayer = true
        toolTip = attachment.url.path

        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 8
        cardView.layer?.masksToBounds = true
        addSubview(cardView)

        if let previewCGImage {
            thumbnailLayerView.wantsLayer = true
            thumbnailLayerView.layer?.contents = previewCGImage
            thumbnailLayerView.layer?.contentsGravity = .resizeAspectFill
            thumbnailLayerView.layer?.masksToBounds = true
            cardView.addSubview(thumbnailLayerView)
        } else {
            fileIconView.unregisterDraggedTypes()
            fileIconView.image = NSWorkspace.shared.icon(forFile: attachment.url.path)
            fileIconView.imageScaling = .scaleProportionallyDown
            cardView.addSubview(fileIconView)

            nameLabel.stringValue = attachment.displayName
            nameLabel.font = typography.bodyFont(ofSize: max(10, (12 * typography.chromeScale).rounded()), weight: .medium)
            nameLabel.textColor = SanttyColors.textPrimary
            nameLabel.lineBreakMode = .byTruncatingMiddle
            nameLabel.maximumNumberOfLines = 1
            cardView.addSubview(nameLabel)
        }

        removeButton.isBordered = false
        removeButton.refusesFirstResponder = true
        removeButton.wantsLayer = true
        removeButton.layer?.cornerRadius = 8
        removeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove attachment")?
            .withSymbolConfiguration(.init(pointSize: 8.5, weight: .bold))
        removeButton.imageScaling = .scaleProportionallyDown
        removeButton.contentTintColor = .white
        removeButton.toolTip = "Remove \(attachment.displayName)"
        removeButton.target = self
        removeButton.action = #selector(removeTapped)
        removeButton.isHidden = true
        addSubview(removeButton)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func updateTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        if !hasImagePreview {
            nameLabel.font = typography.bodyFont(ofSize: max(10, (12 * typography.chromeScale).rounded()), weight: .medium)
        }
        needsLayout = true
    }

    func preferredSize() -> NSSize {
        let itemH = ceil(42 * chromeScale)
        if hasImagePreview {
            return NSSize(width: itemH, height: itemH)
        }
        let textW = ceil(nameLabel.attributedStringValue.size().width)
        let iconW = ceil(18 * chromeScale)
        let width = min(ceil(186 * chromeScale), max(ceil(88 * chromeScale), 10 + iconW + 6 + textW + 12))
        return NSSize(width: width, height: itemH)
    }

    override func layout() {
        super.layout()
        cardView.frame = bounds
        if hasImagePreview {
            thumbnailLayerView.frame = cardView.bounds
        } else {
            let iconSize = ceil(18 * chromeScale)
            fileIconView.frame = NSRect(
                x: 10,
                y: floor((cardView.bounds.height - iconSize) / 2),
                width: iconSize,
                height: iconSize
            )
            let textX = fileIconView.frame.maxX + 6
            let labelH = max(15, ceil(nameLabel.attributedStringValue.size().height) + 2)
            nameLabel.frame = NSRect(
                x: textX,
                y: floor((cardView.bounds.height - labelH) / 2),
                width: max(16, cardView.bounds.width - textX - 10),
                height: labelH
            )
        }
        let removeSize: CGFloat = 16
        removeButton.layer?.cornerRadius = removeSize / 2
        removeButton.frame = NSRect(
            x: bounds.width - removeSize - 3,
            y: 3,
            width: removeSize,
            height: removeSize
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
        removeButton.isHidden = false
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        removeButton.isHidden = true
        updateAppearance()
    }

    override func resetCursorRects() {
        if hasImagePreview {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if hasImagePreview, removeButton.isHidden || !removeButton.frame.contains(pt) {
            onPreview?()
            return
        }
        super.mouseDown(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if hasImagePreview {
                cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
                cardView.layer?.borderWidth = 1
                cardView.layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.28 : 0.14).cgColor
            } else {
                cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.10 : 0.06).cgColor
                cardView.layer?.borderWidth = 1
                cardView.layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.22 : 0.12).cgColor
            }
            removeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
            removeButton.layer?.borderWidth = 1
            removeButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        }
    }

    @objc private func removeTapped() {
        onRemove?()
    }

    private static func loadThumbnailCGImage(for url: URL) -> CGImage? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160,
            ]
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return thumbnail
            }
        }
        guard let image = NSImage(contentsOf: url) else { return nil }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}

/// Floating AppKit Composer with separate Composer and Overlay (Palette / Completion / Approval / Question) cards:
/// - Both cards share the same iOS-matched frosted dark surface (`NSVisualEffectView` + dark neutral tint + hairline border + soft shadow),
///   without Liquid Glass (`NSGlassEffectView`) or a heavy outer wrapper frame.
/// - The Composer card stays fixed and single-layer at the bottom; when Palette, inline `@` Completion,
///   Approval, or Question is active, a separate floating card animates cleanly `8pt` above the Composer.
@MainActor
final class AgentComposerView: NSView {
    enum OverlayContentKind: Equatable {
        case none
        case commandPalette
        case completion
        case approval
        case question
    }

    struct OverlayTransitionRequest {
        let animated: Bool
        let duration: TimeInterval
        let timingFunction: CAMediaTimingFunction
        let applyTransition: @MainActor (_ targetComposerFrame: NSRect, _ animated: Bool) -> Void
        let complete: @MainActor @Sendable () -> Void
    }

    private struct ClosingOverlaySnapshot {
        let shadowLayer: CALayer
        let frameInComposer: NSRect
        let fromKind: OverlayContentKind
    }

    private struct ClosingPanelSnapshot {
        let layer: CALayer
        let fromKind: OverlayContentKind
    }

    private struct LayoutMetrics {
        let cardX: CGFloat
        let cardW: CGFloat
        let overlayH: CGFloat
        let composerY: CGFloat
        let composerH: CGFloat
    }

    static let maxCardWidth: CGFloat = 780
    static let preferredEmbeddedPaletteHeight: CGFloat = 336
    static let cardCornerRadius: CGFloat = 16
    static let overlaySpacing: CGFloat = 8
    static let surfaceTintColor = NSColor(
        srgbRed: 28.0 / 255.0,
        green: 28.0 / 255.0,
        blue: 30.0 / 255.0,
        alpha: 0.58
    )
    static let surfaceBorderColor = NSColor.white.withAlphaComponent(0.14)
    private static let openAnimationDuration: TimeInterval = 0.20
    private static let closeAnimationDuration: TimeInterval = 0.16
    private static let switchAnimationDuration: TimeInterval = 0.18
    private static let overlaySlideOffset: CGFloat = 10

    // Separate floating overlay card (Palette / Completion / Approval / Question) above Composer
    private let overlayShadowView = FlippedContainerView()
    private let overlayCardView = FlippedContainerView()
    private let overlayBackdropView = NSVisualEffectView()
    private let overlayTintView = NSView()
    private var isFloatingPane = false
    let approvalPanelView = AgentApprovalPanelView(presentationMode: .embedded)
    let questionPanelView = AgentQuestionPanelView(presentationMode: .embedded)
    let completionPanelView = AgentComposerCompletionPanelView(presentationMode: .embedded)
    let embeddedCommandPaletteView = CommandPaletteView(presentationMode: .embedded)
    private(set) var isCommandPaletteVisible = false
    private var displayedOverlayContent: OverlayContentKind = .none
    private var pendingClosingOverlaySnapshot: ClosingOverlaySnapshot?
    private var pendingClosingPanelSnapshot: ClosingPanelSnapshot?
    private var activeClosingOverlayLayer: CALayer?
    private var activeClosingPanelLayer: CALayer?
    private var overlayTransitionToken: UInt = 0

    var activeOverlayContent: OverlayContentKind {
        if isCommandPaletteVisible { return .commandPalette }
        if !completionPanelView.items.isEmpty { return .completion }
        if approvalPanelView.hasPendingApproval { return .approval }
        if questionPanelView.hasPendingQuestion { return .question }
        return .none
    }
    var hasOverlayContent: Bool { activeOverlayContent != .none }
    var isOverlayCardVisible: Bool { !overlayShadowView.isHidden && hasOverlayContent }

    var isShowingEmbeddedCompletion: Bool { !isCommandPaletteVisible && !completionPanelView.items.isEmpty }
    var isShowingEmbeddedApproval: Bool { !isCommandPaletteVisible && completionPanelView.items.isEmpty && approvalPanelView.hasPendingApproval }
    var isShowingEmbeddedQuestion: Bool { !isCommandPaletteVisible && completionPanelView.items.isEmpty && !approvalPanelView.hasPendingApproval && questionPanelView.hasPendingQuestion }

    // Standalone floating Composer input card
    private let composerShadowView = FlippedContainerView()
    private let composerCardView = AgentComposerDropCardView()
    private let composerBackdropView = NSVisualEffectView()
    private let composerTintView = NSView()
    private let attachmentScrollView = NSScrollView()
    private let attachmentContentView = FlippedContainerView()
    private let attachmentDividerView = NSView()
    private var attachmentItemViews: [AgentComposerAttachmentItemView] = []
    private let scrollView = NSScrollView()
    let textView: AgentComposerTextView

    // Footer controls inside Composer card
    private let commandPaletteButton = AgentComposerPillControl()
    private let modelPill = AgentComposerPillControl()
    private let contextUsageView = AgentComposerContextUsageView()
    private let subscriptionPill = AgentComposerPillControl()
    private var hasSubscriptionPercent = false
    private var accessory: ComposerAccessoryPreferences = ComposerSettings.shared.accessory
    private var settingsCancellables: Set<AnyCancellable> = []
    var subscriptionUsageAnchorView: NSView { subscriptionPill }
    var onOpenSubscriptionUsage: (() -> Void)?

    func setSubscriptionPopoverOpen(_ open: Bool) {
        subscriptionPill.isActivePopover = open
    }
    private let permissionPill = AgentComposerPillControl()
    private let sendButton = NSButton(title: "", target: nil, action: nil)

    private var hasContextUsage = false
    var actionsBlocked = false
    private var isBusy = false
    private var paneDragActive = false
    private var composerCardDragActive = false
    private var textViewDragActive = false
    private(set) var isDropHighlighted = false
    private(set) var attachments: [AgentPromptAttachment] = []
    private(set) var typography: AgentPaneTypography = .default
    private weak var lastState: AgentThreadState?

    var commandPaletteButtonAnchorView: NSView { commandPaletteButton }
    var modelPickerAnchorView: NSView { modelPill }
    var contextUsageAnchorView: NSView { contextUsageView }
    var permissionPickerAnchorView: NSView { permissionPill }
    var completionAnchorView: NSView { composerCardView }
    var composerCardAnchorView: NSView { composerCardView }
    var overlayCardAnchorView: NSView { overlayCardView }

    var isCommandPaletteButtonVisible: Bool { !commandPaletteButton.isHidden && commandPaletteButton.frame.width > 0 }
    var commandPaletteButtonFrame: NSRect { commandPaletteButton.frame }
    var commandPaletteButtonToolTip: String? { commandPaletteButton.toolTip }
    var isContextUsageVisible: Bool { !contextUsageView.isHidden && contextUsageView.frame.width > 0 }
    var contextUsageToolTip: String? { contextUsageView.toolTip }
    var contextUsageFrame: NSRect { contextUsageView.frame }
    var contextUsageRingFrame: NSRect { contextUsageView.ringFrame }
    var contextUsageSubviewCount: Int { contextUsageView.subviews.count }
    var modelPillFrame: NSRect { modelPill.frame }
    var permissionPillFrame: NSRect { permissionPill.frame }

    var onSend: ((String, [AgentPromptAttachment]) -> Void)?
    var onStop: (() -> Void)?
    var onNewSession: (() -> Void)?
    var onOpenCommandPalette: (() -> Void)?
    var onOpenCommandPaletteButton: (() -> Void)?
    var onOpenModelPicker: (() -> Void)?
    var onOpenContextUsage: (() -> Void)?
    var onOpenPermissionPicker: (() -> Void)?
    var onCyclePermissionMode: (() -> Void)?
    var onHeightChange: (() -> Void)?
    var onOverlayTransition: ((OverlayTransitionRequest) -> Void)?
    var onFocusRequest: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?
    var onCommandPaletteDismiss: ((_ restoreFocus: Bool) -> Void)?
    var onCommandPalettePerformCommand: ((AppCommand) -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        self.textView = AgentComposerTextView(frame: .zero, textContainer: container)

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        configureSubviews()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func configureSurfaceCard(
        shadowView: NSView,
        cardView: NSView,
        backdropView: NSVisualEffectView,
        tintView: NSView
    ) {
        shadowView.wantsLayer = true
        shadowView.layer?.masksToBounds = false

        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = Self.cardCornerRadius
        cardView.layer?.cornerCurve = .continuous
        cardView.layer?.masksToBounds = true
        shadowView.addSubview(cardView)

        backdropView.blendingMode = .withinWindow
        backdropView.material = .hudWindow
        backdropView.state = .active
        backdropView.autoresizingMask = [.width, .height]
        cardView.addSubview(backdropView)

        tintView.wantsLayer = true
        tintView.autoresizingMask = [.width, .height]
        cardView.addSubview(tintView)
    }

    private func configureSubviews() {
        Self.configureSurfaceCard(
            shadowView: overlayShadowView,
            cardView: overlayCardView,
            backdropView: overlayBackdropView,
            tintView: overlayTintView
        )
        overlayShadowView.isHidden = true
        addSubview(overlayShadowView)

        approvalPanelView.isHidden = true
        approvalPanelView.onWillCollapse = { [weak self] in
            self?.prepareClosingSnapshotsIfActive(.approval)
        }
        approvalPanelView.onContentChange = { [weak self] in
            self?.handleApprovalContentChange()
        }
        overlayCardView.addSubview(approvalPanelView)

        questionPanelView.isHidden = true
        questionPanelView.onWillCollapse = { [weak self] in
            self?.prepareClosingSnapshotsIfActive(.question)
        }
        questionPanelView.onContentChange = { [weak self] in
            self?.handleQuestionContentChange()
        }
        overlayCardView.addSubview(questionPanelView)

        completionPanelView.isHidden = true
        completionPanelView.onWillCollapse = { [weak self] in
            self?.prepareClosingSnapshotsIfActive(.completion)
        }
        completionPanelView.onLayoutNeeded = { [weak self] in
            self?.handleCompletionContentChange()
        }
        overlayCardView.addSubview(completionPanelView)

        embeddedCommandPaletteView.isHidden = true
        // AppKit still solves the hidden palette's internal constraints when the pane changes parents.
        embeddedCommandPaletteView.setFrameSize(embeddedCommandPaletteView.preferredContentSize)
        embeddedCommandPaletteView.onDismiss = { [weak self] in
            self?.onCommandPaletteDismiss?(true)
        }
        embeddedCommandPaletteView.onOutsideClickDismiss = { [weak self] in
            self?.onCommandPaletteDismiss?(false)
        }
        embeddedCommandPaletteView.onPerformCommand = { [weak self] command in
            self?.onCommandPalettePerformCommand?(command)
        }
        overlayCardView.addSubview(embeddedCommandPaletteView)

        Self.configureSurfaceCard(
            shadowView: composerShadowView,
            cardView: composerCardView,
            backdropView: composerBackdropView,
            tintView: composerTintView
        )
        composerCardView.onFileDragActiveChange = { [weak self] active in
            self?.setComposerCardDragActive(active)
        }
        composerCardView.onFileDrop = { [weak self] urls in
            self?.handleDroppedFileURLs(urls) ?? false
        }
        addSubview(composerShadowView)

        attachmentScrollView.drawsBackground = false
        attachmentScrollView.contentView.drawsBackground = false
        attachmentScrollView.borderType = .noBorder
        attachmentScrollView.hasVerticalScroller = false
        attachmentScrollView.hasHorizontalScroller = true
        attachmentScrollView.autohidesScrollers = true
        attachmentScrollView.scrollerStyle = .overlay
        attachmentScrollView.documentView = attachmentContentView
        attachmentScrollView.isHidden = true
        composerCardView.addSubview(attachmentScrollView)

        attachmentDividerView.wantsLayer = true
        attachmentDividerView.isHidden = true
        composerCardView.addSubview(attachmentDividerView)

        textView.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        textView.textColor = SanttyColors.textPrimary
        textView.insertionPointColor = SanttyColors.textPrimary
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        NotificationCenter.default.addObserver(
            textView, selector: #selector(AgentComposerTextView.recordEdit),
            name: NSTextStorage.willProcessEditingNotification, object: textView.textStorage
        )
        textView.markdown.applyTypography(typography)
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.registerForDraggedTypes(textView.registeredDraggedTypes + AgentComposerFileDrop.draggedTypes)
        textView.onSubmit = { [weak self] in self?.submitCurrentText() }
        textView.onHistoryMove = { [weak self] delta in self?.moveInHistory(delta) ?? false }
        textView.onTextHeightChange = { [weak self] in self?.handleTextHeightChange() }
        textView.onFocusRequest = { [weak self] in self?.onFocusRequest?() }
        textView.onOpenCommandPalette = { [weak self] in self?.onOpenCommandPalette?() }
        textView.onOpenModelPicker = { [weak self] in self?.onOpenModelPicker?() }
        textView.onCyclePermissionMode = { [weak self] in self?.onCyclePermissionMode?() }
        textView.onOpenPermissionPicker = { [weak self] in self?.onOpenPermissionPicker?() }
        textView.onNewSession = { [weak self] in self?.onNewSession?() }
        textView.onCancelOrStop = { [weak self] in
            guard let self else { return }
            if self.isBusy { self.onStop?() }
        }
        textView.hasVisibleCommandPalette = { [weak self] in
            self?.isCommandPaletteVisible == true
        }
        textView.onCommandPaletteDismiss = { [weak self] in
            self?.onCommandPaletteDismiss?(true)
        }
        textView.onFileDragActiveChange = { [weak self] active in
            self?.setTextViewDragActive(active)
        }
        textView.onFileDrop = { [weak self] urls in
            self?.handleDroppedFileURLs(urls) ?? false
        }

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        composerCardView.addSubview(scrollView)

        commandPaletteButton.iconOnly = true
        commandPaletteButton.setAccessibilityElement(true)
        commandPaletteButton.setAccessibilityRole(.button)
        commandPaletteButton.configure(
            leadingSymbol: "command",
            attributedTitle: NSAttributedString(),
            showsChevron: false,
            chromeScale: typography.chromeScale
        )
        commandPaletteButton.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenCommandPaletteButton?()
        }
        composerCardView.addSubview(commandPaletteButton)

        modelPill.toolTip = "Select Agent, Model & Thinking Level (⌘/)"
        modelPill.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenModelPicker?()
        }
        composerCardView.addSubview(modelPill)

        contextUsageView.isHidden = true
        contextUsageView.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenContextUsage?()
        }
        composerCardView.addSubview(contextUsageView)

        subscriptionPill.isHidden = true
        subscriptionPill.setAccessibilityElement(true)
        subscriptionPill.setAccessibilityRole(.button)
        subscriptionPill.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenSubscriptionUsage?()
        }
        composerCardView.addSubview(subscriptionPill)

        permissionPill.toolTip = "Permissions (⇧Tab to cycle, ⌘⇧L for menu)"
        permissionPill.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenPermissionPicker?()
        }
        composerCardView.addSubview(permissionPill)

        sendButton.isBordered = false
        sendButton.refusesFirstResponder = true
        sendButton.wantsLayer = true
        sendButton.layer?.cornerRadius = 14
        sendButton.layer?.masksToBounds = true
        sendButton.imageScaling = .scaleProportionallyDown
        sendButton.target = self
        sendButton.action = #selector(sendOrStopTapped)
        composerCardView.addSubview(sendButton)

        ComposerSettings.shared.$accessory
            .sink { [weak self] accessory in
                self?.applyAccessoryPreferences(accessory)
            }
            .store(in: &settingsCancellables)
        NotificationCenter.default.publisher(for: KeybindingSettings.didChangeNotification)
            .sink { [weak self] _ in
                self?.refreshCommandPaletteChrome()
            }
            .store(in: &settingsCancellables)
    }

    private var showsCommandPaletteButton: Bool {
        accessory.showsPaletteButton
    }

    private func applyAccessoryPreferences(_ accessory: ComposerAccessoryPreferences) {
        self.accessory = accessory
        commandPaletteButton.isHidden = !showsCommandPaletteButton
        refreshCommandPaletteChrome()
        needsLayout = true
    }

    private func refreshCommandPaletteChrome() {
        let shortcut = KeybindingSettings.displayShortcut(for: .openComposerPalette)
        let tip = shortcut.map { "Open Composer Palette (\($0))" } ?? "Open Composer Palette"
        commandPaletteButton.toolTip = tip
        commandPaletteButton.setAccessibilityLabel(tip)
        updatePlaceholderText()
    }

    private func updatePlaceholderText() {
        guard let state = lastState else { return }
        let descriptor = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue
        if accessory.slashPaletteTrigger == .manual {
            if let shortcut = KeybindingSettings.displayShortcut(for: .openComposerPalette) {
                textView.placeholderText = "Ask \(providerName) anything, @ files, \(shortcut) actions, $ skills"
            } else {
                textView.placeholderText = "Ask \(providerName) anything, @ files, $ skills"
            }
        } else {
            textView.placeholderText = "Ask \(providerName) anything, @ files, / actions, $ skills"
        }
    }

    @discardableResult
    func addAttachments(urls: [URL]) -> Bool {
        var addedAny = false
        let existingURLs = Set(attachments.map { $0.url.standardizedFileURL })
        var seen = existingURLs
        for rawURL in urls where rawURL.isFileURL {
            let standardized = rawURL.standardizedFileURL
            guard seen.insert(standardized).inserted else { continue }
            let attachment = AgentPromptAttachment(url: standardized)
            attachments.append(attachment)
            addedAny = true
        }
        guard addedAny || !urls.isEmpty else { return false }
        if addedAny {
            rebuildAttachmentViews()
            updateSendButtonAppearance()
            needsLayout = true
            onHeightChange?()
        }
        return true
    }

    func removeAttachment(id: UUID) {
        let before = attachments.count
        attachments.removeAll { $0.id == id }
        guard attachments.count != before else { return }
        rebuildAttachmentViews()
        updateSendButtonAppearance()
        needsLayout = true
        onHeightChange?()
        onFocusRequest?()
        onReturnFocusToComposer?()
    }

    func clearAttachments() {
        guard !attachments.isEmpty else { return }
        attachments.removeAll()
        rebuildAttachmentViews()
        updateSendButtonAppearance()
        needsLayout = true
        onHeightChange?()
    }

    private func moveInHistory(_ delta: Int) -> Bool {
        guard let state = lastState, attachments.isEmpty, !isCommandPaletteVisible else { return false }
        let turns = state.turns
        let start: Int
        if textView.string.isEmpty {
            start = turns.endIndex
        } else {
            guard let cursor = textView.historyCursor, cursor.threadID == state.threadID,
                  turns.indices.contains(cursor.index) else { return false }
            start = cursor.index
        }

        var index = start + delta
        while turns.indices.contains(index), turns[index].userText.isEmpty {
            index += delta
        }
        if turns.indices.contains(index) {
            setInputText(turns[index].userText)
            textView.historyCursor = (state.threadID, index)
        } else if delta > 0, start != turns.endIndex {
            setInputText("")
        }
        return true
    }

    /// Appends text directly into the composer without stealing focus, touching the
    /// clipboard, or triggering interactive completion popovers.
    func appendTextFromCLI(_ text: String) {
        setInputText(textView.string + text)
    }

    private func setInputText(_ text: String) {
        textView.string = text
        textView.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        textView.markdown.render()
        textView.needsDisplay = true
        handleTextHeightChange()
    }

    /// Clears the submitted draft after a CLI Enter submission succeeds, preserving
    /// any newer manual edits if the user changed the composer concurrently.
    func clearInputAfterCLISubmit(expectedText: String, expectedAttachmentIDs: Set<UUID>) {
        var didChange = false
        if textView.string == expectedText {
            textView.string = ""
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            textView.needsDisplay = true
            didChange = true
        }
        if !expectedAttachmentIDs.isEmpty {
            let before = attachments.count
            attachments.removeAll { expectedAttachmentIDs.contains($0.id) }
            if attachments.count != before {
                rebuildAttachmentViews()
                didChange = true
            }
        }
        if didChange {
            handleTextHeightChange()
        }
    }

    private func rebuildAttachmentViews() {
        for view in attachmentItemViews {
            view.removeFromSuperview()
        }
        attachmentItemViews = attachments.map { attachment in
            let itemView = AgentComposerAttachmentItemView(
                attachment: attachment,
                typography: typography
            )
            itemView.onRemove = { [weak self] in
                self?.removeAttachment(id: attachment.id)
            }
            if attachment.isImage {
                let imagePath = attachment.url.standardizedFileURL.path
                itemView.onPreview = { [weak self] in
                    guard let self else { return }
                    let allImages = self.attachments.filter(\.isImage).map { $0.url.standardizedFileURL.path }
                    let startIndex = allImages.firstIndex(of: imagePath) ?? 0
                    AgentImagePreviewController.shared.present(
                        imagePaths: allImages.isEmpty ? [imagePath] : allImages,
                        initialIndex: startIndex,
                        in: self.window,
                        onDismiss: { [weak self] in
                            self?.onReturnFocusToComposer?()
                        }
                    )
                }
            }
            attachmentContentView.addSubview(itemView)
            return itemView
        }
        let hasAttachments = !attachments.isEmpty
        attachmentScrollView.isHidden = !hasAttachments
        attachmentDividerView.isHidden = !hasAttachments
    }

    func setPaneFileDragActive(_ active: Bool) {
        guard paneDragActive != active else { return }
        paneDragActive = active
        refreshDropHighlight()
    }

    @discardableResult
    func handlePaneDroppedFileURLs(_ urls: [URL]) -> Bool {
        handleDroppedFileURLs(urls)
    }

    private func setComposerCardDragActive(_ active: Bool) {
        guard composerCardDragActive != active else { return }
        composerCardDragActive = active
        refreshDropHighlight()
    }

    private func setTextViewDragActive(_ active: Bool) {
        guard textViewDragActive != active else { return }
        textViewDragActive = active
        refreshDropHighlight()
    }

    private func refreshDropHighlight() {
        let next = paneDragActive || composerCardDragActive || textViewDragActive
        guard isDropHighlighted != next else { return }
        isDropHighlighted = next
        updateAppearance()
    }

    private func handleDroppedFileURLs(_ urls: [URL]) -> Bool {
        paneDragActive = false
        composerCardDragActive = false
        textViewDragActive = false
        refreshDropHighlight()
        let accepted = addAttachments(urls: urls)
        if accepted {
            onFocusRequest?()
            if let window, window.firstResponder !== textView {
                window.makeFirstResponder(textView)
            }
        }
        return accepted
    }

    func setModelPopoverOpen(_ isOpen: Bool) {
        modelPill.isActivePopover = isOpen
    }

    func setContextUsagePopoverOpen(_ isOpen: Bool) {
        contextUsageView.isActivePopover = isOpen
    }

    func setPermissionPopoverOpen(_ isOpen: Bool) {
        permissionPill.isActivePopover = isOpen
    }

    func triggerCommandPaletteButtonPress() {
        commandPaletteButton.onPress?()
    }

    func triggerContextUsagePress() {
        contextUsageView.onPress?()
    }

    /// Presents a `CommandPalettePage` inside the separate floating overlay card above the Composer.
    func showCommandPalette(page: CommandPalettePage, initialQuery: String = "") {
        embeddedCommandPaletteView.resetToRoot()
        isCommandPaletteVisible = true
        commandPaletteButton.isActivePopover = true
        embeddedCommandPaletteView.activateEmbeddedSession()
        transitionOverlayContent(animated: true)
        embeddedCommandPaletteView.pushPage(page, standalone: true, initialQuery: initialQuery)
    }

    /// Dismisses and deactivates the floating Command Palette card above the Composer.
    func hideCommandPalette() {
        guard isCommandPaletteVisible else { return }
        prepareClosingSnapshotsIfActive(.commandPalette)
        isCommandPaletteVisible = false
        commandPaletteButton.isActivePopover = false
        embeddedCommandPaletteView.deactivateEmbeddedSession()
        transitionOverlayContent(animated: true)
    }

    private func handleApprovalContentChange() {
        transitionOverlayContent(animated: true)
    }

    private func handleQuestionContentChange() {
        transitionOverlayContent(animated: true)
    }

    private func handleCompletionContentChange() {
        transitionOverlayContent(animated: true)
    }

    private func panelView(for kind: OverlayContentKind) -> NSView? {
        switch kind {
        case .none: nil
        case .commandPalette: embeddedCommandPaletteView
        case .completion: completionPanelView
        case .approval: approvalPanelView
        case .question: questionPanelView
        }
    }

    private var canAnimateTransitions: Bool {
        window != nil
            && window?.isVisible == true
            && !isHiddenOrHasHiddenAncestor
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func prepareClosingSnapshotsIfActive(_ kind: OverlayContentKind) {
        guard displayedOverlayContent == kind else { return }
        if let overlaySnapshot = captureOverlayCardSnapshot(for: kind) {
            pendingClosingOverlaySnapshot = overlaySnapshot
        }
        if let panelSnapshot = capturePanelSnapshot(for: kind) {
            pendingClosingPanelSnapshot = panelSnapshot
        }
    }

    private func captureOverlayCardSnapshot(for kind: OverlayContentKind) -> ClosingOverlaySnapshot? {
        guard !overlayShadowView.isHidden,
              overlayCardView.bounds.width > 1,
              overlayCardView.bounds.height > 1,
              canAnimateTransitions else {
            return nil
        }
        guard let rep = overlayCardView.bitmapImageRepForCachingDisplay(in: overlayCardView.bounds) else { return nil }
        overlayCardView.cacheDisplay(in: overlayCardView.bounds, to: rep)
        guard let cgImage = rep.cgImage else { return nil }

        let scale = window?.backingScaleFactor ?? 2
        let shadowLayer = CALayer()
        shadowLayer.isGeometryFlipped = true
        shadowLayer.masksToBounds = false
        shadowLayer.frame = overlayShadowView.frame
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.38
        shadowLayer.shadowRadius = 14
        shadowLayer.shadowOffset = CGSize(width: 0, height: -4)
        shadowLayer.shadowPath = CGPath(
            roundedRect: CGRect(origin: .zero, size: overlayShadowView.frame.size),
            cornerWidth: Self.cardCornerRadius,
            cornerHeight: Self.cardCornerRadius,
            transform: nil
        )

        let cardLayer = CALayer()
        cardLayer.frame = CGRect(origin: .zero, size: overlayShadowView.frame.size)
        cardLayer.cornerRadius = Self.cardCornerRadius
        cardLayer.cornerCurve = .continuous
        cardLayer.masksToBounds = true
        cardLayer.backgroundColor = NSColor(
            srgbRed: 28.0 / 255.0,
            green: 28.0 / 255.0,
            blue: 30.0 / 255.0,
            alpha: 0.84
        ).cgColor
        cardLayer.borderWidth = 1
        cardLayer.borderColor = Self.surfaceBorderColor.cgColor

        let imageLayer = CALayer()
        imageLayer.frame = cardLayer.bounds
        imageLayer.contents = cgImage
        imageLayer.contentsScale = scale
        imageLayer.contentsGravity = .resize
        cardLayer.addSublayer(imageLayer)
        shadowLayer.addSublayer(cardLayer)

        return ClosingOverlaySnapshot(
            shadowLayer: shadowLayer,
            frameInComposer: overlayShadowView.frame,
            fromKind: kind
        )
    }

    private func capturePanelSnapshot(for kind: OverlayContentKind) -> ClosingPanelSnapshot? {
        guard let panel = panelView(for: kind),
              !panel.isHidden,
              panel.bounds.width > 1,
              panel.bounds.height > 1,
              canAnimateTransitions else {
            return nil
        }
        guard let rep = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) else { return nil }
        panel.cacheDisplay(in: panel.bounds, to: rep)
        guard let cgImage = rep.cgImage else { return nil }

        let scale = window?.backingScaleFactor ?? 2
        let imageLayer = CALayer()
        imageLayer.contents = cgImage
        imageLayer.contentsScale = scale
        imageLayer.contentsGravity = .resize
        imageLayer.frame = panel.frame
        return ClosingPanelSnapshot(layer: imageLayer, fromKind: kind)
    }

    private func clearClosingSnapshots() {
        activeClosingOverlayLayer?.removeAllAnimations()
        activeClosingOverlayLayer?.removeFromSuperlayer()
        activeClosingOverlayLayer = nil
        activeClosingPanelLayer?.removeAllAnimations()
        activeClosingPanelLayer?.removeFromSuperlayer()
        activeClosingPanelLayer = nil
    }

    private func transitionOverlayContent(animated: Bool) {
        let previous = displayedOverlayContent
        let next = activeOverlayContent
        displayedOverlayContent = next

        let outgoingOverlay: ClosingOverlaySnapshot?
        let outgoingPanel: ClosingPanelSnapshot?
        if previous != next, previous != .none {
            if let pending = pendingClosingOverlaySnapshot, pending.fromKind == previous {
                outgoingOverlay = pending
            } else {
                outgoingOverlay = captureOverlayCardSnapshot(for: previous)
            }
            if let pending = pendingClosingPanelSnapshot, pending.fromKind == previous {
                outgoingPanel = pending
            } else {
                outgoingPanel = capturePanelSnapshot(for: previous)
            }
        } else {
            outgoingOverlay = nil
            outgoingPanel = nil
        }
        pendingClosingOverlaySnapshot = nil
        pendingClosingPanelSnapshot = nil

        let previousOverlayHeight = overlayShadowView.isHidden ? 0 : overlayShadowView.frame.height
        syncOverlayVisibility()

        guard let onOverlayTransition else {
            clearClosingSnapshots()
            overlayShadowView.alphaValue = 1
            overlayShadowView.layer?.transform = CATransform3DIdentity
            for panel in [embeddedCommandPaletteView, completionPanelView, approvalPanelView, questionPanelView] {
                panel.alphaValue = 1
            }
            updateAppearance()
            needsLayout = true
            onHeightChange?()
            superview?.layoutSubtreeIfNeeded()
            return
        }

        if previous == next, next == .none {
            updateAppearance()
            needsLayout = true
            onHeightChange?()
            return
        }

        overlayTransitionToken &+= 1
        let token = overlayTransitionToken
        let isOpening = previous == .none && next != .none
        let isClosing = previous != .none && next == .none
        let isSwitching = previous != next && previous != .none && next != .none
        let duration: TimeInterval = if isOpening {
            Self.openAnimationDuration
        } else if isClosing {
            Self.closeAnimationDuration
        } else if isSwitching {
            Self.switchAnimationDuration
        } else {
            0.16
        }
        let timingFunction: CAMediaTimingFunction = if isOpening {
            CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        } else if isClosing {
            CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)
        } else {
            CAMediaTimingFunction(controlPoints: 0.25, 0.9, 0.25, 1.0)
        }
        let incomingPanel = panelView(for: next)

        let request = OverlayTransitionRequest(
            animated: animated,
            duration: duration,
            timingFunction: timingFunction,
            applyTransition: { [weak self] targetComposerFrame, shouldAnimate in
                guard let self, self.overlayTransitionToken == token else { return }

                // Always settle Composer and overlay model frames immediately without animations first.
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    ctx.allowsImplicitAnimation = false
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.clearClosingSnapshots()
                    self.overlayShadowView.layer?.removeAllAnimations()
                    self.overlayShadowView.layer?.transform = CATransform3DIdentity
                    self.overlayShadowView.alphaValue = 1
                    self.updateAppearance()
                    self.applyLayout(for: targetComposerFrame.size)
                    if let incomingPanel {
                        incomingPanel.layoutSubtreeIfNeeded()
                        incomingPanel.alphaValue = 1
                    }
                    CATransaction.commit()
                }

                guard shouldAnimate else { return }

                if isOpening {
                    let fromY = Self.overlaySlideOffset
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0
                        ctx.allowsImplicitAnimation = false
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self.overlayShadowView.alphaValue = 0
                        self.overlayShadowView.layer?.transform = CATransform3DMakeTranslation(0, fromY, 0)
                        CATransaction.commit()
                    }
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = duration
                        ctx.timingFunction = timingFunction
                        self.overlayShadowView.animator().alphaValue = 1
                    }
                    if let overlayLayer = self.overlayShadowView.layer {
                        let slide = CABasicAnimation(keyPath: "transform.translation.y")
                        slide.fromValue = fromY
                        slide.toValue = 0
                        slide.duration = duration
                        slide.timingFunction = timingFunction
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        overlayLayer.transform = CATransform3DIdentity
                        CATransaction.commit()
                        overlayLayer.add(slide, forKey: "overlaySlideIn")
                    }
                } else if isClosing {
                    guard let outgoingOverlay, let rootLayer = self.layer else { return }
                    let snapshotLayer = outgoingOverlay.shadowLayer
                    let metrics = self.computeLayoutMetrics(for: targetComposerFrame.size)
                    let startY = metrics.composerY - Self.overlaySpacing - outgoingOverlay.frameInComposer.height
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    snapshotLayer.frame = NSRect(
                        x: metrics.cardX,
                        y: startY,
                        width: outgoingOverlay.frameInComposer.width,
                        height: outgoingOverlay.frameInComposer.height
                    )
                    if let composerLayer = self.composerShadowView.layer {
                        rootLayer.insertSublayer(snapshotLayer, below: composerLayer)
                    } else {
                        rootLayer.addSublayer(snapshotLayer)
                    }
                    self.activeClosingOverlayLayer = snapshotLayer

                    snapshotLayer.opacity = 0
                    snapshotLayer.transform = CATransform3DMakeTranslation(0, Self.overlaySlideOffset, 0)
                    CATransaction.commit()

                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 1.0
                    fade.toValue = 0.0
                    fade.duration = duration
                    fade.timingFunction = timingFunction
                    snapshotLayer.add(fade, forKey: "overlayFadeOut")

                    let slide = CABasicAnimation(keyPath: "transform.translation.y")
                    slide.fromValue = 0
                    slide.toValue = Self.overlaySlideOffset
                    slide.duration = duration
                    slide.timingFunction = timingFunction
                    snapshotLayer.add(slide, forKey: "overlaySlideOut")
                } else {
                    // Switching between overlay panels or resizing an open overlay card.
                    let targetOverlayFrame = self.overlayShadowView.frame
                    if previousOverlayHeight > 1, abs(previousOverlayHeight - targetOverlayFrame.height) > 0.5 {
                        let startFrame = NSRect(
                            x: targetOverlayFrame.minX,
                            y: targetOverlayFrame.maxY - previousOverlayHeight,
                            width: targetOverlayFrame.width,
                            height: previousOverlayHeight
                        )
                        NSAnimationContext.runAnimationGroup { ctx in
                            ctx.duration = 0
                            ctx.allowsImplicitAnimation = false
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            self.overlayShadowView.frame = startFrame
                            self.overlayCardView.frame = self.overlayShadowView.bounds
                            self.updateShadowPath(for: self.overlayShadowView)
                            CATransaction.commit()
                        }
                        NSAnimationContext.runAnimationGroup { ctx in
                            ctx.duration = duration
                            ctx.timingFunction = timingFunction
                            ctx.allowsImplicitAnimation = true
                            self.overlayShadowView.frame = targetOverlayFrame
                            self.overlayCardView.frame = self.overlayShadowView.bounds
                            self.updateShadowPath(for: self.overlayShadowView)
                        }
                    }

                    if isSwitching, let incomingPanel {
                        if let outgoingPanel, let cardLayer = self.overlayCardView.layer {
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            cardLayer.addSublayer(outgoingPanel.layer)
                            self.activeClosingPanelLayer = outgoingPanel.layer
                            outgoingPanel.layer.opacity = 0
                            CATransaction.commit()

                            let fadeOut = CABasicAnimation(keyPath: "opacity")
                            fadeOut.fromValue = 1.0
                            fadeOut.toValue = 0.0
                            fadeOut.duration = min(duration, 0.14)
                            fadeOut.timingFunction = timingFunction
                            outgoingPanel.layer.add(fadeOut, forKey: "panelCrossfadeOut")
                        }
                        NSAnimationContext.runAnimationGroup { ctx in
                            ctx.duration = 0
                            ctx.allowsImplicitAnimation = false
                            incomingPanel.alphaValue = 0
                        }
                        NSAnimationContext.runAnimationGroup { ctx in
                            ctx.duration = duration
                            ctx.timingFunction = timingFunction
                            incomingPanel.animator().alphaValue = 1
                        }
                    }
                }
            },
            complete: { [weak self] in
                guard let self, self.overlayTransitionToken == token else { return }
                self.clearClosingSnapshots()
                self.overlayShadowView.alphaValue = 1
                self.overlayShadowView.layer?.transform = CATransform3DIdentity
                for panel in [self.embeddedCommandPaletteView, self.completionPanelView, self.approvalPanelView, self.questionPanelView] {
                    panel.alphaValue = 1
                }
            }
        )

        onOverlayTransition(request)
    }

    private func syncOverlayVisibility() {
        let hasCompletion = !completionPanelView.items.isEmpty
        let hasApproval = approvalPanelView.hasPendingApproval
        let hasQuestion = questionPanelView.hasPendingQuestion
        let hasAny = isCommandPaletteVisible || hasCompletion || hasApproval || hasQuestion
        if hasAny { textView.suggestions.dismiss() }
        overlayShadowView.isHidden = !hasAny
        embeddedCommandPaletteView.isHidden = !isCommandPaletteVisible
        completionPanelView.isHidden = isCommandPaletteVisible || !hasCompletion
        approvalPanelView.isHidden = isCommandPaletteVisible || hasCompletion || !hasApproval
        questionPanelView.isHidden = isCommandPaletteVisible || hasCompletion || hasApproval || !hasQuestion
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        approvalPanelView.applyTypography(typography)
        questionPanelView.applyTypography(typography)
        completionPanelView.applyTypography(typography)
        commandPaletteButton.configure(
            leadingSymbol: "command",
            attributedTitle: NSAttributedString(),
            showsChevron: false,
            chromeScale: typography.chromeScale
        )
        let inputFont = typography.bodyFont(ofSize: typography.composerInputFontSize, weight: .regular)
        textView.font = inputFont
        var typing = textView.typingAttributes
        typing[.font] = inputFont
        textView.typingAttributes = typing
        textView.markdown.applyTypography(typography)
        textView.needsDisplay = true
        for itemView in attachmentItemViews {
            itemView.updateTypography(typography)
        }
        if let state = lastState {
            update(state: state)
        } else {
            updateSendButtonAppearance()
            needsLayout = true
            onHeightChange?()
        }
    }

    func update(state: AgentThreadState) {
        lastState = state
        textView.suggestions.state = state
        let descriptor = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue

        // Placeholder
        updatePlaceholderText()

        // Agent + Model + Thinking Level pill
        let providerIconSize = ceil(14 * typography.chromeScale)
        let providerBrandImage = descriptor?.brandIcon?.image(size: providerIconSize)
        let fallbackSymbol: String? = providerBrandImage == nil ? "sparkles" : nil
        let modelTitle = NSMutableAttributedString()
        if let model = state.selectedModelInfo {
            modelTitle.append(NSAttributedString(string: model.displayName, attributes: [
                .font: typography.bodyFont(ofSize: typography.composerModelPillFontSize, weight: .medium),
                .foregroundColor: SanttyColors.textPrimary,
            ]))
            if let effort = state.selectedReasoningEffort ?? model.defaultReasoningID, !effort.isEmpty {
                let label = NativeAgentReasoningOption.displayLabel(for: effort)
                modelTitle.append(NSAttributedString(string: "  \(label)", attributes: [
                    .font: typography.bodyFont(ofSize: typography.composerModelPillFontSize, weight: .regular),
                    .foregroundColor: SanttyColors.textSecondary,
                ]))
            }
            modelPill.configure(
                leadingImage: providerBrandImage,
                leadingSymbol: fallbackSymbol,
                attributedTitle: modelTitle,
                showsChevron: true,
                chromeScale: typography.chromeScale
            )
            modelPill.isHidden = false
        } else if !state.availableModels.isEmpty {
            modelTitle.append(NSAttributedString(string: "Select Model", attributes: [
                .font: typography.bodyFont(ofSize: typography.composerModelPillFontSize, weight: .medium),
                .foregroundColor: SanttyColors.textSecondary,
            ]))
            modelPill.configure(
                leadingImage: providerBrandImage,
                leadingSymbol: fallbackSymbol,
                attributedTitle: modelTitle,
                showsChevron: true,
                chromeScale: typography.chromeScale
            )
            modelPill.isHidden = false
        } else {
            let fallbackText: String
            if case .connecting = state.connectionState {
                fallbackText = "\(providerName) · Loading…"
            } else {
                fallbackText = providerName
            }
            modelTitle.append(NSAttributedString(string: fallbackText, attributes: [
                .font: typography.bodyFont(ofSize: typography.composerModelPillFontSize, weight: .medium),
                .foregroundColor: SanttyColors.textSecondary,
            ]))
            modelPill.configure(
                leadingImage: providerBrandImage,
                leadingSymbol: fallbackSymbol,
                attributedTitle: modelTitle,
                showsChevron: true,
                chromeScale: typography.chromeScale
            )
            modelPill.isHidden = false
        }

        // Context usage indicator (right of Model selector)
        if let contextUsage = state.contextUsage, contextUsage.hasMeaningfulData {
            hasContextUsage = true
            contextUsageView.configure(usage: contextUsage, typography: typography)
        } else {
            hasContextUsage = false
            contextUsageView.configure(usage: nil, typography: typography)
            contextUsageView.isHidden = true
        }

        if let usage = state.subscriptionUsage {
            let primary = usage.primary(for: state.selectedModelID, providerID: state.providerID)
            hasSubscriptionPercent = primary != nil
            let percent = primary?.remainingPercentText ?? ""
            let title = NSAttributedString(string: percent, attributes: [
                .font: typography.monospacedDigitFont(ofSize: typography.composerContextUsageFontSize, weight: .medium),
                .foregroundColor: AgentContextUsageFormatter.accentTextColor(for: primary.map { $0.usedPercent / 100 }),
            ])
            subscriptionPill.configure(leadingSymbol: "chart.bar.fill", attributedTitle: title,
                                       showsChevron: false, chromeScale: typography.chromeScale)
            let detail = primary.map { "\n\($0.pool) · \($0.label) · \(percent) remaining" } ?? ""
            subscriptionPill.toolTip = "Subscription quota" + detail
            subscriptionPill.setAccessibilityLabel(subscriptionPill.toolTip)
        } else {
            subscriptionPill.toolTip = nil
            subscriptionPill.isHidden = true
        }

        // Permission mode pill
        let availablePermissionModes = state.availablePermissionModes
        if availablePermissionModes.isEmpty {
            permissionPill.isHidden = true
        } else {
            let permSymbol: String
            switch state.permissionMode {
            case .ask: permSymbol = "lock"
            case .autoEdit: permSymbol = "lock.open"
            case .auto: permSymbol = "checkmark.shield"
            case .fullAccess: permSymbol = "bolt.shield"
            }
            let permTitle = NSAttributedString(string: state.permissionMode.displayName, attributes: [
                .font: typography.bodyFont(ofSize: typography.composerPermissionPillFontSize, weight: .medium),
                .foregroundColor: SanttyColors.textSecondary,
            ])
            permissionPill.configure(leadingSymbol: permSymbol, attributedTitle: permTitle, showsChevron: true, chromeScale: typography.chromeScale)
            permissionPill.isHidden = false
        }

        // Send / Stop button
        isBusy = state.isBusy
        modelPill.isEnabled = !actionsBlocked
        permissionPill.isEnabled = !actionsBlocked
        sendButton.isEnabled = !actionsBlocked && (state.providerID != .hermes || state.core.isReady)
        updateSendButtonAppearance()

        needsLayout = true
        onHeightChange?()
    }

    private var attachmentStripHeight: CGFloat {
        attachments.isEmpty ? 0 : ceil(60 * typography.chromeScale)
    }

    private func measuredComposerCardHeight(forWidth width: CGFloat) -> CGFloat {
        let col = AgentColumnMetrics.columnFrame(in: width, typography: typography)
        let textWidth = max(80, col.width - 20)
        let textH = max(38, measuredTextHeight(forWidth: textWidth))
        let minTextH = max(34, ceil(typography.composerInputFontSize + 24.5))
        let maxTextH = ceil(148 * max(1, typography.scale))
        let clampedTextH = min(maxTextH, max(minTextH, textH))
        let footerH = ceil(38 * typography.chromeScale)
        let attachmentsH = attachments.isEmpty ? 0 : (attachmentStripHeight + 2)
        return attachmentsH + clampedTextH + footerH
    }

    func restingPreferredHeight(forWidth width: CGFloat) -> CGFloat {
        measuredComposerCardHeight(forWidth: width) + 16
    }

    func dockedPreferredHeight(forWidth width: CGFloat, maxApprovalHeight: CGFloat = 420) -> CGFloat {
        let resting = restingPreferredHeight(forWidth: width)
        let col = AgentColumnMetrics.columnFrame(in: width, typography: typography)
        if approvalPanelView.hasPendingApproval {
            let rawApprovalH = approvalPanelView.preferredHeight(forWidth: col.width)
            let approvalH = min(rawApprovalH, max(0, floor(maxApprovalHeight)))
            return resting + Self.overlaySpacing + approvalH
        }
        if questionPanelView.hasPendingQuestion {
            let rawQuestionH = questionPanelView.preferredHeight(forWidth: col.width)
            let questionH = min(rawQuestionH, max(0, floor(maxApprovalHeight)))
            return resting + Self.overlaySpacing + questionH
        }
        return resting
    }

    func preferredHeight(
        forWidth width: CGFloat,
        maxPaletteHeight: CGFloat = AgentComposerView.preferredEmbeddedPaletteHeight,
        maxCompletionHeight: CGFloat = 280,
        maxApprovalHeight: CGFloat = 420
    ) -> CGFloat {
        if isCommandPaletteVisible {
            let resting = restingPreferredHeight(forWidth: width)
            let paletteH = min(Self.preferredEmbeddedPaletteHeight, max(0, floor(maxPaletteHeight)))
            return resting + Self.overlaySpacing + paletteH
        }
        if !completionPanelView.items.isEmpty {
            let resting = restingPreferredHeight(forWidth: width)
            let completionH = min(completionPanelView.preferredHeight, max(0, floor(maxCompletionHeight)))
            return resting + Self.overlaySpacing + completionH
        }
        return dockedPreferredHeight(forWidth: width, maxApprovalHeight: maxApprovalHeight)
    }

    private func applySurfaceAppearance(
        shadowView: NSView,
        cardView: NSView,
        backdropView: NSVisualEffectView,
        tintView: NSView,
        dropHighlighted: Bool
    ) {
        backdropView.isHidden = false
        backdropView.blendingMode = .withinWindow
        backdropView.material = .hudWindow
        backdropView.state = .active
        tintView.isHidden = false

        shadowView.layer?.shadowColor = NSColor.black.cgColor
        shadowView.layer?.shadowOpacity = 0.38
        shadowView.layer?.shadowRadius = 14
        shadowView.layer?.shadowOffset = CGSize(width: 0, height: -4)

        cardView.layer?.cornerRadius = Self.cardCornerRadius
        cardView.layer?.cornerCurve = .continuous
        cardView.layer?.backgroundColor = NSColor.clear.cgColor

        if dropHighlighted {
            let accent = AppAppearanceSettings.accentColor
            tintView.layer?.backgroundColor = accent.withAlphaComponent(0.10).cgColor
            cardView.layer?.borderWidth = 1.5
            cardView.layer?.borderColor = accent.withAlphaComponent(0.85).cgColor
        } else {
            tintView.layer?.backgroundColor = Self.surfaceTintColor.cgColor
            cardView.layer?.borderWidth = 1
            cardView.layer?.borderColor = Self.surfaceBorderColor.cgColor
        }
    }

    func updateAppearance(isFloating: Bool? = nil) {
        if let isFloating {
            isFloatingPane = isFloating
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            applySurfaceAppearance(
                shadowView: overlayShadowView,
                cardView: overlayCardView,
                backdropView: overlayBackdropView,
                tintView: overlayTintView,
                dropHighlighted: false
            )
            applySurfaceAppearance(
                shadowView: composerShadowView,
                cardView: composerCardView,
                backdropView: composerBackdropView,
                tintView: composerTintView,
                dropHighlighted: isDropHighlighted
            )
            attachmentDividerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
        for itemView in attachmentItemViews {
            itemView.updateAppearance()
        }
        approvalPanelView.updateAppearance(isFloating: isFloatingPane)
        questionPanelView.updateAppearance(isFloating: isFloatingPane)
        completionPanelView.updateAppearance()
        contextUsageView.updateAppearance()
        updateSendButtonAppearance()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        let hitsComposer = composerShadowView.frame.contains(localPoint)
        let hitsOverlay = !overlayShadowView.isHidden && overlayShadowView.frame.contains(localPoint)
        guard hitsComposer || hitsOverlay else { return nil }
        return super.hitTest(point)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func setFrameIfChanged(_ view: NSView, _ target: NSRect) {
        if view.frame != target {
            view.frame = target
        }
    }

    private func updateShadowPath(for shadowView: NSView) {
        guard !shadowView.bounds.isEmpty else {
            shadowView.layer?.shadowPath = nil
            return
        }
        shadowView.layer?.shadowPath = CGPath(
            roundedRect: shadowView.bounds,
            cornerWidth: Self.cardCornerRadius,
            cornerHeight: Self.cardCornerRadius,
            transform: nil
        )
    }

    private func computeLayoutMetrics(for size: NSSize) -> LayoutMetrics {
        let col = AgentColumnMetrics.columnFrame(in: size.width, typography: typography)
        let cardW = col.width
        let cardX = col.x
        let availableH = max(56, size.height - 16)
        let desiredComposerH = measuredComposerCardHeight(forWidth: size.width)

        let overlayH: CGFloat
        let composerH: CGFloat
        let composerY: CGFloat
        switch activeOverlayContent {
        case .commandPalette:
            let minOverlayH = min(120, max(0, availableH - Self.overlaySpacing - 56))
            composerH = min(desiredComposerH, max(56, availableH - Self.overlaySpacing - minOverlayH))
            overlayH = max(0, availableH - composerH - Self.overlaySpacing)
            composerY = 4 + overlayH + Self.overlaySpacing
        case .completion:
            let minOverlayH = min(44, max(0, availableH - Self.overlaySpacing - 56))
            composerH = min(desiredComposerH, max(56, availableH - Self.overlaySpacing - minOverlayH))
            overlayH = max(0, availableH - composerH - Self.overlaySpacing)
            composerY = 4 + overlayH + Self.overlaySpacing
        case .approval:
            let minOverlayH = min(80, max(0, availableH - Self.overlaySpacing - 56))
            composerH = min(desiredComposerH, max(56, availableH - Self.overlaySpacing - minOverlayH))
            overlayH = max(0, availableH - composerH - Self.overlaySpacing)
            composerY = 4 + overlayH + Self.overlaySpacing
        case .question:
            let minOverlayH = min(96, max(0, availableH - Self.overlaySpacing - 56))
            composerH = min(desiredComposerH, max(56, availableH - Self.overlaySpacing - minOverlayH))
            overlayH = max(0, availableH - composerH - Self.overlaySpacing)
            composerY = 4 + overlayH + Self.overlaySpacing
        case .none:
            overlayH = 0
            composerH = max(56, availableH)
            composerY = 4
        }

        return LayoutMetrics(
            cardX: cardX,
            cardW: cardW,
            overlayH: overlayH,
            composerY: composerY,
            composerH: composerH
        )
    }

    private func applyLayout(for size: NSSize) {
        let metrics = computeLayoutMetrics(for: size)
        let cardW = metrics.cardW

        if hasOverlayContent, metrics.overlayH > 0 {
            let overlayFrame = NSRect(x: metrics.cardX, y: 4, width: cardW, height: metrics.overlayH)
            setFrameIfChanged(overlayShadowView, overlayFrame)
            setFrameIfChanged(overlayCardView, overlayShadowView.bounds)
            setFrameIfChanged(overlayBackdropView, overlayCardView.bounds)
            setFrameIfChanged(overlayTintView, overlayCardView.bounds)
            updateShadowPath(for: overlayShadowView)
        } else {
            overlayShadowView.frame = .zero
            overlayCardView.frame = .zero
            overlayShadowView.layer?.shadowPath = nil
        }

        switch activeOverlayContent {
        case .commandPalette:
            approvalPanelView.frame = .zero
            questionPanelView.frame = .zero
            completionPanelView.frame = .zero
            setFrameIfChanged(embeddedCommandPaletteView, NSRect(x: 0, y: 0, width: cardW, height: metrics.overlayH))
        case .completion:
            approvalPanelView.frame = .zero
            questionPanelView.frame = .zero
            setFrameIfChanged(completionPanelView, NSRect(x: 0, y: 0, width: cardW, height: metrics.overlayH))
        case .approval:
            questionPanelView.frame = .zero
            completionPanelView.frame = .zero
            setFrameIfChanged(approvalPanelView, NSRect(x: 0, y: 0, width: cardW, height: metrics.overlayH))
        case .question:
            approvalPanelView.frame = .zero
            completionPanelView.frame = .zero
            setFrameIfChanged(questionPanelView, NSRect(x: 0, y: 0, width: cardW, height: metrics.overlayH))
        case .none:
            completionPanelView.frame = .zero
            approvalPanelView.frame = .zero
            questionPanelView.frame = .zero
        }

        let composerFrame = NSRect(x: metrics.cardX, y: metrics.composerY, width: cardW, height: metrics.composerH)
        setFrameIfChanged(composerShadowView, composerFrame)
        setFrameIfChanged(composerCardView, composerShadowView.bounds)
        setFrameIfChanged(composerBackdropView, composerCardView.bounds)
        setFrameIfChanged(composerTintView, composerCardView.bounds)
        updateShadowPath(for: composerShadowView)

        let cardH = metrics.composerH
        let footerH = ceil(38 * typography.chromeScale)
        let stripTopH = attachmentStripHeight
        let textTopY: CGFloat
        if !attachments.isEmpty {
            setFrameIfChanged(attachmentScrollView, NSRect(x: 0, y: 0, width: cardW, height: stripTopH))
            var itemX: CGFloat = 14
            let spacing: CGFloat = 8
            for itemView in attachmentItemViews {
                let itemSize = itemView.preferredSize()
                setFrameIfChanged(
                    itemView,
                    NSRect(
                        x: itemX,
                        y: floor((stripTopH - itemSize.height) / 2),
                        width: itemSize.width,
                        height: itemSize.height
                    )
                )
                itemX += itemSize.width + spacing
            }
            let contentW = max(cardW, itemX + 6)
            setFrameIfChanged(attachmentContentView, NSRect(x: 0, y: 0, width: contentW, height: stripTopH))
            setFrameIfChanged(attachmentDividerView, NSRect(x: 0, y: stripTopH, width: cardW, height: 1))
            textTopY = stripTopH + 2
        } else {
            attachmentScrollView.frame = .zero
            attachmentDividerView.frame = .zero
            textTopY = 2
        }

        let scrollH = max(28, cardH - footerH - textTopY)
        let scrollInsetX: CGFloat = 10
        let scrollFrame = NSRect(x: scrollInsetX, y: textTopY, width: max(60, cardW - scrollInsetX * 2), height: scrollH)
        setFrameIfChanged(scrollView, scrollFrame)
        let viewport = scrollView.contentSize
        let documentHeight = max(viewport.height, measuredTextHeight(forWidth: viewport.width))
        let targetDocSize = NSSize(width: viewport.width, height: documentHeight)
        if textView.frame.size != targetDocSize {
            textView.setFrameSize(targetDocSize)
        }

        // Footer bar inside Composer card
        let footerY = cardH - footerH
        let pillH = ceil(26 * typography.chromeScale)
        let buttonCenterY = footerY + floor((footerH - pillH) / 2)

        let sendSize = ceil(28 * typography.chromeScale)
        sendButton.layer?.cornerRadius = sendSize / 2
        setFrameIfChanged(
            sendButton,
            NSRect(x: cardW - 14 - sendSize, y: footerY + floor((footerH - sendSize) / 2), width: sendSize, height: sendSize)
        )

        let leadingX: CGFloat = 12
        let contextGap: CGFloat = 4
        let modelX: CGFloat
        if showsCommandPaletteButton {
            commandPaletteButton.isHidden = false
            setFrameIfChanged(
                commandPaletteButton,
                NSRect(x: leadingX, y: buttonCenterY, width: pillH, height: pillH)
            )
            modelX = commandPaletteButton.frame.maxX + contextGap
        } else {
            commandPaletteButton.isHidden = true
            commandPaletteButton.frame = .zero
            modelX = leadingX
        }
        let rightLimit = max(modelX, sendButton.frame.minX - 8)
        let leftZoneRightLimit: CGFloat
        if permissionPill.isHidden {
            permissionPill.frame = .zero
            leftZoneRightLimit = rightLimit
        } else {
            let availableForBoth = max(0, rightLimit - modelX - 8)
            let desiredPermW = permissionPill.fittingWidth(maxWidth: ceil(130 * typography.chromeScale))
            let minModelW = min(84, floor(availableForBoth * 0.45))
            let permMaxW = max(44, availableForBoth - minModelW)
            let permW = min(desiredPermW, max(0, min(permMaxW, rightLimit - modelX)))
            setFrameIfChanged(permissionPill, NSRect(x: rightLimit - permW, y: buttonCenterY, width: permW, height: pillH))
            leftZoneRightLimit = permissionPill.frame.minX - 8
        }

        let totalLeftAvail = max(0, leftZoneRightLimit - modelX)
        let desiredContextW = hasContextUsage ? contextUsageView.fittingWidth() : 0
        let minModelWidthWithContext = ceil(92 * typography.chromeScale)
        let showContext = hasContextUsage
            && desiredContextW > 0
            && totalLeftAvail >= minModelWidthWithContext + contextGap + desiredContextW

        let afterContext = totalLeftAvail - (showContext ? contextGap + desiredContextW : 0)
        let room = afterContext - minModelWidthWithContext - contextGap
        let showSubscription = lastState?.subscriptionUsage != nil && room >= pillH
        let fullWidth = subscriptionPill.fittingWidth(maxWidth: .greatestFiniteMagnitude)
        let compact = room < fullWidth || !hasSubscriptionPercent
        let subscriptionW = compact ? pillH : fullWidth
        let modelMaxW = afterContext - (showSubscription ? contextGap + subscriptionW : 0)
        let modelW = modelPill.fittingWidth(maxWidth: modelMaxW)
        setFrameIfChanged(modelPill, NSRect(x: modelX, y: buttonCenterY, width: modelW, height: pillH))
        contextUsageView.isHidden = !showContext
        setFrameIfChanged(
            contextUsageView,
            showContext
                ? NSRect(x: modelPill.frame.maxX + contextGap, y: buttonCenterY, width: desiredContextW, height: pillH)
                : .zero
        )
        let afterModel = showContext ? contextUsageView.frame.maxX : modelPill.frame.maxX
        subscriptionPill.isHidden = !showSubscription
        subscriptionPill.iconOnly = compact
        setFrameIfChanged(
            subscriptionPill,
            showSubscription
                ? NSRect(x: afterModel + contextGap, y: buttonCenterY, width: subscriptionW, height: pillH)
                : .zero
        )
    }

    override func layout() {
        super.layout()
        applyLayout(for: bounds.size)
    }

    private func updateSendButtonAppearance() {
        let canSend = !textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        let sendSize = ceil(AgentComposerActionButtonTokens.baseDiameter * typography.chromeScale)
        sendButton.layer?.cornerRadius = sendSize / 2
        sendButton.setBorderBeam(isBusy)
        if isBusy {
            sendButton.image = Self.makeStopIconImage(scale: typography.chromeScale)
            sendButton.contentTintColor = NSColor(white: AgentComposerActionButtonTokens.stopGlyphWhite, alpha: 1)
            sendButton.toolTip = "Stop (Esc)"
            effectiveAppearance.performAsCurrentDrawingAppearance {
                sendButton.layer?.backgroundColor = NSColor(white: AgentComposerActionButtonTokens.stopBackgroundWhite, alpha: 1).cgColor
                sendButton.layer?.borderWidth = AgentComposerActionButtonTokens.stopBorderWidth
                sendButton.layer?.borderColor = NSColor.white.withAlphaComponent(AgentComposerActionButtonTokens.stopBorderAlpha).cgColor
            }
        } else {
            sendButton.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Send")
            sendButton.contentTintColor = .black
            sendButton.toolTip = "Send (Return)"
            effectiveAppearance.performAsCurrentDrawingAppearance {
                sendButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(
                    canSend
                        ? AgentComposerActionButtonTokens.sendBackgroundEnabledAlpha
                        : AgentComposerActionButtonTokens.sendBackgroundDisabledAlpha
                ).cgColor
                sendButton.layer?.borderWidth = 0
                sendButton.layer?.borderColor = nil
            }
        }
        sendButton.setAccessibilityTitle(sendButton.image?.accessibilityDescription)
    }

    private static func makeStopIconImage(scale: CGFloat) -> NSImage {
        let side = AgentComposerActionButtonTokens.stopGlyphSide(scale: scale)
        let cornerRadius = AgentComposerActionButtonTokens.stopGlyphCornerRadius(scale: scale)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Stop"
        return image
    }

    private func measuredTextHeight(forWidth width: CGFloat) -> CGFloat {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else {
            return 38
        }
        // Match the inset width TextKit uses when wrapping the visible draft.
        let saved = container.containerSize
        let textWidth = width - 2 * textView.textContainerInset.width
        if saved.width != textWidth {
            container.containerSize = NSSize(width: textWidth, height: saved.height)
        }
        layoutManager.ensureLayout(for: container)
        var used = layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2
        if let ghost = textView.suggestions.ghost() {
            used = max(used, ghost.rect.maxY + textView.textContainerInset.height)
        }
        if saved.width != textWidth {
            container.containerSize = saved
        }
        return ceil(used)
    }

    private func handleTextHeightChange() {
        updateSendButtonAppearance()
        needsLayout = true
        onHeightChange?()
    }

    private func submitCurrentText() {
        guard !isBusy, sendButton.isEnabled else { return }
        let trimmed = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        let submittedAttachments = attachments
        textView.string = ""
        if !attachments.isEmpty {
            clearAttachments()
        }
        handleTextHeightChange()
        onSend?(trimmed, submittedAttachments)
    }

    override func mouseDown(with event: NSEvent) {
        onFocusRequest?()
        if !isCommandPaletteVisible {
            onReturnFocusToComposer?()
        }
    }

    @objc private func sendOrStopTapped() {
        onFocusRequest?()
        if isBusy {
            onStop?()
        } else {
            submitCurrentText()
        }
        onReturnFocusToComposer?()
    }
}
