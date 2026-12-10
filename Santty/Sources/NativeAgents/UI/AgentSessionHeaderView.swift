import AppKit

/// Full-width pinned top header bar for `AgentSessionHostView`:
/// shows current directory (`folder` icon + abbreviated path) until a conversation title
/// is available, then replaces the directory with the conversation title.
@MainActor
final class AgentSessionHeaderView: NSView {
    private let glassView = NSVisualEffectView()
    private let tintView = NSView()
    private let bottomDividerView = NSView()
    private let folderIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    private var isFloatingPane = false
    private(set) var typography: AgentPaneTypography = .default
    private(set) var isShowingConversationTitle = false
    private weak var lastState: AgentThreadState?

    var displayedLeadingText: String { titleLabel.stringValue }
    var isFolderIconVisible: Bool { !folderIconView.isHidden }
    var preferredHeight: CGFloat { ceil(34 * typography.chromeScale) }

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
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        if let state = lastState {
            update(state: state)
        } else {
            titleLabel.font = typography.bodyFont(ofSize: typography.composerCwdFontSize, weight: .medium)
            needsLayout = true
        }
    }

    func update(state: AgentThreadState) {
        lastState = state
        let abbreviatedDirectory = (state.workingDirectory as NSString).abbreviatingWithTildeInPath

        if let conversationTitle = state.conversationTitle {
            isShowingConversationTitle = true
            folderIconView.isHidden = true
            titleLabel.font = typography.bodyFont(ofSize: typography.composerCwdFontSize, weight: .medium)
            titleLabel.textColor = ListPaneStyle.primaryTextColor
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.stringValue = conversationTitle
            titleLabel.toolTip = "\(conversationTitle)\n\(abbreviatedDirectory)"
        } else {
            isShowingConversationTitle = false
            folderIconView.isHidden = false
            titleLabel.font = typography.bodyFont(ofSize: typography.composerCwdFontSize, weight: .medium)
            titleLabel.textColor = ListPaneStyle.secondaryTextColor
            titleLabel.lineBreakMode = .byTruncatingHead
            titleLabel.stringValue = abbreviatedDirectory
            titleLabel.toolTip = state.workingDirectory
        }

        needsLayout = true
    }

    func updateAppearance(isFloating: Bool? = nil) {
        if let isFloating {
            isFloatingPane = isFloating
        }
        glassView.blendingMode = .withinWindow
        glassView.material = .hudWindow
        glassView.state = .active
        let tintAlpha: CGFloat = 0.42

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

        let titleMaxW = max(0, bounds.width - leadingX - 14)
        let titleH = max(16, ceil(titleLabel.attributedStringValue.size().height) + 2)
        titleLabel.isHidden = titleMaxW < 12
        titleLabel.frame = NSRect(
            x: leadingX,
            y: floor((h - titleH) / 2),
            width: titleMaxW,
            height: titleH
        )
    }
}
