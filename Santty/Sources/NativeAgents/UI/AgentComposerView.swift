import AppKit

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
        showsChevron: Bool = true
    ) {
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
        let iconW: CGFloat = leadingIconView.isHidden ? 0 : 18
        let chevronW: CGFloat = chevronView.isHidden ? 0 : 14
        let textW = ceil(labelField.attributedStringValue.size().width)
        return min(maxWidth, max(56, 10 + iconW + textW + 6 + chevronW + 8))
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 10
        if !leadingIconView.isHidden {
            leadingIconView.frame = NSRect(x: x, y: floor((bounds.height - 13) / 2), width: 13, height: 13)
            x += 18
        }
        let chevronW: CGFloat = chevronView.isHidden ? 0 : 14
        let textW = max(10, bounds.width - x - chevronW - 10)
        labelField.frame = NSRect(x: x, y: floor((bounds.height - 17) / 2), width: textW, height: 17)
        if !chevronView.isHidden {
            chevronView.frame = NSRect(x: bounds.width - 19, y: floor((bounds.height - 10) / 2), width: 10, height: 10)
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

    func configure(icon: NSImage?, name: String, dotColor: NSColor, isSwitchable: Bool) {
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
        let chevronW: CGFloat = chevronView.isHidden ? 0 : 12
        return min(maxWidth, max(64, 8 + 14 + 5 + nameW + 4 + chevronW + 7 + 7 + 8))
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let dotW: CGFloat = 7
        statusDot.frame = NSRect(x: bounds.width - 8 - dotW, y: floor((h - dotW) / 2), width: dotW, height: dotW)

        var rightEdge = statusDot.frame.minX - 6
        if !chevronView.isHidden {
            chevronView.frame = NSRect(x: rightEdge - 9, y: floor((h - 10) / 2), width: 9, height: 10)
            rightEdge = chevronView.frame.minX - 4
        }
        iconView.frame = NSRect(x: 8, y: floor((h - 14) / 2), width: 14, height: 14)
        let nameX = iconView.frame.maxX + 5
        nameLabel.frame = NSRect(x: nameX, y: floor((h - 16) / 2), width: max(12, rightEdge - nameX), height: 16)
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

/// Two-tier elevated AppKit Composer matching the reference design:
/// - Top context strip: Folder icon + current directory (read-only) & clickable Agent badge + status dot
///   (idle click or `⌘⇧A` switches Agents while keeping the conversation via portable context handoff).
/// - Inner rounded input card: multiline IME-safe text view + footer bar with `+` (New Session),
///   searchable Model/Reasoning pill, Permission mode selector, and circular Send/Stop button (no voice).
@MainActor
final class AgentComposerView: NSView {
    static let maxCardWidth: CGFloat = 780

    // Outer container & top context strip
    private let outerCardView = FlippedContainerView()
    private let folderIconView = NSImageView()
    private let cwdLabel = NSTextField(labelWithString: "")
    private let agentBadge = AgentComposerAgentBadgeControl()

    // Inner elevated input card
    private let innerCardView = FlippedContainerView()
    private let scrollView = NSScrollView()
    let textView: AgentComposerTextView

    // Footer controls inside inner card
    private let newSessionButton = NSButton(title: "", target: nil, action: nil)
    private let modelPill = AgentComposerPillControl()
    private let permissionPill = AgentComposerPillControl()
    private let sendButton = NSButton(title: "", target: nil, action: nil)

    private var isBusy = false

    var modelPickerAnchorView: NSView { modelPill }
    var agentPickerAnchorView: NSView { agentBadge }
    var permissionPickerAnchorView: NSView { permissionPill }
    var completionAnchorView: NSView { innerCardView }
    var outerCardAnchorView: NSView { outerCardView }

    var onSend: ((String) -> Void)?
    var onStop: (() -> Void)?
    var onNewSession: (() -> Void)?
    var onOpenModelPicker: (() -> Void)?
    var onOpenAgentPicker: (() -> Void)?
    var onOpenPermissionPicker: (() -> Void)?
    var onCyclePermissionMode: (() -> Void)?
    var onHeightChange: (() -> Void)?
    var onFocusRequest: (() -> Void)?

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
        outerCardView.addSubview(innerCardView)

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

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        innerCardView.addSubview(scrollView)

        newSessionButton.isBordered = false
        newSessionButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Session")
        newSessionButton.imageScaling = .scaleProportionallyDown
        newSessionButton.contentTintColor = ListPaneStyle.secondaryTextColor
        newSessionButton.toolTip = "New Session (⌘N)"
        newSessionButton.target = self
        newSessionButton.action = #selector(newSessionTapped)
        innerCardView.addSubview(newSessionButton)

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
        sendButton.wantsLayer = true
        sendButton.layer?.cornerRadius = 14
        sendButton.imageScaling = .scaleProportionallyDown
        sendButton.target = self
        sendButton.action = #selector(sendOrStopTapped)
        innerCardView.addSubview(sendButton)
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

    func update(state: AgentThreadState) {
        let descriptor = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue

        // Top context strip: read-only directory + switchable Agent badge + status dot
        let abbreviated = (state.workingDirectory as NSString).abbreviatingWithTildeInPath
        cwdLabel.stringValue = abbreviated
        cwdLabel.toolTip = state.workingDirectory

        agentBadge.configure(
            icon: descriptor?.brandIcon?.image(size: 14),
            name: providerName,
            dotColor: statusDotColor(for: state),
            isSwitchable: !state.isBusy
        )

        // Placeholder
        textView.placeholderText = "Ask \(providerName) anything, @ to mention, / for actions"

        // Model + Reasoning pill
        let modelTitle = NSMutableAttributedString()
        if let model = state.selectedModelInfo {
            modelTitle.append(NSAttributedString(string: model.displayName, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                .foregroundColor: ListPaneStyle.primaryTextColor,
            ]))
            if let effort = state.selectedReasoningEffort ?? model.defaultReasoningID, !effort.isEmpty {
                let label = NativeAgentReasoningOption.displayLabel(for: effort)
                modelTitle.append(NSAttributedString(string: "  \(label)", attributes: [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                    .foregroundColor: ListPaneStyle.secondaryTextColor,
                ]))
            }
            modelPill.configure(attributedTitle: modelTitle, showsChevron: true)
            modelPill.isHidden = false
        } else if !state.availableModels.isEmpty {
            modelTitle.append(NSAttributedString(string: "Select Model", attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                .foregroundColor: ListPaneStyle.secondaryTextColor,
            ]))
            modelPill.configure(attributedTitle: modelTitle, showsChevron: true)
            modelPill.isHidden = false
        } else {
            let fallbackText: String
            if case .connecting = state.connectionState {
                fallbackText = "Loading models…"
            } else {
                fallbackText = "Default Model"
            }
            modelTitle.append(NSAttributedString(string: fallbackText, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: ListPaneStyle.tertiaryTextColor,
            ]))
            modelPill.configure(attributedTitle: modelTitle, showsChevron: false)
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
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: ListPaneStyle.secondaryTextColor,
        ])
        permissionPill.configure(leadingSymbol: permSymbol, attributedTitle: permTitle, showsChevron: true)

        // Send / Stop button
        isBusy = state.isBusy
        updateSendButtonAppearance()

        needsLayout = true
        onHeightChange?()
    }

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        let col = AgentColumnMetrics.columnFrame(in: width)
        let textWidth = max(80, col.width - 20)
        let textH = measuredTextHeight(forWidth: textWidth)
        let clampedTextH = min(148, max(38, textH))
        let topStripH: CGFloat = 32
        let footerH: CGFloat = 38
        let innerH = clampedTextH + footerH
        return topStripH + innerH + 4 + 18
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            outerCardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.03).cgColor
            outerCardView.layer?.borderWidth = 1
            outerCardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.09).cgColor

            innerCardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.045).cgColor
            innerCardView.layer?.borderWidth = 1
            innerCardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor
        }
        updateSendButtonAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func layout() {
        super.layout()
        let col = AgentColumnMetrics.columnFrame(in: bounds.width)
        let cardW = col.width
        let cardX = col.x

        let outerH = max(108, bounds.height - 16)
        outerCardView.frame = NSRect(x: cardX, y: 4, width: cardW, height: outerH)

        // Top strip (32pt)
        let stripH: CGFloat = 32
        let badgeW = agentBadge.fittingWidth(maxWidth: 165)
        agentBadge.frame = NSRect(x: cardW - 8 - badgeW, y: floor((stripH - 22) / 2), width: badgeW, height: 22)

        folderIconView.frame = NSRect(x: 12, y: floor((stripH - 13) / 2), width: 14, height: 13)
        let cwdX: CGFloat = 31
        let cwdMaxW = max(30, agentBadge.frame.minX - cwdX - 8)
        cwdLabel.frame = NSRect(x: cwdX, y: floor((stripH - 16) / 2), width: cwdMaxW, height: 16)

        // Inner elevated card
        let innerInset: CGFloat = 4
        let innerW = max(120, cardW - innerInset * 2)
        let innerH = max(72, outerH - stripH - innerInset)
        innerCardView.frame = NSRect(x: innerInset, y: stripH, width: innerW, height: innerH)

        let footerH: CGFloat = 38
        let scrollH = max(34, innerH - footerH)
        let scrollFrame = NSRect(x: 6, y: 2, width: max(60, innerW - 12), height: scrollH)
        scrollView.frame = scrollFrame
        if abs(textView.frame.width - scrollFrame.width) > 0.5 {
            textView.frame = NSRect(x: 0, y: 0, width: scrollFrame.width, height: max(scrollFrame.height, textView.frame.height))
        }

        // Footer bar inside inner card
        let footerY = innerH - footerH
        let buttonCenterY = footerY + floor((footerH - 26) / 2)

        newSessionButton.frame = NSRect(x: 8, y: buttonCenterY, width: 24, height: 26)

        let sendSize: CGFloat = 28
        sendButton.frame = NSRect(x: innerW - 10 - sendSize, y: footerY + floor((footerH - sendSize) / 2), width: sendSize, height: sendSize)

        let permW = permissionPill.fittingWidth(maxWidth: 130)
        permissionPill.frame = NSRect(x: sendButton.frame.minX - 8 - permW, y: buttonCenterY, width: permW, height: 26)

        let modelX = newSessionButton.frame.maxX + 4
        let modelMaxW = max(60, permissionPill.frame.minX - modelX - 8)
        let modelW = modelPill.fittingWidth(maxWidth: modelMaxW)
        modelPill.frame = NSRect(x: modelX, y: buttonCenterY, width: modelW, height: 26)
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
        let hasText = !textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isBusy {
            sendButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop")
            sendButton.contentTintColor = NSColor.systemRed
            sendButton.layer?.cornerRadius = 9
            sendButton.toolTip = "Stop (Esc)"
            effectiveAppearance.performAsCurrentDrawingAppearance {
                sendButton.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.18).cgColor
                sendButton.layer?.borderWidth = 1
                sendButton.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.35).cgColor
            }
        } else {
            sendButton.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Send")
            sendButton.contentTintColor = .black
            sendButton.layer?.cornerRadius = 14
            sendButton.toolTip = "Send (Return)"
            effectiveAppearance.performAsCurrentDrawingAppearance {
                sendButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(hasText ? 0.94 : 0.28).cgColor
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
        guard !trimmed.isEmpty else { return }
        textView.string = ""
        handleTextHeightChange()
        onSend?(trimmed)
    }

    @objc private func sendOrStopTapped() {
        onFocusRequest?()
        if isBusy {
            onStop?()
        } else {
            submitCurrentText()
        }
    }

    @objc private func newSessionTapped() {
        onFocusRequest?()
        onNewSession?()
    }
}
