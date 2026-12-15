import Foundation

/// One monitor per live adapter, shared by all viewers of the session.
actor SubscriptionMonitor {
    enum Source: Sendable {
        case codex(JSONRPCClient)
        case acp(JSONRPCClient)
        case antigravity(StdioLineTransport.Configuration)

        func read() async throws -> AgentSubscriptionUsage? {
            switch self {
            case let .codex(client):
                let result = try await client.call(method: "account/rateLimits/read", params: .object([:]), timeout: .seconds(10))
                return .codex(result)
            case let .acp(client):
                let result = try await client.call(method: "quota/status", params: .object([:]), timeout: .seconds(10))
                return .acp(result)
            case let .antigravity(config):
                let result = try await GitProcessRunner.run(
                    executableURL: config.executableURL, arguments: ["usage", "--json"],
                    workingDirectory: config.workingDirectoryURL?.path ?? NSHomeDirectory(),
                    environment: config.environment, timeoutSeconds: 15, maxStdoutBytes: 262144, maxStderrBytes: 4096
                )
                guard result.exitCode == 0, !result.stdoutTruncated else { return nil }
                return .antigravity(try JSONDecoder().decode(AgentJSONValue.self, from: result.stdoutData))
            }
        }
    }

    private let source: Source
    private let events: AsyncStream<AgentSessionEvent>.Continuation
    private var latest: AgentSubscriptionUsage?
    private var readTask: Task<Void, Never>?
    private var resetTask: Task<Void, Never>?
    private var lastAttempt = Date.distantPast
    private var stopped = false

    init(_ source: Source, events: AsyncStream<AgentSessionEvent>.Continuation) {
        self.source = source
        self.events = events
    }

    func stop() {
        stopped = true
        readTask?.cancel()
        resetTask?.cancel()
    }

    func refresh(afterTurn: Bool = false) {
        guard !stopped, readTask == nil else { return }
        if afterTurn {
            guard case .antigravity = source, Date().timeIntervalSince(lastAttempt) >= 60 else { return }
        }
        lastAttempt = Date()
        readTask = Task { [weak self, source] in
            let usage = try? await source.read()
            await self?.finishRead(usage)
        }
    }

    private func finishRead(_ usage: AgentSubscriptionUsage?) {
        guard !Task.isCancelled, !stopped else { return }
        readTask = nil
        publish(usage)
    }

    func receive(_ notification: JSONRPCNotification) {
        guard !stopped else { return }
        switch (source, notification.method) {
        case (.codex, "account/updated"), (.acp, "auth/status_update"):
            readTask?.cancel()
            readTask = nil
            publish(nil)
            refresh()
        case (.codex, "account/rateLimits/updated"):
            guard let params = notification.params,
                  let merged = AgentSubscriptionUsage.codex(params, updating: latest) else { return }
            // A rolling notification may cover only one bucket of the pending full read.
            let needsSnapshot = latest == nil && readTask != nil
            readTask?.cancel()
            readTask = nil
            publish(merged)
            if needsSnapshot { refresh() }
        case (.acp, "quota/status_update"):
            guard let params = notification.params, let snapshot = AgentSubscriptionUsage.acp(params) else { return }
            readTask?.cancel()
            readTask = nil
            publish(snapshot)
        default: break
        }
    }

    private func publish(_ value: AgentSubscriptionUsage?) {
        var usage = value
        usage?.discardExpired(at: Date())
        if usage?.windows.isEmpty == true { usage = nil }
        guard latest != usage else { return }
        latest = usage
        events.yield(.subscriptionUsageUpdated(usage))
        resetTask?.cancel()
        guard let reset = usage?.windows.compactMap(\.resetsAt).min() else { return }
        resetTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(1, reset.timeIntervalSinceNow + 1)), clock: .continuous) }
            catch { return }
            await self?.expire()
        }
    }

    private func expire() {
        guard !Task.isCancelled, !stopped else { return }
        publish(latest)
        refresh()
    }
}
