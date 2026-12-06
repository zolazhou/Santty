import AppKit
import ImageIO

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
    var onSubmit: (() -> Void)?
    var onTextHeightChange: (() -> Void)?
    var onFocusRequest: (() -> Void)?
    var onOpenModelPicker: (() -> Void)?
    var onOpenAgentPicker: (() -> Void)?
    var onCyclePermissionMode: (() -> Void)?
    var onOpenPermissionPicker: (() -> Void)?
    var onNewSession: (() -> Void)?
    var onCancelOrStop: (() -> Void)?
    var onApproveOnce: (() -> Void)?
    var onApproveAlways: (() -> Void)?
    var onRejectApproval: (() -> Void)?
    var hasPendingApproval: (() -> Bool)?
    var onApprovalMove: ((Int) -> Void)?
    var onApprovalSelectNumber: ((Int) -> Bool)?
    var onApprovalSubmit: (() -> Void)?
    var onApprovalSkip: (() -> Void)?
    var hasActiveCompletion: (() -> Bool)?
    var onCompletionMove: ((Int) -> Void)?
    var onCompletionAccept: (() -> Bool)?
    var onCompletionDismiss: (() -> Void)?
    var onTextOrSelectionChange: (() -> Void)?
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
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { onFocusRequest?() }
        return result
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onPerformFontKeyEquivalent?(event) == true {
            return true
        }
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // ⌘/ or ⌃M -> Open searchable Model + Reasoning popover
        if (mods == .command && ch == "/") || (mods == .control && ch == "m") {
            onOpenModelPicker?()
            return true
        }
        // ⌘⇧A -> Switch Agent (keeps conversation via handoff)
        if mods == [.command, .shift], ch == "a" {
            onOpenAgentPicker?()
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
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if !hasMarkedText() {
            let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

            if hasActiveCompletion?() == true {
                if event.keyCode == 126 || (mods == .control && ch == "p") {
                    onCompletionMove?(-1)
                    return
                }
                if event.keyCode == 125 || (mods == .control && ch == "n") {
                    onCompletionMove?(1)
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
                if event.keyCode == 126 || (mods == .control && ch == "p") {
                    onApprovalMove?(-1)
                    return
                }
                if event.keyCode == 125 || (mods == .control && ch == "n") {
                    onApprovalMove?(1)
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

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextHeightChange?()
        onTextOrSelectionChange?()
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
        if string.isEmpty, !placeholderText.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 13.5),
                .foregroundColor: ListPaneStyle.tertiaryTextColor,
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
    var showsBackgroundWhenIdle = false { didSet { updateAppearance() } }
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11

        leadingIconView.imageScaling = .scaleProportionallyDown
        leadingIconView.isHidden = true
        addSubview(leadingIconView)

        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        addSubview(labelField)

        chevronView.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: nil)
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.contentTintColor = ListPaneStyle.tertiaryTextColor
        addSubview(chevronView)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        leadingSymbol: String? = nil,
        attributedTitle: NSAttributedString,
        showsChevron: Bool = true,
        chromeScale: CGFloat = 1
    ) {
        self.chromeScale = chromeScale
        layer?.cornerRadius = ceil(11 * chromeScale)
        if let leadingSymbol {
            leadingIconView.image = NSImage(systemSymbolName: leadingSymbol, accessibilityDescription: nil)
            leadingIconView.contentTintColor = ListPaneStyle.secondaryTextColor
            leadingIconView.isHidden = false
        } else {
            leadingIconView.isHidden = true
        }
        labelField.attributedStringValue = attributedTitle
        chevronView.isHidden = !showsChevron
        needsLayout = true
    }

    func fittingWidth(maxWidth: CGFloat) -> CGFloat {
        let iconW: CGFloat = leadingIconView.isHidden ? 0 : ceil(18 * chromeScale)
        let chevronW: CGFloat = chevronView.isHidden ? 0 : ceil(14 * chromeScale)
        let textW = ceil(labelField.attributedStringValue.size().width)
        return min(maxWidth, max(56, 10 + iconW + textW + 6 + chevronW + 8))
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 10
        let iconSize = ceil(13 * chromeScale)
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

/// Interactive Agent badge in the top-right of the Composer strip: shows provider icon, name,
/// subtle switch chevron (when idle), and connection status dot. Clicking opens the Agent switcher.
@MainActor
private final class AgentComposerAgentBadgeControl: NSControl {
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private let statusDot = NSView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var chromeScale: CGFloat = 1
    var isSwitchable = true { didSet { updateAppearance() } }
    var isActivePopover = false { didSet { updateAppearance() } }
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8

        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        nameLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        nameLabel.textColor = ListPaneStyle.secondaryTextColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        addSubview(nameLabel)

        chevronView.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.contentTintColor = ListPaneStyle.tertiaryTextColor
        addSubview(chevronView)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        addSubview(statusDot)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        icon: NSImage?,
        name: String,
        dotColor: NSColor,
        isSwitchable: Bool,
        typography: AgentPaneTypography = .default
    ) {
        chromeScale = typography.chromeScale
        nameLabel.font = NSFont.systemFont(ofSize: typography.composerAgentBadgeFontSize, weight: .medium)
        iconView.image = icon
        nameLabel.stringValue = name
        self.isSwitchable = isSwitchable
        chevronView.isHidden = !isSwitchable
        toolTip = isSwitchable
            ? "Switch Agent (⌘⇧A) — keeps conversation"
            : "Wait for current turn to finish before switching Agent"
        effectiveAppearance.performAsCurrentDrawingAppearance {
            statusDot.layer?.backgroundColor = dotColor.cgColor
        }
        needsLayout = true
    }

    func fittingWidth(maxWidth: CGFloat) -> CGFloat {
        let nameW = ceil(nameLabel.attributedStringValue.size().width)
        let iconSize = ceil(14 * chromeScale)
        let chevronW: CGFloat = chevronView.isHidden ? 0 : ceil(12 * chromeScale)
        return min(maxWidth, max(64, 8 + iconSize + 5 + nameW + 4 + chevronW + 7 + 7 + 8))
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let dotW: CGFloat = 7
        statusDot.frame = NSRect(x: bounds.width - 8 - dotW, y: floor((h - dotW) / 2), width: dotW, height: dotW)

        var rightEdge = statusDot.frame.minX - 6
        if !chevronView.isHidden {
            let chevW = ceil(9 * chromeScale)
            let chevH = ceil(10 * chromeScale)
            chevronView.frame = NSRect(x: rightEdge - chevW, y: floor((h - chevH) / 2), width: chevW, height: chevH)
            rightEdge = chevronView.frame.minX - 4
        }
        let iconSize = ceil(14 * chromeScale)
        iconView.frame = NSRect(x: 8, y: floor((h - iconSize) / 2), width: iconSize, height: iconSize)
        let nameX = iconView.frame.maxX + 5
        let labelH = max(16, ceil(nameLabel.attributedStringValue.size().height) + 2)
        nameLabel.frame = NSRect(x: nameX, y: floor((h - labelH) / 2), width: max(12, rightEdge - nameX), height: labelH)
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
        guard isSwitchable else {
            NSSound.beep()
            return
        }
        onPress?()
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
            } else if isHovered, isSwitchable {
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

@MainActor
final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class AgentComposerDropCardView: NSView {
    var onFileDragActiveChange: ((Bool) -> Void)?
    var onFileDrop: (([URL]) -> Bool)?
    private var isHandlingFileDrag = false

    override var isFlipped: Bool { true }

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
    private var chromeScale: CGFloat = 1
    var onRemove: (() -> Void)?
    var onPreview: (() -> Void)?

    override var isFlipped: Bool { true }

    init(attachment: AgentPromptAttachment, chromeScale: CGFloat = 1) {
        self.attachment = attachment
        self.chromeScale = chromeScale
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
            nameLabel.font = NSFont.systemFont(ofSize: max(10, (12 * chromeScale).rounded()), weight: .medium)
            nameLabel.textColor = ListPaneStyle.primaryTextColor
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

    func updateScale(_ scale: CGFloat) {
        chromeScale = scale
        if !hasImagePreview {
            nameLabel.font = NSFont.systemFont(ofSize: max(10, (12 * chromeScale).rounded()), weight: .medium)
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

/// Two-tier elevated AppKit Composer matching the reference design:
/// - Top context strip: Folder icon + current directory (read-only) & clickable Agent badge + status dot
///   (idle click or `⌘⇧A` switches Agents while keeping the conversation via portable context handoff).
/// - Inner rounded input card: optional top dropped-files strip + multiline IME-safe text view + footer bar
///   with searchable Model/Reasoning pill, Permission mode selector, and circular Send/Stop button (no voice).
@MainActor
final class AgentComposerView: NSView {
    static let maxCardWidth: CGFloat = 780

    // Outer container & top context strip
    private let outerCardView = FlippedContainerView()
    private let outerGlassView = NSVisualEffectView()
    private let outerTintView = NSView()
    private let folderIconView = NSImageView()
    private let cwdLabel = NSTextField(labelWithString: "")
    private let agentBadge = AgentComposerAgentBadgeControl()

    // Inner elevated input card
    private let innerCardView = AgentComposerDropCardView()
    private let attachmentScrollView = NSScrollView()
    private let attachmentContentView = FlippedContainerView()
    private let attachmentDividerView = NSView()
    private var attachmentItemViews: [AgentComposerAttachmentItemView] = []
    private let scrollView = NSScrollView()
    let textView: AgentComposerTextView

    // Footer controls inside inner card
    private let modelPill = AgentComposerPillControl()
    private let permissionPill = AgentComposerPillControl()
    private let sendButton = NSButton(title: "", target: nil, action: nil)

    private var isBusy = false
    private var innerCardDragActive = false
    private var textViewDragActive = false
    private(set) var isDropHighlighted = false
    private(set) var attachments: [AgentPromptAttachment] = []
    private(set) var typography: AgentPaneTypography = .default
    private weak var lastState: AgentThreadState?

    var modelPickerAnchorView: NSView { modelPill }
    var agentPickerAnchorView: NSView { agentBadge }
    var permissionPickerAnchorView: NSView { permissionPill }
    var completionAnchorView: NSView { innerCardView }
    var outerCardAnchorView: NSView { outerCardView }

    var onSend: ((String, [AgentPromptAttachment]) -> Void)?
    var onStop: (() -> Void)?
    var onNewSession: (() -> Void)?
    var onOpenModelPicker: (() -> Void)?
    var onOpenAgentPicker: (() -> Void)?
    var onOpenPermissionPicker: (() -> Void)?
    var onCyclePermissionMode: (() -> Void)?
    var onHeightChange: (() -> Void)?
    var onFocusRequest: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?

    override var isFlipped: Bool { true }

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
        configureSubviews()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureSubviews() {
        outerCardView.wantsLayer = true
        outerCardView.layer?.cornerRadius = 16
        outerCardView.layer?.masksToBounds = true
        addSubview(outerCardView)

        outerGlassView.blendingMode = .withinWindow
        outerGlassView.material = .hudWindow
        outerGlassView.state = .active
        outerCardView.addSubview(outerGlassView)

        outerTintView.wantsLayer = true
        outerCardView.addSubview(outerTintView)

        folderIconView.unregisterDraggedTypes()
        folderIconView.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Directory")
        folderIconView.imageScaling = .scaleProportionallyDown
        folderIconView.contentTintColor = ListPaneStyle.secondaryTextColor
        outerCardView.addSubview(folderIconView)

        cwdLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        cwdLabel.textColor = ListPaneStyle.secondaryTextColor
        cwdLabel.lineBreakMode = .byTruncatingHead
        cwdLabel.maximumNumberOfLines = 1
        outerCardView.addSubview(cwdLabel)

        agentBadge.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenAgentPicker?()
        }
        outerCardView.addSubview(agentBadge)

        innerCardView.wantsLayer = true
        innerCardView.layer?.cornerRadius = 13
        innerCardView.layer?.masksToBounds = true
        innerCardView.onFileDragActiveChange = { [weak self] active in
            self?.setInnerCardDragActive(active)
        }
        innerCardView.onFileDrop = { [weak self] urls in
            self?.handleDroppedFileURLs(urls) ?? false
        }
        outerCardView.addSubview(innerCardView)

        attachmentScrollView.drawsBackground = false
        attachmentScrollView.contentView.drawsBackground = false
        attachmentScrollView.borderType = .noBorder
        attachmentScrollView.hasVerticalScroller = false
        attachmentScrollView.hasHorizontalScroller = true
        attachmentScrollView.autohidesScrollers = true
        attachmentScrollView.scrollerStyle = .overlay
        attachmentScrollView.documentView = attachmentContentView
        attachmentScrollView.isHidden = true
        innerCardView.addSubview(attachmentScrollView)

        attachmentDividerView.wantsLayer = true
        attachmentDividerView.isHidden = true
        innerCardView.addSubview(attachmentDividerView)

        textView.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        textView.textColor = ListPaneStyle.primaryTextColor
        textView.insertionPointColor = ListPaneStyle.primaryTextColor
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.registerForDraggedTypes(textView.registeredDraggedTypes + AgentComposerFileDrop.draggedTypes)
        textView.onSubmit = { [weak self] in self?.submitCurrentText() }
        textView.onTextHeightChange = { [weak self] in self?.handleTextHeightChange() }
        textView.onFocusRequest = { [weak self] in self?.onFocusRequest?() }
        textView.onOpenModelPicker = { [weak self] in self?.onOpenModelPicker?() }
        textView.onOpenAgentPicker = { [weak self] in self?.onOpenAgentPicker?() }
        textView.onCyclePermissionMode = { [weak self] in self?.onCyclePermissionMode?() }
        textView.onOpenPermissionPicker = { [weak self] in self?.onOpenPermissionPicker?() }
        textView.onNewSession = { [weak self] in self?.onNewSession?() }
        textView.onCancelOrStop = { [weak self] in
            guard let self else { return }
            if self.isBusy { self.onStop?() }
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
        innerCardView.addSubview(scrollView)

        modelPill.toolTip = "Select Model & Reasoning (⌘/ or ⌃M)"
        modelPill.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenModelPicker?()
        }
        innerCardView.addSubview(modelPill)

        permissionPill.toolTip = "Permissions (⇧Tab to cycle, ⌘⇧L for menu)"
        permissionPill.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenPermissionPicker?()
        }
        innerCardView.addSubview(permissionPill)

        sendButton.isBordered = false
        sendButton.refusesFirstResponder = true
        sendButton.wantsLayer = true
        sendButton.layer?.cornerRadius = 14
        sendButton.imageScaling = .scaleProportionallyDown
        sendButton.target = self
        sendButton.action = #selector(sendOrStopTapped)
        innerCardView.addSubview(sendButton)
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

    private func rebuildAttachmentViews() {
        for view in attachmentItemViews {
            view.removeFromSuperview()
        }
        attachmentItemViews = attachments.map { attachment in
            let itemView = AgentComposerAttachmentItemView(
                attachment: attachment,
                chromeScale: typography.chromeScale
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

    private func setInnerCardDragActive(_ active: Bool) {
        guard innerCardDragActive != active else { return }
        innerCardDragActive = active
        refreshDropHighlight()
    }

    private func setTextViewDragActive(_ active: Bool) {
        guard textViewDragActive != active else { return }
        textViewDragActive = active
        refreshDropHighlight()
    }

    private func refreshDropHighlight() {
        let next = innerCardDragActive || textViewDragActive
        guard isDropHighlighted != next else { return }
        isDropHighlighted = next
        updateAppearance()
    }

    private func handleDroppedFileURLs(_ urls: [URL]) -> Bool {
        innerCardDragActive = false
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

    func setAgentPopoverOpen(_ isOpen: Bool) {
        agentBadge.isActivePopover = isOpen
    }

    func setPermissionPopoverOpen(_ isOpen: Bool) {
        permissionPill.isActivePopover = isOpen
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        let inputFont = NSFont.systemFont(ofSize: typography.composerInputFontSize, weight: .regular)
        textView.font = inputFont
        var typing = textView.typingAttributes
        typing[.font] = inputFont
        textView.typingAttributes = typing
        textView.needsDisplay = true
        cwdLabel.font = NSFont.systemFont(ofSize: typography.composerCwdFontSize, weight: .medium)
        for itemView in attachmentItemViews {
            itemView.updateScale(typography.chromeScale)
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
        let descriptor = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue

        // Top context strip: read-only directory + switchable Agent badge + status dot
        let abbreviated = (state.workingDirectory as NSString).abbreviatingWithTildeInPath
        cwdLabel.font = NSFont.systemFont(ofSize: typography.composerCwdFontSize, weight: .medium)
        cwdLabel.stringValue = abbreviated
        cwdLabel.toolTip = state.workingDirectory

        agentBadge.configure(
            icon: descriptor?.brandIcon?.image(size: ceil(14 * typography.chromeScale)),
            name: providerName,
            dotColor: statusDotColor(for: state),
            isSwitchable: !state.isBusy,
            typography: typography
        )

        // Placeholder
        textView.placeholderText = "Ask \(providerName) anything, @ files, / actions, $ skills"

        // Model + Reasoning pill
        let modelTitle = NSMutableAttributedString()
        if let model = state.selectedModelInfo {
            modelTitle.append(NSAttributedString(string: model.displayName, attributes: [
                .font: NSFont.systemFont(ofSize: typography.composerModelPillFontSize, weight: .medium),
                .foregroundColor: ListPaneStyle.primaryTextColor,
            ]))
            if let effort = state.selectedReasoningEffort ?? model.defaultReasoningID, !effort.isEmpty {
                let label = NativeAgentReasoningOption.displayLabel(for: effort)
                modelTitle.append(NSAttributedString(string: "  \(label)", attributes: [
                    .font: NSFont.systemFont(ofSize: typography.composerModelPillFontSize, weight: .regular),
                    .foregroundColor: ListPaneStyle.secondaryTextColor,
                ]))
            }
            modelPill.configure(attributedTitle: modelTitle, showsChevron: true, chromeScale: typography.chromeScale)
            modelPill.isHidden = false
        } else if !state.availableModels.isEmpty {
            modelTitle.append(NSAttributedString(string: "Select Model", attributes: [
                .font: NSFont.systemFont(ofSize: typography.composerModelPillFontSize, weight: .medium),
                .foregroundColor: ListPaneStyle.secondaryTextColor,
            ]))
            modelPill.configure(attributedTitle: modelTitle, showsChevron: true, chromeScale: typography.chromeScale)
            modelPill.isHidden = false
        } else {
            let fallbackText: String
            if case .connecting = state.connectionState {
                fallbackText = "Loading models…"
            } else {
                fallbackText = "Default Model"
            }
            modelTitle.append(NSAttributedString(string: fallbackText, attributes: [
                .font: NSFont.systemFont(ofSize: typography.composerModelPillFontSize, weight: .regular),
                .foregroundColor: ListPaneStyle.tertiaryTextColor,
            ]))
            modelPill.configure(attributedTitle: modelTitle, showsChevron: false, chromeScale: typography.chromeScale)
            modelPill.isHidden = false
        }

        // Permission mode pill
        let permSymbol: String
        switch state.permissionMode {
        case .ask: permSymbol = "lock"
        case .autoEdit: permSymbol = "lock.open"
        case .fullAccess: permSymbol = "bolt.shield"
        }
        let permTitle = NSAttributedString(string: state.permissionMode.displayName, attributes: [
            .font: NSFont.systemFont(ofSize: typography.composerPermissionPillFontSize, weight: .medium),
            .foregroundColor: ListPaneStyle.secondaryTextColor,
        ])
        permissionPill.configure(leadingSymbol: permSymbol, attributedTitle: permTitle, showsChevron: true, chromeScale: typography.chromeScale)

        // Send / Stop button
        isBusy = state.isBusy
        updateSendButtonAppearance()

        needsLayout = true
        onHeightChange?()
    }

    private var attachmentStripHeight: CGFloat {
        attachments.isEmpty ? 0 : ceil(60 * typography.chromeScale)
    }

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        let col = AgentColumnMetrics.columnFrame(in: width, typography: typography)
        let textWidth = max(80, col.width - 20)
        let textH = measuredTextHeight(forWidth: textWidth)
        let minTextH = max(34, ceil(typography.composerInputFontSize + 24.5))
        let maxTextH = ceil(148 * max(1, typography.scale))
        let clampedTextH = min(maxTextH, max(minTextH, textH))
        let topStripH = ceil(32 * typography.chromeScale)
        let footerH = ceil(38 * typography.chromeScale)
        let attachmentsH = attachments.isEmpty ? 0 : (attachmentStripHeight + 2)
        let innerH = attachmentsH + clampedTextH + footerH
        return topStripH + innerH + 4 + 18
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            outerCardView.layer?.backgroundColor = NSColor.clear.cgColor
            outerCardView.layer?.borderWidth = 1
            outerCardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
            outerTintView.layer?.backgroundColor = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 0.34).cgColor

            if isDropHighlighted {
                let accent = AppAppearanceSettings.accentColor
                innerCardView.layer?.backgroundColor = accent.withAlphaComponent(0.10).cgColor
                innerCardView.layer?.borderWidth = 1.5
                innerCardView.layer?.borderColor = accent.withAlphaComponent(0.85).cgColor
            } else {
                innerCardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
                innerCardView.layer?.borderWidth = 1
                innerCardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor
            }
            attachmentDividerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
        for itemView in attachmentItemViews {
            itemView.updateAppearance()
        }
        updateSendButtonAppearance()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        guard outerCardView.frame.contains(localPoint) else { return nil }
        return super.hitTest(point)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width, typography: typography)
        let cardW = col.width
        let cardX = col.x

        let outerH = max(72, bounds.height - 16)
        outerCardView.frame = NSRect(x: cardX, y: 4, width: cardW, height: outerH)
        outerGlassView.frame = outerCardView.bounds
        outerTintView.frame = outerCardView.bounds

        // Top strip
        let stripH = ceil(32 * typography.chromeScale)
        let badgeH = ceil(22 * typography.chromeScale)
        let badgeW = agentBadge.fittingWidth(maxWidth: ceil(165 * typography.chromeScale))
        agentBadge.frame = NSRect(x: cardW - 8 - badgeW, y: floor((stripH - badgeH) / 2), width: badgeW, height: badgeH)

        let folderW = ceil(14 * typography.chromeScale)
        let folderH = ceil(13 * typography.chromeScale)
        folderIconView.frame = NSRect(x: 12, y: floor((stripH - folderH) / 2), width: folderW, height: folderH)
        let cwdX = folderIconView.frame.maxX + 5
        let cwdMaxW = max(30, agentBadge.frame.minX - cwdX - 8)
        let cwdH = max(16, ceil(cwdLabel.attributedStringValue.size().height) + 2)
        cwdLabel.frame = NSRect(x: cwdX, y: floor((stripH - cwdH) / 2), width: cwdMaxW, height: cwdH)

        // Inner elevated card
        let innerInset: CGFloat = 4
        let innerW = max(120, cardW - innerInset * 2)
        let innerH = max(56, outerH - stripH - innerInset)
        innerCardView.frame = NSRect(x: innerInset, y: stripH, width: innerW, height: innerH)

        let footerH = ceil(38 * typography.chromeScale)
        let stripTopH = attachmentStripHeight
        let textTopY: CGFloat
        if !attachments.isEmpty {
            attachmentScrollView.frame = NSRect(x: 0, y: 0, width: innerW, height: stripTopH)
            var itemX: CGFloat = 12
            let spacing: CGFloat = 8
            for itemView in attachmentItemViews {
                let itemSize = itemView.preferredSize()
                itemView.frame = NSRect(
                    x: itemX,
                    y: floor((stripTopH - itemSize.height) / 2),
                    width: itemSize.width,
                    height: itemSize.height
                )
                itemX += itemSize.width + spacing
            }
            let contentW = max(innerW, itemX + 4)
            attachmentContentView.frame = NSRect(x: 0, y: 0, width: contentW, height: stripTopH)
            attachmentDividerView.frame = NSRect(x: 0, y: stripTopH, width: innerW, height: 1)
            textTopY = stripTopH + 2
        } else {
            attachmentScrollView.frame = .zero
            attachmentDividerView.frame = .zero
            textTopY = 2
        }

        let scrollH = max(28, innerH - footerH - textTopY)
        let scrollFrame = NSRect(x: 6, y: textTopY, width: max(60, innerW - 12), height: scrollH)
        scrollView.frame = scrollFrame
        if abs(textView.frame.width - scrollFrame.width) > 0.5 {
            textView.frame = NSRect(x: 0, y: 0, width: scrollFrame.width, height: max(scrollFrame.height, textView.frame.height))
        }

        // Footer bar inside inner card
        let footerY = innerH - footerH
        let pillH = ceil(26 * typography.chromeScale)
        let buttonCenterY = footerY + floor((footerH - pillH) / 2)

        let sendSize = ceil(28 * typography.chromeScale)
        sendButton.layer?.cornerRadius = isBusy ? ceil(9 * typography.chromeScale) : sendSize / 2
        sendButton.frame = NSRect(x: innerW - 10 - sendSize, y: footerY + floor((footerH - sendSize) / 2), width: sendSize, height: sendSize)

        let permW = permissionPill.fittingWidth(maxWidth: ceil(130 * typography.chromeScale))
        permissionPill.frame = NSRect(x: sendButton.frame.minX - 8 - permW, y: buttonCenterY, width: permW, height: pillH)

        let modelX: CGFloat = 8
        let modelMaxW = max(60, permissionPill.frame.minX - modelX - 8)
        let modelW = modelPill.fittingWidth(maxWidth: modelMaxW)
        modelPill.frame = NSRect(x: modelX, y: buttonCenterY, width: modelW, height: pillH)
    }

    private func statusDotColor(for state: AgentThreadState) -> NSColor {
        if !state.pendingApprovals.isEmpty {
            return .systemOrange
        }
        switch state.connectionState {
        case .ready:
            return state.isBusy ? .systemYellow : NSColor(srgbRed: 0.35, green: 0.82, blue: 0.50, alpha: 1.0)
        case .connecting:
            return .systemYellow
        case .failed:
            return .systemRed
        case .idle, .closed:
            return ListPaneStyle.tertiaryTextColor
        }
    }

    private func updateSendButtonAppearance() {
        let canSend = !textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        let sendSize = ceil(28 * typography.chromeScale)
        if isBusy {
            sendButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop")
            sendButton.contentTintColor = NSColor.systemRed
            sendButton.layer?.cornerRadius = ceil(9 * typography.chromeScale)
            sendButton.toolTip = "Stop (Esc)"
            effectiveAppearance.performAsCurrentDrawingAppearance {
                sendButton.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.18).cgColor
                sendButton.layer?.borderWidth = 1
                sendButton.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.35).cgColor
            }
        } else {
            sendButton.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Send")
            sendButton.contentTintColor = .black
            sendButton.layer?.cornerRadius = sendSize / 2
            sendButton.toolTip = "Send (Return)"
            effectiveAppearance.performAsCurrentDrawingAppearance {
                sendButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(canSend ? 0.94 : 0.28).cgColor
                sendButton.layer?.borderWidth = 0
                sendButton.layer?.borderColor = nil
            }
        }
    }

    private func measuredTextHeight(forWidth width: CGFloat) -> CGFloat {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else {
            return 38
        }
        let saved = container.containerSize
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2
        container.containerSize = saved
        return max(38, ceil(used))
    }

    private func handleTextHeightChange() {
        updateSendButtonAppearance()
        needsLayout = true
        onHeightChange?()
    }

    private func submitCurrentText() {
        if isBusy { return }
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
        onReturnFocusToComposer?()
        super.mouseDown(with: event)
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
