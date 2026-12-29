import Foundation
import Observation
import SanttyAgentClient
import UIKit

@MainActor
@Observable
final class MobileAgentPaneController {
    let hostController: HostConnectionController
    private(set) var threadID: UUID
    private(set) var providerID: NativeAgentProviderID
    private(set) var workingDirectory: String
    private(set) var state: AgentThreadCoreState
    private var modelChange = HermesModelChange()
    var sessionNotice: String? { modelChange.notice }
    var blocksActions: Bool { modelChange.blocksActions(in: state) }
    var canSend: Bool {
        guard !blocksActions, !isSending, !isSwitchingProvider, !isLoading, !isClosing else { return false }
        return state.providerID != .hermes || (state.isReady && !state.isBusy)
    }
    var canRetry: Bool { !isLoading && subscription == nil && errorMessage != nil }
    private(set) var isLoading = false
    private(set) var isSending = false
    private(set) var isSwitchingProvider = false
    private(set) var isForking = false
    private(set) var errorMessage: String?
    private(set) var imageCache: [String: UIImage] = [:]
    private(set) var providerAvailability: [AgentProviderAvailability] = []
    private var rememberedSelections: [NativeAgentProviderID: (modelID: String, reasoningEffort: String?)] = [:]

    let onNewPane: ((NativeAgentProviderID, String) -> Void)?
    private(set) var pendingPaneTarget: MobileAgentPaneTarget?

    var canStartNewThread: Bool {
        !blocksActions && !isClosing && !isLoading && (onNewPane != nil || hostController.allowsStandaloneThreads)
    }

    private(set) var isClosing = false
    private var attachTask: Task<Void, Never>?
    private var subscription: AgentSessionSubscription?
    private var eventTask: Task<Void, Never>?
    private var resyncTask: Task<Void, Never>?
    private var attachedConnectionGen = -1

    init(
        hostController: HostConnectionController,
        threadID: UUID,
        providerID: NativeAgentProviderID,
        workingDirectory: String,
        split: MobileAgentPaneTarget? = nil,
        onNewPane: ((NativeAgentProviderID, String) -> Void)? = nil
    ) {
        self.hostController = hostController
        pendingPaneTarget = split
        self.onNewPane = onNewPane
        self.threadID = threadID
        self.providerID = providerID
        self.workingDirectory = workingDirectory
        self.state = AgentThreadCoreState(
            threadID: threadID,
            providerID: providerID,
            workingDirectory: workingDirectory
        )
        self.providerAvailability = hostController.availableProviders
    }

    var effectiveProviderAvailability: [AgentProviderAvailability] {
        providerAvailability.isEmpty ? hostController.availableProviders : providerAvailability
    }

    var pickerProviders: [NativeAgentProviderDescriptor] {
        var descriptors = NativeAgentProviderDescriptor.builtInDefaults
        var seen = Set(descriptors.map(\.id))
        for entry in effectiveProviderAvailability where !seen.contains(entry.providerID) {
            seen.insert(entry.providerID)
            descriptors.append(NativeAgentProviderDescriptor(
                id: entry.providerID,
                displayName: entry.displayName,
                brandIconID: nil,
                executableName: entry.executableName,
                defaultArguments: entry.defaultArguments,
                protocolKind: entry.protocolKind
            ))
        }
        if !seen.contains(providerID) {
            let fallback = NativeAgentProviderDescriptor.builtIn(for: providerID)
                ?? NativeAgentProviderDescriptor(
                    id: providerID,
                    displayName: providerID.rawValue.capitalized,
                    brandIconID: nil,
                    executableName: providerID.rawValue,
                    defaultArguments: [],
                    protocolKind: .acp
                )
            descriptors.insert(fallback, at: 0)
        }
        return descriptors
    }

    var unavailableReasonByProvider: [NativeAgentProviderID: String] {
        var reasons: [NativeAgentProviderID: String] = [:]
        for entry in effectiveProviderAvailability where !entry.installed {
            reasons[entry.providerID] = entry.unavailableReason(on: hostController.host.name)
        }
        return reasons
    }

    /// Authoritative model list per provider pushed by `santtyd`, overlaid with the live
    /// session's models (so older daemons without `models.catalog` still show active models).
    var serverModelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]] {
        var map = hostController.modelCatalog.typedModelsByProvider
        if !state.availableModels.isEmpty {
            map[state.providerID] = state.availableModels
        }
        return map
    }

    /// Server-managed favorite model keys (`"<providerID>::<modelID>"`) pushed by `santtyd`.
    var favoriteModelKeys: Set<String> {
        hostController.modelCatalog.favoriteKeys
    }

    var probingProviders: Set<NativeAgentProviderID> {
        hostController.probingProviders
    }

    var probeErrorsByProvider: [NativeAgentProviderID: String] {
        hostController.modelProbeErrors
    }

    var rememberedSelectionByProvider: [NativeAgentProviderID: (modelID: String, reasoningEffort: String?)] {
        rememberedSelections
    }

    func attachIfNeeded() {
        let gen = hostController.connectionGeneration
        guard !isClosing, hostController.client != nil,
              attachedConnectionGen != gen || (subscription == nil && !isLoading) else { return }
        attachedConnectionGen = gen
        attachTask?.cancel()
        isLoading = true
        attachTask = Task { await performAttach() }
    }

    func refreshProviderAvailability() async {
        guard let client = hostController.client else { return }
        if let list = try? await client.listAvailableProviders() {
            providerAvailability = list
        }
    }

    func probeProviderModels(_ targetProviderID: NativeAgentProviderID) async {
        await hostController.probeProviderModels(targetProviderID)
    }

    func setModelFavorite(providerID targetProviderID: NativeAgentProviderID, modelID: String, isFavorite: Bool) async {
        await hostController.setModelFavorite(
            providerID: targetProviderID,
            modelID: modelID,
            isFavorite: isFavorite
        )
    }

    func detach() {
        attachTask?.cancel()
        attachTask = nil
        isLoading = false
        modelChange.finish()
        unsubscribe()
    }

    private func unsubscribe() {
        eventTask?.cancel()
        eventTask = nil
        resyncTask?.cancel()
        resyncTask = nil
        let existing = subscription
        subscription = nil
        if let existing {
            Task { await existing.unsubscribe() }
        }
    }

    var canCloseSession: Bool {
        !isClosing && (blocksActions || (!isLoading && !isSwitchingProvider && !isSending && !isForking))
    }

    func closeSession() async -> Bool {
        guard canCloseSession else { return false }
        guard let client = hostController.client else {
            errorMessage = "Disconnected from host."
            return false
        }
        isClosing = true
        let id = threadID
        do {
            try await client.stopSession(threadID: id)
            guard threadID == id else {
                isClosing = false
                return false
            }
            detach()
            return true
        } catch {
            isClosing = false
            errorMessage = error.localizedDescription
            return false
        }
    }

    func switchThread(to summary: AgentThreadSummary) {
        guard !blocksActions else { return }
        detach()
        pendingPaneTarget = nil
        threadID = summary.id
        providerID = summary.activeProviderID
        workingDirectory = summary.workingDirectory
        state = AgentThreadCoreState(
            threadID: summary.id,
            providerID: summary.activeProviderID,
            workingDirectory: summary.workingDirectory
        )
        errorMessage = nil
        attachedConnectionGen = -1
        attachIfNeeded()
    }

    func startNewThread(providerID: NativeAgentProviderID, workingDirectory: String) {
        guard canStartNewThread else { return }
        if let onNewPane {
            onNewPane(providerID, workingDirectory)
            return
        }
        resetThread(providerID: providerID, workingDirectory: workingDirectory)
    }

    private func resetThread(providerID: NativeAgentProviderID, workingDirectory: String) {
        detach()
        pendingPaneTarget = nil
        let keepModel = providerID == self.providerID
        let previous = state
        let newID = UUID()
        self.threadID = newID
        self.providerID = providerID
        self.workingDirectory = workingDirectory
        self.state = AgentThreadCoreState(
            threadID: newID,
            providerID: providerID,
            workingDirectory: workingDirectory,
            permissionMode: previous.permissionMode
        )
        if keepModel {
            state.selectedModelID = previous.selectedModelID
            state.selectedReasoningEffort = previous.selectedReasoningEffort
        }
        self.errorMessage = nil
        self.attachedConnectionGen = -1
        attachIfNeeded()
    }

    private func performAttach() async {
        guard !Task.isCancelled else { return }
        defer { if !Task.isCancelled { isLoading = false } }
        guard let client = hostController.client else {
            errorMessage = "Not connected to \(hostController.host.name)."
            return
        }
        errorMessage = nil

        async let providersFetch: Void = refreshProviderAvailability()

        do {
            // 1. Load persisted history first so user sees full context immediately.
            let persisted = try await client.loadThread(id: threadID)
            guard !Task.isCancelled else { return }
            if let persisted {
                providerID = persisted.summary.activeProviderID
                if !persisted.summary.workingDirectory.isEmpty {
                    workingDirectory = persisted.summary.workingDirectory
                }
                let restored = AgentThreadState(
                    threadID: persisted.summary.id,
                    providerID: persisted.summary.activeProviderID,
                    workingDirectory: persisted.summary.workingDirectory
                )
                restored.restore(from: persisted)
                state = restored.core
                recordRememberedSelectionFromState()
            }

            // 2. Try subscribing to an already-running session first; if not running, ensure it.
            let sub: AgentSessionSubscription
            do {
                sub = try await client.subscribeSession(threadID: threadID, epoch: nil, afterSeq: nil)
            } catch {
                guard !Task.isCancelled else { return }
                if providerID == .hermes { _ = await providersFetch }
                guard !Task.isCancelled else { return }
                if providerID == .hermes, let reason = unavailableReasonByProvider[providerID] {
                    errorMessage = reason
                    return
                }
                let spec = launchSpec(for: providerID)
                let resumeID = persisted?.providerBindings[providerID.rawValue]?.nativeSessionID
                    ?? state.providerBindings[providerID]?.nativeSessionID
                let ensured = try await client.ensureSession(
                    AgentSessionEnsureRequest(
                        threadID: threadID,
                        launchSpec: spec,
                        workingDirectory: workingDirectory.isEmpty ? "/" : workingDirectory,
                        resumeSessionID: resumeID,
                        modelID: state.selectedModelID,
                        reasoningEffort: state.selectedReasoningEffort,
                        permissionMode: state.permissionMode,
                        initialThread: persisted,
                        mobilePaneTarget: pendingPaneTarget
                    )
                )
                guard !Task.isCancelled else { return }
                applySnapshot(ensured.snapshot)
                sub = try await client.subscribeSession(
                    threadID: threadID,
                    epoch: ensured.epoch,
                    afterSeq: ensured.latestSeq
                )
            }

            guard !Task.isCancelled else {
                await sub.unsubscribe()
                return
            }
            pendingPaneTarget = nil
            installSubscription(sub)
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            if providerID == .hermes {
                errorMessage = "\(error.localizedDescription) Run hermes-acp --check or hermes-acp --setup on \(hostController.host.name), then retry."
                state.apply(.disconnected(reason: errorMessage))
                modelChange.finish()
                unsubscribe()
            }
        }
        _ = await providersFetch
    }

    func launchSpec(for targetProviderID: NativeAgentProviderID) -> AgentProviderLaunchSpec {
        if let avail = effectiveProviderAvailability.first(where: { $0.providerID == targetProviderID }) {
            return AgentProviderLaunchSpec(
                providerID: avail.providerID,
                displayName: avail.displayName,
                protocolKind: avail.protocolKind,
                executableName: avail.executableName,
                defaultArguments: avail.defaultArguments,
                executableOverridePath: avail.isManagedAdapter ? avail.resolvedExecutablePath : nil
            )
        }
        return AgentProviderLaunchSpec.builtIn(for: targetProviderID)
            ?? AgentProviderLaunchSpec(
                providerID: targetProviderID,
                displayName: targetProviderID.rawValue.capitalized,
                protocolKind: .acp,
                executableName: targetProviderID.rawValue,
                defaultArguments: []
            )
    }

    private func recordRememberedSelectionFromState() {
        if let selectedModel = state.selectedModelID, !selectedModel.isEmpty {
            rememberedSelections[state.providerID] = (selectedModel, state.selectedReasoningEffort)
        }
    }

    private func watchModelChange() {
        modelChange.begin { [weak self] in
            self?.applySessionEvent(.disconnected(reason: "Hermes model approval timed out. Retry to reconnect."))
        }
    }

    private func applySnapshot(_ snapshot: AgentThreadCoreState) {
        state = snapshot
        state.validatePermissionMode()
        providerID = state.providerID
        if providerID == .hermes, !state.isBusy, state.hasPendingInteraction {
            watchModelChange()
        } else {
            modelChange.finish()
        }
        recordRememberedSelectionFromState()
    }

    func applySessionEvent(_ event: AgentSessionEvent) {
        modelChange.receive(event, before: state)
        state.apply(event)
        providerID = state.providerID
        if providerID == .hermes {
            if case let .disconnected(reason) = event {
                errorMessage = reason ?? "Hermes disconnected. Retry to reconnect."
                unsubscribe()
            } else if !state.isBusy, state.hasPendingInteraction {
                watchModelChange()
            }
        }
        recordRememberedSelectionFromState()
    }

    private func applyPayload(_ payload: AgentSessionSubscribePayload) {
        if let snapshot = payload.snapshot { applySnapshot(snapshot) }
        for envelope in payload.replayedEvents { applySessionEvent(envelope.event) }
    }

    private func installSubscription(_ sub: AgentSessionSubscription) {
        unsubscribe()
        subscription = sub
        applyPayload(sub.initial)

        eventTask = Task { [weak self] in
            for await envelope in sub.events {
                guard !Task.isCancelled, let self else { break }
                self.applySessionEvent(envelope.event)
            }
            if !Task.isCancelled, let self, self.providerID == .hermes, self.state.isReady {
                self.applySessionEvent(.disconnected(reason: "Hermes could not resume this session. Retry to reconnect."))
            }
        }

        resyncTask = Task { [weak self] in
            for await payload in sub.resyncs {
                guard !Task.isCancelled, let self else { break }
                self.applyPayload(payload)
            }
        }
    }

    func sendPrompt(text: String, uploadedAttachments: [AgentUploadedAttachment]) async {
        guard canSend else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !uploadedAttachments.isEmpty else { return }
        guard let client = hostController.client else {
            errorMessage = "Disconnected from host."
            return
        }

        isSending = true
        errorMessage = nil
        defer { isSending = false }

        let imagePaths = uploadedAttachments.map(\.path)
        let attachments = uploadedAttachments.map {
            AgentPromptAttachment(
                url: URL(fileURLWithPath: $0.path),
                displayName: $0.attachmentID,
                isImage: true,
                mimeType: nil
            )
        }
        let delivery: AgentPromptDelivery = state.isBusy && state.capabilities.supportsSteering ? .steer : .standard

        do {
            try await client.sendTurn(
                AgentSessionSendTurnRequest(
                    threadID: threadID,
                    displayText: trimmed,
                    wireText: trimmed,
                    imagePaths: imagePaths,
                    attachments: attachments,
                    delivery: delivery
                )
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func cancelTurn() async {
        guard !blocksActions else { return }
        guard let client = hostController.client else { return }
        do {
            try await client.cancelTurn(threadID: threadID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func respondApproval(requestID: String, decision: AgentApprovalDecision) async {
        guard let client = hostController.client else { return }
        do {
            _ = try await client.respondToApproval(
                threadID: threadID,
                requestID: requestID,
                decision: decision
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func respondQuestion(requestID: String, resolution: AgentQuestionResolution) async {
        guard let client = hostController.client else { return }
        do {
            _ = try await client.respondToQuestion(
                threadID: threadID,
                requestID: requestID,
                resolution: resolution
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectProviderAndModel(
        providerID targetProviderID: NativeAgentProviderID,
        modelID: String?,
        reasoningEffort: String?
    ) async {
        if targetProviderID == state.providerID {
            guard let modelID, !modelID.isEmpty else { return }
            await setModel(modelID: modelID, reasoningEffort: reasoningEffort)
            return
        }
        await switchProvider(to: targetProviderID, modelID: modelID, reasoningEffort: reasoningEffort)
    }

    func setModel(modelID: String, reasoningEffort: String?) async {
        guard let client = hostController.client else { return }
        errorMessage = nil
        guard !blocksActions, !isSwitchingProvider, !isLoading else { return }
        if state.providerID == .hermes {
            guard !state.isBusy, state.selectedModelID != modelID else { return }
            watchModelChange()
        }
        do {
            try await client.setModel(threadID: threadID, modelID: modelID, reasoningEffort: reasoningEffort)
        } catch {
            modelChange.finish()
            errorMessage = error.localizedDescription
        }
    }

    func switchProvider(
        to nextProvider: NativeAgentProviderID,
        modelID: String? = nil,
        reasoningEffort: String? = nil
    ) async {
        guard !blocksActions, !isSwitchingProvider, !isLoading, !state.isBusy, nextProvider != state.providerID else { return }
        guard let client = hostController.client else {
            errorMessage = "Disconnected from host."
            return
        }

        isSwitchingProvider = true
        errorMessage = nil
        defer { isSwitchingProvider = false }

        if nextProvider == .hermes {
            await refreshProviderAvailability()
            guard !blocksActions, !isClosing else { return }
            if let reason = unavailableReasonByProvider[nextProvider] {
                errorMessage = reason
                return
            }
        }
        let remembered = nextProvider == .hermes ? nil : rememberedSelections[nextProvider]
        let resolvedModelID = (modelID?.isEmpty == false) ? modelID : remembered?.modelID
        let resolvedEffort = (modelID?.isEmpty == false) ? reasoningEffort : remembered?.reasoningEffort

        do {
            let response = try await client.switchProvider(
                AgentSessionSwitchProviderRequest(
                    threadID: threadID,
                    launchSpec: launchSpec(for: nextProvider),
                    modelID: resolvedModelID,
                    reasoningEffort: resolvedEffort,
                    permissionMode: nextProvider == .hermes ? .ask : state.permissionMode
                )
            )
            guard !isClosing else { return }
            applySnapshot(response.snapshot)
            let sub = try await client.subscribeSession(
                threadID: threadID,
                epoch: response.epoch,
                afterSeq: response.latestSeq
            )
            guard !isClosing else {
                await sub.unsubscribe()
                return
            }
            installSubscription(sub)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func forkThread(throughTurnID turnID: String) async {
        guard !blocksActions, !isForking, let client = hostController.client else { return }
        isForking = true
        errorMessage = nil
        defer { isForking = false }
        do {
            let forked = try await client.forkThread(threadID: threadID, throughTurnID: turnID)
            switchThread(to: forked)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setPermissionMode(_ mode: NativeAgentPermissionMode) async {
        guard !blocksActions, state.availablePermissionModes.contains(mode) else { return }
        guard let client = hostController.client else { return }
        do {
            try await client.setPermissionMode(threadID: threadID, mode: mode)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func listWorkspaceFiles(query: String, limit: Int = 50) async -> [String] {
        guard let client = hostController.client else { return [] }
        let dir = workingDirectory.isEmpty ? "/" : workingDirectory
        return (try? await client.listWorkspaceFiles(
            workingDirectory: dir,
            query: query,
            limit: limit
        )) ?? []
    }

    func listThreads(includeAllDirectories: Bool, query: String) async -> [AgentThreadSummary] {
        guard let client = hostController.client else { return [] }
        let dir: String? = includeAllDirectories ? nil : (workingDirectory.isEmpty ? nil : workingDirectory)
        return (try? await client.listThreads(
            workingDirectory: dir,
            includeAllDirectories: includeAllDirectories,
            query: query
        )) ?? []
    }

    func togglePinThread(id: UUID) async {
        guard let client = hostController.client else { return }
        try? await client.togglePinThread(id: id)
    }

    func deleteThread(id: UUID) async {
        guard let client = hostController.client else { return }
        try? await client.deleteThread(id: id)
        if id == threadID, !state.isBusy {
            resetThread(providerID: providerID, workingDirectory: workingDirectory)
        }
    }

    func refreshSubscriptionUsage() async {
        guard let client = hostController.client else { return }
        try? await client.refreshSubscriptionUsage(threadID: threadID)
    }

    func uploadImage(data: Data, filename: String) async throws -> AgentUploadedAttachment? {
        guard let client = hostController.client else {
            throw AgentTransportError("Disconnected from host.", kind: .closed)
        }
        return try await client.uploadImageAttachment(data: data, filename: filename)
    }

    func loadThumbnail(for pathOrID: String) async {
        guard imageCache[pathOrID] == nil, let client = hostController.client else { return }
        if let fetched = try? await client.fetchImageAttachment(pathOrID: pathOrID),
           let image = UIImage(data: fetched.data) {
            imageCache[pathOrID] = image
        }
    }

    #if DEBUG
    func applyPreviewStateForTesting(_ core: AgentThreadCoreState, availability: [AgentProviderAvailability] = []) {
        applySnapshot(core)
        self.providerAvailability = availability
    }

    func setCachedImageForTesting(_ image: UIImage, for pathOrID: String) {
        imageCache[pathOrID] = image
    }
    #endif
}
