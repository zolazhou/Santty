import AppKit

/// Interactive Agent badge in the top-right of the Agent pane header: shows provider icon,
/// name, subtle switch chevron (when idle), and connection status dot. Clicking opens the Agent switcher.
@MainActor
final class AgentProviderBadgeControl: NSControl {
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private let statusDot = NSView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var chromeScale: CGFloat = 1
    private var currentDotColor: NSColor = ListPaneStyle.tertiaryTextColor
    var isSwitchable = true { didSet { updateAppearance() } }
    var isActivePopover = false { didSet { updateAppearance() } }
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8

        iconView.unregisterDraggedTypes()
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        nameLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        nameLabel.textColor = ListPaneStyle.secondaryTextColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        addSubview(nameLabel)

        chevronView.unregisterDraggedTypes()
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
        currentDotColor = dotColor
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
            statusDot.layer?.backgroundColor = currentDotColor.cgColor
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

/// Full-width pinned top header bar for `AgentSessionHostView`:
/// - Left: shows current directory (`folder` icon + abbreviated path) until a conversation title
///   is available, then replaces the directory with the conversation title.
/// - Right: interactive Agent switcher badge with provider icon, name, chevron, and status dot.
@MainActor
final class AgentSessionHeaderView: NSView {
    private let glassView = NSVisualEffectView()
    private let tintView = NSView()
    private let bottomDividerView = NSView()
    private let folderIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let agentBadge = AgentProviderBadgeControl()

    private var isFloatingPane = false
    private(set) var typography: AgentPaneTypography = .default
    private(set) var isShowingConversationTitle = false
    private weak var lastState: AgentThreadState?

    var agentPickerAnchorView: NSView { agentBadge }
    var displayedLeadingText: String { titleLabel.stringValue }
    var isFolderIconVisible: Bool { !folderIconView.isHidden }
    var preferredHeight: CGFloat { ceil(34 * typography.chromeScale) }

    var onOpenAgentPicker: (() -> Void)?
    var onFocusRequest: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        configureSubviews()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureSubviews() {
        glassView.blendingMode = .withinWindow
        glassView.material = .hudWindow
        glassView.state = .active
        addSubview(glassView)

        tintView.wantsLayer = true
        addSubview(tintView)

        bottomDividerView.wantsLayer = true
        addSubview(bottomDividerView)

        folderIconView.unregisterDraggedTypes()
        folderIconView.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Directory")
        folderIconView.imageScaling = .scaleProportionallyDown
        folderIconView.contentTintColor = ListPaneStyle.secondaryTextColor
        addSubview(folderIconView)

        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = ListPaneStyle.secondaryTextColor
        titleLabel.lineBreakMode = .byTruncatingHead
        titleLabel.maximumNumberOfLines = 1
        addSubview(titleLabel)

        agentBadge.onPress = { [weak self] in
            self?.onFocusRequest?()
            self?.onOpenAgentPicker?()
        }
        addSubview(agentBadge)
    }

    func setAgentPopoverOpen(_ isOpen: Bool) {
        agentBadge.isActivePopover = isOpen
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        if let state = lastState {
            update(state: state)
        } else {
            titleLabel.font = NSFont.systemFont(ofSize: typography.composerCwdFontSize, weight: .medium)
            needsLayout = true
        }
    }

    func update(state: AgentThreadState) {
        lastState = state
        let descriptor = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue
        let abbreviatedDirectory = (state.workingDirectory as NSString).abbreviatingWithTildeInPath

        if let conversationTitle = state.conversationTitle {
            isShowingConversationTitle = true
            folderIconView.isHidden = true
            titleLabel.font = NSFont.systemFont(ofSize: typography.composerCwdFontSize, weight: .medium)
            titleLabel.textColor = ListPaneStyle.primaryTextColor
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.stringValue = conversationTitle
            titleLabel.toolTip = "\(conversationTitle)\n\(abbreviatedDirectory)"
        } else {
            isShowingConversationTitle = false
            folderIconView.isHidden = false
            titleLabel.font = NSFont.systemFont(ofSize: typography.composerCwdFontSize, weight: .medium)
            titleLabel.textColor = ListPaneStyle.secondaryTextColor
            titleLabel.lineBreakMode = .byTruncatingHead
            titleLabel.stringValue = abbreviatedDirectory
            titleLabel.toolTip = state.workingDirectory
        }

        agentBadge.configure(
            icon: descriptor?.brandIcon?.image(size: ceil(14 * typography.chromeScale)),
            name: providerName,
            dotColor: statusDotColor(for: state),
            isSwitchable: !state.isBusy,
            typography: typography
        )
        needsLayout = true
    }

    func updateAppearance(isFloating: Bool? = nil) {
        if let isFloating {
            isFloatingPane = isFloating
        }
        glassView.blendingMode = .withinWindow
        glassView.material = isFloatingPane ? .popover : .hudWindow
        glassView.state = .active
        let tintAlpha: CGFloat = isFloatingPane ? 0.22 : 0.42

        effectiveAppearance.performAsCurrentDrawingAppearance {
            tintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(tintAlpha).cgColor
            bottomDividerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        onFocusRequest?()
        onReturnFocusToComposer?()
    }

    override func layout() {
        super.layout()
        glassView.frame = bounds
        tintView.frame = bounds
        bottomDividerView.frame = NSRect(x: 0, y: max(0, bounds.height - 1), width: bounds.width, height: 1)

        let h = bounds.height
        let leadingX: CGFloat
        if folderIconView.isHidden {
            folderIconView.frame = .zero
            leadingX = 14
        } else {
            let folderW = ceil(14 * typography.chromeScale)
            let folderH = ceil(13 * typography.chromeScale)
            folderIconView.frame = NSRect(x: 14, y: floor((h - folderH) / 2), width: folderW, height: folderH)
            leadingX = folderIconView.frame.maxX + 6
        }

        let badgeH = ceil(22 * typography.chromeScale)
        let preferredMaxBadgeW = ceil(180 * typography.chromeScale)
        let maxBadgeForBounds = max(64, bounds.width - leadingX - 24)
        let badgeMaxW = min(preferredMaxBadgeW, min(maxBadgeForBounds, max(64, bounds.width - 20)))
        let badgeW = min(agentBadge.fittingWidth(maxWidth: badgeMaxW), max(0, bounds.width - 20))
        agentBadge.frame = NSRect(
            x: max(10, bounds.width - 10 - badgeW),
            y: floor((h - badgeH) / 2),
            width: badgeW,
            height: badgeH
        )

        let titleMaxW = max(0, agentBadge.frame.minX - leadingX - 10)
        let titleH = max(16, ceil(titleLabel.attributedStringValue.size().height) + 2)
        titleLabel.isHidden = titleMaxW < 12
        titleLabel.frame = NSRect(
            x: leadingX,
            y: floor((h - titleH) / 2),
            width: titleMaxW,
            height: titleH
        )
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
}
