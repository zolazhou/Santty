import PhotosUI
import SanttyAgentClient
import SwiftUI
import UIKit

/// Screen 04: NativeAgent Pane detail aligned with macOS Native Agent's timeline
/// (grouped activity steps, `Worked for Xs` collapsible work phases, structured
/// markdown/code/table/Q&A/plan/handoff/footer/changes cards) and unified
/// Agent + Model + Thinking Level switcher in the composer.
struct MobileAgentPaneView: View {
    struct FilePreviewRequest: Identifiable {
        let id = UUID()
        let link: MarkdownFileLink
    }

    struct MermaidPreviewRequest: Identifiable {
        let id = UUID()
        let source: String
    }

    struct ImagePreviewRequest: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    private struct ActiveComposerPalette: Identifiable {
        let id = UUID()
        let page: MobileComposerPalettePage
        let initialQuery: String
        let trigger: AgentComposerTrigger?
    }

    let hostController: HostConnectionController
    let initialThreadID: UUID
    let initialProviderID: NativeAgentProviderID
    let initialWorkingDirectory: String
    let displayTitle: String?
    let breadcrumb: String
    private let onClosed: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(SanttyMobileAppStore.self) private var store: SanttyMobileAppStore?
    @State private var controller: MobileAgentPaneController
    @State private var composerText = ""
    @State private var composerTextController = MobileComposerTextController()
    @State private var activeComposerPalette: ActiveComposerPalette?
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var pendingUploads: [(attachment: AgentUploadedAttachment, preview: UIImage)] = []
    @State private var isUploadingPhoto = false
    @State private var expandedRowIDs: Set<String> = []
    @State private var showCloseConfirmation = false
    @State private var showThreadsSheet = false
    @State private var showModelPicker = false
    @State private var showContextUsage = false
    @State private var showSubscriptionUsage = false
    @State private var activeDiffDestination: MobileTurnDiffDestination?
    @State private var activeFilePreview: FilePreviewRequest?
    @State private var activeMermaidPreview: MermaidPreviewRequest?
    @State private var activeImagePreview: ImagePreviewRequest?
    @State private var autoScroll = TimelineAutoScrollController()
    @State private var jumpToBottomNonce = 0

    init(
        hostController: HostConnectionController,
        threadID: UUID,
        providerID: NativeAgentProviderID,
        workingDirectory: String,
        displayTitle: String? = nil,
        breadcrumb: String = "",
        split: MobileAgentPaneTarget? = nil,
        onNewPane: ((NativeAgentProviderID, String) -> Void)? = nil,
        onClosed: @escaping () -> Void
    ) {
        self.onClosed = onClosed
        self.hostController = hostController
        self.initialThreadID = threadID
        self.initialProviderID = providerID
        self.initialWorkingDirectory = workingDirectory
        self.displayTitle = displayTitle
        self.breadcrumb = breadcrumb
        self._controller = State(
            initialValue: MobileAgentPaneController(
                hostController: hostController,
                threadID: threadID,
                providerID: providerID,
                workingDirectory: workingDirectory,
                split: split,
                onNewPane: onNewPane
            )
        )
    }

    #if DEBUG
    init(
        controller: MobileAgentPaneController,
        displayTitle: String? = nil,
        breadcrumb: String = "",
        initialExpandedRowIDs: Set<String> = [],
        autoScroll: TimelineAutoScrollController = TimelineAutoScrollController()
    ) {
        self.onClosed = {}
        self.hostController = controller.hostController
        self.initialThreadID = controller.threadID
        self.initialProviderID = controller.providerID
        self.initialWorkingDirectory = controller.workingDirectory
        self.displayTitle = displayTitle
        self.breadcrumb = breadcrumb
        self._controller = State(initialValue: controller)
        self._expandedRowIDs = State(initialValue: initialExpandedRowIDs)
        self._autoScroll = State(initialValue: autoScroll)
    }
    #endif

    private var providerDisplayName: String {
        if let builtIn = NativeAgentProviderDescriptor.builtIn(for: controller.providerID) {
            return builtIn.displayName
        }
        return controller.providerID.rawValue.capitalized
    }

    private var navTitle: String {
        if let displayTitle, !displayTitle.isEmpty { return displayTitle }
        return providerDisplayName
    }

    private var flattenedRows: [AgentTimelineRow] {
        AgentTimelineRow.flatten(
            turns: controller.state.turns,
            expandedRowIDs: expandedRowIDs
        )
    }

    private var modelPillPrimaryText: String {
        if let model = controller.state.selectedModelInfo {
            return model.displayName
        }
        if !controller.state.availableModels.isEmpty {
            return "Select Model"
        }
        if case .connecting = controller.state.connectionState {
            return "\(providerDisplayName) · Loading…"
        }
        return providerDisplayName
    }

    private var modelPillReasoningText: String? {
        guard let model = controller.state.selectedModelInfo else { return nil }
        guard let effort = controller.state.selectedReasoningEffort ?? model.defaultReasoningID,
              !effort.isEmpty else { return nil }
        return NativeAgentReasoningOption.displayLabel(for: effort)
    }

    private var isRegularLayout: Bool {
        MobileLayoutMode.resolve(horizontalSizeClass: horizontalSizeClass) == .regular
    }

    private var slashPaletteTrigger: ComposerSlashPaletteTrigger {
        store?.composerSettings.slashPaletteTrigger ?? .atStart
    }

    private var showsPaletteButton: Bool {
        store?.composerSettings.showsPaletteButton ?? true
    }

    private var composerPlaceholder: String {
        if slashPaletteTrigger == .manual {
            return "Ask \(providerDisplayName) anything, @ files, $ skills"
        }
        return "Ask \(providerDisplayName) anything, @ files, / actions, $ skills"
    }

    var body: some View {
        ZStack {
            timelineScrollView

            if activeComposerPalette != nil {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture {
                        dismissComposerPalette(restoreFocus: true)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .mobileUnifiedCanvasBackground()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            floatingBottomOverlay
        }
        .mobilePaneNavigationHeader(
            title: navTitle,
            subtitle: breadcrumb,
            isRegularLayout: isRegularLayout
        )
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        toggleComposerCommandsPalette()
                    } label: {
                        Label("Command Palette", systemImage: "command")
                    }

                    if controller.canStartNewThread {
                        Button(action: startNewThread) {
                            Label(controller.onNewPane == nil ? "New Agent Thread" : "New Native Agent Pane",
                                  systemImage: "plus.bubble")
                        }
                    }

                    Button {
                        showThreadsSheet = true
                    } label: {
                        Label("Sessions & History", systemImage: "clock.arrow.circlepath")
                    }

                    Button {
                        showModelPicker = true
                        Task { await controller.refreshProviderAvailability() }
                    } label: {
                        Label("Agent & Model…", systemImage: "cpu")
                    }
                    .disabled(controller.blocksActions)

                    if controller.state.subscriptionUsage != nil {
                        Button {
                            showSubscriptionUsage = true
                        } label: {
                            Label("Subscription Quota", systemImage: "chart.bar.fill")
                        }
                    }

                    if !controller.blocksActions && !controller.state.availablePermissionModes.isEmpty {
                        Menu {
                            ForEach(controller.state.availablePermissionModes, id: \.self) { mode in
                                Button {
                                    Task { await controller.setPermissionMode(mode) }
                                } label: {
                                    HStack {
                                        Text(mode.displayName)
                                        if mode == controller.state.permissionMode {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Label(
                                "Permission: \(controller.state.permissionMode.displayName)",
                                systemImage: permissionSymbol(for: controller.state.permissionMode)
                            )
                        }
                    }

                    if controller.state.isBusy && !controller.blocksActions {
                        Divider()
                        Button(role: .destructive) {
                            Task { await controller.cancelTurn() }
                        } label: {
                            Label("Stop Current Turn", systemImage: "stop.circle")
                        }
                    }

                    Divider()
                    Button(role: .destructive) {
                        showCloseConfirmation = true
                    } label: {
                        Label("Close Agent Session…", systemImage: "xmark.circle")
                    }
                    .disabled(!controller.canCloseSession)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Agent Options")
            }
        }
        .disabled(controller.isClosing)
        .confirmationDialog("Close Agent Session?", isPresented: $showCloseConfirmation, titleVisibility: .visible) {
            Button("Close Session", role: .destructive) {
                Task {
                    if await controller.closeSession() { onClosed() }
                }
            }
        } message: {
            Text("This stops the agent on the host for everyone, including any running turn. Saved history is kept. Go back to leave it running.")
        }
        .onAppear {
            controller.attachIfNeeded()
        }
        .onChange(of: hostController.connectionGeneration) {
            controller.attachIfNeeded()
        }
        .onChange(of: controller.blocksActions) {
            if controller.blocksActions {
                activeComposerPalette = nil
                showModelPicker = false
                showThreadsSheet = false
            }
        }
        .onChange(of: controller.threadID) {
            activeComposerPalette = nil
        }
        .onDisappear {
            activeComposerPalette = nil
            composerTextController.blur()
            controller.detach()
        }
        .sheet(isPresented: $showThreadsSheet) {
            AgentThreadsSheet(
                hostController: hostController,
                workingDirectory: controller.workingDirectory,
                allowsCreation: controller.canStartNewThread,
                onSelectThread: { summary in
                    expandedRowIDs.removeAll()
                    controller.switchThread(to: summary)
                },
                onCreateThread: { providerID, cwd in
                    expandedRowIDs.removeAll()
                    controller.startNewThread(providerID: providerID, workingDirectory: cwd)
                }
            )
        }
        .sheet(isPresented: $showModelPicker) {
            MobileAgentModelPickerSheet(
                hostName: hostController.host.name,
                providers: controller.pickerProviders,
                activeProviderID: controller.state.providerID,
                activeModelID: controller.state.selectedModelID,
                activeReasoningEffort: controller.state.selectedReasoningEffort,
                permissionMode: controller.state.permissionMode,
                availablePermissionModes: controller.state.availablePermissionModes,
                modelsByProvider: controller.serverModelsByProvider,
                favoriteKeys: controller.favoriteModelKeys,
                probingProviders: controller.probingProviders,
                probeErrorsByProvider: controller.probeErrorsByProvider,
                rememberedSelectionByProvider: controller.rememberedSelectionByProvider,
                unavailableReasonByProvider: controller.unavailableReasonByProvider,
                isBusy: controller.state.isBusy,
                isConnecting: {
                    if case .connecting = controller.state.connectionState { return true }
                    return false
                }(),
                onRequestProbeProvider: { targetProviderID in
                    Task { await controller.probeProviderModels(targetProviderID) }
                },
                onToggleFavorite: { targetProviderID, modelID, isFavorite in
                    Task {
                        await controller.setModelFavorite(
                            providerID: targetProviderID,
                            modelID: modelID,
                            isFavorite: isFavorite
                        )
                    }
                },
                onCommit: { targetProviderID, modelID, reasoningEffort in
                    Task {
                        await controller.selectProviderAndModel(
                            providerID: targetProviderID,
                            modelID: modelID,
                            reasoningEffort: reasoningEffort
                        )
                    }
                },
                onSetPermissionMode: { mode in
                    Task { await controller.setPermissionMode(mode) }
                }
            )
        }
        .sheet(isPresented: $showContextUsage) {
            if let usage = controller.state.contextUsage {
                MobileAgentContextUsageSheet(usage: usage)
            }
        }
        .sheet(isPresented: $showSubscriptionUsage) {
            if let usage = controller.state.subscriptionUsage {
                MobileAgentSubscriptionUsageSheet(
                    usage: usage,
                    onRefresh: {
                        await controller.refreshSubscriptionUsage()
                    }
                )
            }
        }
        .navigationDestination(item: $activeDiffDestination) { req in
            MobileTurnDiffView(summary: req.summary, initialFilePath: req.initialFilePath)
        }
        .sheet(item: $activeFilePreview) { req in
            MobileRemoteFilePreviewSheet(
                hostController: hostController,
                workingDirectory: controller.workingDirectory,
                link: req.link
            )
        }
        .fullScreenCover(item: $activeMermaidPreview) { req in
            MobileMermaidPreviewSheet(source: req.source)
        }
        .fullScreenCover(item: $activeImagePreview) { req in
            MobileImagePreviewSheet(image: req.image)
        }
    }

    // MARK: - Timeline

    private var timelineScrollView: some View {
        let rows = flattenedRows
        return ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if let error = controller.errorMessage {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                                Text(error).font(.caption).foregroundStyle(.red)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if controller.isLoading && controller.state.turns.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Connecting to agent session…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 36)
                            .frame(maxWidth: .infinity)
                        } else if rows.isEmpty {
                            ContentUnavailableView(
                                "Start a Conversation",
                                systemImage: "sparkles",
                                description: Text(controller.workingDirectory)
                            )
                            .padding(.top, 32)
                        } else {
                            ForEach(rows) { row in
                                timelineRowView(row)
                            }
                        }
                        Color.clear.frame(height: 6).id("timeline-bottom")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .mobileSoftScrollEdge([.top, .bottom])
                .modifier(TimelineScrollTrackerModifier(autoScroll: autoScroll))
                .onChange(of: controller.state.revision) {
                    guard autoScroll.shouldAutoScrollOnContentUpdate else { return }
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("timeline-bottom", anchor: .bottom)
                    }
                }
                .onChange(of: controller.threadID) {
                    autoScroll.pinToBottom()
                    proxy.scrollTo("timeline-bottom", anchor: .bottom)
                }
                .onChange(of: jumpToBottomNonce) {
                    autoScroll.pinToBottom()
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("timeline-bottom", anchor: .bottom)
                    }
                }

                if autoScroll.showJumpToBottomButton {
                    Button {
                        jumpToBottomNonce &+= 1
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .tint(.primary)
                    .background(.regularMaterial, in: Circle())
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .accessibilityLabel("Scroll to bottom")
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .animation(.easeOut(duration: 0.15), value: autoScroll.showJumpToBottomButton)
        }
    }

    @ViewBuilder
    private func timelineRowView(_ row: AgentTimelineRow) -> some View {
        switch row {
        case let .userMessage(_, text, imagePaths, timestamp):
            userMessageRow(text: text, imagePaths: imagePaths, timestamp: timestamp)
                .padding(.top, 6)

        case let .turnWorkHeader(id, title, isExpanded):
            quietDisclosureHeader(
                title: title,
                isActive: false,
                isExpanded: isExpanded,
                indentLevel: 0
            ) {
                toggleRow(id)
            }

        case let .activityGroupHeader(id, title, isActive, isExpanded, indentLevel):
            quietDisclosureHeader(
                title: title,
                isActive: isActive,
                isExpanded: isExpanded,
                indentLevel: indentLevel
            ) {
                toggleRow(id)
            }

        case let .activityStep(rowID, _, step, isApproved, isExpanded, indentLevel, isDirect):
            let toggleID = isDirect ? rowID : step.id
            activityStepRow(
                step: step,
                isApproved: isApproved,
                isExpanded: isExpanded,
                indentLevel: indentLevel,
                isDirect: isDirect
            ) {
                toggleRow(toggleID)
            }

        case let .thinking(id, text, isStreaming, durationSeconds, isExpanded, indentLevel):
            thinkingRow(
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds,
                isExpanded: isExpanded,
                indentLevel: indentLevel
            ) {
                toggleRow(id)
            }

        case let .toolCall(id, call, isExpanded):
            activityStepRow(
                step: .toolCall(call),
                isApproved: false,
                isExpanded: isExpanded,
                indentLevel: 0,
                isDirect: true
            ) {
                toggleRow(id)
            }

        case let .markdownProse(_, source, isFinal, indentLevel):
            MobileMarkdownProseView(
                source: source,
                isFinal: isFinal,
                onOpenFileLink: { link in
                    activeFilePreview = FilePreviewRequest(link: link)
                }
            )
            .padding(.leading, CGFloat(indentLevel) * 14)

        case let .outputImages(_, images, indentLevel):
            if !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(images, id: \.path) { img in
                            Text(img.caption)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .padding(.leading, CGFloat(indentLevel) * 14)
            }

        case let .codeBlock(_, language, code, isFinal, indentLevel):
            if MermaidBlockDetector.isMermaidLanguage(language) {
                MobileMarkdownMermaidCardView(
                    language: language,
                    code: code,
                    isFinal: isFinal,
                    onExpand: { source in
                        activeMermaidPreview = MermaidPreviewRequest(source: source)
                    }
                )
                .padding(.leading, CGFloat(indentLevel) * 14)
            } else {
                MobileMarkdownCodeBlockCardView(language: language, code: code)
                    .padding(.leading, CGFloat(indentLevel) * 14)
            }

        case let .markdownTable(_, source, _, indentLevel):
            MobileMarkdownTableCardView(
                source: source,
                onOpenFileLink: { link in
                    activeFilePreview = FilePreviewRequest(link: link)
                }
            )
            .padding(.leading, CGFloat(indentLevel) * 14)

        case let .markdownDivider(_, indentLevel):
            Divider()
                .padding(.vertical, 4)
                .padding(.leading, CGFloat(indentLevel) * 14)

        case let .plan(_, entries, indentLevel):
            PlanCardView(entries: entries)
                .padding(.leading, CGFloat(indentLevel) * 14)

        case let .approval(_, request, resolution, indentLevel):
            resolvedApprovalLine(request: request, resolution: resolution)
                .padding(.leading, CGFloat(indentLevel) * 14)

        case let .question(_, request, resolution, indentLevel):
            QuestionFeedbackCardView(request: request, resolution: resolution)
                .padding(.leading, CGFloat(indentLevel) * 14)

        case let .handoff(_, fromProvider, toProvider):
            handoffDividerRow(from: fromProvider, to: toProvider)

        case let .notice(_, text, isError, indentLevel):
            Text(text)
                .font(.footnote)
                .foregroundStyle(isError ? .red : .secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, CGFloat(indentLevel) * 14)

        case let .turnStatus(_, status):
            HStack(spacing: 8) {
                if status.isActive {
                    ProgressView().controlSize(.mini)
                }
                Text(turnStatusTitle(for: status))
                    .font(.footnote)
                    .foregroundStyle({
                        if case .failed = status { return Color.red }
                        return Color.secondary
                    }())
            }
            .padding(.vertical, 2)

        case let .turnFooter(_, turnID, copyText, timestamp, canFork):
            TurnFooterRowView(
                copyText: copyText,
                timestamp: timestamp,
                canFork: canFork,
                isForking: controller.isForking,
                onFork: {
                    Task { await controller.forkThread(throughTurnID: turnID) }
                }
            )

        case let .forkOrigin(origin, _):
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption2)
                Text("Forked from \(origin.title)")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            .padding(.vertical, 2)

        case let .turnChangesSummary(_, _, summary):
            TurnChangesSummaryCardView(
                summary: summary,
                onReviewAll: {
                    activeDiffDestination = MobileTurnDiffDestination(summary: summary, initialFilePath: nil)
                },
                onSelectFile: { path in
                    activeDiffDestination = MobileTurnDiffDestination(summary: summary, initialFilePath: path)
                }
            )
        }
    }

    private func toggleRow(_ id: String) {
        withAnimation(.easeInOut(duration: 0.16)) {
            if expandedRowIDs.contains(id) {
                expandedRowIDs.remove(id)
            } else {
                expandedRowIDs.insert(id)
            }
        }
    }

    // MARK: - Individual Row Views

    private func userMessageRow(text: String, imagePaths: [String], timestamp: Date) -> some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !imagePaths.isEmpty {
                ViewThatFits(in: .horizontal) {
                    userMessageThumbnailsStrip(imagePaths: imagePaths)
                    ScrollView(.horizontal, showsIndicators: false) {
                        userMessageThumbnailsStrip(imagePaths: imagePaths)
                    }
                }
            }

            if !text.isEmpty {
                ProportionalMaxWidthLayout(ratio: 0.78, alignment: .trailing) {
                    Text(text)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                        .textSelection(.enabled)
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = text
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                        }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func userMessageThumbnailsStrip(imagePaths: [String]) -> some View {
        HStack(spacing: 8) {
            ForEach(imagePaths, id: \.self) { pathOrID in
                if let img = controller.imageCache[pathOrID] {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .onTapGesture { activeImagePreview = ImagePreviewRequest(image: img) }
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(.tertiarySystemBackground))
                        .frame(width: 72, height: 72)
                        .overlay { ProgressView().controlSize(.small) }
                        .task { await controller.loadThumbnail(for: pathOrID) }
                }
            }
        }
    }

    private func quietDisclosureHeader(
        title: String,
        isActive: Bool,
        isExpanded: Bool,
        indentLevel: Int,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isActive {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .lineLimit(1)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .padding(.leading, CGFloat(indentLevel) * 14)
    }

    @ViewBuilder
    private func thinkingRow(
        text: String,
        isStreaming: Bool,
        durationSeconds: TimeInterval?,
        isExpanded: Bool,
        indentLevel: Int,
        onToggle: @escaping () -> Void
    ) -> some View {
        let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let title = AgentDurationFormatter.thinkingTitle(
            isStreaming: isStreaming,
            durationSeconds: durationSeconds
        )
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if hasContent { onToggle() }
            } label: {
                HStack(spacing: 6) {
                    if isStreaming {
                        ProgressView().controlSize(.mini)
                    }
                    Text(title)
                        .font(.footnote)
                        .foregroundStyle(isStreaming ? .primary : .secondary)
                        .lineLimit(1)
                    if hasContent || isStreaming {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasContent)

            if isExpanded && hasContent {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(
                        Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color(.separator).opacity(0.4), lineWidth: 0.75)
                    )
            }
        }
        .padding(.leading, CGFloat(indentLevel) * 14)
    }

    @ViewBuilder
    private func activityStepRow(
        step: AgentActivityStep,
        isApproved: Bool,
        isExpanded: Bool,
        indentLevel: Int,
        isDirect: Bool,
        onToggle: @escaping () -> Void
    ) -> some View {
        let extraIndent: CGFloat = isDirect ? 0 : 14
        switch step {
        case let .thinking(_, text, isStreaming, durationSeconds):
            thinkingRow(
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds,
                isExpanded: isExpanded,
                indentLevel: indentLevel,
                onToggle: onToggle
            )
            .padding(.leading, extraIndent)

        case let .toolCall(call):
            let approvedSet: Set<String> = isApproved ? [call.id] : []
            let pres = AgentToolCallPresentation.format(call: call, approvedToolCallIDs: approvedSet)
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    if pres.hasDetails { onToggle() }
                } label: {
                    HStack(spacing: 6) {
                        if pres.isRunning {
                            ProgressView().controlSize(.mini)
                        }
                        switch pres.style {
                        case let .file(verb, ref, showChevron):
                            Text(verb)
                                .font(.footnote)
                                .foregroundStyle(pres.isRunning ? .primary : .secondary)
                            Image(uiImage: PlatformFileIconBridge.iconImage(for: ref.iconKind, pointSize: 13))
                                .resizable()
                                .frame(width: 13, height: 13)
                            Text(ref.displayName)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(pres.isFailed ? .red : .primary.opacity(pres.isRunning ? 0.95 : 0.78))
                                .lineLimit(1)
                            if let anchor = ref.lineAnchor {
                                Text(anchor)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                            if let stats = pres.diffStats, !stats.isEmpty {
                                HStack(spacing: 4) {
                                    if stats.added > 0 {
                                        Text("+\(stats.added)").foregroundStyle(.green)
                                    }
                                    if stats.removed > 0 {
                                        Text("-\(stats.removed)").foregroundStyle(.red)
                                    }
                                }
                                .font(.caption2.monospaced())
                            }
                            if showChevron && pres.hasDetails {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        case let .action(verb, iconKind, summary, showShield, showChevron):
                            if let verb {
                                Text(verb)
                                    .font(.footnote)
                                    .foregroundStyle(pres.isRunning ? .primary : .secondary)
                            }
                            toolActionIconView(iconKind, isFailed: pres.isFailed)
                            Text(summary)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(pres.isFailed ? .red : .primary.opacity(pres.isRunning ? 0.95 : 0.78))
                                .lineLimit(1)
                            if let stats = pres.diffStats, !stats.isEmpty {
                                HStack(spacing: 4) {
                                    if stats.added > 0 {
                                        Text("+\(stats.added)").foregroundStyle(.green)
                                    }
                                    if stats.removed > 0 {
                                        Text("-\(stats.removed)").foregroundStyle(.red)
                                    }
                                }
                                .font(.caption2.monospaced())
                            }
                            if showShield {
                                Image(systemName: "shield")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            if showChevron && pres.hasDetails {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 1)
                }
                .buttonStyle(.plain)
                .disabled(!pres.hasDetails)

                if isExpanded && pres.hasDetails {
                    ToolCallDetailCardView(call: call)
                }
            }
            .padding(.leading, CGFloat(indentLevel) * 14 + extraIndent)
        }
    }

    @ViewBuilder
    private func toolActionIconView(_ kind: AgentToolIconKind, isFailed: Bool) -> some View {
        switch kind {
        case let .file(fileKind):
            Image(uiImage: PlatformFileIconBridge.iconImage(for: fileKind, pointSize: 13))
                .resizable()
                .frame(width: 13, height: 13)
        default:
            Image(systemName: toolSymbolName(for: kind))
                .font(.caption)
                .foregroundStyle(isFailed ? .red : .secondary)
        }
    }

    private func toolSymbolName(for kind: AgentToolIconKind) -> String {
        switch kind {
        case .file: "doc.text"
        case .terminal: "terminal"
        case .mcp: "puzzlepiece.extension"
        case .python: "chevron.left.forwardslash.chevron.right"
        case .node, .typescript: "hexagon"
        case .swift: "swift"
        case .rust, .go, .ruby, .java, .kotlin, .php: "chevron.left.forwardslash.chevron.right"
        case .git: "arrow.triangle.branch"
        case .docker: "shippingbox"
        case .database: "cylinder.split.1x2"
        case .vite, .vitest: "bolt"
        case .search: "magnifyingglass"
        case .web: "globe"
        case .agent: "sparkles"
        case .tool: "wrench.and.screwdriver"
        }
    }

    private func resolvedApprovalLine(request: AgentApprovalRequest, resolution: AgentApprovalDecision?) -> some View {
        let labelText: String
        switch resolution {
        case let .selected(optionID):
            let name = request.options.first(where: { $0.id == optionID })?.label ?? optionID
            labelText = "\(name) · \(request.title)"
        case .cancelled:
            labelText = "Skipped · \(request.title)"
        case nil:
            labelText = "Waiting for approval · \(request.title)"
        }
        return Text(labelText)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .lineLimit(2)
            .padding(.leading, 8)
    }

    private func handoffDividerRow(from: NativeAgentProviderID, to: NativeAgentProviderID) -> some View {
        let fromName = NativeAgentProviderDescriptor.builtIn(for: from)?.displayName ?? from.rawValue.capitalized
        let toName = NativeAgentProviderDescriptor.builtIn(for: to)?.displayName ?? to.rawValue.capitalized
        return HStack(spacing: 10) {
            Rectangle()
                .fill(Color(.separator).opacity(0.45))
                .frame(height: 0.75)
            Text("Switched from \(fromName) to \(toName) · Context carried over")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().strokeBorder(Color(.separator).opacity(0.4), lineWidth: 0.75))
            Rectangle()
                .fill(Color(.separator).opacity(0.45))
                .frame(height: 0.75)
        }
        .padding(.vertical, 4)
    }

    private func turnStatusTitle(for status: AgentTurnStatus) -> String {
        switch status {
        case .waitingApproval: "Waiting for user input"
        case let .failed(msg): "✕ \(msg)"
        case .running, .completed: "Working…"
        }
    }

    // MARK: - Floating Bottom Overlay & Composer (Aligned with macOS AgentComposerView)

    private var floatingBottomOverlay: some View {
        VStack(spacing: 8) {
            if let palette = activeComposerPalette, !controller.blocksActions {
                MobileComposerPaletteCardView(
                    rootPage: palette.page,
                    initialQuery: palette.initialQuery,
                    isRegularLayout: isRegularLayout,
                    onSelectItem: { item in
                        handlePaletteItemSelection(item)
                    },
                    onEmptyRootBackspace: {
                        handleEmptyRootBackspace()
                    },
                    onDismiss: { restoreFocus in
                        dismissComposerPalette(restoreFocus: restoreFocus)
                    }
                )
                .id(palette.id)
                .padding(.horizontal, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                if !controller.state.pendingApprovals.isEmpty {
                    ForEach(controller.state.pendingApprovals) { req in
                        ApprovalBannerView(request: req) { decision in
                            Task { await controller.respondApproval(requestID: req.id, decision: decision) }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.75)
                        )
                        .padding(.horizontal, 12)
                    }
                }
                if !controller.state.pendingQuestions.isEmpty {
                    ForEach(controller.state.pendingQuestions) { req in
                        QuestionBannerView(request: req) { resolution in
                            Task { await controller.respondQuestion(requestID: req.id, resolution: resolution) }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.blue.opacity(0.35), lineWidth: 0.75)
                        )
                        .padding(.horizontal, 12)
                    }
                }
            }

            if let notice = controller.sessionNotice {
                Text(notice).font(.callout).padding(.horizontal, 14)
            }
            if controller.canRetry {
                Button("Retry connection") { controller.attachIfNeeded() }
            }
            floatingComposerCard
        }
        .animation(.easeOut(duration: 0.16), value: activeComposerPalette?.id)
    }

    private var floatingComposerCard: some View {
        let canSend = controller.canSend
            && (!composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingUploads.isEmpty)

        return VStack(spacing: 8) {
            if !pendingUploads.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(pendingUploads.enumerated()), id: \.offset) { idx, entry in
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: entry.preview)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 52, height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                Button {
                                    pendingUploads.remove(at: idx)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.white, .black)
                                }
                                .offset(x: 4, y: -4)
                            }
                        }
                    }
                }
            }

            VStack(spacing: 10) {
                MobileComposerTextView(
                    text: $composerText,
                    placeholder: composerPlaceholder,
                    controller: composerTextController,
                    slashTrigger: slashPaletteTrigger,
                    isPaletteVisible: activeComposerPalette != nil,
                    onPaletteTrigger: { trigger in
                        handleComposerPaletteTrigger(trigger)
                    },
                    onDidBeginEditing: {
                        if activeComposerPalette != nil {
                            dismissComposerPalette(restoreFocus: false)
                        }
                    },
                    onToggleCommandPalette: {
                        toggleComposerCommandsPalette()
                    },
                    onDismissCommandPalette: {
                        dismissComposerPalette(restoreFocus: true)
                    },
                    onSubmitShortcut: {
                        sendCurrentComposerMessage()
                    }
                )

                HStack(spacing: 6) {
                    let uploadingPhoto = isUploadingPhoto
                    PhotosPicker(selection: $selectedPhotoItems, maxSelectionCount: 4, matching: .images) {
                        if uploadingPhoto {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "plus")
                                .font(.title3.weight(.regular))
                                .foregroundStyle(.primary)
                                .frame(width: 28, height: 28)
                        }
                    }
                    .tint(.primary)
                    .onChange(of: selectedPhotoItems) { _, newItems in
                        guard !newItems.isEmpty else { return }
                        Task { await uploadSelectedPhotos(newItems) }
                    }

                    if showsPaletteButton {
                        composerPaletteTriggerButton
                    }

                    // Unified Agent + Model + Thinking Level Pill (mirrors macOS AgentComposerView)
                    Button {
                        showModelPicker = true
                        Task { await controller.refreshProviderAvailability() }
                    } label: {
                        HStack(spacing: 5) {
                            MobileAgentProviderIconView(providerID: controller.state.providerID, size: 14)
                                .foregroundStyle(.secondary)
                            Text(modelPillPrimaryText)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .layoutPriority(2)
                            if let reasoning = modelPillReasoningText {
                                Text(reasoning)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                            }
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isSwitchingProvider || controller.blocksActions)
                    .accessibilityLabel("Select Agent, Model and Thinking Level")

                    // Context Usage Ring (mirrors macOS AgentComposerContextUsageView)
                    if let usage = controller.state.contextUsage, usage.hasMeaningfulData {
                        Button {
                            showContextUsage = true
                        } label: {
                            MobileAgentContextRingView(usage: usage)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Context usage \(usage.percent.map { "\($0)%" } ?? "")")
                    }

                    Spacer(minLength: 2)

                    // Permission Mode Pill (mirrors macOS iconOnly collapse on compact width)
                    if !controller.blocksActions && !controller.state.availablePermissionModes.isEmpty {
                        Menu {
                            ForEach(controller.state.availablePermissionModes, id: \.self) { mode in
                                Button {
                                    Task { await controller.setPermissionMode(mode) }
                                } label: {
                                    HStack {
                                        Text(mode.displayName)
                                        if mode == controller.state.permissionMode {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: permissionSymbol(for: controller.state.permissionMode))
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 28)
                                .background(Color(.tertiarySystemFill).opacity(0.75), in: Circle())
                        }
                        .tint(.secondary)
                        .accessibilityLabel("Permission mode: \(controller.state.permissionMode.displayName)")
                    }

                    // Shared Send / Stop Button (identical tokens + animated Metal BorderBeam as macOS)
                    AgentComposerActionButton(
                        isBusy: controller.state.isBusy,
                        canSend: canSend,
                        diameter: 30,
                        onSend: {
                            sendCurrentComposerMessage()
                        },
                        onStop: {
                            Task { await controller.cancelTurn() }
                        }
                    )
                    .disabled(controller.blocksActions)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .modifier(FloatingComposerCardSurfaceModifier())
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private var composerPaletteTriggerButton: some View {
        let isPaletteOpen = activeComposerPalette != nil
        return Button {
            toggleComposerCommandsPalette()
        } label: {
            Image(systemName: "command")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isPaletteOpen ? Color.primary : Color.secondary)
                .frame(width: 28, height: 28)
                .background(
                    isPaletteOpen ? Color.white.opacity(0.14) : Color(.tertiarySystemFill).opacity(0.75),
                    in: Circle()
                )
                .overlay(
                    Circle()
                        .strokeBorder(
                            isPaletteOpen ? Color.white.opacity(0.20) : Color.clear,
                            lineWidth: 0.75
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPaletteOpen ? "Close Composer Palette" : "Open Composer Palette")
    }

    private func sendCurrentComposerMessage() {
        guard controller.canSend else { return }
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingUploads.isEmpty else { return }
        activeComposerPalette = nil
        let text = composerText
        let uploads = pendingUploads.map(\.attachment)
        composerText = ""
        pendingUploads = []
        jumpToBottomNonce &+= 1
        Task { await controller.sendPrompt(text: text, uploadedAttachments: uploads) }
    }

    // MARK: - Composer Command Palette

    private func handleComposerPaletteTrigger(_ trigger: AgentComposerTrigger) {
        switch trigger {
        case let .slashCommand(_, query):
            openComposerCommandsPalette(initialQuery: query, trigger: trigger)
        case let .skillCommand(_, query):
            openComposerSkillsPalette(initialQuery: query, trigger: trigger)
        case let .fileMention(_, query):
            openComposerFilesPalette(initialQuery: query, trigger: trigger)
        }
    }

    private func startNewThread() {
        expandedRowIDs.removeAll()
        controller.startNewThread(providerID: controller.providerID, workingDirectory: controller.workingDirectory)
    }

    private func toggleComposerCommandsPalette() {
        if activeComposerPalette != nil {
            dismissComposerPalette(restoreFocus: true)
        } else {
            openComposerCommandsPalette(initialQuery: "", trigger: nil)
        }
    }

    private func openComposerCommandsPalette(initialQuery: String, trigger: AgentComposerTrigger?) {
        let openUsageAction: (@MainActor () -> Void)? = controller.state.subscriptionUsage == nil
            ? nil
            : { @MainActor in showSubscriptionUsage = true }
        let page = MobileComposerPaletteBuilder.makeCommandsPage(
            providerName: providerDisplayName,
            providerID: controller.providerID,
            isBusy: controller.state.isBusy,
            permissionMode: controller.state.permissionMode,
            availablePermissionModes: controller.state.availablePermissionModes,
            hasSubscriptionUsage: controller.state.subscriptionUsage != nil,
            availableCommands: controller.state.availableCommands,
            makeSessionsPage: {
                makeSessionsPalettePage()
            },
            onOpenModelPicker: {
                showModelPicker = true
                Task { await controller.refreshProviderAvailability() }
            },
            onSelectPermissionMode: { mode in
                Task { await controller.setPermissionMode(mode) }
            },
            onOpenUsage: openUsageAction,
            onNewSession: controller.canStartNewThread ? startNewThread : nil,
            onStopTurn: {
                Task { await controller.cancelTurn() }
            }
        )
        activeComposerPalette = ActiveComposerPalette(
            page: page,
            initialQuery: initialQuery,
            trigger: trigger
        )
    }

    private func openComposerSkillsPalette(initialQuery: String, trigger: AgentComposerTrigger?) {
        let page = MobileComposerPaletteBuilder.makeSkillsPage(
            providerName: providerDisplayName,
            availableCommands: controller.state.availableCommands
        )
        activeComposerPalette = ActiveComposerPalette(
            page: page,
            initialQuery: initialQuery,
            trigger: trigger
        )
    }

    private func openComposerFilesPalette(initialQuery: String, trigger: AgentComposerTrigger?) {
        let page = MobileComposerPaletteBuilder.makeFilesPage(
            workingDirectory: controller.workingDirectory,
            fetchFiles: { query, limit in
                await controller.listWorkspaceFiles(query: query, limit: limit)
            }
        )
        activeComposerPalette = ActiveComposerPalette(
            page: page,
            initialQuery: initialQuery,
            trigger: trigger
        )
    }

    private func makeSessionsPalettePage() -> MobileComposerPalettePage {
        MobileComposerPaletteBuilder.makeSessionsPage(
            workingDirectory: controller.workingDirectory,
            activeThreadID: controller.threadID,
            runtimeSessions: { hostController.runtimeSessions },
            fetchThreads: { includeAll, query in
                await controller.listThreads(includeAllDirectories: includeAll, query: query)
            },
            onSelectThread: { summary in
                expandedRowIDs.removeAll()
                controller.switchThread(to: summary)
            },
            onTogglePin: { threadID in
                await controller.togglePinThread(id: threadID)
            },
            onDeleteThread: { threadID in
                await controller.deleteThread(id: threadID)
            }
        )
    }

    private func dismissComposerPalette(restoreFocus: Bool) {
        guard activeComposerPalette != nil else { return }
        activeComposerPalette = nil
        if restoreFocus {
            DispatchQueue.main.async {
                composerTextController.focus()
            }
        }
    }

    private func handleEmptyRootBackspace() {
        let trigger = activeComposerPalette?.trigger
        activeComposerPalette = nil
        if let trigger {
            composerTextController.deleteSlashTriggerIfIntact(trigger)
        }
        DispatchQueue.main.async {
            composerTextController.focus()
        }
    }

    private func handlePaletteItemSelection(_ item: MobileComposerPaletteItem) {
        let trigger = activeComposerPalette?.trigger
        activeComposerPalette = nil

        switch item.kind {
        case let .insertText(insertion):
            if let trigger {
                guard trigger.isValid(in: composerText) else { return }
                composerTextController.insertPaletteResult(insertion, replacing: trigger.tokenRange)
            } else {
                composerTextController.insertPaletteResult(insertion)
            }
            DispatchQueue.main.async {
                composerTextController.focus()
            }
        case let .action(handler):
            if let trigger {
                guard trigger.isValid(in: composerText) else { return }
                composerTextController.insertPaletteResult("", replacing: trigger.tokenRange)
            }
            handler()
        case .subpage:
            break
        }
    }

    private func permissionSymbol(for mode: NativeAgentPermissionMode) -> String {
        switch mode {
        case .ask: "lock"
        case .autoEdit: "lock.open"
        case .auto: "checkmark.shield"
        case .fullAccess: "bolt.shield"
        }
    }

    private func uploadSelectedPhotos(_ items: [PhotosPickerItem]) async {
        isUploadingPhoto = true
        defer {
            isUploadingPhoto = false
            selectedPhotoItems = []
        }
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let uiImage = UIImage(data: data),
                  let jpeg = uiImage.jpegData(compressionQuality: 0.85) else { continue }
            if let uploaded = try? await controller.uploadImage(data: jpeg, filename: "photo-\(UUID().uuidString.prefix(6)).jpg") {
                pendingUploads.append((uploaded, uiImage))
            }
        }
    }
}

// MARK: - Tool Detail, Plan, Q&A, Footer & Changes Summary Cards

private struct ToolCallDetailCardView: View {
    let call: AgentToolCallSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !call.locations.isEmpty {
                Text(call.locations.joined(separator: ", "))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            if let rawInput = call.rawInput {
                let formatted = rawInput.prettyPrintedString()
                if !formatted.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Input")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(String(formatted.prefix(2000)))
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            ForEach(call.diffs, id: \.path) { diff in
                UnifiedDiffBlockView(path: diff.path, patch: diff.unifiedPatch ?? diff.newText)
            }
            if let output = call.outputText, !output.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Output")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(String(output.prefix(4000)))
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
        )
    }
}

private struct PlanCardView: View {
    let entries: [AgentPlanEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Plan")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                HStack(alignment: .top, spacing: 8) {
                    Text(bullet(for: entry.status))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(color(for: entry.status))
                    Text(entry.content)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
        )
    }

    private func bullet(for status: AgentPlanStatus) -> String {
        switch status {
        case .pending: "○"
        case .inProgress: "◐"
        case .completed: "●"
        }
    }

    private func color(for status: AgentPlanStatus) -> Color {
        switch status {
        case .pending: .secondary
        case .inProgress: .yellow
        case .completed: .green
        }
    }
}

private struct QuestionFeedbackCardView: View {
    let request: AgentQuestionRequest
    let resolution: AgentQuestionResolution

    private var entries: [(question: String, answer: String, isSkipped: Bool)] {
        let answersByID: [String: AgentQuestionAnswer]
        let skipped: Bool
        switch resolution {
        case let .answered(list):
            answersByID = Dictionary(uniqueKeysWithValues: list.map { ($0.questionID, $0) })
            skipped = false
        case .cancelled:
            answersByID = [:]
            skipped = true
        }
        return request.questions.map { q in
            if skipped {
                return (q.prompt, "Skipped", true)
            }
            let text = answersByID[q.id]?.formattedDisplayText ?? ""
            return (q.prompt, text.isEmpty ? "No response" : text, text.isEmpty)
        }
    }

    var body: some View {
        let count = request.questions.count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.square")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(request.title ?? "\(count) \(count == 1 ? "question" : "questions")")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.question)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(entry.answer)
                        .font(.footnote)
                        .foregroundStyle(entry.isSkipped ? .tertiary : .secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
        )
    }
}

private struct TurnFooterRowView: View {
    let copyText: String
    let timestamp: Date
    let canFork: Bool
    let isForking: Bool
    let onFork: () -> Void

    @State private var copied = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        HStack(spacing: 12) {
            if !copyText.isEmpty {
                Button {
                    UIPasteboard.general.string = copyText
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.caption)
                        .foregroundStyle(copied ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy response")
            }

            if canFork {
                Button(action: onFork) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(isForking)
                .accessibilityLabel("Fork from this response")
            }

            Text(Self.timeFormatter.string(from: timestamp))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)

            Spacer()
        }
        .padding(.top, 2)
    }
}

private struct TurnChangesSummaryCardView: View {
    let summary: AgentTurnChangesSummary
    let onReviewAll: () -> Void
    let onSelectFile: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("\(summary.fileCount) file\(summary.fileCount == 1 ? "" : "s") changed")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                HStack(spacing: 5) {
                    if summary.totalAddedLines > 0 {
                        Text("+\(summary.totalAddedLines)").foregroundStyle(.green)
                    }
                    if summary.totalRemovedLines > 0 {
                        Text("-\(summary.totalRemovedLines)").foregroundStyle(.red)
                    }
                }
                .font(.caption.monospaced().weight(.medium))

                Spacer()

                Button(action: onReviewAll) {
                    HStack(spacing: 4) {
                        Text("Review")
                            .font(.caption.weight(.semibold))
                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(summary.files.prefix(6).enumerated()), id: \.element.path) { idx, file in
                    let nsPath = file.path as NSString
                    let fileName = nsPath.lastPathComponent
                    let parentDir = nsPath.deletingLastPathComponent
                    Button {
                        onSelectFile(file.path)
                    } label: {
                        HStack(spacing: 8) {
                            Image(uiImage: PlatformFileIconBridge.iconImage(for: AgentFileIconKind.resolve(for: fileName), pointSize: 14))
                                .resizable()
                                .frame(width: 14, height: 14)
                            Text(fileName.isEmpty ? file.path : fileName)
                                .font(.footnote.monospaced().weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if !parentDir.isEmpty {
                                Text(parentDir)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                            Spacer(minLength: 6)
                            Text(file.kind.shortBadge)
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(badgeColor(for: file.kind))
                            if file.isBinary {
                                Text("Binary")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            } else {
                                HStack(spacing: 5) {
                                    if file.addedLines > 0 {
                                        Text("+\(file.addedLines)").foregroundStyle(.green)
                                    }
                                    if file.removedLines > 0 {
                                        Text("-\(file.removedLines)").foregroundStyle(.red)
                                    }
                                }
                                .font(.caption2.monospaced())
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < min(summary.files.count, 6) - 1 {
                        Divider().padding(.leading, 36)
                    }
                }
                if summary.files.count > 6 {
                    Button(action: onReviewAll) {
                        Text("+\(summary.files.count - 6) more files")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
        )
    }

    private func badgeColor(for kind: AgentTurnFileChangeKind) -> Color {
        switch kind {
        case .added: .green
        case .modified: .secondary
        case .deleted: .red
        case .renamed: .blue
        }
    }
}

private struct UnifiedDiffBlockView: View {
    let path: String
    let patch: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(path)
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(patch.split(separator: "\n", omittingEmptySubsequences: false).prefix(200).enumerated()), id: \.offset) { _, rawLine in
                        let line = String(rawLine)
                        Text(line.isEmpty ? " " : line)
                            .font(.caption2.monospaced())
                            .foregroundStyle(diffColor(for: line))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(diffBackground(for: line))
                    }
                }
                .padding(6)
            }
            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func diffColor(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        if line.hasPrefix("@@") { return .cyan }
        return .primary
    }

    private func diffBackground(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.12) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.12) }
        return .clear
    }
}

private struct ApprovalBannerView: View {
    let request: AgentApprovalRequest
    let onDecide: (AgentApprovalDecision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text(request.title).font(.subheadline.weight(.semibold))
            }
            if let detail = request.detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(request.options) { opt in
                        let isReject = opt.kind == .rejectOnce || opt.kind == .rejectAlways
                        Button(role: isReject ? .destructive : nil) {
                            onDecide(.selected(optionID: opt.id))
                        } label: {
                            Text(opt.label).font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isReject ? .red : (opt.kind == .allowAlways ? .blue : .green))
                        .controlSize(.small)
                    }
                    if request.options.isEmpty {
                        Button("Deny", role: .destructive) { onDecide(.cancelled) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14))
    }
}

extension AgentQuestionItem {
    func answer(selected ids: [String], text: String) -> AgentQuestionAnswer {
        let labels = ids.compactMap { id in options.first { $0.id == id }?.label }
        return AgentQuestionAnswer(
            questionID: id, selectedOptionIDs: ids,
            customText: text.isEmpty ? nil : text,
            displayValues: text.isEmpty ? labels : labels + [text]
        )
    }
}

private struct QuestionBannerView: View {
    let request: AgentQuestionRequest
    let onRespond: (AgentQuestionResolution) -> Void
    @State private var answers: [String: String] = [:]
    @State private var selections: [String: [String]] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.title ?? "Agent Question")
                .font(.subheadline.weight(.semibold))
            ForEach(request.questions) { q in
                VStack(alignment: .leading, spacing: 6) {
                    Text(q.prompt).font(.caption)
                    if !q.options.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(q.options) { opt in
                                    let selected = selections[q.id]?.contains(opt.id) == true
                                    Button(opt.label) {
                                        if q.inputKind == .multiSelect {
                                            if selected {
                                                selections[q.id]?.removeAll { $0 == opt.id }
                                            } else {
                                                selections[q.id, default: []].append(opt.id)
                                            }
                                        } else {
                                            selections[q.id] = [opt.id]
                                            answers[q.id] = nil
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(selected ? .accentColor : .secondary)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    if q.options.isEmpty || q.allowsOther {
                        let answer = Binding(
                            get: { answers[q.id] ?? "" },
                            set: {
                                answers[q.id] = $0
                                if q.inputKind != .multiSelect { selections[q.id] = nil }
                            }
                        )
                        Group {
                            if q.isSecret {
                                SecureField(q.placeholder ?? "Your answer…", text: answer)
                            } else {
                                TextField(q.placeholder ?? "Your answer…", text: answer)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    }
                }
            }
            HStack {
                Button("Dismiss", role: .cancel) {
                    onRespond(.cancelled)
                }
                .controlSize(.small)
                Spacer()
                Button("Submit") {
                    let built = request.questions.map { q -> AgentQuestionAnswer in
                        q.answer(selected: selections[q.id] ?? [], text: answers[q.id] ?? "")
                    }
                    onRespond(.answered(built))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial)
        .background(Color.blue.opacity(0.14))
    }
}

/// Floating frosted-glass Composer surface matching macOS `AgentComposerView`'s
/// `outerCardView`: blurs scrolled timeline content softly behind the card while
/// keeping input text and controls crisp and legible.
private struct FloatingComposerCardSurfaceModifier: ViewModifier {
    private let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(.regularMaterial)
                    shape.fill(Color(.secondarySystemGroupedBackground).opacity(0.58))
                }
            }
            .overlay(
                shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.38), radius: 16, y: 4)
    }
}

/// Constrains its child to at most `ratio` of the proposed container width while
/// keeping short content at its natural intrinsic width (aligned with macOS's 78% user bubble).
struct ProportionalMaxWidthLayout: Layout {
    let ratio: CGFloat
    let alignment: HorizontalAlignment

    init(ratio: CGFloat = 0.78, alignment: HorizontalAlignment = .trailing) {
        self.ratio = ratio
        self.alignment = alignment
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let maxChildWidth = proposal.width.map { max(0, floor($0 * ratio)) }
        let childSize = subview.sizeThatFits(
            ProposedViewSize(width: maxChildWidth, height: proposal.height)
        )
        let resolvedWidth = proposal.width ?? childSize.width
        return CGSize(width: resolvedWidth, height: childSize.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let maxChildWidth = max(0, floor(bounds.width * ratio))
        let childSize = subview.sizeThatFits(
            ProposedViewSize(width: maxChildWidth, height: bounds.height)
        )
        let placedWidth = min(childSize.width, maxChildWidth)
        let x: CGFloat
        switch alignment {
        case .leading:
            x = bounds.minX
        case .center:
            x = bounds.midX - placedWidth / 2
        default:
            x = bounds.maxX - placedWidth
        }
        subview.place(
            at: CGPoint(x: x, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: placedWidth, height: childSize.height)
        )
    }
}

/// Pure state machine governing sticky-to-bottom auto-scroll in `MobileAgentPaneView`.
/// Keeps the timeline pinned while streaming new items, detaches as soon as the user scrolls
/// away from the bottom, and re-pins when scrolling back to the bottom or explicitly jumping.
struct TimelineAutoScrollState: Equatable {
    static let detachThreshold: CGFloat = 36
    static let reattachThreshold: CGFloat = 24

    private(set) var isPinnedToBottom: Bool = true
    private(set) var isUserDragging: Bool = false
    private(set) var isUserDecelerating: Bool = false
    private(set) var isScrolledAwayFromBottom: Bool = false
    private var lastOffsetY: CGFloat?

    var shouldAutoScrollOnContentUpdate: Bool {
        isPinnedToBottom && !isUserDragging
    }

    var shouldShowJumpToBottomButton: Bool {
        !isPinnedToBottom && isScrolledAwayFromBottom
    }

    mutating func updateScrollPhase(isDragging: Bool, isDecelerating: Bool) {
        isUserDragging = isDragging
        isUserDecelerating = isDecelerating
    }

    /// Evaluates scroll geometry from SwiftUI's `onScrollGeometryChange`.
    ///
    /// On iOS, `ScrollGeometry.containerSize` already excludes `contentInsets` (safe area and
    /// `.safeAreaInset` overlays), whereas `ScrollGeometry.visibleRect.height` matches
    /// `UIScrollView.bounds.height`. Pass `geo.visibleRect.height` as `visibleHeight` so
    /// `maxOffsetY` matches UIKit's true bottom scroll limit.
    mutating func handleScrollMetrics(
        offsetY: CGFloat,
        contentHeight: CGFloat,
        visibleHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) {
        guard visibleHeight > 0 else { return }
        let maxOffsetY = max(-topInset, contentHeight + bottomInset - visibleHeight)
        let clampedOffsetY = max(-topInset, offsetY)
        let distanceFromBottom = max(0, maxOffsetY - clampedOffsetY)
        let movedUpward = lastOffsetY.map { offsetY < $0 - 2 } ?? false
        lastOffsetY = offsetY

        isScrolledAwayFromBottom = distanceFromBottom > Self.detachThreshold

        if distanceFromBottom <= Self.reattachThreshold {
            isPinnedToBottom = true
        } else if (isUserDragging || isUserDecelerating || movedUpward),
                  distanceFromBottom > Self.detachThreshold {
            isPinnedToBottom = false
        }
    }

    mutating func detachFromBottom() {
        isPinnedToBottom = false
        isScrolledAwayFromBottom = true
    }

    mutating func pinToBottom() {
        isPinnedToBottom = true
        isScrolledAwayFromBottom = false
    }
}

/// `@Observable` wrapper that isolates high-frequency scroll metrics from SwiftUI body updates,
/// publishing only `showJumpToBottomButton` transitions.
@MainActor
@Observable
final class TimelineAutoScrollController {
    @ObservationIgnored private var state = TimelineAutoScrollState()
    private(set) var showJumpToBottomButton: Bool = false

    var shouldAutoScrollOnContentUpdate: Bool {
        state.shouldAutoScrollOnContentUpdate
    }

    func updateScrollPhase(isDragging: Bool, isDecelerating: Bool) {
        state.updateScrollPhase(isDragging: isDragging, isDecelerating: isDecelerating)
        syncPublished()
    }

    func handleScrollMetrics(
        offsetY: CGFloat,
        contentHeight: CGFloat,
        visibleHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) {
        state.handleScrollMetrics(
            offsetY: offsetY,
            contentHeight: contentHeight,
            visibleHeight: visibleHeight,
            topInset: topInset,
            bottomInset: bottomInset
        )
        syncPublished()
    }

    func detachFromBottom() {
        state.detachFromBottom()
        syncPublished()
    }

    func pinToBottom() {
        state.pinToBottom()
        syncPublished()
    }

    private func syncPublished() {
        let next = state.shouldShowJumpToBottomButton
        if showJumpToBottomButton != next {
            showJumpToBottomButton = next
        }
    }
}

private struct TimelineScrollMetrics: Equatable {
    let offsetY: CGFloat
    let contentHeight: CGFloat
    let visibleHeight: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat
}

private struct TimelineScrollTrackerModifier: ViewModifier {
    let autoScroll: TimelineAutoScrollController

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollPhaseChange { _, newPhase in
                    autoScroll.updateScrollPhase(
                        isDragging: newPhase == .interacting,
                        isDecelerating: newPhase == .decelerating
                    )
                }
                .onScrollGeometryChange(for: TimelineScrollMetrics.self) { geo in
                    TimelineScrollMetrics(
                        offsetY: geo.contentOffset.y,
                        contentHeight: geo.contentSize.height,
                        visibleHeight: geo.visibleRect.height,
                        topInset: geo.contentInsets.top,
                        bottomInset: geo.contentInsets.bottom
                    )
                } action: { _, metrics in
                    autoScroll.handleScrollMetrics(
                        offsetY: metrics.offsetY,
                        contentHeight: metrics.contentHeight,
                        visibleHeight: metrics.visibleHeight,
                        topInset: metrics.topInset,
                        bottomInset: metrics.bottomInset
                    )
                }
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        // Dragging downward scrolls content upward toward older messages.
                        if value.translation.height > 16 {
                            autoScroll.detachFromBottom()
                        }
                    }
            )
        }
    }
}
