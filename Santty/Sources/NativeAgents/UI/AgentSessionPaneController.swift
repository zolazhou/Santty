import AppKit

/// Host container matching Santty's pane chrome (`ListPaneHostView` / `TerminalPaneHostView`):
/// vibrancy, corner radius, focus border, `PaneNameBadgeView`, and global dark appearance inheritance.
@MainActor
final class AgentSessionHostView: NSView, NSMenuItemValidation {
    var onOpenWebLink: ((URL) -> Bool)?
    private let vibrancyView = PaneStyle.makeVibrancyView()
    let nameBadge = PaneNameBadgeView()
    let headerView = AgentSessionHeaderView()
    let timelineView = AgentTimelineTableView()
    let composerView = AgentComposerView()
    weak var markdownPreviewTextView: MarkdownPreviewTextView?
    var approvalPanelView: AgentApprovalPanelView { composerView.approvalPanelView }
    var questionPanelView: AgentQuestionPanelView { composerView.questionPanelView }
    var completionPanelView: AgentComposerCompletionPanelView { composerView.completionPanelView }

    private struct ChromeHeights: Equatable {
        let header: CGFloat
        let dockedComposer: CGFloat
        let composer: CGFloat
    }

    private(set) var typography: AgentPaneTypography = .default
    private var lastChromeHeights: ChromeHeights?
    var onFocus: (() -> Void)?
    var onFocusComposerFallback: (() -> Void)?
    var onTypographyChange: ((AgentPaneTypography) -> Void)?
    var isFocused = false
    var isFloating = false

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var canPerformZoom: Bool {
        guard !isHiddenOrHasHiddenAncestor, let window, window.attachedSheet == nil else {
            return false
        }
        guard let firstResponder = window.firstResponder else { return false }
        if firstResponder === self { return true }
        if let view = firstResponder as? NSView {
            return view.isDescendant(of: self)
        }
        return false
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(vibrancyView)
        addSubview(timelineView)
        addSubview(headerView)
        addSubview(composerView)
        addSubview(nameBadge)
        composerView.textView.onPerformFontKeyEquivalent = { [weak self] event in
            self?.performFontKeyEquivalent(event) ?? false
        }
        composerView.onOverlayTransition = { [weak self] request in
            self?.performComposerOverlayTransition(request)
        }
        registerForDraggedTypes(AgentComposerFileDrop.draggedTypes)
        updateAppearance()
    }

    convenience init() { self.init(frame: .zero) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc func increaseFontSize(_ sender: Any?) { _ = zoom(by: 1) }
    @objc func decreaseFontSize(_ sender: Any?) { _ = zoom(by: -1) }
    @objc func resetFontSize(_ sender: Any?) { _ = zoom(by: nil) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(increaseFontSize(_:)),
             #selector(decreaseFontSize(_:)),
             #selector(resetFontSize(_:)):
            return canPerformZoom
        default:
            return false
        }
    }

    @discardableResult
    func zoom(by delta: CGFloat?) -> Bool {
        guard canPerformZoom else { return false }
        applyTypography(typography.zoomed(by: delta))
        return true
    }

    func applyTypography(_ next: AgentPaneTypography, notify: Bool = true) {
        guard typography != next else { return }
        typography = next
        headerView.applyTypography(next)
        timelineView.applyTypography(next)
        composerView.applyTypography(next)
        markdownPreviewTextView?.applyTypography(next)
        needsLayout = true
        layoutSubtreeIfNeeded()
        if notify {
            onTypographyChange?(next)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if performFontKeyEquivalent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    func performFontKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.window == nil || event.window === window else {
            return false
        }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])
        guard modifiers == .command || modifiers == [.command, .shift] else { return false }
        let delta: CGFloat?
        switch event.charactersIgnoringModifiers {
        case "=", "+":
            delta = 1
        case "-" where modifiers == .command:
            delta = -1
        case "0" where modifiers == .command:
            delta = nil
        default:
            return false
        }
        return zoom(by: delta)
    }

    override func mouseDown(with event: NSEvent) {
        onFocus?()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard AgentComposerFileDrop.canReadFileURLs(from: sender.draggingPasteboard) else {
            composerView.setPaneFileDragActive(false)
            return []
        }
        composerView.setPaneFileDragActive(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        composerView.setPaneFileDragActive(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        composerView.setPaneFileDragActive(false)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        AgentComposerFileDrop.canReadFileURLs(from: sender.draggingPasteboard)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        composerView.setPaneFileDragActive(false)
        let urls = AgentComposerFileDrop.extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        return composerView.handlePaneDroppedFileURLs(urls)
    }

    override func keyDown(with event: NSEvent) {
        if composerView.isShowingEmbeddedApproval, approvalPanelView.handleKeyEvent(event) {
            return
        }
        if composerView.isShowingEmbeddedQuestion, questionPanelView.handleKeyEvent(event) {
            return
        }
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])
        if mods.isEmpty, event.charactersIgnoringModifiers == "i" {
            onFocusComposerFallback?()
            return
        }
        super.keyDown(with: event)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview != nil {
            relayoutForContainerChange()
        }
    }

    func relayoutForContainerChange() {
        headerView.needsLayout = true
        composerView.needsLayout = true
        timelineView.needsLayout = true
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func computedChromeHeights(in contentBounds: NSRect) -> ChromeHeights {
        let headerH = headerView.preferredHeight
        let minComposerH = min(84, ceil(84 * typography.chromeScale))
        let restingComposerH = min(
            max(minComposerH, composerView.restingPreferredHeight(forWidth: contentBounds.width)),
            max(minComposerH, floor(contentBounds.height * 0.50))
        )
        let maxAvailableForComposer = max(restingComposerH, contentBounds.height - headerH - 8)
        let maxApprovalH = max(120, floor((contentBounds.height - headerH - restingComposerH) * 0.62))
        let dockedComposerH = min(
            composerView.dockedPreferredHeight(forWidth: contentBounds.width, maxApprovalHeight: maxApprovalH),
            maxAvailableForComposer
        )
        let composerH: CGFloat
        if composerView.isCommandPaletteVisible {
            let maxPaletteH = max(0, maxAvailableForComposer - restingComposerH - AgentComposerView.overlaySpacing)
            composerH = min(
                composerView.preferredHeight(forWidth: contentBounds.width, maxPaletteHeight: maxPaletteH),
                maxAvailableForComposer
            )
        } else if composerView.isShowingEmbeddedCompletion {
            let maxCompletionH = max(0, maxAvailableForComposer - restingComposerH - AgentComposerView.overlaySpacing)
            composerH = min(
                composerView.preferredHeight(forWidth: contentBounds.width, maxCompletionHeight: maxCompletionH),
                maxAvailableForComposer
            )
        } else {
            composerH = dockedComposerH
        }
        return ChromeHeights(header: headerH, dockedComposer: dockedComposerH, composer: composerH)
    }

    private func performComposerOverlayTransition(_ request: AgentComposerView.OverlayTransitionRequest) {
        let contentBounds = bounds.insetBy(dx: SanttyMetrics.nativeContentInset, dy: SanttyMetrics.nativeContentInset)
        guard contentBounds.width > 0, contentBounds.height > 0 else {
            request.complete()
            composerView.updateAppearance()
            needsLayout = true
            return
        }

        let chrome = computedChromeHeights(in: contentBounds)
        lastChromeHeights = chrome
        let targetComposerFrame = NSRect(
            x: contentBounds.minX,
            y: contentBounds.maxY - chrome.composer,
            width: contentBounds.width,
            height: chrome.composer
        )

        let shouldAnimate = request.animated
            && window != nil
            && window?.isVisible == true
            && !isHiddenOrHasHiddenAncestor
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            composerView.frame = targetComposerFrame
            CATransaction.commit()
        }

        let complete = request.complete
        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = request.duration
                context.timingFunction = request.timingFunction
                request.applyTransition(targetComposerFrame, true)
            } completionHandler: {
                MainActor.assumeIsolated {
                    complete()
                }
            }
        } else {
            request.applyTransition(targetComposerFrame, false)
            complete()
        }

        timelineView.setContentInsets(top: chrome.header, bottom: chrome.dockedComposer, deferScrollToLayout: true)
    }

    func setNeedsLayoutIfChromeChanged() {
        let contentBounds = bounds.insetBy(dx: SanttyMetrics.nativeContentInset, dy: SanttyMetrics.nativeContentInset)
        let next = computedChromeHeights(in: contentBounds)
        if lastChromeHeights != next {
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        vibrancyView.frame = bounds
        let contentBounds = bounds.insetBy(dx: SanttyMetrics.nativeContentInset, dy: SanttyMetrics.nativeContentInset)
        let chrome = computedChromeHeights(in: contentBounds)
        lastChromeHeights = chrome

        // Full-width pinned top header bar (Directory -> Conversation Title + Agent badge)
        headerView.frame = NSRect(
            x: contentBounds.minX,
            y: contentBounds.minY,
            width: contentBounds.width,
            height: chrome.header
        )

        // Extend the timeline across the full pane height so scrolled content passes behind
        // both the frosted top header bar and bottom Composer overlay (including any embedded
        // permission approval, file picker, or command palette inside Composer's outer shell);
        // reserve clearance via contentInsets.
        timelineView.frame = contentBounds
        composerView.frame = NSRect(
            x: contentBounds.minX,
            y: contentBounds.maxY - chrome.composer,
            width: contentBounds.width,
            height: chrome.composer
        )
        timelineView.setContentInsets(top: chrome.header, bottom: chrome.dockedComposer, deferScrollToLayout: true)
        nameBadge.layout(in: self)
    }

    func updateAppearance() {
        nameBadge.isFocused = isFocused
        PaneStyle.apply(to: self, vibrancyView: vibrancyView, isFocused: isFocused, isFloating: isFloating)
        headerView.updateAppearance(isFloating: isFloating)
        timelineView.updateAppearance(isFloating: isFloating)
        composerView.updateAppearance(isFloating: isFloating)
    }
}

/// Production pure-AppKit Workspace Pane for interacting with a native coding agent
/// (Antigravity ACP, Codex app-server, Pi RPC, or registry/custom ACP adapters).
/// Supports local session history (`/sessions`) and unified Agent/Model switching (`⌘/` / `/model`)
/// with automatic portable context handoff.
@MainActor
final class AgentSessionPaneController: ScrollablePane {
    let id: PaneID
    let remote: HerdrRemote?
    var isRemote: Bool { remote != nil }
    let state: AgentThreadState
    private let imageStore: AgentImageAttachmentStore
    private(set) var sessionService: any AgentSessionService
    private var resolveRemoteService: (@MainActor () async -> any AgentSessionService)?
    private var remoteServiceTask: Task<Void, Never>?
    private let settingsStore: NativeAgentSettingsStore
    private let container = AgentSessionHostView()
    private let fontSettingsDefaults: UserDefaults
    private var paneZoomScale: CGFloat = 1
    nonisolated(unsafe) private var fontSettingsObserver: NSObjectProtocol?
    private var fetchedRemoteAttachmentPaths: [String: String] = [:]
    private var pendingRemoteAttachmentFetches: Set<String> = []
    private var remoteProviderAvailability: [AgentProviderAvailability]?

    private var subscription: AgentSessionSubscription?
    private var subscribedThreadID: UUID?
    private var requestedSessionThreadID: UUID?
    private var currentEpoch: UInt64?
    private var lastSeenSeq: UInt64?
    private var eventTask: Task<Void, Never>?
    private var resyncTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var connectTaskID: UUID?
    private var promptTask: Task<Void, Never>?
    private var pendingOptimisticTurn: AgentTurn?
    private var persistTask: Task<Void, Never>?
    private var modelPickerPopover: AgentModelPickerPopoverController?
    private var modelProbeTasks: [NativeAgentProviderID: Task<Void, Never>] = [:]
    private var subscriptionPanel: AgentFloatingPanelController?
    private var subscriptionView: AgentSubscriptionUsageView?
    private var lastSubscriptionDismissTime: CFAbsoluteTime = 0
    private var contextUsagePopover: AgentContextUsagePopoverController?
    private var lastContextUsageToggleDismissTime: CFAbsoluteTime = 0
    private var permissionPickerPopover: AgentPermissionPickerPopoverController?
    private var diffReviewController: AgentTurnDiffReviewController?
    private var gitCommitPopover: GitCommitPopoverController?
    private var cachedGitStatus: GitWorkingTreeStatus?
    private var gitStatusRefreshTask: Task<Void, Never>?
    private var remoteFilePreviewController: AgentRemoteFilePreviewController?
    private var markdownPreview: MarkdownPreviewPanel?
    private var remoteFileOpenTask: Task<Void, Never>?
    private let fileIndex = WorkspaceFileIndex()
    private var paletteTrigger: AgentComposerTrigger?
    private var lastCommandPaletteButtonDismissTime: CFAbsoluteTime = 0
    private var completionSearchTask: Task<Void, Never>?
    private var pendingResumeSessionID: String?
    private var modelChange = HermesModelChange()
    private var blocksActions: Bool { modelChange.blocksActions(in: state.core) }
    private var pendingModelID: String?
    private var pendingReasoningEffort: String?
    private var needsInitialThreadLoad: Bool
    private var restoredServiceThreadID: UUID?
    private var startedOnce = false
    private var isClosed = false
    private var isSubmittingCLIPrompt = false
    private var isFocusingComposer = false
    private var lastPublishedAgentStatus: NativeAgentSessionUpdate?

    /// Returns true if another open pane in Santty is currently attached to the same `threadID`.
    var isSessionSharedWithOtherPane: (() -> Bool)?

    private(set) lazy var closeHandle: PaneCloseHandle = makeCloseHandle()

    private func makeCloseHandle() -> PaneCloseHandle {
        PaneCloseHandle(
            id: id,
            policy: .awaitedOwner,
            hasResources: { [weak self] in
                guard let self else { return false }
                return self.subscription != nil
                    || self.connectTask != nil
                    || self.requestedSessionThreadID == self.state.threadID
                    || self.promptTask != nil
                    || self.isSubmittingCLIPrompt
                    || !self.state.turns.isEmpty
                    || self.state.isBusy
            },
            operation: { [weak self] intent in
                guard let self else { return }
                self.exitScrollMode()
                self.isClosed = true
                self.markdownPreview?.close()
                self.remoteServiceTask?.cancel()
                self.closeAllPopovers()
                self.completionSearchTask?.cancel()
                await self.invalidateFileIndex()
                self.persistTask?.cancel()
                await self.persistCurrentThreadNow()

                let targetThreadID = self.subscribedThreadID ?? self.state.threadID
                let wasBusy = self.hasActiveTurn
                let canCancel = self.state.isBusy && !self.blocksActions
                let sharedWithOtherPane = self.isSessionSharedWithOtherPane?() == true

                if intent == .detach, let pendingPrompt = self.promptTask {
                    // Let an already-submitted turn.send RPC finish reaching santtyd before detaching.
                    await pendingPrompt.value
                }

                await self.cancelUITasksAndUnsubscribe()

                switch intent {
                case .detach:
                    // Window close, app quit, or "Keep Running in Background":
                    // leave the backend session running uninterrupted inside santtyd.
                    break
                case .terminate:
                    if canCancel {
                        try? await self.sessionService.cancelTurn(threadID: targetThreadID)
                    }
                    if wasBusy || !sharedWithOtherPane {
                        try await self.sessionService.stopSession(threadID: targetThreadID)
                    }
                }
            }
        )
    }

    var hostView: NSView { container }
    var focusTargetView: NSView {
        isScrollModeActive ? container.timelineView : container.composerView.textView
    }
    var isScrollModeActive: Bool { container.timelineView.scrollMode != nil }
    var canEnterScrollMode: Bool {
        !isClosed && !isScrollModeActive && !hasPresentedFloatingPicker
            && !container.composerView.textView.hasMarkedText()
            && container.window?.attachedSheet == nil
    }

    func scrollByLines(_ lines: Int) {
        container.timelineView.scrollTimeline(by: CGFloat(lines) * fontSize * 1.5)
    }

    func enterScrollMode() {
        guard canEnterScrollMode else { return }
        dismissCompletion()
        container.layoutSubtreeIfNeeded()
        container.timelineView.enterScrollMode()
    }

    func exitScrollMode() {
        container.timelineView.exitScrollMode()
    }

    func handleScrollModeKeyEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let mode = container.timelineView.scrollMode,
              let window = container.window, window.firstResponder === container.timelineView,
              event.window == nil || event.window === window, window.attachedSheet == nil,
              !hasPresentedFloatingPicker, !container.isHiddenOrHasHiddenAncestor else { return false }
        return mode.handle(event)
    }

    var fontSize: CGFloat { container.typography.baseFontSize }
    var zoomScale: CGFloat { paneZoomScale }
    var persistedZoomScale: CGFloat? {
        abs(paneZoomScale - 1) < 0.0001 ? nil : paneZoomScale
    }
    var providerID: NativeAgentProviderID { state.providerID }
    var hasActiveTurn: Bool {
        state.isBusy || state.core.hasPendingInteraction || blocksActions
    }
    var isLive: Bool {
        if case .ready = state.connectionState { return true }
        return subscription != nil
    }
    var displayTitle: String {
        let name = settingsStore.descriptor(for: state.providerID)?.displayName ?? state.providerID.rawValue
        let folder = (state.workingDirectory as NSString).lastPathComponent
        let base = folder.isEmpty || folder == "~" ? name : "\(name) · \(folder)"
        if let remote {
            return "\(base) (\(remote.name))"
        }
        return base
    }
    var name: String? {
        didSet {
            container.nameBadge.name = name
            publishAgentStatusIfNeeded()
        }
    }
    var workingDirectory: String { state.workingDirectory }
    var agentSessionTitle: String {
        if let customName = name?.trimmingCharacters(in: .whitespacesAndNewlines), !customName.isEmpty {
            return customName
        }
        return state.conversationTitle ?? displayTitle
    }
    var agentStatusUpdate: NativeAgentSessionUpdate {
        let descriptor = settingsStore.descriptor(for: state.providerID)
        let agent = AgentKind(rawValue: state.providerID.rawValue, displayName: descriptor?.displayName)
        let (displayState, statusMessage) = resolvedAgentStatus()
        return NativeAgentSessionUpdate(
            paneID: id,
            agent: agent,
            title: agentSessionTitle,
            workingDirectory: state.workingDirectory,
            state: displayState,
            message: statusMessage,
            updatedAt: state.updatedAt
        )
    }
    var lastAssistantSummary: String? {
        guard let lastTurn = state.turns.last else { return nil }
        for item in lastTurn.items.reversed() {
            if case let .assistantText(_, text, false) = item {
                let singleLine = text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                if !singleLine.isEmpty {
                    return singleLine.count > 140 ? String(singleLine.prefix(137)) + "…" : singleLine
                }
            }
        }
        return nil
    }

    var onFocusRequest: ((PaneID) -> Void)?
    var onTitleChange: ((PaneID) -> Void)?
    var onStatePersistChange: ((PaneID) -> Void)?
    var onProviderUsed: ((NativeAgentProviderID) -> Void)?
    var onAgentStatusChange: ((PaneID, NativeAgentSessionUpdate) -> Void)?
    var onNotableTransition: ((PaneID, AgentNotableTransition) -> Void)?
    var onOpenFileLink: ((PaneID, WorkspaceFileLink) -> Void)?
    var onOpenRemoteHTML: ((PaneID, AgentWorkspaceFileContent) -> Bool)?
    var onResolveRemoteNeovimHints: ((PaneID, String) -> [(paneID: PaneID, pid: Int32)])?
    var onFocusRemotePane: ((PaneID) -> Void)?
    var canOpenFork: (() -> Bool)?
    var onOpenRelatedThread: ((AgentThreadSummary) -> Void)?
    private var originID: UUID?
    private var originSummary: AgentThreadSummary?
    var makeSessionsPalettePage: ((PaneID) -> CommandPalettePage)?

    var hasPresentedFloatingPicker: Bool {
        modelPickerPopover?.isShown == true
            || contextUsagePopover?.isShown == true
            || subscriptionPanel?.isShown == true
            || permissionPickerPopover?.isShown == true
            || diffReviewController?.isShown == true
            || gitCommitPopover?.isShown == true
            || container.composerView.isCommandPaletteVisible
    }

    var activeDiffReviewController: AgentTurnDiffReviewController? {
        diffReviewController
    }

    var isShowingPendingApproval: Bool {
        container.composerView.isShowingEmbeddedApproval
    }

    var isShowingPendingQuestion: Bool {
        container.composerView.isShowingEmbeddedQuestion
    }

    @discardableResult
    func handleApprovalKeyEvent(_ event: NSEvent) -> Bool {
        if container.composerView.isShowingEmbeddedApproval {
            return container.approvalPanelView.handleKeyEvent(event)
        }
        if container.composerView.isShowingEmbeddedQuestion {
            return container.questionPanelView.handleKeyEvent(event)
        }
        return false
    }

    init(
        id: PaneID = UUID(),
        providerID: NativeAgentProviderID,
        workingDirectory: String,
        remote: HerdrRemote? = nil,
        threadID: UUID? = nil,
        resumeSessionID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: NativeAgentPermissionMode? = nil,
        zoomScale: CGFloat? = nil,
        imageStore: AgentImageAttachmentStore = AgentImageAttachmentStore(directory: SanttyDaemonPaths.defaultThreadStoreDirectory().appendingPathComponent("attachments")),
        settingsStore: NativeAgentSettingsStore = .shared,
        fontSettingsDefaults: UserDefaults = .standard,
        sessionService: (any AgentSessionService)? = nil
    ) {
        self.id = id
        self.remote = remote
        self.imageStore = imageStore
        self.settingsStore = settingsStore
        self.fontSettingsDefaults = fontSettingsDefaults
        self.sessionService = sessionService ?? SanttyAgentServiceRegistry.shared.service(for: remote)

        let resolvedPermissionMode = permissionMode ?? settingsStore.resolvedDefaultPermissionMode(for: providerID)
        self.state = AgentThreadState(
            threadID: threadID ?? UUID(),
            providerID: providerID,
            workingDirectory: workingDirectory,
            permissionMode: resolvedPermissionMode
        )
        self.needsInitialThreadLoad = (threadID != nil)
        self.pendingResumeSessionID = resumeSessionID
        let initialModelSelection: NativeAgentModelSelection? = {
            if let modelID, !modelID.isEmpty {
                return NativeAgentModelSelection(modelID: modelID, reasoningEffort: reasoningEffort)
            }
            if remote == nil, threadID == nil, resumeSessionID == nil {
                return settingsStore.lastUsedModelSelection(for: providerID)
            }
            return nil
        }()
        self.pendingModelID = initialModelSelection?.modelID
        self.pendingReasoningEffort = initialModelSelection?.reasoningEffort ?? reasoningEffort

        if let zoomScale, zoomScale.isFinite, SavedWorkspace.Pane.zoomScaleRange.contains(zoomScale),
           abs(zoomScale - 1) >= 0.0001 {
            self.paneZoomScale = zoomScale
        } else {
            self.paneZoomScale = 1
        }
        let initialTypography = NativeAgentFontSettings.currentTypography(
            zoomScale: self.paneZoomScale,
            defaults: fontSettingsDefaults
        )
        if initialTypography != .default {
            container.applyTypography(initialTypography, notify: false)
        }
        fontSettingsObserver = NotificationCenter.default.addObserver(
            forName: NativeAgentFontSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyGlobalFontSettings()
            }
        }
        if let remote {
            self.remoteProviderAvailability = SanttyAgentServiceRegistry.shared.cachedRemoteProviders(for: remote.id)
        }
        wireCallbacks()
        syncViews(immediate: true)
        updateAppearance()
        refreshGitStatus()
    }

    deinit {
        if let observer = fontSettingsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func applyGlobalFontSettings() {
        guard !isClosed else { return }
        let next = NativeAgentFontSettings.currentTypography(
            zoomScale: paneZoomScale,
            defaults: fontSettingsDefaults
        )
        container.applyTypography(next, notify: false)
        diffReviewController?.contentView.applyTypography(next)
        updateSubscriptionUsage()
        if let contextUsagePopover, contextUsagePopover.isShown, let usage = state.contextUsage, usage.hasMeaningfulData {
            contextUsagePopover.update(usage: usage, typography: next)
        }
    }

    var restorationSnapshot: SavedWorkspace.AgentSession {
        SavedWorkspace.AgentSession(
            providerID: state.providerID.rawValue,
            threadID: state.threadID,
            sessionID: state.sessionID ?? pendingResumeSessionID,
            modelID: state.providerID == .hermes ? state.selectedModelID : state.selectedModelID ?? pendingModelID,
            reasoningEffort: state.selectedReasoningEffort ?? pendingReasoningEffort,
            permissionMode: state.permissionMode.rawValue
        )
    }

    /// Start discovery for background monitoring even if the tab has not been shown.
    func prepareRemoteService(using resolve: @escaping @MainActor () async -> any AgentSessionService) {
        guard !isClosed, remoteServiceTask == nil, sessionService is UnavailableRemoteAgentSessionService else { return }
        resolveRemoteService = resolve
        remoteServiceTask = Task { [weak self] in
            let service = await resolve()
            guard let self, !self.isClosed, !Task.isCancelled else { return }
            self.remoteServiceTask = nil
            self.sessionService = service
            if !(service is UnavailableRemoteAgentSessionService) {
                self.resolveRemoteService = nil
                self.refreshGitStatus()
            }
        }
    }

    func startIfNeeded() {
        guard !startedOnce, !isClosed else { return }
        startedOnce = true
        connect()
    }

    func fitToSize() {
        container.relayoutForContainerChange()
        container.layoutSubtreeIfNeeded()
    }

    func focusComposerInput(forceReactivate: Bool = false) {
        guard !isClosed, !hasPresentedFloatingPicker, !isFocusingComposer else { return }
        let textView = container.composerView.textView
        guard let window = textView.window, window.attachedSheet == nil else { return }
        isFocusingComposer = true
        defer { isFocusingComposer = false }
        if forceReactivate, window.firstResponder === textView {
            window.makeFirstResponder(nil)
        }
        if window.firstResponder !== textView {
            window.makeFirstResponder(textView)
        } else if textView.inputContext !== NSTextInputContext.current {
            window.makeFirstResponder(nil)
            window.makeFirstResponder(textView)
        }
    }

    @discardableResult
    func zoom(by delta: CGFloat?) -> Bool {
        container.zoom(by: delta)
    }

    func setNameVisible(_ visible: Bool) {
        container.nameBadge.isRevealed = visible
    }

    func updatePresentation(isFocused: Bool, isFloating: Bool) {
        let floatingChanged = container.isFloating != isFloating
        container.isFocused = isFocused
        container.isFloating = isFloating
        if !isFocused {
            exitScrollMode()
            dismissEmbeddedCommandPalette(restoreFocus: false)
        }
        updateAppearance()
        if floatingChanged {
            container.relayoutForContainerChange()
            container.layoutSubtreeIfNeeded()
        }
    }

    func updateAppearance() {
        container.updateAppearance()
    }

    func sendUserMessage(_ text: String, attachments: [AgentPromptAttachment] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!trimmed.isEmpty || !attachments.isEmpty), !isClosed else { return }

        if attachments.isEmpty, handleDirectSlashCommand(trimmed) {
            return
        }
        guard !hasActiveTurn else { return }
        if state.providerID == .hermes, subscription == nil || !state.core.isReady { return }

        onProviderUsed?(state.providerID)

        let submission = Self.prepareUserSubmission(
            trimmedText: trimmed,
            attachments: attachments,
            workingDirectory: state.workingDirectory,
            imageStore: isRemote ? nil : imageStore
        )
        let turnID = UUID().uuidString
        let targetThreadID = state.threadID
        state.beginUserTurn(turnID: turnID, text: submission.displayText, imagePaths: submission.imagePaths)
        pendingOptimisticTurn = state.turns.last(where: { $0.id == turnID })
        container.timelineView.scrollToBottom(animated: false)

        promptTask?.cancel()
        promptTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.ensureConnected()
            guard !Task.isCancelled else {
                if self.pendingOptimisticTurn?.id == turnID { self.pendingOptimisticTurn = nil }
                return
            }
            guard self.subscription != nil, case .ready = self.state.connectionState else {
                if self.pendingOptimisticTurn?.id == turnID { self.pendingOptimisticTurn = nil }
                let detail: String
                if case let .failed(reason) = self.state.connectionState {
                    detail = reason
                } else {
                    detail = "Agent is not connected."
                }
                self.state.apply(.error(message: detail, recoverable: true))
                return
            }

            do {
                var finalImagePaths = submission.imagePaths
                var finalAttachments = submission.resolvedAttachments
                var finalWireText = submission.wireText

                if self.isRemote, !submission.imagePaths.isEmpty {
                    let uploaded = try await self.uploadRemoteImageAttachments(
                        localImagePaths: submission.imagePaths,
                        attachments: submission.resolvedAttachments,
                        wireText: submission.wireText
                    )
                    finalImagePaths = uploaded.remoteImagePaths
                    finalAttachments = uploaded.remoteAttachments
                    finalWireText = uploaded.remoteWireText
                }

                let sendRequest = AgentSessionSendTurnRequest(
                    threadID: targetThreadID,
                    turnID: turnID,
                    displayText: submission.displayText,
                    wireText: finalWireText,
                    imagePaths: finalImagePaths,
                    attachments: finalAttachments,
                    delivery: .standard
                )
                do {
                    try await self.sessionService.sendTurn(sendRequest)
                } catch where self.isPreDeliveryInactiveSessionError(error) {
                    // Daemon restarted or swept an idle session before receiving this turn:
                    // transparently re-ensure + resubscribe and deliver the turn once.
                    await self.reconnectSession()
                    guard !Task.isCancelled else {
                        if self.pendingOptimisticTurn?.id == turnID { self.pendingOptimisticTurn = nil }
                        return
                    }
                    guard self.subscription != nil, case .ready = self.state.connectionState else {
                        throw error
                    }
                    try await self.sessionService.sendTurn(sendRequest)
                }
                if self.pendingOptimisticTurn?.id == turnID { self.pendingOptimisticTurn = nil }
            } catch is CancellationError {
                if self.pendingOptimisticTurn?.id == turnID { self.pendingOptimisticTurn = nil }
            } catch {
                if self.pendingOptimisticTurn?.id == turnID { self.pendingOptimisticTurn = nil }
                if let turn = self.state.turns.last(where: { $0.id == turnID }), turn.status.isActive {
                    self.state.apply(.error(message: error.localizedDescription, recoverable: true))
                }
            }
        }
    }

    func sendForCLI(
        _ request: CLIRequest,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async throws {
        guard !isClosed, !closeHandle.hasBegun, isCurrent(),
              !container.composerView.textView.hasMarkedText() else {
            throw CLIError("Agent pane is not ready for input. Input was not queued.", code: "input_unavailable")
        }

        switch request.command {
        case "pane.send-text":
            guard !hasActiveTurn, !isSubmittingCLIPrompt else {
                throw CLIError("Agent pane is busy with an active turn.", code: "busy")
            }
            let text = request.text ?? ""
            guard !text.isEmpty else {
                throw CLIError("Text must not be empty.", code: "invalid_request")
            }
            container.composerView.appendTextFromCLI(text)
            return

        case "pane.send-key":
            let key = try CLIKey(request.key ?? "")
            if key.base == "enter", !key.control, key.shift {
                guard !hasActiveTurn, !isSubmittingCLIPrompt else {
                    throw CLIError("Agent pane is busy with an active turn.", code: "busy")
                }
                container.composerView.appendTextFromCLI("\n")
                return
            }
            guard key.base == "enter", !key.control, !key.shift else {
                throw CLIError("Only terminal panes accept this key. Native agent panes support Enter.", code: "not_terminal")
            }
            try await submitComposerForCLI(isCurrent: isCurrent)

        default:
            throw CLIError("Unsupported pane command.", code: "unsupported_command")
        }
    }

    private func submitComposerForCLI(
        isCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        guard !hasActiveTurn, !isSubmittingCLIPrompt else {
            throw CLIError("Agent pane is busy with an active turn.", code: "busy")
        }

        let rawText = container.composerView.textView.string
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = container.composerView.attachments
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            throw CLIError("Composer input is empty.", code: "invalid_request")
        }
        let attachmentIDs = Set(attachments.map(\.id))

        isSubmittingCLIPrompt = true
        defer { isSubmittingCLIPrompt = false }

        startedOnce = true
        await ensureConnected()
        try Task.checkCancellation()

        guard !isClosed, !closeHandle.hasBegun, isCurrent() else {
            throw CLIError("Pane changed while sending input.", code: "pane_changed")
        }
        guard !hasActiveTurn else {
            throw CLIError("Agent pane is busy with an active turn.", code: "busy")
        }
        guard subscription != nil, case .ready = state.connectionState else {
            let detail: String
            if case let .failed(reason) = state.connectionState {
                detail = reason
            } else {
                detail = "Agent is not connected."
            }
            throw CLIError(detail, code: "input_unavailable")
        }

        let submission = Self.prepareUserSubmission(
            trimmedText: trimmed,
            attachments: attachments,
            workingDirectory: state.workingDirectory,
            imageStore: isRemote ? nil : imageStore
        )
        let turnID = UUID().uuidString
        let targetThreadID = state.threadID

        var finalImagePaths = submission.imagePaths
        var finalAttachments = submission.resolvedAttachments
        var finalWireText = submission.wireText

        if isRemote, !submission.imagePaths.isEmpty {
            do {
                let uploaded = try await uploadRemoteImageAttachments(
                    localImagePaths: submission.imagePaths,
                    attachments: submission.resolvedAttachments,
                    wireText: submission.wireText
                )
                finalImagePaths = uploaded.remoteImagePaths
                finalAttachments = uploaded.remoteAttachments
                finalWireText = uploaded.remoteWireText
            } catch {
                throw CLIError(error.localizedDescription, code: "input_unavailable")
            }
            guard !isClosed, !closeHandle.hasBegun, isCurrent(), state.threadID == targetThreadID else {
                throw CLIError("Pane changed while sending input.", code: "pane_changed")
            }
            guard !hasActiveTurn else {
                throw CLIError("Agent pane is busy with an active turn.", code: "busy")
            }
        }

        let sendRequest = AgentSessionSendTurnRequest(
            threadID: targetThreadID,
            turnID: turnID,
            displayText: submission.displayText,
            wireText: finalWireText,
            imagePaths: finalImagePaths,
            attachments: finalAttachments,
            delivery: .standard
        )

        do {
            try await sessionService.sendTurn(sendRequest)
        } catch where isPreDeliveryInactiveSessionError(error) {
            await reconnectSession()
            try Task.checkCancellation()
            guard !isClosed, !closeHandle.hasBegun, isCurrent(), state.threadID == targetThreadID else {
                throw CLIError("Pane changed while sending input.", code: "pane_changed")
            }
            guard !hasActiveTurn else {
                throw CLIError("Agent pane is busy with an active turn.", code: "busy")
            }
            guard subscription != nil, case .ready = state.connectionState else {
                let detail: String
                if case let .failed(reason) = state.connectionState {
                    detail = reason
                } else {
                    detail = error.localizedDescription
                }
                throw CLIError(detail, code: "input_unavailable")
            }
            do {
                try await sessionService.sendTurn(sendRequest)
            } catch {
                throw Self.cliError(forSendTurnFailure: error)
            }
        } catch {
            throw Self.cliError(forSendTurnFailure: error)
        }

        if !isClosed, state.threadID == targetThreadID {
            container.composerView.clearInputAfterCLISubmit(
                expectedText: rawText,
                expectedAttachmentIDs: attachmentIDs
            )
            onProviderUsed?(state.providerID)
            state.beginUserTurn(turnID: turnID, text: submission.displayText, imagePaths: submission.imagePaths)
            container.timelineView.scrollToBottom(animated: false)
        }
    }

    private static func cliError(forSendTurnFailure error: any Error) -> CLIError {
        if let cliError = error as? CLIError { return cliError }
        if let transportError = error as? AgentTransportError,
           transportError.kind == .protocolError,
           transportError.message.lowercased().contains("already running") {
            return CLIError(transportError.message, code: "busy")
        }
        return CLIError(error.localizedDescription, code: "input_unavailable")
    }

    static func composeUserPromptText(
        trimmedText: String,
        attachments: [AgentPromptAttachment],
        workingDirectory: String
    ) -> String {
        guard !attachments.isEmpty else { return trimmedText }
        let mentions = attachments.map { attachment -> String in
            let path = attachment.displayPath(relativeTo: workingDirectory)
            return path.contains(where: \.isWhitespace) ? "@\"\(path)\"" : "@\(path)"
        }.joined(separator: " ")
        if trimmedText.isEmpty {
            return mentions
        }
        return "\(mentions)\n\(trimmedText)"
    }

    static func prepareUserSubmission(
        trimmedText: String,
        attachments: [AgentPromptAttachment],
        workingDirectory: String,
        imageStore: AgentImageAttachmentStore? = nil
    ) -> (displayText: String, imagePaths: [String], wireText: String, resolvedAttachments: [AgentPromptAttachment]) {
        let extractedInline = AgentUserImageExtractor.extract(
            from: trimmedText,
            workingDirectory: workingDirectory
        )

        var imagePaths: [String] = []
        var seenImagePaths = Set<String>()
        var nonImageAttachments: [AgentPromptAttachment] = []
        var resolvedAttachments: [AgentPromptAttachment] = []
        var existingAttachmentURLs = Set<URL>()

        func resolveManagedImageURL(_ rawURL: URL) -> URL {
            let standardized = rawURL.standardizedFileURL
            guard let imageStore,
                  let archivedURL = imageStore.archiveImage(at: standardized) else {
                return standardized
            }
            return archivedURL
        }

        for attachment in attachments {
            if attachment.isImage {
                let managedURL = resolveManagedImageURL(attachment.url)
                let path = managedURL.path
                if seenImagePaths.insert(path).inserted {
                    imagePaths.append(path)
                }
                if existingAttachmentURLs.insert(managedURL).inserted {
                    resolvedAttachments.append(AgentPromptAttachment(url: managedURL, isImage: true))
                }
            } else {
                let standardized = attachment.url.standardizedFileURL
                nonImageAttachments.append(attachment)
                if existingAttachmentURLs.insert(standardized).inserted {
                    resolvedAttachments.append(attachment)
                }
            }
        }

        for inlinePath in extractedInline.imagePaths {
            let managedURL = resolveManagedImageURL(URL(fileURLWithPath: inlinePath))
            let path = managedURL.path
            if seenImagePaths.insert(path).inserted {
                imagePaths.append(path)
            }
            if existingAttachmentURLs.insert(managedURL).inserted {
                resolvedAttachments.append(AgentPromptAttachment(url: managedURL, isImage: true))
            }
        }

        let displayText = composeUserPromptText(
            trimmedText: extractedInline.cleanedText,
            attachments: nonImageAttachments,
            workingDirectory: workingDirectory
        )
        let wireText: String
        if imageStore != nil {
            wireText = composeUserPromptText(
                trimmedText: extractedInline.cleanedText,
                attachments: resolvedAttachments,
                workingDirectory: workingDirectory
            )
        } else {
            wireText = composeUserPromptText(
                trimmedText: trimmedText,
                attachments: attachments,
                workingDirectory: workingDirectory
            )
        }
        return (displayText, imagePaths, wireText, resolvedAttachments)
    }

    private func handleDirectSlashCommand(_ trimmed: String) -> Bool {
        switch trimmed.lowercased() {
        case "/sessions":
            openSessionsPicker()
            return true
        case "/model":
            openModelPicker()
            return true
        case "/mode":
            openPermissionPicker()
            return true
        case "/new":
            startNewSession()
            return true
        case "/stop":
            cancelActiveTurn()
            return true
        default:
            return false
        }
    }

    func cancelActiveTurn() {
        guard !blocksActions else { return }
        let threadID = state.threadID
        let service = sessionService
        if subscription == nil {
            promptTask?.cancel()
            promptTask = nil
            pendingOptimisticTurn = nil
            if state.isBusy {
                state.apply(.turnCompleted(turnID: state.turns.last?.id, stopReason: .cancelled, usage: nil))
            }
            return
        }
        Task {
            try? await service.cancelTurn(threadID: threadID)
        }
    }

    func respondToApproval(requestID: String, decision: AgentApprovalDecision) {
        let threadID = state.threadID
        let service = sessionService
        Task {
            _ = try? await service.respondToApproval(
                threadID: threadID,
                requestID: requestID,
                decision: decision
            )
        }
    }

    func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) {
        let threadID = state.threadID
        let service = sessionService
        Task {
            _ = try? await service.respondToQuestion(
                threadID: threadID,
                requestID: requestID,
                resolution: resolution
            )
        }
    }

    private func watchModelChange() {
        modelChange.begin { [weak self] in
            guard let self else { return }
            self.modelChange.finish()
            self.state.apply(.disconnected(reason: "Hermes model approval timed out. Reconnect to retry."))
            await self.unsubscribeFromService()
        }
    }

    func selectModel(_ modelID: String, reasoningEffort: String?) {
        guard !blocksActions else { return }
        let providerID = state.providerID
        if providerID == .hermes || subscription != nil {
            guard !state.isBusy else {
                NSSound.beep()
                return
            }
            guard subscription != nil else {
                pendingModelID = modelID
                connect()
                return
            }
            let effort = providerID == .hermes ? nil : reasoningEffort
            guard modelID != state.selectedModelID || effort != state.selectedReasoningEffort else { return }
            if providerID == .hermes {
                watchModelChange()
                syncViews(immediate: true)
            }
            let threadID = state.threadID
            let epoch = currentEpoch
            Task { [weak self, sessionService] in
                do {
                    try await sessionService.setModel(threadID: threadID, modelID: modelID, reasoningEffort: effort)
                } catch {
                    guard let self, !self.isClosed, self.state.threadID == threadID, self.currentEpoch == epoch,
                          self.state.providerID == providerID, providerID != .hermes || self.modelChange.isPending else { return }
                    self.modelChange.finish(notice: error.localizedDescription)
                    self.syncViews(immediate: true)
                }
            }
            return
        }
        pendingModelID = modelID
        pendingReasoningEffort = reasoningEffort
        state.updateModelSelection(modelID: modelID, reasoningEffort: reasoningEffort)
        if !isRemote { settingsStore.recordLastUsedModel(modelID, reasoningEffort: reasoningEffort, for: state.providerID) }
        onStatePersistChange?(id)
    }

    func selectProviderAndModel(
        providerID: NativeAgentProviderID,
        modelID: String?,
        reasoningEffort: String?
    ) {
        if providerID == state.providerID {
            if let modelID {
                selectModel(modelID, reasoningEffort: reasoningEffort)
            }
        } else {
            guard !state.isBusy else {
                NSSound.beep()
                return
            }
            switchProvider(to: providerID, modelID: modelID, reasoningEffort: reasoningEffort)
        }
    }

    func selectPermissionMode(_ mode: NativeAgentPermissionMode) {
        guard !blocksActions else { return }
        guard subscription != nil else {
            state.updatePermissionMode(mode)
            settingsStore.recordLastUsedPermissionMode(mode, for: state.providerID)
            onStatePersistChange?(id)
            return
        }

        // A live session publishes the confirmed policy to every attached pane.
        let threadID = state.threadID
        let epoch = currentEpoch
        Task { [weak self, sessionService] in
            do {
                try await sessionService.setPermissionMode(threadID: threadID, mode: mode)
                guard let self, !self.isClosed, self.state.threadID == threadID, self.currentEpoch == epoch else { return }
                self.settingsStore.recordLastUsedPermissionMode(mode, for: self.state.providerID)
            } catch {
                guard let self, !self.isClosed, self.state.threadID == threadID, self.currentEpoch == epoch else { return }
                self.container.headerView.update(state: self.state, notice: error.localizedDescription)
            }
        }
    }

    func cyclePermissionMode() {
        let modes = state.availablePermissionModes
        guard !modes.isEmpty else { return }
        let currentIdx = modes.firstIndex(of: state.permissionMode) ?? 0
        let next = modes[(currentIdx + 1) % modes.count]
        selectPermissionMode(next)
    }

    func openModelPicker() {
        guard !blocksActions else { return }
        if let existing = modelPickerPopover, existing.isShown {
            existing.close()
            return
        }
        let providers: [NativeAgentProviderDescriptor]
        let unavailableReasons: [NativeAgentProviderID: String]
        if let remote {
            let built = buildRemotePickerProviders(for: remote)
            providers = built.providers
            unavailableReasons = built.unavailableReasons
        } else {
            providers = settingsStore.allAvailableDescriptors()
            unavailableReasons = [:]
        }
        guard !providers.isEmpty || !state.availableModels.isEmpty else {
            NSSound.beep()
            return
        }
        closeAllPopovers()

        var modelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]] = [:]
        var rememberedByProvider: [NativeAgentProviderID: NativeAgentModelSelection] = [:]
        for provider in providers {
            if !isRemote, unavailableReasons[provider.id] == nil {
                let cached = settingsStore.cachedModels(for: provider.id)
                if !cached.isEmpty {
                    modelsByProvider[provider.id] = cached
                }
            }
            if !isRemote, let remembered = settingsStore.lastUsedModelSelection(for: provider.id) {
                rememberedByProvider[provider.id] = remembered
            }
        }
        if !state.availableModels.isEmpty {
            modelsByProvider[state.providerID] = state.availableModels
            if !isRemote { settingsStore.cacheModels(state.availableModels, for: state.providerID) }
        }

        let popover = AgentModelPickerPopoverController(
            providers: providers,
            activeProviderID: state.providerID,
            activeModelID: restorationSnapshot.modelID,
            activeReasoningEffort: state.selectedReasoningEffort ?? pendingReasoningEffort,
            modelsByProvider: modelsByProvider,
            rememberedSelectionByProvider: rememberedByProvider,
            unavailableReasonByProvider: unavailableReasons,
            isBusy: state.isBusy,
            previousFirstResponder: container.composerView.textView,
            onRequestProbeProvider: { [weak self] providerID in
                self?.probeModelsForPicker(providerID)
            },
            onCommit: { [weak self] providerID, modelID, reasoning in
                self?.selectProviderAndModel(
                    providerID: providerID,
                    modelID: modelID,
                    reasoningEffort: reasoning
                )
            },
            onClose: { [weak self] in
                self?.cancelAllModelProbeTasks()
                self?.modelPickerPopover = nil
                self?.container.composerView.setModelPopoverOpen(false)
            }
        )
        if (modelsByProvider[state.providerID] ?? []).isEmpty, case .connecting = state.connectionState {
            popover.setProviderLoading(state.providerID, isLoading: true)
        }
        popover.pickerView.onSetFavorite = { [weak popover, sessionService] favorite, enabled in
            Task { @MainActor in
                do {
                    let catalog = try await sessionService.setModelFavorite(
                        providerID: favorite.providerID, modelID: favorite.modelID, isFavorite: enabled
                    )
                    popover?.pickerView.updateFavorites(catalog.favorites)
                } catch {
                    NSSound.beep()
                }
            }
        }
        modelPickerPopover = popover
        container.composerView.setModelPopoverOpen(true)
        popover.show(relativeTo: container.composerView.modelPickerAnchorView)

        if let remote {
            refreshRemoteProviderAvailabilityInBackground(for: remote)
        } else if settingsStore.launchSpec(for: .hermes)?.executableOverridePath == nil {
            Task { [weak popover, sessionService] in
                guard let entry = try? await sessionService.listAvailableProviders().first(where: { $0.providerID == .hermes }),
                      !entry.installed else { return }
                popover?.updateUnavailableReasons([.hermes: entry.unavailableReason(on: "this Mac")])
            }
        }

        // Hydrate picker with server-managed catalog from santtyd (local or remote).
        Task { @MainActor [weak self, sessionService] in
            guard let self, let catalog = try? await sessionService.modelCatalog() else { return }
            guard !self.isClosed else { return }
            self.modelPickerPopover?.pickerView.updateFavorites(catalog.favorites)
            for (pid, models) in catalog.typedModelsByProvider where !models.isEmpty {
                if pid == self.state.providerID, !self.state.availableModels.isEmpty { continue }
                if self.remote == nil {
                    self.settingsStore.cacheModels(models, for: pid)
                }
                self.modelPickerPopover?.updateModels(models, for: pid)
            }
        }
    }

    private func buildRemotePickerProviders(
        for remote: HerdrRemote
    ) -> (providers: [NativeAgentProviderDescriptor], unavailableReasons: [NativeAgentProviderID: String]) {
        var descriptors: [NativeAgentProviderDescriptor] = NativeAgentProviderDescriptor.builtInDefaults
        var seen = Set(descriptors.map(\.id))
        var reasons: [NativeAgentProviderID: String] = [:]

        if let availability = remoteProviderAvailability {
            for entry in availability {
                if !seen.contains(entry.providerID) {
                    seen.insert(entry.providerID)
                    descriptors.append(NativeAgentProviderDescriptor(
                        id: entry.providerID,
                        displayName: entry.displayName,
                        brandIcon: nil,
                        executableName: entry.executableName,
                        defaultArguments: entry.defaultArguments,
                        protocolKind: entry.protocolKind
                    ))
                }
                if !entry.installed {
                    reasons[entry.providerID] = entry.unavailableReason(on: remote.name)
                }
            }
        }
        return (descriptors, reasons)
    }

    private func refreshRemoteProviderAvailabilityInBackground(for remote: HerdrRemote) {
        let service = sessionService
        Task { @MainActor [weak self] in
            guard let self, !self.isClosed else { return }
            guard let availability = try? await service.listAvailableProviders(), !availability.isEmpty else { return }
            self.remoteProviderAvailability = availability
            SanttyAgentServiceRegistry.shared.recordRemoteProviders(availability, for: remote.id)
            if let popover = self.modelPickerPopover, popover.isShown {
                let built = self.buildRemotePickerProviders(for: remote)
                popover.updateUnavailableReasons(built.unavailableReasons)
            }
        }
    }

    private func probeModelsForPicker(_ providerID: NativeAgentProviderID) {
        guard !isClosed, modelProbeTasks[providerID] == nil else { return }
        if providerID == state.providerID {
            if !state.availableModels.isEmpty {
                if !isRemote { settingsStore.cacheModels(state.availableModels, for: providerID) }
                modelPickerPopover?.updateModels(state.availableModels, for: providerID)
                return
            }
            if case .connecting = state.connectionState {
                modelPickerPopover?.setProviderLoading(providerID, isLoading: true)
                return
            }
        }

        if let remote {
            refreshRemoteProviderAvailabilityInBackground(for: remote)
            if let entry = remoteProviderAvailability?.first(where: { $0.providerID == providerID }),
               !entry.installed
            {
                modelPickerPopover?.updateModels(
                    [],
                    for: providerID,
                    errorMessage: entry.unavailableReason(on: remote.name)
                )
                return
            }
        }
        modelPickerPopover?.setProviderLoading(providerID, isLoading: true)
        modelProbeTasks[providerID] = Task { @MainActor [weak self, sessionService] in
            defer {
                if !Task.isCancelled {
                    self?.modelProbeTasks.removeValue(forKey: providerID)
                }
            }
            do {
                let catalog = try await sessionService.probeProviderModels(providerID: providerID)
                guard let self, !self.isClosed, !Task.isCancelled else { return }
                let models = catalog.models(for: providerID)
                if !models.isEmpty, remote == nil { settingsStore.cacheModels(models, for: providerID) }
                self.modelPickerPopover?.updateModels(
                    models,
                    for: providerID,
                    errorMessage: models.isEmpty ? "Select this agent to load models from \(remote?.name ?? "this Mac")." : nil
                )
            } catch is CancellationError {
                return
            } catch {
                guard let self, !self.isClosed, !Task.isCancelled else { return }
                self.modelPickerPopover?.updateModels(
                    [],
                    for: providerID,
                    errorMessage: providerID == .hermes
                        ? "\(error.localizedDescription) Run hermes-acp --check on \(remote?.name ?? "this Mac")."
                        : error.localizedDescription
                )
            }
        }
    }

    private func cancelAllModelProbeTasks() {
        for task in modelProbeTasks.values {
            task.cancel()
        }
        modelProbeTasks.removeAll()
    }

    func openSessionsPicker() {
        closeAllPopovers()
        Task { @MainActor [weak self] in
            guard let self, !self.isClosed else { return }
            await self.persistCurrentThreadNow()
            guard !self.isClosed else { return }
            self.presentEmbeddedCommandPalette(self.resolveSessionsPalettePage())
        }
    }

    func openComposerCommandsPalette(initialQuery: String = "") {
        presentEmbeddedCommandPalette(makeCommandsPalettePage(), initialQuery: initialQuery)
    }

    func toggleComposerCommandsPalette() {
        if container.composerView.isCommandPaletteVisible,
           container.composerView.embeddedCommandPaletteView.currentPageID == AgentComposerCommandsPalettePage.pageID {
            dismissEmbeddedCommandPalette(restoreFocus: true)
            return
        }
        openComposerCommandsPalette()
    }

    private func toggleComposerCommandsPaletteFromButton() {
        if container.composerView.isCommandPaletteVisible {
            dismissEmbeddedCommandPalette(restoreFocus: true)
            lastCommandPaletteButtonDismissTime = 0
            return
        }
        if CFAbsoluteTimeGetCurrent() - lastCommandPaletteButtonDismissTime < 0.3 {
            lastCommandPaletteButtonDismissTime = 0
            focusComposerInput(forceReactivate: true)
            return
        }
        openComposerCommandsPalette()
    }

    func openComposerSkillsPalette(initialQuery: String = "") {
        presentEmbeddedCommandPalette(makeSkillsPalettePage(), initialQuery: initialQuery)
    }

    func openComposerFilesPalette(initialQuery: String = "") {
        presentEmbeddedCommandPalette(makeFilesPalettePage(), initialQuery: initialQuery)
    }

    func presentEmbeddedCommandPalette(_ page: CommandPalettePage, initialQuery: String = "") {
        guard !isClosed, !blocksActions else { return }
        exitScrollMode()
        closeAllPopovers()
        paletteTrigger = nil
        lastCommandPaletteButtonDismissTime = 0
        container.composerView.showCommandPalette(page: page, initialQuery: initialQuery)
    }

    func dismissEmbeddedCommandPalette(restoreFocus: Bool = true) {
        guard container.composerView.isCommandPaletteVisible else { return }
        paletteTrigger = nil
        container.composerView.hideCommandPalette()
        container.layoutSubtreeIfNeeded()
        if restoreFocus {
            focusComposerInput(forceReactivate: true)
        }
    }

    func makeCommandsPalettePage() -> CommandPalettePage {
        let descriptor = settingsStore.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue
        let openUsage: @MainActor () -> Void = { [weak self] in self?.openSubscriptionUsage() }
        return AgentComposerCommandsPalettePage.makePage(
            providerName: providerName,
            isBusy: state.isBusy,
            supportsPermissionModes: !state.availablePermissionModes.isEmpty,
            availableCommands: state.availableCommands,
            makeSessionsPage: { [weak self] in
                self?.resolveSessionsPalettePage() ?? AgentSessionsPalettePage.emptyPlaceholder()
            },
            onOpenModelPicker: { [weak self] in self?.openModelPicker() },
            onOpenPermissionPicker: { [weak self] in self?.openPermissionPicker() },
            onOpenUsage: state.subscriptionUsage == nil ? nil : openUsage,
            onNewSession: { [weak self] in self?.startNewSession() },
            onStopTurn: { [weak self] in self?.cancelActiveTurn() },
            onInsertSlashCommand: { [weak self] text in
                self?.insertComposerPaletteResult(text)
            }
        )
    }

    func makeSkillsPalettePage() -> CommandPalettePage {
        let descriptor = settingsStore.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue
        return AgentComposerSkillsPalettePage.makePage(
            providerName: providerName,
            availableCommands: state.availableCommands,
            onInsertSlashCommand: { [weak self] text in
                self?.insertComposerPaletteResult(text)
            }
        )
    }

    func makeFilesPalettePage() -> CommandPalettePage {
        let service = sessionService
        let cwd = state.workingDirectory
        let remoteProvider: (@Sendable (String, Int) async -> [String])? = isRemote ? { @Sendable query, limit in
            (try? await service.listWorkspaceFiles(workingDirectory: cwd, query: query, limit: limit)) ?? []
        } : nil
        return AgentComposerFilesPalettePage.makePage(
            workingDirectory: state.workingDirectory,
            fileIndex: fileIndex,
            remoteListFiles: remoteProvider,
            onInsertFileMention: { [weak self] mentionText in
                self?.insertComposerPaletteResult(mentionText)
            }
        )
    }

    private func resolveSessionsPalettePage() -> CommandPalettePage {
        if let makeSessionsPalettePage {
            return makeSessionsPalettePage(id)
        }
        return AgentSessionsPalettePage.makePage(
            workingDirectory: state.workingDirectory,
            activeThreadID: state.threadID,
            sessionService: sessionService,
            beforeLoad: { [weak self] in
                await self?.persistCurrentThreadNow()
            },
            onSelectThread: { [weak self] summary in
                self?.loadThread(id: summary.id)
            },
            onDeleteThread: { [weak self] deletedThreadID in
                if self?.originID == deletedThreadID { self?.refreshForkOrigin() }
                guard let self, self.state.threadID == deletedThreadID, !self.state.isBusy else { return }
                await self.startNewSessionAsync(saveCurrent: false)
            }
        )
    }

    private func insertComposerPaletteResult(_ text: String) {
        let editor = container.composerView.textView
        editor.insertPaletteResult(text, replacing: editor.selectedRange())
    }

    private func updateSubscriptionUsage() {
        guard let subscriptionPanel, let subscriptionView else { return }
        guard let usage = state.subscriptionUsage else {
            subscriptionPanel.close(restoreFocus: false)
            return
        }
        let oldSize = subscriptionView.preferredSize
        subscriptionView.update(usage, typography: container.composerView.typography)
        if oldSize != subscriptionView.preferredSize {
            subscriptionPanel.updateSize(subscriptionView.preferredSize)
        }
    }

    private func openSubscriptionUsage() {
        if let panel = subscriptionPanel, panel.isShown {
            panel.close()
            lastSubscriptionDismissTime = 0
            return
        }
        guard CFAbsoluteTimeGetCurrent() - lastSubscriptionDismissTime >= 0.3,
              let usage = state.subscriptionUsage else { return }
        closeAllPopovers()
        let composer = container.composerView
        let anchor = composer.subscriptionUsageAnchorView
        let view = AgentSubscriptionUsageView(frame: .zero)
        view.update(usage, typography: composer.typography)
        view.onRefresh = { [weak self] in
            guard let self, let threadID = self.subscribedThreadID else { return }
            Task { [sessionService] in try? await sessionService.refreshSubscriptionUsage(threadID: threadID) }
        }
        let panel = AgentFloatingPanelController(
            contentView: view, initialSize: view.preferredSize, previousFirstResponder: composer.textView,
            onKeyDown: { [weak self] event in
                guard event.keyCode == 53 else { return false }
                self?.subscriptionPanel?.close()
                return true
            },
            onClose: { [weak self] in
                guard let self else { return }
                if let window = anchor.window,
                   window.convertToScreen(anchor.convert(anchor.bounds, to: nil)).contains(NSEvent.mouseLocation) {
                    self.lastSubscriptionDismissTime = CFAbsoluteTimeGetCurrent()
                }
                self.subscriptionPanel = nil
                self.subscriptionView = nil
                self.container.composerView.setSubscriptionPopoverOpen(false)
            }
        )
        subscriptionView = view
        subscriptionPanel = panel
        composer.setSubscriptionPopoverOpen(true)
        let target = anchor.isHidden ? composer.completionAnchorView : anchor
        panel.show(placement: .aboveView(target, alignment: .center), size: view.preferredSize, initialFirstResponder: { nil })
        view.onRefresh?()
    }

    func openContextUsagePopover() {
        if let existing = contextUsagePopover, existing.isShown {
            existing.close()
            lastContextUsageToggleDismissTime = 0
            return
        }
        // Clicking the context button while its floating panel is key resigns the panel
        // immediately before mouseDown reaches the button; treat that click as toggle-close.
        if CFAbsoluteTimeGetCurrent() - lastContextUsageToggleDismissTime < 0.3 {
            lastContextUsageToggleDismissTime = 0
            return
        }
        guard let usage = state.contextUsage, usage.hasMeaningfulData else {
            return
        }
        closeAllPopovers()
        let anchorView = container.composerView.contextUsageAnchorView
        let popover = AgentContextUsagePopoverController(
            usage: usage,
            typography: container.composerView.typography,
            previousFirstResponder: container.composerView.textView,
            onClose: { [weak self] in
                guard let self else { return }
                if let window = anchorView.window {
                    let anchorRectInScreen = window.convertToScreen(anchorView.convert(anchorView.bounds, to: nil))
                    if anchorRectInScreen.contains(NSEvent.mouseLocation) {
                        self.lastContextUsageToggleDismissTime = CFAbsoluteTimeGetCurrent()
                    }
                }
                self.contextUsagePopover = nil
                self.container.composerView.setContextUsagePopoverOpen(false)
            }
        )
        contextUsagePopover = popover
        container.composerView.setContextUsagePopoverOpen(true)
        popover.show(relativeTo: anchorView)
    }

    func openPermissionPicker() {
        guard !blocksActions else { return }
        if let existing = permissionPickerPopover, existing.isShown {
            existing.close()
            return
        }
        let availableModes = state.availablePermissionModes
        guard !availableModes.isEmpty else {
            NSSound.beep()
            return
        }
        closeAllPopovers()
        let popover = AgentPermissionPickerPopoverController(
            currentMode: state.permissionMode,
            availableModes: availableModes,
            providerID: state.providerID,
            previousFirstResponder: container.composerView.textView,
            onSelect: { [weak self] mode in
                self?.selectPermissionMode(mode)
            },
            onClose: { [weak self] in
                self?.permissionPickerPopover = nil
                self?.container.composerView.setPermissionPopoverOpen(false)
            }
        )
        permissionPickerPopover = popover
        container.composerView.setPermissionPopoverOpen(true)
        popover.show(relativeTo: container.composerView.permissionPickerAnchorView)
    }

    func switchProvider(
        to nextProvider: NativeAgentProviderID,
        modelID: String? = nil,
        reasoningEffort: String? = nil
    ) {
        Task { @MainActor [weak self] in
            await self?.switchProviderAsync(
                to: nextProvider,
                modelID: modelID,
                reasoningEffort: reasoningEffort
            )
        }
    }

    func switchProviderAsync(
        to nextProvider: NativeAgentProviderID,
        modelID: String? = nil,
        reasoningEffort: String? = nil
    ) async {
        guard !isClosed, !hasActiveTurn, nextProvider != state.providerID else { return }
        await persistCurrentThreadNow()
        guard !isClosed, !hasActiveTurn, nextProvider != state.providerID else { return }

        let rememberedMode = settingsStore.lastUsedPermissionMode(for: nextProvider)
        let targetSelection: NativeAgentModelSelection?
        if let modelID, !modelID.isEmpty {
            targetSelection = NativeAgentModelSelection(modelID: modelID, reasoningEffort: reasoningEffort)
            if nextProvider != .hermes, subscription == nil, !isRemote {
                settingsStore.recordLastUsedModel(modelID, reasoningEffort: reasoningEffort, for: nextProvider)
            }
        } else {
            targetSelection = isRemote || nextProvider == .hermes ? nil : settingsStore.lastUsedModelSelection(for: nextProvider)
        }

        guard let launchSpec = resolvedLaunchSpec(for: nextProvider) else {
            let name = settingsStore.descriptor(for: nextProvider)?.displayName ?? nextProvider.rawValue
            state.apply(.error(message: "No adapter configured for \(name).", recoverable: false))
            return
        }

        needsInitialThreadLoad = false
        onProviderUsed?(nextProvider)

        if subscription != nil {
            // Live session already exists in daemon/runtime: switch provider directly in place so all
            // panes sharing this threadID stay synchronized.
            do {
                let response = try await sessionService.switchProvider(AgentSessionSwitchProviderRequest(
                    threadID: state.threadID,
                    launchSpec: launchSpec,
                    modelID: targetSelection?.modelID,
                    reasoningEffort: targetSelection?.reasoningEffort,
                    permissionMode: rememberedMode
                ))
                applyEnsureSnapshot(response)
                if nextProvider != .hermes, !isRemote, modelID != nil, let confirmed = state.selectedModelID {
                    settingsStore.recordLastUsedModel(confirmed, reasoningEffort: state.selectedReasoningEffort, for: nextProvider)
                }
                if container.isFocused { focusComposerInput() }
                onTitleChange?(id)
                onStatePersistChange?(id)
                return
            } catch {
                if !isClosed {
                    state.apply(.error(message: error.localizedDescription, recoverable: false))
                }
                return
            }
        }

        await cancelUITasksAndUnsubscribe()
        guard !isClosed else { return }

        pendingModelID = targetSelection?.modelID
        pendingReasoningEffort = targetSelection?.reasoningEffort
        state.prepareProviderSwitch(to: nextProvider)
        if let rememberedMode {
            state.updatePermissionMode(rememberedMode)
        }
        pendingResumeSessionID = state.resumableNativeSessionID(for: nextProvider)
        if nextProvider != .hermes, let targetSelection {
            state.updateModelSelection(
                modelID: targetSelection.modelID,
                reasoningEffort: targetSelection.reasoningEffort
            )
        }
        syncViews(immediate: true)
        if container.isFocused { focusComposerInput() }
        await persistCurrentThreadNow()
        onTitleChange?(id)
        onStatePersistChange?(id)
        connect()
        if let task = connectTask {
            await task.value
        }
    }

    func forkThread(throughTurnID turnID: String) {
        guard !isClosed, !closeHandle.hasBegun, !container.timelineView.isForking,
              state.turns.contains(where: { $0.id == turnID && $0.canFork }) else { return }
        guard canOpenFork?() == true else {
            NSSound.beep()
            return
        }
        let threadID = state.threadID
        container.timelineView.isForking = true
        Task { [weak self, sessionService] in
            defer { self?.container.timelineView.isForking = false }
            do {
                let summary = try await sessionService.forkThread(threadID: threadID, throughTurnID: turnID)
                guard let self, !isClosed, !closeHandle.hasBegun, state.threadID == threadID else { return }
                onOpenRelatedThread?(summary)
            } catch {
                guard let self, !isClosed, state.threadID == threadID, let window = container.window else { return }
                let alert = NSAlert()
                alert.messageText = "Couldn’t fork this thread"
                alert.informativeText = (error as? AgentTransportError)?.kind == .unsupported
                    ? "Update santtyd on this host to enable conversation forks."
                    : error.localizedDescription
                await alert.beginSheetModal(for: window)
            }
        }
    }

    func refreshForkOrigin() {
        let id = state.core.forkOrigin?.threadID
        originID = id
        originSummary = nil
        container.timelineView.originAvailable = false
        guard let id else { return }
        Task { [weak self, sessionService] in
            let summaries = try? await sessionService.listThreads(
                workingDirectory: nil, includeAllDirectories: true, query: ""
            )
            guard let self, !isClosed, originID == id else { return }
            originSummary = summaries?.first { $0.id == id }
            container.timelineView.originAvailable = originSummary != nil
        }
    }

    func loadThread(id threadID: UUID) {
        Task { @MainActor [weak self] in
            await self?.loadThreadAsync(id: threadID)
        }
    }

    private func loadPersistedThread(id: UUID) async -> PersistedAgentThread? {
        let loaded = try? await sessionService.loadThread(id: id)
        restoredServiceThreadID = loaded?.summary.id
        if let loaded { return loaded }
        guard !isRemote else { return nil }
        return await SavedThreadReader.shared.loadSavedThreadReadOnly(id: id)
    }

    func loadThreadAsync(id threadID: UUID) async {
        guard !isClosed, !hasActiveTurn else { return }
        if threadID == state.threadID, !needsInitialThreadLoad {
            return
        }
        await persistCurrentThreadNow()

        // Check if thread is already live in santtyd OR persisted on disk.
        let liveRuntime = (try? await sessionService.listRuntimeSessions())?.first { $0.threadID == threadID }
        let persisted = await loadPersistedThread(id: threadID)
        guard liveRuntime != nil || persisted != nil else { return }

        let oldThreadID = state.threadID
        let wasShared = isSessionSharedWithOtherPane?() == true
        await cancelUITasksAndUnsubscribe()
        if !wasShared, oldThreadID != threadID, !state.isBusy {
            try? await sessionService.stopSession(threadID: oldThreadID)
        }
        guard !isClosed else { return }

        needsInitialThreadLoad = false
        let previousCWD = state.workingDirectory
        if let persisted {
            state.restore(from: persisted)
        } else if let liveRuntime {
            state.applyRuntimeSnapshot(AgentThreadCoreState(
                threadID: liveRuntime.threadID,
                providerID: liveRuntime.providerID,
                workingDirectory: liveRuntime.workingDirectory,
                permissionMode: state.permissionMode
            ))
        }
        if state.workingDirectory != previousCWD {
            await fileIndex.invalidate()
            refreshGitStatus()
        }
        pendingResumeSessionID = state.resumableNativeSessionID(for: state.providerID)
        pendingModelID = state.selectedModelID
        pendingReasoningEffort = state.selectedReasoningEffort
        syncViews(immediate: true)
        container.timelineView.scrollToBottom(animated: false)
        if container.isFocused { focusComposerInput() }
        onTitleChange?(id)
        onStatePersistChange?(id)
        connect()
        if let task = connectTask {
            await task.value
        }
    }

    func startNewSession() {
        Task { @MainActor [weak self] in
            await self?.startNewSessionAsync(saveCurrent: true)
        }
    }

    func startNewSessionAsync(saveCurrent: Bool = true) async {
        guard !blocksActions else { return }
        guard !isClosed else { return }
        if saveCurrent {
            await persistCurrentThreadNow()
        }
        let retainedModelSelection: NativeAgentModelSelection? = {
            if let currentModelID = state.selectedModelID ?? pendingModelID, !currentModelID.isEmpty {
                return NativeAgentModelSelection(
                    modelID: currentModelID,
                    reasoningEffort: state.selectedReasoningEffort ?? pendingReasoningEffort
                )
            }
            return isRemote ? nil : settingsStore.lastUsedModelSelection(for: state.providerID)
        }()
        let oldThreadID = state.threadID
        let wasShared = isSessionSharedWithOtherPane?() == true
        let wasBusy = hasActiveTurn

        pendingResumeSessionID = nil
        pendingModelID = retainedModelSelection?.modelID
        pendingReasoningEffort = retainedModelSelection?.reasoningEffort
        needsInitialThreadLoad = false
        await cancelUITasksAndUnsubscribe()
        if !wasShared, !wasBusy {
            try? await sessionService.stopSession(threadID: oldThreadID)
        }
        guard !isClosed else { return }
        state.resetForNewThread()
        if state.providerID != .hermes, let retainedModelSelection {
            state.updateModelSelection(
                modelID: retainedModelSelection.modelID,
                reasoningEffort: retainedModelSelection.reasoningEffort
            )
        }
        syncViews(immediate: true)
        if container.isFocused { focusComposerInput() }
        onTitleChange?(id)
        onStatePersistChange?(id)
        connect()
    }

    func openTurnDiffReview(summary: AgentTurnChangesSummary, initialFileIndex: Int = 0) {
        guard !isClosed, !summary.isEmpty else { return }
        closeAllPopovers()
        let baseRoot = summary.repoRootPath ?? state.workingDirectory
        let controller = AgentTurnDiffReviewController(
            summary: summary,
            initialFileIndex: initialFileIndex,
            typography: container.typography,
            previousFirstResponder: container.composerView.textView,
            onOpenFile: { [weak self] fileChange in
                guard let self else { return }
                if self.isRemote {
                    self.openRemoteFileLink(
                        workingDirectory: baseRoot,
                        path: fileChange.path,
                        line: nil,
                        column: nil
                    )
                    return
                }
                let fileURL = URL(fileURLWithPath: baseRoot)
                    .appendingPathComponent(fileChange.path)
                    .standardizedFileURL
                let link = WorkspaceFileLink(fileURL: fileURL, line: nil, column: nil)
                if let onOpenFileLink = self.onOpenFileLink {
                    onOpenFileLink(self.id, link)
                } else {
                    NSWorkspace.shared.open(fileURL)
                }
            },
            onCommit: { [weak self] anchorView in
                self?.openGitCommitPopover(
                    anchorView: anchorView,
                    workingDirectoryOverride: baseRoot,
                    turnFilePaths: summary.files.map(\.path)
                )
            },
            onClose: { [weak self] in
                self?.diffReviewController = nil
            }
        )
        diffReviewController = controller
        controller.show(in: container.window)
    }

    private func openRemoteFileLink(
        workingDirectory: String,
        path: String,
        line: Int?,
        column: Int?,
        sandboxRoot: String? = nil,
        previewMarkdown: Bool = MarkdownPreviewPanel.isEnabled
    ) {
        guard !isClosed, let remote else { return }
        remoteFileOpenTask?.cancel()
        let service = sessionService
        let remoteName = remote.name

        remoteFileOpenTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, self?.isClosed == false else { return }
            let kind = WorkspaceFileLink.kind(forPath: path)
            let result: Result<AgentWorkspaceFileContent?, Error>
            do {
                result = .success(try await service.readWorkspaceFile(
                    workingDirectory: sandboxRoot ?? workingDirectory, path: path,
                    maxBytes: kind == .html ? 512 * 1024 : 256 * 1024
                ))
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled, !self.isClosed else { return }
            let file = try? result.get()
            if kind == .html, let file, !file.isBinary, !file.truncated,
               self.onOpenRemoteHTML?(self.id, file) == true { return }

            if previewMarkdown, WorkspaceFileLink.isMarkdown(path), let file, !file.isBinary, !file.truncated {
                self.remoteFilePreviewController?.close()
                self.markdownPreview?.close()
                let directory = (file.resolvedPath as NSString).deletingLastPathComponent
                self.markdownPreview = MarkdownPreviewPanel(
                    title: "\((path as NSString).lastPathComponent) · \(remoteName)", source: file.content,
                    in: self.container.window, agentHost: self.container,
                    onOpenFileLink: { [weak self] target in
                        let location = WorkspaceFileLink.parseLocation(fromDestination: target.destination, fragment: target.fragment)
                        let targetPath = target.isAbsolutePath ? target.filePath : (directory as NSString).appendingPathComponent(target.filePath)
                        self?.openRemoteFileLink(
                            workingDirectory: workingDirectory, path: targetPath, line: location.line, column: location.column,
                            sandboxRoot: sandboxRoot ?? target.sandboxRoot
                        )
                    },
                    openNormally: { [weak self] in
                        self?.openRemoteFileLink(
                            workingDirectory: workingDirectory, path: path, line: line, column: column,
                            sandboxRoot: sandboxRoot, previewMarkdown: false
                        )
                    }
                )
                return
            }

            let useEditor = sandboxRoot == nil && file?.isBinary == false && (kind == .text || kind == .unknown)
            let hints = useEditor ? self.onResolveRemoteNeovimHints?(self.id, remote.id) ?? [] : []
            if useEditor, let nvimResult = try? await service.openFileInHostNeovim(
                workingDirectory: workingDirectory,
                path: path,
                line: line,
                column: column,
                preferredPIDs: hints.map(\.pid)
            ), nvimResult.opened {
                guard !Task.isCancelled, !self.isClosed else { return }
                let matchedPID = nvimResult.matchedPreferredPID ?? nvimResult.pid
                if let matchedPID,
                   let targetPane = hints.first(where: { $0.pid == matchedPID })?.paneID
                {
                    self.onFocusRemotePane?(targetPane)
                }
                return
            }

            guard !Task.isCancelled, !self.isClosed else { return }

            self.remoteFilePreviewController?.close()
            let preview = AgentRemoteFilePreviewController(
                remoteName: remoteName,
                path: path,
                targetLine: line,
                typography: self.container.typography,
                previousFirstResponder: self.container.composerView.textView,
                onClose: { [weak self] in
                    self?.remoteFilePreviewController = nil
                }
            )
            self.remoteFilePreviewController = preview
            preview.show(in: self.container.window)

            switch result {
            case .success(let content?):
                preview.display(file: content)
            case .success(nil) where sandboxRoot != nil:
                preview.displayError("Sandbox file unavailable on \(remoteName). Ask the agent to save it in the workspace.")
            case .success(nil):
                preview.displayError("File not found on \(remoteName): \(path)")
            case .failure(let error):
                preview.displayError("Failed reading file from \(remoteName): \(error.localizedDescription)")
            }
        }
    }

    func refreshGitStatus() {
        guard !isClosed else { return }
        let cwd = state.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cwd.isEmpty else {
            cachedGitStatus = nil
            container.headerView.updateGitStatus(nil)
            return
        }
        gitStatusRefreshTask?.cancel()
        let service = sessionService
        gitStatusRefreshTask = Task { [weak self] in
            let next = try? await service.gitStatus(workingDirectory: cwd, includeRemotePRLookup: false)
            guard !Task.isCancelled, let self, !self.isClosed else { return }
            guard self.state.workingDirectory == cwd else { return }
            self.cachedGitStatus = next
            self.container.headerView.updateGitStatus(next)
        }
    }

    func openGitCommitPopover(
        anchorView: NSView,
        workingDirectoryOverride: String? = nil,
        turnFilePaths: [String] = []
    ) {
        guard !isClosed else { return }
        if let existing = gitCommitPopover, existing.isShown {
            existing.close()
            gitCommitPopover = nil
            return
        }
        modelPickerPopover?.close()
        subscriptionPanel?.close()
        lastSubscriptionDismissTime = 0
        contextUsagePopover?.close()
        lastContextUsageToggleDismissTime = 0
        permissionPickerPopover?.close()
        dismissEmbeddedCommandPalette(restoreFocus: false)
        dismissCompletion()

        let cwd = workingDirectoryOverride ?? state.workingDirectory
        let initial = cachedGitStatus ?? GitWorkingTreeStatus(isGitRepository: true, repoRoot: cwd)
        let popoverController = GitCommitPopoverController(
            sessionService: sessionService,
            workingDirectory: cwd,
            initialStatus: initial,
            threadID: state.threadID,
            preferredProviderID: state.providerID,
            isRemote: isRemote,
            turnFilePaths: turnFilePaths,
            onStatusUpdated: { [weak self] updated in
                guard let self, !self.isClosed else { return }
                self.cachedGitStatus = updated
                self.container.headerView.updateGitStatus(updated)
            },
            onActionCompleted: { [weak self] _ in
                self?.refreshGitStatus()
            },
            onClose: { [weak self] in
                self?.gitCommitPopover = nil
                self?.refreshGitStatus()
            }
        )
        gitCommitPopover = popoverController
        popoverController.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
    }

    private func closeAllPopovers() {
        cancelAllModelProbeTasks()
        gitStatusRefreshTask?.cancel()
        gitStatusRefreshTask = nil
        gitCommitPopover?.close()
        gitCommitPopover = nil
        remoteFileOpenTask?.cancel()
        remoteFileOpenTask = nil
        remoteFilePreviewController?.close()
        remoteFilePreviewController = nil
        modelPickerPopover?.close()
        subscriptionPanel?.close()
        lastSubscriptionDismissTime = 0
        contextUsagePopover?.close()
        lastContextUsageToggleDismissTime = 0
        permissionPickerPopover?.close()
        diffReviewController?.close(restoreFocus: false)
        diffReviewController = nil
        lastCommandPaletteButtonDismissTime = 0
        dismissEmbeddedCommandPalette(restoreFocus: false)
        dismissCompletion()
    }

    private func schedulePersistCurrentThread() {
        guard !isClosed, !state.turns.isEmpty else { return }
        persistTask?.cancel()
        let snapshot = state.snapshotForPersistence()
        let service = sessionService
        persistTask = Task {
            try? await service.saveThread(snapshot)
        }
    }

    func persistCurrentThreadNow() async {
        guard !state.turns.isEmpty else { return }
        let snapshot = state.snapshotForPersistence()
        try? await sessionService.saveThread(snapshot)
    }

    private func approvePending(kind preferredKind: AgentApprovalOptionKind) {
        guard let pending = state.pendingApprovals.first else { return }
        if preferredKind == .allowAlways, let exact = pending.options.first(where: { $0.kind == .allowAlways && $0.id == "allow_always" }) {
            respondToApproval(requestID: pending.id, decision: .selected(optionID: exact.id))
            return
        }
        if let option = pending.options.first(where: { $0.kind == preferredKind })
            ?? (preferredKind == .allowAlways ? pending.options.first(where: { $0.kind == .allowOnce }) : nil) {
            respondToApproval(requestID: pending.id, decision: .selected(optionID: option.id))
        } else if preferredKind == .rejectOnce {
            respondToApproval(requestID: pending.id, decision: .cancelled)
        }
    }

    private func isPreDeliveryInactiveSessionError(_ error: Error) -> Bool {
        guard let transportError = error as? AgentTransportError,
              transportError.kind == .closed
        else { return false }
        let message = transportError.message.lowercased()
        if message.contains("session is not active") || message.contains("no active session") {
            return true
        }
        return !isRemote && message.contains("not running")
    }

    private func reconnectSession() async {
        connect(forceReconnect: true)
        if let activeTask = connectTask {
            await activeTask.value
        }
    }

    private func ensureConnected() async {
        if let activeTask = connectTask {
            await activeTask.value
            if case .ready = state.connectionState, subscription != nil {
                return
            }
        }
        if case .ready = state.connectionState, subscription != nil {
            return
        }
        connect()
        if let activeTask = connectTask {
            await activeTask.value
        }
    }

    private func connect(forceReconnect: Bool = false) {
        guard !isClosed else { return }
        connectTask?.cancel()
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performConnect(forceReconnect: forceReconnect)
            if self.connectTaskID == taskID {
                self.connectTask = nil
            }
        }
        connectTaskID = taskID
        connectTask = task
    }

    func resolvedLaunchSpec(for providerID: NativeAgentProviderID) -> AgentProviderLaunchSpec? {
        var identityEnv: [String: String] = [
            "SANTTY_PANE_ID": id.uuidString,
            "SANTTY_THREAD_ID": state.threadID.uuidString,
        ]
        if isRemote { identityEnv["SANTTY_TARGET"] = "app:" + CLIControlServer.appID.uuidString }
        if isRemote,
           let remoteEntry = remoteProviderAvailability?.first(where: { $0.providerID == providerID })
        {
            return AgentProviderLaunchSpec(
                providerID: remoteEntry.providerID,
                displayName: remoteEntry.displayName,
                protocolKind: remoteEntry.protocolKind,
                executableName: remoteEntry.executableName,
                defaultArguments: remoteEntry.defaultArguments,
                executableOverridePath: remoteEntry.isManagedAdapter ? remoteEntry.resolvedExecutablePath : nil,
                extraEnvironment: identityEnv
            )
        }
        if let spec = settingsStore.launchSpec(for: providerID, isRemote: isRemote) {
            return spec.mergingExtraEnvironment(identityEnv)
        }
        return nil
    }

    private func performConnect(forceReconnect: Bool = false) async {
        guard !isClosed, !Task.isCancelled else { return }
        // Resolve before consuming the one-time history load. A missing profile must
        // leave the saved thread and resume ID intact for Reconnect.
        if let resolveRemoteService {
            state.markConnecting()
            prepareRemoteService(using: resolveRemoteService)
            await remoteServiceTask?.value
            guard !isClosed, !Task.isCancelled else { return }
        }
        if let unavailable = sessionService as? UnavailableRemoteAgentSessionService {
            state.apply(.error(message: unavailable.unavailableError().localizedDescription, recoverable: false))
            return
        }
        var skippedHistory = false
        if needsInitialThreadLoad {
            let id = state.threadID
            // A live local session already has the authoritative history, including unfinished turns.
            if !isRemote, resolvedLaunchSpec(for: state.providerID) != nil,
               let live = try? await sessionService.listRuntimeSessions().first(where: { $0.threadID == id }),
               live.providerID == state.providerID, case .ready = live.connectionState {
                skippedHistory = true
            }
            guard !isClosed, !Task.isCancelled, state.threadID == id else { return }
            needsInitialThreadLoad = false
            if skippedHistory {
                restoredServiceThreadID = id
            } else if let persisted = await loadPersistedThread(id: id) {
                guard !isClosed, !Task.isCancelled, state.threadID == id else { return }
                state.restore(from: persisted)
                pendingResumeSessionID = state.resumableNativeSessionID(for: state.providerID) ?? pendingResumeSessionID
                if let modelID = state.selectedModelID { pendingModelID = modelID }
                if let effort = state.selectedReasoningEffort { pendingReasoningEffort = effort }
                syncViews(immediate: true)
            }
        }
        if !isRemote, !skippedHistory, pendingModelID == nil, state.turns.isEmpty, pendingResumeSessionID == nil,
           let remembered = settingsStore.lastUsedModelSelection(for: state.providerID) {
            pendingModelID = remembered.modelID
            pendingReasoningEffort = pendingReasoningEffort ?? remembered.reasoningEffort
        }
        guard !isClosed, !Task.isCancelled else { return }
        if !forceReconnect, subscription != nil, subscribedThreadID == state.threadID, case .ready = state.connectionState {
            return
        }

        await unsubscribeFromService()
        guard !isClosed, !Task.isCancelled else { return }

        if let remote {
            // Probe which coding agents are installed on the remote Linux host so we can
            // automatically fall back from a missing Mac-default agent (e.g. `agy`) to an
            // installed remote agent (e.g. `codex`/`pi`), or surface a clear install guide.
            if let availability = try? await sessionService.listAvailableProviders(), !availability.isEmpty {
                guard !isClosed, !Task.isCancelled else { return }
                remoteProviderAvailability = availability
                SanttyAgentServiceRegistry.shared.recordRemoteProviders(availability, for: remote.id)
                let currentInstalled = availability.first(where: { $0.providerID == state.providerID })?.installed ?? true
                if !currentInstalled {
                    if state.providerID == .hermes, let entry = availability.first(where: { $0.providerID == .hermes }) {
                        state.apply(.error(message: entry.unavailableReason(on: remote.name), recoverable: false))
                        return
                    }
                    if state.turns.isEmpty, pendingResumeSessionID == nil {
                        if let firstInstalled = availability.first(where: \.installed) {
                            state.prepareProviderSwitch(to: firstInstalled.providerID)
                            pendingModelID = nil
                            pendingReasoningEffort = nil
                            syncViews(immediate: true)
                            onTitleChange?(id)
                            onStatePersistChange?(id)
                        } else {
                            let names = availability.map(\.executableName).joined(separator: ", ")
                            state.apply(.error(
                                message: "No supported coding agents found on \(remote.name). Install one on \(remote.name) (e.g. \(names)) and click Retry.",
                                recoverable: false
                            ))
                            return
                        }
                    } else if let missingEntry = availability.first(where: { $0.providerID == state.providerID }) {
                        let installedNames = availability.filter(\.installed).map(\.displayName).joined(separator: ", ")
                        let hint = installedNames.isEmpty
                            ? "Install '\(missingEntry.executableName)' on \(remote.name) and click Retry."
                            : "Press ⌘/ to switch to an installed agent on \(remote.name) (\(installedNames)), or install '\(missingEntry.executableName)'."
                        state.apply(.error(
                            message: "\(missingEntry.displayName) is not installed on \(remote.name). \(hint)",
                            recoverable: false
                        ))
                        return
                    }
                }
            }
        }

        guard let launchSpec = resolvedLaunchSpec(for: state.providerID) else {
            let name = settingsStore.descriptor(for: state.providerID)?.displayName ?? state.providerID.rawValue
            state.apply(.error(
                message: "No adapter configured for \(name).",
                recoverable: false
            ))
            return
        }

        state.markConnecting()

        do {
            // Only pass settled (non-optimistic) turns as initialThread so an in-flight
            // optimistic user turn awaiting ensureConnected() is never treated as interrupted.
            let initialThreadForEnsure: PersistedAgentThread? = {
                // Older daemons can stall reading a full history they just returned.
                guard restoredServiceThreadID != state.threadID else { return nil }
                let settledTurns = state.turns.filter { $0.id != pendingOptimisticTurn?.id }
                guard !settledTurns.isEmpty else { return nil }
                let full = state.snapshotForPersistence()
                if settledTurns.count == full.turns.count { return full }
                let settledIDs = Set(settledTurns.map(\.id))
                return PersistedAgentThread(
                    summary: full.summary,
                    providerBindings: full.providerBindings,
                    turns: full.turns.filter { settledIDs.contains($0.id) },
                    forkOrigin: full.forkOrigin
                )
            }()
            let ensureRequest = AgentSessionEnsureRequest(
                threadID: state.threadID,
                launchSpec: launchSpec,
                workingDirectory: state.workingDirectory,
                resumeSessionID: pendingResumeSessionID,
                modelID: pendingModelID,
                reasoningEffort: pendingReasoningEffort,
                permissionMode: state.permissionMode,
                initialThread: initialThreadForEnsure
            )
            // santtyd can retain a session even when startup fails before subscription.
            requestedSessionThreadID = ensureRequest.threadID
            let ensured = try await sessionService.ensureSession(ensureRequest)
            guard !isClosed, !Task.isCancelled else { return }

            let sub = try await sessionService.subscribeSession(
                threadID: ensured.threadID,
                epoch: ensured.epoch,
                afterSeq: ensured.latestSeq
            )
            guard !isClosed, !Task.isCancelled else {
                await sub.unsubscribe()
                return
            }

            self.subscription = sub
            self.subscribedThreadID = state.threadID
            self.currentEpoch = sub.initial.epoch
            self.lastSeenSeq = sub.initial.latestSeq

            if let snapshot = sub.initial.snapshot {
                applyRuntimeSnapshot(snapshot)
            } else {
                applyEnsureSnapshot(ensured)
                for env in sub.initial.replayedEvents {
                    handleIncomingEnvelope(env)
                }
            }

            eventTask = Task { @MainActor [weak self] in
                guard let self else { return }
                for await env in sub.events {
                    if Task.isCancelled || self.isClosed { break }
                    self.handleIncomingEnvelope(env)
                }
                if !Task.isCancelled, !self.isClosed, self.state.providerID == .hermes, self.state.core.isReady {
                    self.modelChange.finish()
                    self.state.apply(.disconnected(reason: "Hermes could not resume this session. Retry to reconnect."))
                }
            }

            resyncTask = Task { @MainActor [weak self] in
                guard let self else { return }
                for await payload in sub.resyncs {
                    if Task.isCancelled || self.isClosed { break }
                    if let snapshot = payload.snapshot {
                        self.currentEpoch = payload.epoch
                        self.lastSeenSeq = payload.latestSeq
                        self.applyRuntimeSnapshot(snapshot)
                    } else {
                        for env in payload.replayedEvents {
                            self.handleIncomingEnvelope(env)
                        }
                    }
                }
            }

            onTitleChange?(id)
            onStatePersistChange?(id)
        } catch {
            if !Task.isCancelled, !isClosed {
                if skippedHistory {
                    let id = state.threadID
                    let persisted = await loadPersistedThread(id: id)
                    guard !Task.isCancelled, !isClosed, state.threadID == id else { return }
                    if let persisted { state.restore(from: persisted) }
                }
                let message: String
                if state.providerID == .hermes {
                    message = "\(error.localizedDescription) Run hermes-acp --check or hermes-acp --setup on \(remote?.name ?? "this Mac"), then retry."
                } else if let remote,
                   let transportError = error as? AgentTransportError,
                   transportError.kind == .notInstalled
                {
                    let name = settingsStore.descriptor(for: state.providerID)?.displayName ?? state.providerID.rawValue
                    message = "\(name) is not installed on \(remote.name). Install it on \(remote.name) or press ⌘/ to switch to an installed agent."
                } else {
                    message = error.localizedDescription
                }
                state.apply(.error(message: message, recoverable: false))
                modelPickerPopover?.updateModels([], for: state.providerID, errorMessage: message)
            }
            await unsubscribeFromService()
        }
    }

    private func applyEnsureSnapshot(_ response: AgentSessionEnsureResponse) {
        currentEpoch = response.epoch
        lastSeenSeq = response.latestSeq
        applyRuntimeSnapshot(response.snapshot)
    }

    private func applyRuntimeSnapshot(_ snapshot: AgentThreadCoreState) {
        var effective = snapshot
        if let optimistic = pendingOptimisticTurn,
           !effective.turns.contains(where: { $0.id == optimistic.id }) {
            effective.turns.append(optimistic)
        }
        if isRemote {
            effective = remappingRemoteImagesToLocalCache(in: effective)
        }
        if effective.providerID == .hermes, !effective.isBusy, effective.hasPendingInteraction {
            watchModelChange()
        } else {
            modelChange.finish()
        }
        state.applyRuntimeSnapshot(effective)
        pendingResumeSessionID = snapshot.sessionID ?? state.resumableNativeSessionID(for: snapshot.providerID)
        rememberConfirmedModel()
        if !snapshot.availableModels.isEmpty {
            if !isRemote { settingsStore.cacheModels(snapshot.availableModels, for: snapshot.providerID) }
            modelPickerPopover?.updateModels(snapshot.availableModels, for: snapshot.providerID)
        }
    }

    private func rememberConfirmedModel() {
        pendingModelID = state.selectedModelID
        pendingReasoningEffort = state.selectedReasoningEffort
        if state.providerID != .hermes { modelChange.finish() }
        if state.providerID == .hermes, !isRemote, let model = state.selectedModelID {
            settingsStore.recordLastUsedModel(model, reasoningEffort: nil, for: .hermes)
        }
    }

    private func handleIncomingEnvelope(_ env: AgentSessionEventEnvelope) {
        if let currentEpoch, let lastSeenSeq, env.epoch == currentEpoch, env.seq <= lastSeenSeq {
            return
        }
        currentEpoch = env.epoch
        lastSeenSeq = env.seq
        let oldSessionID = state.sessionID
        var eventToApply = env.event
        if isRemote, case let .userTurnSubmitted(turnID, text, imagePaths, providerID, modelID) = eventToApply, !imagePaths.isEmpty {
            let mapped = imagePaths.map { mapOrFetchRemoteImagePath($0) }
            eventToApply = .userTurnSubmitted(
                turnID: turnID,
                text: text,
                imagePaths: mapped,
                providerID: providerID,
                modelID: modelID
            )
        }
        modelChange.receive(eventToApply, before: state.core)
        state.apply(eventToApply)
        if state.providerID == .hermes, !state.isBusy, state.core.hasPendingInteraction, !modelChange.isPending {
            watchModelChange()
        }
        switch env.event {
        case .permissionModeChanged:
            onStatePersistChange?(id)
        case .modelChanged, .sessionReady, .providerSwitched:
            rememberConfirmedModel()
            if case let .modelChanged(model, effort, updated) = env.event {
                if state.providerID != .hermes, !isRemote {
                    settingsStore.recordLastUsedModel(model, reasoningEffort: effort, for: state.providerID)
                }
                if updated != nil {
                    if !isRemote { settingsStore.cacheModels(state.availableModels, for: state.providerID) }
                    modelPickerPopover?.updateModels(state.availableModels, for: state.providerID)
                }
            }
            onStatePersistChange?(id)
        case .notice where state.providerID == .hermes:
            syncViews(immediate: true)
        default: break
        }
        if case let .sessionReady(_, _, _, _, models, _, _) = env.event, !models.isEmpty {
            if !isRemote { settingsStore.cacheModels(models, for: state.providerID) }
            modelPickerPopover?.updateModels(models, for: state.providerID)
        }
        if state.sessionID != oldSessionID {
            pendingResumeSessionID = state.sessionID
            onStatePersistChange?(id)
        }
    }

    // MARK: - Remote Attachment Upload & Local Thumbnail Cache

    private func uploadRemoteImageAttachments(
        localImagePaths: [String],
        attachments: [AgentPromptAttachment],
        wireText: String
    ) async throws -> (remoteImagePaths: [String], remoteAttachments: [AgentPromptAttachment], remoteWireText: String) {
        var uploadedByLocalPath: [String: AgentUploadedAttachment] = [:]
        for localPath in localImagePaths {
            let localURL = URL(fileURLWithPath: localPath).standardizedFileURL
            guard let data = try? Data(contentsOf: localURL, options: .mappedIfSafe),
                  !data.isEmpty,
                  data.count <= AgentImageAttachmentStore.maxArchiveBytes
            else { continue }
            if let uploaded = try await sessionService.uploadImageAttachment(
                data: data,
                filename: localURL.lastPathComponent
            ) {
                uploadedByLocalPath[localPath] = uploaded
                cacheRemoteAttachmentLocally(data: data, attachmentID: uploaded.attachmentID, remotePath: uploaded.path)
            }
        }

        let remoteImagePaths = localImagePaths.map { uploadedByLocalPath[$0]?.path ?? $0 }
        let remoteAttachments = attachments.map { att -> AgentPromptAttachment in
            guard att.isImage, let uploaded = uploadedByLocalPath[att.url.standardizedFileURL.path] else {
                return att
            }
            return AgentPromptAttachment(
                id: att.id,
                url: URL(fileURLWithPath: uploaded.path, isDirectory: false),
                displayName: att.displayName,
                isImage: true,
                mimeType: att.mimeType
            )
        }
        var updatedWireText = wireText
        for (localPath, uploaded) in uploadedByLocalPath {
            updatedWireText = updatedWireText.replacingOccurrences(of: localPath, with: uploaded.path)
        }
        return (remoteImagePaths, remoteAttachments, updatedWireText)
    }

    private func cacheRemoteAttachmentLocally(data: Data, attachmentID: String, remotePath: String) {
        guard let coreID = remote?.id else { return }
        let cacheDir = SanttyAgentServiceRegistry.remoteAttachmentCacheDirectory(for: coreID)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fileURL = cacheDir.appendingPathComponent(attachmentID)
            if !fm.fileExists(atPath: fileURL.path) {
                try data.write(to: fileURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
            fetchedRemoteAttachmentPaths[remotePath] = fileURL.path
        } catch {}
    }

    private func remappingRemoteImagesToLocalCache(in snapshot: AgentThreadCoreState) -> AgentThreadCoreState {
        guard isRemote else { return snapshot }
        var copy = snapshot
        for idx in copy.turns.indices where !copy.turns[idx].userImages.isEmpty {
            copy.turns[idx].userImages = copy.turns[idx].userImages.map { mapOrFetchRemoteImagePath($0) }
        }
        return copy
    }

    private func mapOrFetchRemoteImagePath(_ path: String) -> String {
        if let cached = fetchedRemoteAttachmentPaths[path], FileManager.default.fileExists(atPath: cached) {
            return cached
        }
        if FileManager.default.fileExists(atPath: path) {
            return path
        }
        guard let coreID = remote?.id else { return path }
        let fileName = (path as NSString).lastPathComponent
        if !fileName.isEmpty {
            let localCacheURL = SanttyAgentServiceRegistry.remoteAttachmentCacheDirectory(for: coreID)
                .appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: localCacheURL.path) {
                fetchedRemoteAttachmentPaths[path] = localCacheURL.path
                return localCacheURL.path
            }
        }
        if pendingRemoteAttachmentFetches.insert(path).inserted {
            let service = sessionService
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                defer { self.pendingRemoteAttachmentFetches.remove(path) }
                guard let fetched = try? await service.fetchImageAttachment(pathOrID: path) else { return }
                self.cacheRemoteAttachmentLocally(data: fetched.data, attachmentID: fetched.attachmentID, remotePath: path)
                if let cachedPath = self.fetchedRemoteAttachmentPaths[path] {
                    var updated = self.state.core
                    var mutated = false
                    for idx in updated.turns.indices {
                        if updated.turns[idx].userImages.contains(path) {
                            updated.turns[idx].userImages = updated.turns[idx].userImages.map { $0 == path ? cachedPath : $0 }
                            mutated = true
                        }
                    }
                    if mutated {
                        self.state.applyRuntimeSnapshot(updated)
                    }
                }
            }
        }
        return path
    }

    private func unsubscribeFromService() async {
        modelChange.finish()
        eventTask?.cancel()
        eventTask = nil
        resyncTask?.cancel()
        resyncTask = nil
        let oldSub = subscription
        subscription = nil
        subscribedThreadID = nil
        currentEpoch = nil
        lastSeenSeq = nil
        if let oldSub {
            await oldSub.unsubscribe()
        }
    }

    private func cancelUITasksAndUnsubscribe() async {
        connectTask?.cancel()
        connectTask = nil
        connectTaskID = nil
        promptTask?.cancel()
        promptTask = nil
        await unsubscribeFromService()
    }

    private func wireCallbacks() {
        container.onFocus = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
            self.focusComposerInput()
        }
        container.onFocusComposerFallback = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
            self.focusComposerInput(forceReactivate: true)
        }
        container.onTypographyChange = { [weak self] next in
            guard let self else { return }
            self.paneZoomScale = next.zoomScale
            self.onStatePersistChange?(self.id)
        }

        container.timelineView.onFork = { [weak self] turnID in
            self?.forkThread(throughTurnID: turnID)
        }
        container.timelineView.onOpenOrigin = { [weak self] in
            guard let self, let originSummary else { return }
            onFocusRequest?(id)
            onOpenRelatedThread?(originSummary)
        }
        container.timelineView.onFocusRequest = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
        }
        container.timelineView.onReturnFocusToComposer = { [weak self] in
            self?.focusComposerInput()
        }
        container.timelineView.onApprovalDecision = { [weak self] requestID, decision in
            self?.respondToApproval(requestID: requestID, decision: decision)
        }
        container.headerView.onRetry = { [weak self] in self?.connect(forceReconnect: true) }
        container.timelineView.onRetryConnection = { [weak self] in
            self?.connect()
        }
        container.timelineView.isRemote = isRemote
        container.timelineView.onOpenFileLink = { [weak self] link in
            guard let self else { return }
            if self.isRemote {
                let location = WorkspaceFileLink.parseLocation(fromDestination: link.destination, fragment: link.fragment)
                self.openRemoteFileLink(
                    workingDirectory: self.state.workingDirectory,
                    path: link.filePath,
                    line: location.line,
                    column: location.column,
                    sandboxRoot: link.sandboxRoot
                )
                return
            }
            guard let resolved = link.resolvedFileLink(relativeTo: self.state.workingDirectory) else { return }
            if let onOpenFileLink = self.onOpenFileLink {
                onOpenFileLink(self.id, resolved)
            } else {
                NSWorkspace.shared.open(resolved.fileURL)
            }
        }
        container.timelineView.onOpenTurnReview = { [weak self] summary, fileIndex in
            self?.openTurnDiffReview(summary: summary, initialFileIndex: fileIndex)
        }

        container.approvalPanelView.onFocusRequest = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
        }
        container.approvalPanelView.onReturnFocusToComposer = { [weak self] in
            self?.focusComposerInput()
        }
        container.approvalPanelView.onDecision = { [weak self] requestID, decision in
            self?.respondToApproval(requestID: requestID, decision: decision)
        }

        container.questionPanelView.onFocusRequest = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
        }
        container.questionPanelView.onReturnFocusToComposer = { [weak self] in
            self?.focusComposerInput()
        }
        container.questionPanelView.onResolution = { [weak self] requestID, resolution in
            self?.respondToQuestion(requestID: requestID, resolution: resolution)
        }

        container.headerView.onFocusRequest = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
        }
        container.headerView.onReturnFocusToComposer = { [weak self] in
            self?.focusComposerInput()
        }
        container.headerView.onGitActionTapped = { [weak self] anchorView in
            self?.openGitCommitPopover(anchorView: anchorView)
        }

        container.composerView.onFocusRequest = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
        }
        container.composerView.onReturnFocusToComposer = { [weak self] in
            self?.focusComposerInput()
        }
        container.composerView.onCommandPaletteDismiss = { [weak self] restoreFocus in
            guard let self else { return }
            if !restoreFocus {
                let anchorView = self.container.composerView.commandPaletteButtonAnchorView
                if !anchorView.isHidden, let window = anchorView.window {
                    let anchorRectInScreen = window.convertToScreen(anchorView.convert(anchorView.bounds, to: nil))
                    if anchorRectInScreen.contains(NSEvent.mouseLocation) {
                        self.lastCommandPaletteButtonDismissTime = CFAbsoluteTimeGetCurrent()
                    }
                }
            }
            self.dismissEmbeddedCommandPalette(restoreFocus: restoreFocus)
        }
        container.composerView.embeddedCommandPaletteView.onEmptyBackspace = { [weak self] in
            guard let self, case let .slashCommand(range, "") = self.paletteTrigger else { return false }
            self.dismissEmbeddedCommandPalette()
            let editor = self.container.composerView.textView
            if editor.selectedRange() == NSRange(location: NSMaxRange(range), length: 0),
               let token = Range(range, in: editor.string), editor.string[token] == "/" {
                editor.deleteBackward(nil)
            }
            return true
        }
        container.composerView.onCommandPalettePerformCommand = { [weak self] command in
            guard let self else { return }
            let trigger = self.paletteTrigger
            self.dismissEmbeddedCommandPalette(restoreFocus: true)
            if let trigger {
                let editor = self.container.composerView.textView
                let range = trigger.tokenRange
                guard AgentComposerTrigger.detect(
                    in: editor.string,
                    cursorUTF16Location: NSMaxRange(range),
                    editedRange: range,
                    slashTrigger: .anywhere
                ) == trigger else { return }
                editor.insertPaletteResult("", replacing: range)
            }
            command.perform()
        }
        container.composerView.onSend = { [weak self] text, attachments in
            self?.sendUserMessage(text, attachments: attachments)
        }
        container.composerView.onStop = { [weak self] in
            self?.cancelActiveTurn()
        }
        container.composerView.onNewSession = { [weak self] in
            self?.startNewSession()
        }
        container.composerView.onOpenCommandPalette = { [weak self] in
            self?.toggleComposerCommandsPalette()
        }
        container.composerView.onOpenCommandPaletteButton = { [weak self] in
            self?.toggleComposerCommandsPaletteFromButton()
        }
        container.composerView.onOpenModelPicker = { [weak self] in
            self?.openModelPicker()
        }
        container.composerView.onOpenSubscriptionUsage = { [weak self] in
            self?.openSubscriptionUsage()
        }
        container.composerView.onOpenContextUsage = { [weak self] in
            self?.openContextUsagePopover()
        }
        container.composerView.onOpenPermissionPicker = { [weak self] in
            self?.openPermissionPicker()
        }
        container.composerView.onCyclePermissionMode = { [weak self] in
            self?.cyclePermissionMode()
        }
        container.composerView.onHeightChange = { [weak self] in
            self?.container.needsLayout = true
        }

        container.composerView.textView.hasActiveCompletion = { [weak self] in
            self?.container.completionPanelView.isShown == true
        }
        container.composerView.textView.onCompletionMove = { [weak self] delta in
            self?.container.completionPanelView.moveSelection(by: delta)
        }
        container.composerView.textView.onCompletionAccept = { [weak self] in
            self?.container.completionPanelView.acceptCurrent() ?? false
        }
        container.composerView.textView.onCompletionDismiss = { [weak self] in
            self?.dismissCompletion()
        }
        container.composerView.textView.onPaletteTrigger = { [weak self] trigger in
            guard let self else { return }
            switch trigger {
            case let .slashCommand(_, query): self.openComposerCommandsPalette(initialQuery: query)
            case let .skillCommand(_, query): self.openComposerSkillsPalette(initialQuery: query)
            case let .fileMention(_, query): self.openComposerFilesPalette(initialQuery: query)
            }
            self.paletteTrigger = trigger
        }
        container.completionPanelView.onSelect = { [weak self] item in
            self?.applyCompletion(item)
        }

        container.composerView.textView.hasPendingApproval = { [weak self] in
            guard let self else { return false }
            return self.container.composerView.isShowingEmbeddedApproval
                || self.container.composerView.isShowingEmbeddedQuestion
        }
        container.composerView.textView.onApprovalKeyEvent = { [weak self] event in
            self?.handleApprovalKeyEvent(event) ?? false
        }
        container.composerView.textView.onApprovalMove = { [weak self] delta in
            guard let self else { return }
            if self.container.composerView.isShowingEmbeddedApproval {
                self.container.approvalPanelView.moveSelection(by: delta)
            } else if self.container.composerView.isShowingEmbeddedQuestion {
                self.container.questionPanelView.moveSelection(by: delta)
            }
        }
        container.composerView.textView.onApprovalSelectNumber = { [weak self] number in
            guard let self else { return false }
            if self.container.composerView.isShowingEmbeddedApproval {
                return self.container.approvalPanelView.activateOption(number: number)
            }
            if self.container.composerView.isShowingEmbeddedQuestion {
                return self.container.questionPanelView.activateOption(number: number)
            }
            return false
        }
        container.composerView.textView.onApprovalSubmit = { [weak self] in
            guard let self else { return }
            if self.container.composerView.isShowingEmbeddedApproval {
                self.container.approvalPanelView.submitSelected()
            } else if self.container.composerView.isShowingEmbeddedQuestion {
                self.container.questionPanelView.continueOrSubmit()
            }
        }
        container.composerView.textView.onApprovalSkip = { [weak self] in
            guard let self else { return }
            if self.container.composerView.isShowingEmbeddedApproval {
                self.container.approvalPanelView.skip()
            } else if self.container.composerView.isShowingEmbeddedQuestion {
                self.container.questionPanelView.skipCurrentOrCancel()
            }
        }

        container.composerView.textView.onApproveOnce = { [weak self] in
            self?.approvePending(kind: .allowOnce)
        }
        container.composerView.textView.onApproveAlways = { [weak self] in
            self?.approvePending(kind: .allowAlways)
        }
        container.composerView.textView.onRejectApproval = { [weak self] in
            self?.approvePending(kind: .rejectOnce)
        }
        container.composerView.textView.onScrollTimelinePage = { [weak self] fraction in
            self?.container.timelineView.scrollByPageFraction(fraction)
        }
        container.composerView.textView.onJumpTimelineBottom = { [weak self] in
            self?.container.timelineView.scrollToBottom(animated: true)
        }

        state.onChange = { [weak self] in
            self?.syncViews(immediate: false)
        }
        state.onNotableTransition = { [weak self] transition in
            guard let self, !self.isClosed else { return }
            switch transition {
            case .turnCompleted, .turnFailed:
                self.onStatePersistChange?(self.id)
                self.refreshGitStatus()
            case .waitingApproval, .waitingQuestion:
                break
            }
            self.onNotableTransition?(self.id, transition)
        }
    }

    private func invalidateFileIndex() async {
        await fileIndex.invalidate()
    }

    private func dismissCompletion() {
        completionSearchTask?.cancel()
        completionSearchTask = nil
        container.completionPanelView.close()
    }

    private func applyCompletion(_ item: AgentCompletionItem) {
        let textView = container.composerView.textView
        let range = textView.selectedRange()
        dismissCompletion()

        let nsText = textView.string as NSString
        guard range.location != NSNotFound, range.location + range.length <= nsText.length else { return }

        switch item.action {
        case let .insertText(insertion):
            textView.replaceCharacters(in: range, with: insertion)
            let newCaret = range.location + (insertion as NSString).length
            textView.setSelectedRange(NSRange(location: newCaret, length: 0))
            textView.didChangeText()
            focusComposerInput()
        case .builtInSessionsPicker:
            textView.replaceCharacters(in: range, with: "")
            textView.didChangeText()
            openSessionsPicker()
        case .builtInNewSession:
            textView.replaceCharacters(in: range, with: "")
            textView.didChangeText()
            startNewSession()
        case .builtInModelPicker:
            textView.replaceCharacters(in: range, with: "")
            textView.didChangeText()
            openModelPicker()
        case .builtInPermissionPicker:
            textView.replaceCharacters(in: range, with: "")
            textView.didChangeText()
            openPermissionPicker()
        case .builtInStopTurn:
            textView.replaceCharacters(in: range, with: "")
            textView.didChangeText()
            cancelActiveTurn()
        }
    }

    private func syncViews(immediate: Bool) {
        if blocksActions && !container.composerView.actionsBlocked {
            dismissEmbeddedCommandPalette(restoreFocus: false)
            dismissCompletion()
            modelPickerPopover?.close()
            permissionPickerPopover?.close()
        }
        container.headerView.update(state: state, notice: modelChange.notice)
        container.approvalPanelView.update(pendingApprovals: state.pendingApprovals)
        container.questionPanelView.update(pendingQuestions: state.pendingQuestions)
        container.composerView.actionsBlocked = blocksActions
        container.composerView.update(state: state)
        updateSubscriptionUsage()
        if let contextUsagePopover, contextUsagePopover.isShown {
            if let usage = state.contextUsage, usage.hasMeaningfulData {
                contextUsagePopover.update(usage: usage, typography: container.composerView.typography)
            } else {
                contextUsagePopover.close(restoreFocus: false)
            }
        }
        if originID != state.core.forkOrigin?.threadID { refreshForkOrigin() }
        container.timelineView.update(state: state, immediate: immediate)
        if immediate {
            container.needsLayout = true
        } else {
            container.setNeedsLayoutIfChromeChanged()
        }
        publishAgentStatusIfNeeded()
    }

    private func publishAgentStatusIfNeeded() {
        guard !isClosed else { return }
        let update = agentStatusUpdate
        if let last = lastPublishedAgentStatus, update.hasSameDisplayState(as: last) {
            return
        }
        lastPublishedAgentStatus = update
        onAgentStatusChange?(id, update)
    }

    private func resolvedAgentStatus() -> (AgentSessionDisplayState, String?) {
        if let pending = state.pendingApprovals.first {
            let trimmed = pending.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return (.waitingForUser, trimmed.isEmpty ? "Approval required" : "Approval required: \(trimmed)")
        }
        if let pendingQuestion = state.pendingQuestions.first {
            let prompt = (pendingQuestion.questions.first?.prompt ?? pendingQuestion.title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (.waitingForUser, prompt.isEmpty ? "Question waiting for answer" : "Question: \(prompt)")
        }
        if let lastTurn = state.turns.last {
            switch lastTurn.status {
            case .waitingApproval:
                return (.waitingForUser, "Approval required")
            case .running:
                let activeTool = lastTurn.items.reversed().compactMap { item -> String? in
                    guard case let .toolCall(call) = item,
                          call.status == .pending || call.status == .inProgress
                    else { return nil }
                    let trimmed = call.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }.first
                return (.running, activeTool)
            case let .failed(message):
                return (.failed, message)
            case .completed:
                break
            }
        }
        switch state.connectionState {
        case let .failed(message):
            return (.failed, message)
        case .connecting:
            return (.idle, "Connecting…")
        case .idle, .ready, .closed:
            return (.idle, lastAssistantSummary)
        }
    }
}
