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
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    var onRetry: (() -> Void)?
    private let gitActionButton = NSButton(title: "", target: nil, action: nil)

    private var isFloatingPane = false
    private(set) var typography: AgentPaneTypography = .default
    private(set) var isShowingConversationTitle = false
    private(set) var gitStatus: GitWorkingTreeStatus?
    private weak var lastState: AgentThreadState?

    var displayedLeadingText: String { titleLabel.stringValue }
    var isFolderIconVisible: Bool { !folderIconView.isHidden }
    var isGitActionButtonVisible: Bool { !gitActionButton.isHidden }
    var displayedGitButtonTitle: String { gitActionButton.title }
    var gitActionAnchorView: NSView { gitActionButton }
    var preferredHeight: CGFloat { ceil(34 * typography.chromeScale) }

    var onFocusRequest: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?
    var onGitActionTapped: ((NSView) -> Void)?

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
        folderIconView.contentTintColor = SanttyColors.textSecondary
        addSubview(folderIconView)

        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = SanttyColors.textSecondary
        titleLabel.lineBreakMode = .byTruncatingHead
        titleLabel.maximumNumberOfLines = 1
        addSubview(titleLabel)

        retryButton.isHidden = true
        retryButton.controlSize = .small
        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        addSubview(retryButton)

        gitActionButton.isBordered = false
        gitActionButton.refusesFirstResponder = true
        gitActionButton.wantsLayer = true
        gitActionButton.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Git actions")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        gitActionButton.imagePosition = .imageLeading
        gitActionButton.imageHugsTitle = true
        gitActionButton.contentTintColor = SanttyColors.textPrimary
        gitActionButton.target = self
        gitActionButton.action = #selector(gitActionButtonClicked)
        gitActionButton.isHidden = true
        addSubview(gitActionButton)
    }

    @objc private func gitActionButtonClicked() {
        onFocusRequest?()
        onGitActionTapped?(gitActionButton)
    }

    func updateGitStatus(_ status: GitWorkingTreeStatus?) {
        gitStatus = status
        guard let status, status.isGitRepository else {
            gitActionButton.isHidden = true
            needsLayout = true
            return
        }

        let branchText = status.branch ?? (status.isDetachedHead ? "detached" : "git")
        let truncatedBranch = branchText.count > 22 ? String(branchText.prefix(21)) + "…" : branchText
        var suffixParts: [String] = []
        if !status.files.isEmpty {
            suffixParts.append("· \(status.files.count)")
        }
        if status.aheadCount > 0 {
            suffixParts.append("↑\(status.aheadCount)")
        }
        let title = suffixParts.isEmpty ? truncatedBranch : "\(truncatedBranch) \(suffixParts.joined(separator: " "))"
        let font = typography.bodyFont(ofSize: max(10.5, typography.composerCwdFontSize - 0.5), weight: .medium)
        let color = status.hasMergeConflicts ? NSColor.systemOrange : SanttyColors.textPrimary
        gitActionButton.title = title
        gitActionButton.attributedTitle = NSAttributedString(
            string: " \(title)",
            attributes: [.font: font, .foregroundColor: color]
        )
        gitActionButton.contentTintColor = color
        gitActionButton.toolTip = status.hasMergeConflicts
            ? "Git (\(branchText)) — Unresolved merge conflicts"
            : "Git Commit, Push & PR (\(branchText))"
        gitActionButton.isHidden = false
        updateAppearance()
        needsLayout = true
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

    @objc private func retryTapped() { onRetry?() }

    func update(state: AgentThreadState, notice: String? = nil) {
        lastState = state
        let abbreviatedDirectory = (state.workingDirectory as NSString).abbreviatingWithTildeInPath

        var message = notice
        retryButton.isHidden = true
        if state.providerID == .hermes, case let .failed(reason) = state.connectionState {
            message = reason
            retryButton.isHidden = false
        }
        if let conversationTitle = message ?? state.conversationTitle {
            isShowingConversationTitle = true
            folderIconView.isHidden = true
            titleLabel.font = typography.bodyFont(ofSize: typography.composerCwdFontSize, weight: .medium)
            titleLabel.textColor = SanttyColors.textPrimary
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.stringValue = conversationTitle
            titleLabel.toolTip = "\(conversationTitle)\n\(abbreviatedDirectory)"
        } else {
            isShowingConversationTitle = false
            folderIconView.isHidden = false
            titleLabel.font = typography.bodyFont(ofSize: typography.composerCwdFontSize, weight: .medium)
            titleLabel.textColor = SanttyColors.textSecondary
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
        gitActionButton.updateGlassBezel()

        effectiveAppearance.performAsCurrentDrawingAppearance {
            tintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(tintAlpha).cgColor
            bottomDividerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            let hasDirty = (gitStatus?.files.isEmpty == false)
            gitActionButton.layer?.backgroundColor = gitActionButton.isBordered
                ? nil : NSColor.white.withAlphaComponent(hasDirty ? 0.11 : 0.06).cgColor
            gitActionButton.layer?.borderWidth = gitActionButton.isBordered ? 0 : 0.5
            gitActionButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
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

        let trailingRightPad: CGFloat = 12
        var trailingLimitX = bounds.width - trailingRightPad
        if !gitActionButton.isHidden {
            let btnH = min(max(20, ceil(22 * typography.chromeScale)), max(20, h - 8))
            gitActionButton.layer?.cornerRadius = btnH / 2
            let textW = ceil(gitActionButton.attributedTitle.size().width)
            let btnW = min(210, max(54, textW + 28))
            let btnX = max(leadingX + 12, bounds.width - trailingRightPad - btnW)
            gitActionButton.frame = NSRect(
                x: btnX,
                y: floor((h - btnH) / 2),
                width: min(btnW, max(0, bounds.width - trailingRightPad - btnX)),
                height: btnH
            )
            trailingLimitX = gitActionButton.frame.minX - 10
        } else {
            gitActionButton.frame = .zero
        }

        if !retryButton.isHidden {
            retryButton.frame = NSRect(x: trailingLimitX - 64, y: (h - 24) / 2, width: 64, height: 24)
            trailingLimitX -= 70
        }
        let titleMaxW = max(0, trailingLimitX - leadingX)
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
