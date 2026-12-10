import AppKit

/// Host container matching Santty's pane chrome (`ListPaneHostView` / `TerminalPaneHostView`):
/// vibrancy, corner radius, focus border, `PaneNameBadgeView`, and global dark appearance inheritance.
@MainActor
final class AgentSessionHostView: NSView, NSMenuItemValidation {
    private let vibrancyView = AppAppearanceDefaults.makeVibrancyView(
        tintViewAlpha: AppAppearanceDefaults.vibrancyTintAlpha
    )
    let nameBadge = PaneNameBadgeView()
    let headerView = AgentSessionHeaderView()
    let timelineView = AgentTimelineTableView()
    let composerView = AgentComposerView()
    var approvalPanelView: AgentApprovalPanelView { composerView.approvalPanelView }
    var questionPanelView: AgentQuestionPanelView { composerView.questionPanelView }
    var completionPanelView: AgentComposerCompletionPanelView { composerView.completionPanelView }

    private(set) var typography: AgentPaneTypography = .default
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
        layer?.masksToBounds = true
        addSubview(vibrancyView)
        addSubview(timelineView)
        addSubview(headerView)
        addSubview(composerView)
        addSubview(nameBadge)
        composerView.textView.onPerformFontKeyEquivalent = { [weak self] event in
            self?.performFontKeyEquivalent(event) ?? false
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
        timelineView.invalidateLayoutForContainerChange()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func layout() {
        super.layout()
        vibrancyView.frame = bounds
        let contentBounds = bounds.insetBy(dx: 2, dy: 2)

        // Full-width pinned top header bar (Directory -> Conversation Title + Agent badge)
        let headerH = headerView.preferredHeight
        headerView.frame = NSRect(
            x: contentBounds.minX,
            y: contentBounds.minY,
            width: contentBounds.width,
            height: headerH
        )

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
            let maxPaletteH = max(0, maxAvailableForComposer - restingComposerH)
            composerH = min(
                composerView.preferredHeight(forWidth: contentBounds.width, maxPaletteHeight: maxPaletteH),
                maxAvailableForComposer
            )
        } else if composerView.isShowingEmbeddedCompletion {
            let maxCompletionH = max(0, maxAvailableForComposer - restingComposerH)
            composerH = min(
                composerView.preferredHeight(forWidth: contentBounds.width, maxCompletionHeight: maxCompletionH),
                maxAvailableForComposer
            )
        } else {
            composerH = dockedComposerH
        }

        // Extend the timeline across the full pane height so scrolled content passes behind
        // both the frosted top header bar and bottom Composer overlay (including any embedded
        // permission approval, file picker, or command palette inside Composer's outer shell);
        // reserve clearance via contentInsets.
        timelineView.frame = contentBounds
        composerView.frame = NSRect(
            x: contentBounds.minX,
            y: contentBounds.maxY - composerH,
            width: contentBounds.width,
            height: composerH
        )
        timelineView.setTopContentInset(headerH)
        timelineView.setBottomContentInset(dockedComposerH)
        nameBadge.layout(in: self)
    }

    func updateAppearance() {
        vibrancyView.isHidden = !(AppAppearanceSettings.isWindowHidden || isFloating)
        vibrancyView.blendingMode = isFloating
            ? AppAppearanceDefaults.floatingPaneVibrancyBlendingMode
            : AppAppearanceDefaults.vibrancyBlendingMode
        vibrancyView.material = isFloating
            ? AppAppearanceDefaults.floatingPaneVibrancyMaterial
            : AppAppearanceDefaults.vibrancyMaterial
        let tintAlpha = isFloating
            ? AppAppearanceDefaults.floatingPaneVibrancyTintAlpha
            : AppAppearanceDefaults.vibrancyTintAlpha
        vibrancyView.subviews
            .first { $0.identifier == AppAppearanceDefaults.vibrancyTintIdentifier }?
            .layer?.backgroundColor = NSColor.black.withAlphaComponent(tintAlpha).cgColor
        layer?.cornerRadius = AppAppearanceSettings.paneCornerRadius
        layer?.borderWidth = isFocused ? AppAppearanceSettings.activePaneBorderWidth : 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = (isFocused ? AppAppearanceSettings.accentColor : NSColor.separatorColor).cgColor
            layer?.backgroundColor = NSColor.black.withAlphaComponent(AppAppearanceSettings.isWindowHidden ? 0 : 0.5).cgColor
        }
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
final class AgentSessionPaneController: PaneControlling {
    typealias AdapterFactory = @MainActor (NativeAgentProviderID) -> (any AgentProviderAdapter)?

    let id: PaneID
    let state: AgentThreadState
    let threadStore: AgentThreadStore
    private let settingsStore: NativeAgentSettingsStore
    private let container = AgentSessionHostView()
    private let adapterFactory: AdapterFactory
    private let fontSettingsDefaults: UserDefaults
    private var paneZoomScale: CGFloat = 1
    nonisolated(unsafe) private var fontSettingsObserver: NSObjectProtocol?

    private var adapter: (any AgentProviderAdapter)?
    private var eventTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var connectTaskID: UUID?
    private var promptTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private var turnGitBaselines: [String: AgentTurnGitTracker.Baseline] = [:]
    private var turnSummaryTasks: [String: Task<Void, Never>] = [:]
    private var modelPickerPopover: AgentModelPickerPopoverController?
    private var modelProbeTasks: [NativeAgentProviderID: Task<Void, Never>] = [:]
    private var permissionPickerPopover: AgentPermissionPickerPopoverController?
    private var diffReviewController: AgentTurnDiffReviewController?
    private let fileIndex = WorkspaceFileIndex()
    private var activeCompletionTrigger: AgentComposerTrigger?
    private var completionSearchTask: Task<Void, Never>?
    private var pendingResumeSessionID: String?
    private var pendingModelID: String?
    private var pendingReasoningEffort: String?
    private var needsInitialThreadLoad: Bool
    private var startedOnce = false
    private var isClosed = false
    private var isFocusingComposer = false
    private var lastPublishedAgentStatus: NativeAgentSessionUpdate?

    private(set) lazy var closeHandle: PaneCloseHandle = PaneCloseHandle(
        id: id,
        policy: .awaitedOwner,
        hasResources: { [weak self] in
            guard let self else { return false }
            return self.adapter != nil || self.connectTask != nil || self.promptTask != nil || !self.state.turns.isEmpty
        },
        operation: { [weak self] _ in
            guard let self else { return }
            self.isClosed = true
            self.closeAllPopovers()
            self.completionSearchTask?.cancel()
            await self.invalidateFileIndex()
            self.persistTask?.cancel()
            self.cancelTurnGitTracking()
            await self.persistCurrentThreadNow()
            await self.cancelAllAndShutdownAdapter()
        }
    )

    var hostView: NSView { container }
    var focusTargetView: NSView { container.composerView.textView }
    var fontSize: CGFloat { container.typography.baseFontSize }
    var zoomScale: CGFloat { paneZoomScale }
    var persistedZoomScale: CGFloat? {
        abs(paneZoomScale - 1) < 0.0001 ? nil : paneZoomScale
    }
    var providerID: NativeAgentProviderID { state.providerID }
    var isLive: Bool {
        if case .ready = state.connectionState { return true }
        return adapter != nil
    }
    var displayTitle: String {
        let name = settingsStore.descriptor(for: state.providerID)?.displayName ?? state.providerID.rawValue
        let folder = URL(fileURLWithPath: state.workingDirectory).lastPathComponent
        return folder.isEmpty ? name : "\(name) · \(folder)"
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
    var makeSessionsPalettePage: ((PaneID) -> CommandPalettePage)?

    var hasPresentedFloatingPicker: Bool {
        modelPickerPopover?.isShown == true
            || permissionPickerPopover?.isShown == true
            || diffReviewController?.isShown == true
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
        threadID: UUID? = nil,
        resumeSessionID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: NativeAgentPermissionMode? = nil,
        zoomScale: CGFloat? = nil,
        threadStore: AgentThreadStore = .shared,
        settingsStore: NativeAgentSettingsStore = .shared,
        fontSettingsDefaults: UserDefaults = .standard,
        adapterFactory: @escaping AdapterFactory = AgentSessionPaneController.defaultAdapterFactory
    ) {
        self.id = id
        self.threadStore = threadStore
        self.settingsStore = settingsStore
        self.fontSettingsDefaults = fontSettingsDefaults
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
            if threadID == nil, resumeSessionID == nil {
                return settingsStore.lastUsedModelSelection(for: providerID)
            }
            return nil
        }()
        self.pendingModelID = initialModelSelection?.modelID
        self.pendingReasoningEffort = initialModelSelection?.reasoningEffort ?? reasoningEffort
        self.adapterFactory = adapterFactory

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
        wireCallbacks()
        syncViews(immediate: true)
        updateAppearance()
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
    }

    static func defaultAdapterFactory(for providerID: NativeAgentProviderID) -> (any AgentProviderAdapter)? {
        NativeAgentSettingsStore.shared.makeAdapter(for: providerID)
    }

    var restorationSnapshot: SavedWorkspace.AgentSession {
        SavedWorkspace.AgentSession(
            providerID: state.providerID.rawValue,
            threadID: state.threadID,
            sessionID: state.sessionID ?? pendingResumeSessionID,
            modelID: state.selectedModelID ?? pendingModelID,
            reasoningEffort: state.selectedReasoningEffort ?? pendingReasoningEffort,
            permissionMode: state.permissionMode.rawValue
        )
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
        container.nameBadge.isFocused = isFocused
        if !isFocused {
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
        guard !state.isBusy else { return }

        onProviderUsed?(state.providerID)

        let submission = Self.prepareUserSubmission(
            trimmedText: trimmed,
            attachments: attachments,
            workingDirectory: state.workingDirectory,
            imageStore: threadStore.imageAttachmentStore
        )
        let priorTurns = state.turns
        let turnID = UUID().uuidString
        state.beginUserTurn(turnID: turnID, text: submission.displayText, imagePaths: submission.imagePaths)
        container.timelineView.scrollToBottom(animated: false)

        promptTask?.cancel()
        let workingDir = state.workingDirectory
        promptTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let baselineSnapshot = AgentTurnGitTracker.captureBaseline(workingDirectory: workingDir)
            await self.ensureConnected()
            let baseline = await baselineSnapshot
            guard !Task.isCancelled else { return }
            if let baseline {
                self.turnGitBaselines[turnID] = baseline
            }
            guard let activeAdapter = self.adapter, case .ready = self.state.connectionState else {
                let detail: String
                if case let .failed(reason) = self.state.connectionState {
                    detail = reason
                } else {
                    detail = "Agent is not connected."
                }
                self.state.apply(.error(message: detail, recoverable: true))
                return
            }

            let wireText: String
            if let handoff = self.state.pendingHandoff, !priorTurns.isEmpty {
                wireText = AgentContextHandoffBuilder.buildWirePrompt(
                    priorTurns: priorTurns,
                    fromProvider: handoff.fromProvider,
                    toProvider: self.state.providerID,
                    newUserMessage: submission.wireText,
                    mode: handoff.builderMode,
                    threadID: self.state.threadID
                )
            } else {
                wireText = submission.wireText
            }

            do {
                try await activeAdapter.sendPrompt(.init(
                    turnID: turnID,
                    text: wireText,
                    attachments: submission.resolvedAttachments
                ))
            } catch is CancellationError {
                // Handled by cancelTurn
            } catch {
                // Adapter already emits structured `.error` or `.disconnected` into `events`.
            }
        }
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
        guard let adapter else { return }
        Task {
            try? await adapter.cancelTurn()
        }
    }

    func respondToApproval(requestID: String, decision: AgentApprovalDecision) {
        guard let adapter else { return }
        Task {
            try? await adapter.respondToApproval(requestID: requestID, decision: decision)
        }
    }

    func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) {
        guard let adapter else { return }
        Task {
            try? await adapter.respondToQuestion(requestID: requestID, resolution: resolution)
        }
    }

    func selectModel(_ modelID: String, reasoningEffort: String?) {
        pendingModelID = modelID
        pendingReasoningEffort = reasoningEffort
        state.updateModelSelection(modelID: modelID, reasoningEffort: reasoningEffort)
        settingsStore.recordLastUsedModel(modelID, reasoningEffort: reasoningEffort, for: state.providerID)
        onStatePersistChange?(id)
        if let adapter {
            Task {
                try? await adapter.setModel(modelID, reasoningEffort: reasoningEffort)
            }
        }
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
        let allowed = state.availablePermissionModes
        guard !allowed.isEmpty else { return }
        let resolved = allowed.contains(mode) ? mode : (allowed.contains(.ask) ? .ask : allowed[0])
        state.updatePermissionMode(resolved)
        settingsStore.recordLastUsedPermissionMode(resolved, for: state.providerID)
        onStatePersistChange?(id)
        if let adapter {
            Task { try? await adapter.setPermissionMode(resolved) }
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
        if let existing = modelPickerPopover, existing.isShown {
            existing.close()
            return
        }
        let providers = settingsStore.allAvailableDescriptors()
        guard !providers.isEmpty || !state.availableModels.isEmpty else {
            NSSound.beep()
            return
        }
        closeAllPopovers()

        var modelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]] = [:]
        var rememberedByProvider: [NativeAgentProviderID: NativeAgentModelSelection] = [:]
        for provider in providers {
            let cached = settingsStore.cachedModels(for: provider.id)
            if !cached.isEmpty {
                modelsByProvider[provider.id] = cached
            }
            if let remembered = settingsStore.lastUsedModelSelection(for: provider.id) {
                rememberedByProvider[provider.id] = remembered
            }
        }
        if !state.availableModels.isEmpty {
            modelsByProvider[state.providerID] = state.availableModels
            settingsStore.cacheModels(state.availableModels, for: state.providerID)
        }

        let popover = AgentModelPickerPopoverController(
            providers: providers,
            activeProviderID: state.providerID,
            activeModelID: state.selectedModelID ?? pendingModelID,
            activeReasoningEffort: state.selectedReasoningEffort ?? pendingReasoningEffort,
            modelsByProvider: modelsByProvider,
            rememberedSelectionByProvider: rememberedByProvider,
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
        modelPickerPopover = popover
        container.composerView.setModelPopoverOpen(true)
        popover.show(relativeTo: container.composerView.modelPickerAnchorView)
    }

    private func probeModelsForPicker(_ providerID: NativeAgentProviderID) {
        guard !isClosed, modelProbeTasks[providerID] == nil else { return }
        if providerID == state.providerID {
            if !state.availableModels.isEmpty {
                settingsStore.cacheModels(state.availableModels, for: providerID)
                modelPickerPopover?.updateModels(state.availableModels, for: providerID)
                return
            }
            if case .connecting = state.connectionState {
                modelPickerPopover?.setProviderLoading(providerID, isLoading: true)
                return
            }
        }

        guard let probeAdapter = adapterFactory(providerID) else {
            let name = settingsStore.descriptor(for: providerID)?.displayName ?? providerID.rawValue
            modelPickerPopover?.updateModels([], for: providerID, errorMessage: "No adapter configured for \(name).")
            return
        }

        let workingDir = state.workingDirectory
        let permissionMode = state.permissionMode
        modelPickerPopover?.setProviderLoading(providerID, isLoading: true)

        modelProbeTasks[providerID] = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.modelProbeTasks.removeValue(forKey: providerID)
                }
            }
            var discoveredModels: [NativeAgentModelInfo] = []
            var failureMessage: String?
            do {
                let result = try await probeAdapter.startSession(.init(
                    workingDirectory: workingDir,
                    permissionMode: permissionMode
                ))
                discoveredModels = result.models
            } catch is CancellationError {
                await probeAdapter.stop()
                return
            } catch {
                failureMessage = error.localizedDescription
            }
            await probeAdapter.stop()
            guard let self, !self.isClosed, !Task.isCancelled else { return }
            if !discoveredModels.isEmpty {
                self.settingsStore.cacheModels(discoveredModels, for: providerID)
            }
            self.modelPickerPopover?.updateModels(
                discoveredModels,
                for: providerID,
                errorMessage: failureMessage
            )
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

    func openComposerSkillsPalette(initialQuery: String = "") {
        presentEmbeddedCommandPalette(makeSkillsPalettePage(), initialQuery: initialQuery)
    }

    func presentEmbeddedCommandPalette(_ page: CommandPalettePage, initialQuery: String = "") {
        guard !isClosed else { return }
        closeAllPopovers()
        container.composerView.showCommandPalette(page: page, initialQuery: initialQuery)
    }

    func dismissEmbeddedCommandPalette(restoreFocus: Bool = true) {
        guard container.composerView.isCommandPaletteVisible else { return }
        container.composerView.hideCommandPalette()
        container.layoutSubtreeIfNeeded()
        if restoreFocus {
            focusComposerInput(forceReactivate: true)
        }
    }

    func makeCommandsPalettePage() -> CommandPalettePage {
        let descriptor = settingsStore.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue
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
            onNewSession: { [weak self] in self?.startNewSession() },
            onStopTurn: { [weak self] in self?.cancelActiveTurn() },
            onInsertSlashCommand: { [weak self] text in
                self?.insertSlashCommandFromPalette(text)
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
                self?.insertSlashCommandFromPalette(text)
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
            threadStore: threadStore,
            beforeLoad: { [weak self] in
                await self?.persistCurrentThreadNow()
            },
            onSelectThread: { [weak self] summary in
                self?.loadThread(id: summary.id)
            },
            onDeleteThread: { [weak self] deletedThreadID in
                guard let self, self.state.threadID == deletedThreadID, !self.state.isBusy else { return }
                await self.startNewSessionAsync(saveCurrent: false)
            }
        )
    }

    func insertSlashCommandFromPalette(_ slashText: String) {
        let textView = container.composerView.textView
        textView.string = slashText
        let len = (slashText as NSString).length
        textView.setSelectedRange(NSRange(location: len, length: 0))
        textView.didChangeText()
    }

    func openPermissionPicker() {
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
        guard !isClosed, !state.isBusy, nextProvider != state.providerID else { return }
        await persistCurrentThreadNow()
        await cancelAllAndShutdownAdapter()
        guard !isClosed else { return }

        needsInitialThreadLoad = false
        state.prepareProviderSwitch(to: nextProvider)
        if let rememberedMode = settingsStore.lastUsedPermissionMode(for: nextProvider) {
            state.updatePermissionMode(rememberedMode)
        }
        onProviderUsed?(nextProvider)
        pendingResumeSessionID = state.resumableNativeSessionID(for: nextProvider)
        let targetSelection: NativeAgentModelSelection?
        if let modelID, !modelID.isEmpty {
            targetSelection = NativeAgentModelSelection(modelID: modelID, reasoningEffort: reasoningEffort)
            settingsStore.recordLastUsedModel(modelID, reasoningEffort: reasoningEffort, for: nextProvider)
        } else {
            targetSelection = settingsStore.lastUsedModelSelection(for: nextProvider)
        }
        pendingModelID = targetSelection?.modelID
        pendingReasoningEffort = targetSelection?.reasoningEffort
        if let targetSelection {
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

    func loadThread(id threadID: UUID) {
        Task { @MainActor [weak self] in
            await self?.loadThreadAsync(id: threadID)
        }
    }

    func loadThreadAsync(id threadID: UUID) async {
        guard !isClosed, !state.isBusy else { return }
        if threadID == state.threadID, !needsInitialThreadLoad {
            return
        }
        await persistCurrentThreadNow()
        guard let persisted = await threadStore.loadThread(id: threadID) else { return }
        await cancelAllAndShutdownAdapter()
        guard !isClosed else { return }

        needsInitialThreadLoad = false
        cancelTurnGitTracking()
        let previousCWD = state.workingDirectory
        state.restore(from: persisted)
        if state.workingDirectory != previousCWD {
            await fileIndex.invalidate()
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
            return settingsStore.lastUsedModelSelection(for: state.providerID)
        }()
        pendingResumeSessionID = nil
        pendingModelID = retainedModelSelection?.modelID
        pendingReasoningEffort = retainedModelSelection?.reasoningEffort
        needsInitialThreadLoad = false
        cancelTurnGitTracking()
        await cancelAllAndShutdownAdapter()
        guard !isClosed else { return }
        state.resetForNewThread()
        if let retainedModelSelection {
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

    private func cancelTurnGitTracking() {
        for task in turnSummaryTasks.values {
            task.cancel()
        }
        turnSummaryTasks.removeAll()
        turnGitBaselines.removeAll()
    }

    private func computeTurnChangesSummaryIfNeeded(forTurnID turnID: String) {
        guard let baseline = turnGitBaselines.removeValue(forKey: turnID) else { return }
        turnSummaryTasks[turnID]?.cancel()
        let currentThreadID = state.threadID
        turnSummaryTasks[turnID] = Task { @MainActor [weak self] in
            let summary = await AgentTurnGitTracker.computeSummary(from: baseline)
            guard let self, !self.isClosed, !Task.isCancelled else { return }
            self.turnSummaryTasks.removeValue(forKey: turnID)
            guard self.state.threadID == currentThreadID, let summary, !summary.isEmpty else { return }
            self.state.setTurnChangesSummary(summary, forTurnID: turnID)
            self.schedulePersistCurrentThread()
            self.onStatePersistChange?(self.id)
        }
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
            onClose: { [weak self] in
                self?.diffReviewController = nil
            }
        )
        diffReviewController = controller
        controller.show(in: container.window)
    }

    private func closeAllPopovers() {
        cancelAllModelProbeTasks()
        modelPickerPopover?.close()
        permissionPickerPopover?.close()
        diffReviewController?.close(restoreFocus: false)
        diffReviewController = nil
        dismissEmbeddedCommandPalette(restoreFocus: false)
        dismissCompletion()
    }

    private func schedulePersistCurrentThread() {
        guard !isClosed, !state.turns.isEmpty else { return }
        persistTask?.cancel()
        let snapshot = state.snapshotForPersistence()
        let store = threadStore
        persistTask = Task {
            try? await store.saveThread(snapshot)
        }
    }

    func persistCurrentThreadNow() async {
        guard !state.turns.isEmpty else { return }
        let snapshot = state.snapshotForPersistence()
        try? await threadStore.saveThread(snapshot)
    }

    private func approvePending(kind preferredKind: AgentApprovalOptionKind) {
        guard let pending = state.pendingApprovals.first else { return }
        if let option = pending.options.first(where: { $0.kind == preferredKind })
            ?? (preferredKind == .allowAlways ? pending.options.first(where: { $0.kind == .allowOnce }) : nil) {
            respondToApproval(requestID: pending.id, decision: .selected(optionID: option.id))
        } else if preferredKind == .rejectOnce {
            respondToApproval(requestID: pending.id, decision: .cancelled)
        }
    }

    private func ensureConnected() async {
        if let activeTask = connectTask {
            await activeTask.value
            if case .ready = state.connectionState, adapter != nil {
                return
            }
        }
        if case .ready = state.connectionState, adapter != nil {
            return
        }
        connect()
        if let activeTask = connectTask {
            await activeTask.value
        }
    }

    private func connect() {
        guard !isClosed else { return }
        connectTask?.cancel()
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performConnect()
            if self.connectTaskID == taskID {
                self.connectTask = nil
            }
        }
        connectTaskID = taskID
        connectTask = task
    }

    private func performConnect() async {
        guard !isClosed, !Task.isCancelled else { return }
        if needsInitialThreadLoad {
            needsInitialThreadLoad = false
            if let persisted = await threadStore.loadThread(id: state.threadID) {
                state.restore(from: persisted)
                pendingResumeSessionID = state.resumableNativeSessionID(for: state.providerID) ?? pendingResumeSessionID
                if let modelID = state.selectedModelID { pendingModelID = modelID }
                if let effort = state.selectedReasoningEffort { pendingReasoningEffort = effort }
                syncViews(immediate: true)
            }
        }
        if pendingModelID == nil, state.turns.isEmpty, pendingResumeSessionID == nil,
           let remembered = settingsStore.lastUsedModelSelection(for: state.providerID) {
            pendingModelID = remembered.modelID
            pendingReasoningEffort = pendingReasoningEffort ?? remembered.reasoningEffort
        }
        guard !isClosed, !Task.isCancelled else { return }
        if adapter != nil, case .ready = state.connectionState {
            return
        }

        await teardownActiveAdapter()
        guard !isClosed, !Task.isCancelled else { return }

        guard let nextAdapter = adapterFactory(state.providerID) else {
            let name = settingsStore.descriptor(for: state.providerID)?.displayName ?? state.providerID.rawValue
            state.apply(.error(
                message: "No adapter configured for \(name).",
                recoverable: false
            ))
            return
        }

        self.adapter = nextAdapter
        state.markConnecting()

        eventTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await event in nextAdapter.events {
                if Task.isCancelled { break }
                let oldSessionID = self.state.sessionID
                self.state.apply(event)
                if case let .sessionReady(_, _, _, _, models, _, _) = event, !models.isEmpty {
                    self.settingsStore.cacheModels(models, for: self.state.providerID)
                    self.modelPickerPopover?.updateModels(models, for: self.state.providerID)
                }
                if self.state.sessionID != oldSessionID {
                    self.pendingResumeSessionID = self.state.sessionID
                    self.onStatePersistChange?(self.id)
                }
            }
        }

        do {
            let result = try await nextAdapter.startSession(.init(
                workingDirectory: state.workingDirectory,
                resumeSessionID: pendingResumeSessionID,
                suppressHistoryReplay: !state.turns.isEmpty,
                modelID: pendingModelID,
                reasoningEffort: pendingReasoningEffort,
                permissionMode: state.permissionMode
            ))
            pendingResumeSessionID = result.sessionID
            if result.didFallbackToNewSession, !state.turns.isEmpty {
                state.markNeedsHandoff(from: state.pendingHandoff?.fromProvider ?? state.providerID)
            }
            if let modelID = result.selectedModelID {
                pendingModelID = modelID
                pendingReasoningEffort = result.selectedReasoningEffort
            } else if let effort = result.selectedReasoningEffort {
                pendingReasoningEffort = effort
            }
            if !result.models.isEmpty {
                settingsStore.cacheModels(result.models, for: state.providerID)
                modelPickerPopover?.updateModels(result.models, for: state.providerID)
            }
            if !state.turns.isEmpty {
                schedulePersistCurrentThread()
            }
            onTitleChange?(id)
            onStatePersistChange?(id)
        } catch {
            if !Task.isCancelled {
                state.apply(.error(message: error.localizedDescription, recoverable: false))
                modelPickerPopover?.updateModels([], for: state.providerID, errorMessage: error.localizedDescription)
            }
            await teardownActiveAdapter()
        }
    }

    private func teardownActiveAdapter() async {
        let oldAdapter = adapter
        adapter = nil
        if let oldAdapter {
            await oldAdapter.stop()
        }
        eventTask?.cancel()
        eventTask = nil
    }

    private func cancelAllAndShutdownAdapter() async {
        connectTask?.cancel()
        connectTask = nil
        connectTaskID = nil
        promptTask?.cancel()
        promptTask = nil
        await teardownActiveAdapter()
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
        container.timelineView.onRetryConnection = { [weak self] in
            self?.connect()
        }
        container.timelineView.onOpenFileLink = { [weak self] link in
            guard let self, let resolved = link.resolvedFileLink(relativeTo: self.state.workingDirectory) else { return }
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

        container.composerView.onFocusRequest = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
        }
        container.composerView.onReturnFocusToComposer = { [weak self] in
            self?.focusComposerInput()
        }
        container.composerView.onCommandPaletteDismiss = { [weak self] restoreFocus in
            self?.dismissEmbeddedCommandPalette(restoreFocus: restoreFocus)
        }
        container.composerView.onCommandPalettePerformCommand = { [weak self] command in
            self?.dismissEmbeddedCommandPalette(restoreFocus: true)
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
        container.composerView.onOpenModelPicker = { [weak self] in
            self?.openModelPicker()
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
        container.composerView.textView.onTextOrSelectionChange = { [weak self] in
            self?.refreshComposerCompletion()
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
            case let .turnCompleted(turnID, _):
                self.computeTurnChangesSummaryIfNeeded(forTurnID: turnID)
                self.schedulePersistCurrentThread()
                self.onStatePersistChange?(self.id)
            case let .turnFailed(turnID, _):
                if let turnID {
                    self.computeTurnChangesSummaryIfNeeded(forTurnID: turnID)
                }
                self.schedulePersistCurrentThread()
                self.onStatePersistChange?(self.id)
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
        activeCompletionTrigger = nil
        container.completionPanelView.close()
    }

    private func refreshComposerCompletion() {
        let textView = container.composerView.textView
        let caret = textView.selectedRange().location
        guard let trigger = AgentComposerTrigger.detect(in: textView.string, cursorUTF16Location: caret) else {
            dismissCompletion()
            return
        }
        activeCompletionTrigger = trigger
        switch trigger {
        case let .slashCommand(range, query):
            completionSearchTask?.cancel()
            dismissCompletion()
            let nsText = textView.string as NSString
            if range.location != NSNotFound, range.location + range.length <= nsText.length {
                textView.replaceCharacters(in: range, with: "")
                textView.setSelectedRange(NSRange(location: range.location, length: 0))
                textView.onTextHeightChange?()
            }
            openComposerCommandsPalette(initialQuery: query)
        case let .skillCommand(range, query):
            completionSearchTask?.cancel()
            dismissCompletion()
            let nsText = textView.string as NSString
            if range.location != NSNotFound, range.location + range.length <= nsText.length {
                textView.replaceCharacters(in: range, with: "")
                textView.setSelectedRange(NSRange(location: range.location, length: 0))
                textView.onTextHeightChange?()
            }
            openComposerSkillsPalette(initialQuery: query)
        case let .fileMention(_, query):
            completionSearchTask?.cancel()
            let directory = state.workingDirectory
            completionSearchTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let matches = await self.fileIndex.searchEntries(
                    in: directory,
                    query: query,
                    limit: 25,
                    includeDirectories: true
                )
                guard !Task.isCancelled, self.activeCompletionTrigger == trigger else { return }
                let items = matches.map { entry in
                    let displayName = (entry.path as NSString).lastPathComponent
                    let parent = (entry.path as NSString).deletingLastPathComponent
                    let insertion = entry.isDirectory ? "@\(entry.path)/ " : "@\(entry.path) "
                    return AgentCompletionItem(
                        id: "\(entry.isDirectory ? "dir" : "file"):\(entry.path)",
                        title: entry.isDirectory ? "\(displayName)/" : displayName,
                        subtitle: parent.isEmpty ? nil : parent,
                        symbolName: entry.isDirectory ? "folder" : "doc.text",
                        action: .insertText(insertion)
                    )
                }
                self.container.completionPanelView.update(items: items)
            }
        }
    }

    private func applyCompletion(_ item: AgentCompletionItem) {
        let textView = container.composerView.textView
        let range = activeCompletionTrigger?.tokenRange ?? NSRange(location: textView.selectedRange().location, length: 0)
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
        container.headerView.update(state: state)
        container.approvalPanelView.update(pendingApprovals: state.pendingApprovals)
        container.questionPanelView.update(pendingQuestions: state.pendingQuestions)
        container.composerView.update(state: state)
        container.timelineView.update(state: state, immediate: immediate)
        container.needsLayout = true
        publishAgentStatusIfNeeded()
    }

    private func publishAgentStatusIfNeeded() {
        guard !isClosed else { return }
        let update = agentStatusUpdate
        guard update != lastPublishedAgentStatus else { return }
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
