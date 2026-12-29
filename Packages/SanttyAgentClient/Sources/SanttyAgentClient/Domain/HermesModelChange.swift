import Foundation

/// Session-level approvals can outlive the setModel RPC and never belong to a turn.
@MainActor
public struct HermesModelChange {
    public private(set) var notice: String?
    private var timeout: Task<Void, Never>?
    public var isPending: Bool { timeout != nil }

    public init() {}

    public func blocksActions(in state: AgentThreadCoreState) -> Bool {
        state.providerID == .hermes && (isPending || state.hasPendingInteraction)
    }

    public mutating func begin(onTimeout: @escaping @MainActor () async -> Void) {
        guard timeout == nil else { return }
        notice = nil
        timeout = Task {
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            await onTimeout()
        }
    }

    public mutating func finish(notice: String? = nil) {
        timeout?.cancel()
        timeout = nil
        self.notice = notice
    }

    public mutating func receive(_ event: AgentSessionEvent, before state: AgentThreadCoreState) {
        guard state.providerID == .hermes else { return }
        switch event {
        case .modelChanged, .providerSwitched, .disconnected, .userTurnSubmitted:
            finish()
        case let .notice(text) where !state.isBusy:
            finish(notice: text)
        case let .error(message, _) where !state.isBusy:
            finish(notice: message)
        case let .approvalResolved(id, decision, timedOut) where !state.isBusy:
            guard let request = state.pendingApprovals.first(where: { $0.id == id }) else { return }
            if case let .selected(optionID) = decision,
               let option = request.options.first(where: { $0.id == optionID }),
               option.kind != .rejectOnce, option.kind != .rejectAlways, timedOut != true {
                return
            }
            finish(notice: timedOut == true ? "Model approval timed out." : "Model change declined.")
        default:
            break
        }
    }
}
