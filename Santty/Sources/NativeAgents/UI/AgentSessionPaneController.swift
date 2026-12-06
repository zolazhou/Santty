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
    let approvalPanelView = AgentApprovalPanelView()
    let composerView = AgentComposerView()
    let completionPanelView = AgentComposerCompletionPanelView()

    private(set) var typography: AgentPaneTypography = .default
    var onFocus: (() -> Void)?
    var onFocusComposerFallback: (() -> Void)?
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
        addSubview(approvalPanelView)
        addSubview(composerView)
        addSubview(completionPanelView)
        addSubview(nameBadge)
        composerView.textView.onPerformFontKeyEquivalent = { [weak self] event in
            self?.performFontKeyEquivalent(event) ?? false
        }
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

    func applyTypography(_ next: AgentPaneTypography) {
        guard typography != next else { return }
        typography = next
        headerView.applyTypography(next)
        timelineView.applyTypography(next)
        approvalPanelView.applyTypography(next)
        composerView.applyTypography(next)
        completionPanelView.applyTypography(next)
        needsLayout = true
        layoutSubtreeIfNeeded()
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
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])
        if mods.isEmpty, event.charactersIgnoringModifiers == "i" {
            onFocusComposerFallback?()
            return
        }
        super.keyDown(with: event)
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
        let composerH: CGFloat
        if composerView.isCommandPaletteVisible {
            let maxAvailableForComposer = max(restingComposerH, contentBounds.height - headerH - 8)
            let maxPaletteH = max(0, maxAvailableForComposer - restingComposerH)
            composerH = min(
                composerView.preferredHeight(forWidth: contentBounds.width, maxPaletteHeight: maxPaletteH),
                maxAvailableForComposer
            )
        } else {
            composerH = restingComposerH
        }

        let approvalH: CGFloat = approvalPanelView.hasPendingApproval
            ? min(
                approvalPanelView.preferredHeight(forWidth: contentBounds.width),
                max(120, floor((contentBounds.height - headerH - restingComposerH) * 0.62))
            )
            : 0
        // Extend the timeline across the full pane height so scrolled content passes behind
        // both the frosted top header bar and bottom Composer/Approval overlay; reserve
        // clearance via top & bottom contentInsets.
        timelineView.frame = contentBounds
        composerView.frame = NSRect(
            x: contentBounds.minX,
            y: contentBounds.maxY - composerH,
            width: contentBounds.width,
            height: composerH
        )
        approvalPanelView.frame = NSRect(
            x: contentBounds.minX,
            y: composerView.frame.minY - approvalH,
            width: contentBounds.width,
            height: approvalH
        )
        timelineView.setTopContentInset(headerH)
        timelineView.setBottomContentInset(restingComposerH + approvalH)
        if completionPanelView.isShown {
            let col = AgentColumnMetrics.columnFrame(in: contentBounds.width, typography: typography)
            let anchorTopY = (approvalPanelView.hasPendingApproval ? approvalPanelView.frame.minY : composerView.frame.minY) - 6
            let availableAbove = max(44, anchorTopY - (contentBounds.minY + headerH + 8))
            let panelH = min(completionPanelView.preferredHeight, availableAbove)
            completionPanelView.frame = NSRect(
                x: contentBounds.minX + col.x,
                y: anchorTopY - panelH,
                width: col.width,
                height: panelH
            )
        }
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
        approvalPanelView.updateAppearance(isFloating: isFloating)
        composerView.updateAppearance(isFloating: isFloating)
        completionPanelView.updateAppearance()
    }
}

/// Production pure-AppKit Workspace Pane for interacting with a native coding agent
/// (Antigravity ACP, Codex app-server, Pi RPC, or registry/custom ACP adapters).
/// Supports local session history (`/sessions`) and idle Agent switching (`⌘⇧A` / `/agent`)
/// with automatic portable context handoff.
@MainActor
final class AgentSessionPaneController: PaneControlling {
    typealias AdapterFactory = @MainActor (NativeAgentProviderID) -> (any AgentProviderAdapter)?

    let id: PaneID
    let state: AgentThreadState
    let threadStore: AgentThreadStore
    private let container = AgentSessionHostView()
    private let adapterFactory: AdapterFactory

    private var adapter: (any AgentProviderAdapter)?
    private var eventTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var connectTaskID: UUID?
    private var promptTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private var modelPickerPopover: AgentModelPickerPopoverController?
    private var agentPickerPopover: AgentProviderPickerPopoverController?
    private var permissionPickerPopover: AgentPermissionPickerPopoverController?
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
            self.persistTask?.cancel()
            await self.persistCurrentThreadNow()
            await self.cancelAllAndShutdownAdapter()
        }
    )

    var hostView: NSView { container }
    var focusTargetView: NSView { container.composerView.textView }
    var fontSize: CGFloat { container.typography.baseFontSize }
    var providerID: NativeAgentProviderID { state.providerID }
    var isLive: Bool {
        if case .ready = state.connectionState { return true }
        return adapter != nil
    }
    var displayTitle: String {
        let name = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)?.displayName ?? state.providerID.rawValue
        let folder = URL(fileURLWithPath: state.workingDirectory).lastPathComponent
        return folder.isEmpty ? name : "\(name) · \(folder)"
    }
    var name: String? { didSet { container.nameBadge.name = name } }
    var workingDirectory: String { state.workingDirectory }

    var onFocusRequest: ((PaneID) -> Void)?
    var onTitleChange: ((PaneID) -> Void)?
    var onStatePersistChange: ((PaneID) -> Void)?
    var onProviderUsed: ((NativeAgentProviderID) -> Void)?
    var onNotableTransition: ((PaneID, AgentNotableTransition) -> Void)?
    var makeSessionsPalettePage: ((PaneID) -> CommandPalettePage)?

    var hasPresentedFloatingPicker: Bool {
        modelPickerPopover?.isShown == true
            || agentPickerPopover?.isShown == true
            || permissionPickerPopover?.isShown == true
            || container.composerView.isCommandPaletteVisible
    }

    init(
        id: PaneID = UUID(),
        providerID: NativeAgentProviderID,
        workingDirectory: String,
        threadID: UUID? = nil,
        resumeSessionID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        permissionMode: NativeAgentPermissionMode = .ask,
        threadStore: AgentThreadStore = .shared,
        adapterFactory: @escaping AdapterFactory = AgentSessionPaneController.defaultAdapterFactory
    ) {
        self.id = id
        self.threadStore = threadStore
        self.state = AgentThreadState(
            threadID: threadID ?? UUID(),
            providerID: providerID,
            workingDirectory: workingDirectory,
            permissionMode: permissionMode
        )
        self.needsInitialThreadLoad = (threadID != nil)
        self.pendingResumeSessionID = resumeSessionID
        self.pendingModelID = modelID
        self.pendingReasoningEffort = reasoningEffort
        self.adapterFactory = adapterFactory

        wireCallbacks()
        syncViews(immediate: true)
        updateAppearance()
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
        container.isFocused = isFocused
        container.isFloating = isFloating
        container.nameBadge.isFocused = isFocused
        if !isFocused {
            dismissEmbeddedCommandPalette(restoreFocus: false)
        }
        updateAppearance()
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
            workingDirectory: state.workingDirectory
        )
        let priorTurns = state.turns
        let turnID = UUID().uuidString
        state.beginUserTurn(turnID: turnID, text: submission.displayText, imagePaths: submission.imagePaths)
        container.timelineView.scrollToBottom(animated: false)

        promptTask?.cancel()
        promptTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.ensureConnected()
            guard !Task.isCancelled else { return }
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
            if let fromProvider = self.state.pendingHandoffFrom, !priorTurns.isEmpty {
                wireText = AgentContextHandoffBuilder.buildWirePrompt(
                    priorTurns: priorTurns,
                    fromProvider: fromProvider,
                    toProvider: self.state.providerID,
                    newUserMessage: submission.wireText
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
        workingDirectory: String
    ) -> (displayText: String, imagePaths: [String], wireText: String, resolvedAttachments: [AgentPromptAttachment]) {
        let extractedInline = AgentUserImageExtractor.extract(
            from: trimmedText,
            workingDirectory: workingDirectory
        )

        var imagePaths: [String] = []
        var seenImagePaths = Set<String>()
        var nonImageAttachments: [AgentPromptAttachment] = []
        var resolvedAttachments = attachments
        var existingAttachmentURLs = Set(attachments.map { $0.url.standardizedFileURL })

        for attachment in attachments {
            if attachment.isImage {
                let path = attachment.url.standardizedFileURL.path
                if seenImagePaths.insert(path).inserted {
                    imagePaths.append(path)
                }
            } else {
                nonImageAttachments.append(attachment)
            }
        }

        for inlinePath in extractedInline.imagePaths {
            if seenImagePaths.insert(inlinePath).inserted {
                imagePaths.append(inlinePath)
            }
            let url = URL(fileURLWithPath: inlinePath).standardizedFileURL
            if existingAttachmentURLs.insert(url).inserted {
                resolvedAttachments.append(AgentPromptAttachment(url: url, isImage: true))
            }
        }

        let displayText = composeUserPromptText(
            trimmedText: extractedInline.cleanedText,
            attachments: nonImageAttachments,
            workingDirectory: workingDirectory
        )
        let wireText = composeUserPromptText(
            trimmedText: trimmedText,
            attachments: attachments,
            workingDirectory: workingDirectory
        )
        return (displayText, imagePaths, wireText, resolvedAttachments)
    }

    private func handleDirectSlashCommand(_ trimmed: String) -> Bool {
        switch trimmed.lowercased() {
        case "/sessions":
            openSessionsPicker()
            return true
        case "/agent":
            openAgentPicker()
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

    func selectModel(_ modelID: String, reasoningEffort: String?) {
        pendingModelID = modelID
        pendingReasoningEffort = reasoningEffort
        state.updateModelSelection(modelID: modelID, reasoningEffort: reasoningEffort)
        onStatePersistChange?(id)
        if let adapter {
            Task {
                try? await adapter.setModel(modelID, reasoningEffort: reasoningEffort)
            }
        }
    }

    func selectPermissionMode(_ mode: NativeAgentPermissionMode) {
        state.updatePermissionMode(mode)
        onStatePersistChange?(id)
        if let adapter {
            Task { try? await adapter.setPermissionMode(mode) }
        }
    }

    func cyclePermissionMode() {
        let all = NativeAgentPermissionMode.allCases
        let currentIdx = all.firstIndex(of: state.permissionMode) ?? 0
        let next = all[(currentIdx + 1) % all.count]
        selectPermissionMode(next)
    }

    func openModelPicker() {
        if let existing = modelPickerPopover, existing.isShown {
            existing.close()
            return
        }
        guard !state.availableModels.isEmpty else {
            NSSound.beep()
            return
        }
        closeAllPopovers()
        let popover = AgentModelPickerPopoverController(
            models: state.availableModels,
            selectedModelID: state.selectedModelID ?? pendingModelID,
            selectedReasoningEffort: state.selectedReasoningEffort ?? pendingReasoningEffort,
            previousFirstResponder: container.composerView.textView,
            onCommit: { [weak self] modelID, reasoning in
                self?.selectModel(modelID, reasoningEffort: reasoning)
            },
            onClose: { [weak self] in
                self?.modelPickerPopover = nil
                self?.container.composerView.setModelPopoverOpen(false)
            }
        )
        modelPickerPopover = popover
        container.composerView.setModelPopoverOpen(true)
        popover.show(relativeTo: container.composerView.modelPickerAnchorView)
    }

    func openAgentPicker() {
        if let existing = agentPickerPopover, existing.isShown {
            existing.close()
            return
        }
        guard !state.isBusy else {
            NSSound.beep()
            return
        }
        closeAllPopovers()
        let popover = AgentProviderPickerPopoverController(
            providers: NativeAgentSettingsStore.shared.allAvailableDescriptors(),
            title: "Switch Agent",
            activeProviderID: state.providerID,
            previousFirstResponder: container.composerView.textView,
            restoreFocusOnSelect: true,
            onSelect: { [weak self] providerID in
                self?.switchProvider(to: providerID)
            },
            onClose: { [weak self] in
                self?.agentPickerPopover = nil
                self?.container.headerView.setAgentPopoverOpen(false)
            }
        )
        agentPickerPopover = popover
        container.headerView.setAgentPopoverOpen(true)
        popover.show(relativeTo: container.headerView.agentPickerAnchorView, preferredEdge: .maxY)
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
        let descriptor = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)
        let providerName = descriptor?.displayName ?? state.providerID.rawValue
        return AgentComposerCommandsPalettePage.makePage(
            providerName: providerName,
            isBusy: state.isBusy,
            availableCommands: state.availableCommands,
            makeSessionsPage: { [weak self] in
                self?.resolveSessionsPalettePage() ?? AgentSessionsPalettePage.emptyPlaceholder()
            },
            onOpenAgentPicker: { [weak self] in self?.openAgentPicker() },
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
        let descriptor = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)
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
        closeAllPopovers()
        let popover = AgentPermissionPickerPopoverController(
            currentMode: state.permissionMode,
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

    func switchProvider(to nextProvider: NativeAgentProviderID) {
        Task { @MainActor [weak self] in
            await self?.switchProviderAsync(to: nextProvider)
        }
    }

    func switchProviderAsync(to nextProvider: NativeAgentProviderID) async {
        guard !isClosed, !state.isBusy, nextProvider != state.providerID else { return }
        await persistCurrentThreadNow()
        await cancelAllAndShutdownAdapter()
        guard !isClosed else { return }

        needsInitialThreadLoad = false
        state.prepareProviderSwitch(to: nextProvider)
        onProviderUsed?(nextProvider)
        pendingResumeSessionID = state.resumableNativeSessionID(for: nextProvider)
        pendingModelID = nil
        pendingReasoningEffort = nil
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
        pendingResumeSessionID = nil
        pendingModelID = nil
        pendingReasoningEffort = nil
        needsInitialThreadLoad = false
        await cancelAllAndShutdownAdapter()
        guard !isClosed else { return }
        state.resetForNewThread()
        syncViews(immediate: true)
        if container.isFocused { focusComposerInput() }
        onTitleChange?(id)
        onStatePersistChange?(id)
        connect()
    }

    private func closeAllPopovers() {
        modelPickerPopover?.close()
        agentPickerPopover?.close()
        permissionPickerPopover?.close()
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
        guard !isClosed, !Task.isCancelled else { return }
        if adapter != nil, case .ready = state.connectionState {
            return
        }

        await teardownActiveAdapter()
        guard !isClosed, !Task.isCancelled else { return }

        guard let nextAdapter = adapterFactory(state.providerID) else {
            let name = NativeAgentSettingsStore.shared.descriptor(for: state.providerID)?.displayName ?? state.providerID.rawValue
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
                state.markNeedsHandoff(from: state.providerID)
            }
            if let modelID = result.selectedModelID { pendingModelID = modelID }
            if let effort = result.selectedReasoningEffort { pendingReasoningEffort = effort }
            if !state.turns.isEmpty {
                schedulePersistCurrentThread()
            }
            onTitleChange?(id)
            onStatePersistChange?(id)
        } catch {
            if !Task.isCancelled {
                state.apply(.error(message: error.localizedDescription, recoverable: false))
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

        container.headerView.onFocusRequest = { [weak self] in
            guard let self else { return }
            self.onFocusRequest?(self.id)
        }
        container.headerView.onReturnFocusToComposer = { [weak self] in
            self?.focusComposerInput()
        }
        container.headerView.onOpenAgentPicker = { [weak self] in
            self?.openAgentPicker()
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
        container.composerView.onOpenAgentPicker = { [weak self] in
            self?.openAgentPicker()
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
        container.completionPanelView.onLayoutNeeded = { [weak self] in
            self?.container.needsLayout = true
        }

        container.composerView.textView.hasPendingApproval = { [weak self] in
            self?.container.approvalPanelView.hasPendingApproval == true
        }
        container.composerView.textView.onApprovalMove = { [weak self] delta in
            self?.container.approvalPanelView.moveSelection(by: delta)
        }
        container.composerView.textView.onApprovalSelectNumber = { [weak self] number in
            self?.container.approvalPanelView.selectOption(number: number) ?? false
        }
        container.composerView.textView.onApprovalSubmit = { [weak self] in
            self?.container.approvalPanelView.submitSelected()
        }
        container.composerView.textView.onApprovalSkip = { [weak self] in
            self?.container.approvalPanelView.skip()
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
            guard let self else { return }
            switch transition {
            case .turnCompleted, .turnFailed:
                self.schedulePersistCurrentThread()
                self.onStatePersistChange?(self.id)
            case .waitingApproval:
                break
            }
            self.onNotableTransition?(self.id, transition)
        }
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
                let matches = await self.fileIndex.search(in: directory, query: query, limit: 20)
                guard !Task.isCancelled, self.activeCompletionTrigger == trigger else { return }
                let items = matches.map { path in
                    let fileName = (path as NSString).lastPathComponent
                    let parent = (path as NSString).deletingLastPathComponent
                    return AgentCompletionItem(
                        id: "file:\(path)",
                        title: fileName,
                        subtitle: parent.isEmpty ? nil : parent,
                        symbolName: "doc.text",
                        action: .insertText("@\(path) ")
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
        case .builtInAgentPicker:
            textView.replaceCharacters(in: range, with: "")
            textView.didChangeText()
            openAgentPicker()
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
        container.composerView.update(state: state)
        container.timelineView.update(state: state, immediate: immediate)
        container.needsLayout = true
    }
}
