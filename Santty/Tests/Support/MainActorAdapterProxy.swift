import Foundation
@testable import Santty

actor MainActorAdapterProxy: AgentProviderAdapter {
    nonisolated let providerID: NativeAgentProviderID
    nonisolated let events: AsyncStream<AgentSessionEvent>
    private let continuation: AsyncStream<AgentSessionEvent>.Continuation
    private let factory: AgentSessionPaneController.AdapterFactory
    private var inner: (any AgentProviderAdapter)?
    private var forwardTask: Task<Void, Never>?

    init(
        providerID: NativeAgentProviderID,
        factory: @escaping AgentSessionPaneController.AdapterFactory
    ) {
        self.providerID = providerID
        self.factory = factory
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream
        self.continuation = continuation
    }

    func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
        let factory = self.factory
        let pid = self.providerID
        let created: (any AgentProviderAdapter)? = await MainActor.run {
            factory(pid)
        }
        guard let created else {
            throw AgentTransportError("No adapter configured for \(pid.rawValue).", kind: .notInstalled)
        }
        inner = created
        forwardTask?.cancel()
        forwardTask = Task { [continuation] in
            for await event in created.events {
                if Task.isCancelled { break }
                continuation.yield(event)
            }
        }
        return try await created.startSession(request)
    }

    func sendPrompt(_ request: AgentPromptRequest) async throws {
        guard let inner else { throw AgentTransportError("Agent is not connected.", kind: .closed) }
        try await inner.sendPrompt(request)
    }

    func cancelTurn() async throws {
        try await inner?.cancelTurn()
    }

    func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {
        try await inner?.respondToApproval(requestID: requestID, decision: decision)
    }

    func respondToQuestion(requestID: String, resolution: AgentQuestionResolution) async throws {
        try await inner?.respondToQuestion(requestID: requestID, resolution: resolution)
    }

    func refreshSubscriptionUsage() async {
        await inner?.refreshSubscriptionUsage()
    }

    func setModel(_ modelID: String, reasoningEffort: String?) async throws {
        try await inner?.setModel(modelID, reasoningEffort: reasoningEffort)
    }

    func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {
        try await inner?.setPermissionMode(mode)
    }

    func stop() async {
        forwardTask?.cancel()
        forwardTask = nil
        if let inner {
            await inner.stop()
        }
        inner = nil
        continuation.finish()
    }
}

extension AgentSessionPaneController {
    typealias AdapterFactory = @MainActor (NativeAgentProviderID) -> (any AgentProviderAdapter)?

    convenience init(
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
        threadStore: AgentThreadStore = .shared,
        settingsStore: NativeAgentSettingsStore = .shared,
        fontSettingsDefaults: UserDefaults = .standard,
        adapterFactory: @escaping AdapterFactory
    ) {
        let service = MockAgentService(threadStore: threadStore, adapterFactory: { spec in
            MainActorAdapterProxy(providerID: spec.providerID, factory: adapterFactory)
        })
        self.init(id: id, providerID: providerID, workingDirectory: workingDirectory,
                  remote: remote, threadID: threadID, resumeSessionID: resumeSessionID,
                  modelID: modelID, reasoningEffort: reasoningEffort, permissionMode: permissionMode,
                  zoomScale: zoomScale, imageStore: threadStore.imageAttachmentStore, settingsStore: settingsStore,
                  fontSettingsDefaults: fontSettingsDefaults, sessionService: service)
    }
}
