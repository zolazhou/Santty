import Foundation

enum AgentSessionDisplayState: Equatable {
    case running, turnCompleted, waitingForUser, idle, failed, unknown, sessionEnded
}

/// Where an agent lives: the name of its pane (row title) and the
/// workspace › tab breadcrumb shown beneath it.
struct AgentTerminalContext: Equatable {
    let paneName: String?
    let location: String
}

enum AgentSessionTarget: Hashable, Sendable {
    case herdr(HerdrTerminalBinding)
    case nativePane(PaneID)
    case daemonThread(UUID)
    case remoteDaemonThread(coreID: String, threadID: UUID)

    var herdrBinding: HerdrTerminalBinding? {
        if case let .herdr(binding) = self { return binding }
        return nil
    }

    var nativePaneID: PaneID? {
        if case let .nativePane(paneID) = self { return paneID }
        return nil
    }

    var daemonThreadID: UUID? {
        switch self {
        case let .daemonThread(threadID): return threadID
        case let .remoteDaemonThread(_, threadID): return threadID
        default: return nil
        }
    }

    var remoteDaemonCoreID: String? {
        if case let .remoteDaemonThread(coreID, _) = self { return coreID }
        return nil
    }
}

struct DaemonAgentSessionUpdate: Equatable, Sendable {
    let threadID: UUID
    let remoteCoreID: String?
    let agent: AgentKind
    let title: String
    let workingDirectory: String
    let state: AgentSessionDisplayState
    let message: String?
    let updatedAt: Date
    let notableEvent: NativeAgentNotableEvent?

    init(
        threadID: UUID,
        remoteCoreID: String? = nil,
        agent: AgentKind,
        title: String,
        workingDirectory: String,
        state: AgentSessionDisplayState,
        message: String?,
        updatedAt: Date,
        notableEvent: NativeAgentNotableEvent?
    ) {
        self.threadID = threadID
        self.remoteCoreID = remoteCoreID
        self.agent = agent
        self.title = title
        self.workingDirectory = workingDirectory
        self.state = state
        self.message = message
        self.updatedAt = updatedAt
        self.notableEvent = notableEvent
    }
}

struct NativeAgentNotableEvent: Equatable, Sendable {
    let deduplicationKey: String
    let state: AgentSessionDisplayState
    let verb: String
    let body: String?
}

struct NativeAgentSessionUpdate: Equatable, Sendable {
    let paneID: PaneID
    let agent: AgentKind
    let title: String
    let workingDirectory: String
    let state: AgentSessionDisplayState
    let message: String?
    let updatedAt: Date

    /// Compares user-visible fields while ignoring `updatedAt`, which changes on
    /// every streaming delta and would otherwise flood `AgentSessionStore`.
    func hasSameDisplayState(as other: NativeAgentSessionUpdate) -> Bool {
        paneID == other.paneID
            && agent == other.agent
            && title == other.title
            && workingDirectory == other.workingDirectory
            && state == other.state
            && message == other.message
    }
}

struct AgentSessionSnapshot: Equatable, Identifiable {
    let id: String
    let agent: AgentKind
    let displayState: AgentSessionDisplayState
    let paneTitle: String
    let location: String
    let workingDirectory: String?
    let message: String?
    let lastEventAt: Date
    let isUnread: Bool
    let backendStatusAvailable: Bool
    let target: AgentSessionTarget
    let revision: UInt64
    var recordID: String? = nil

    var herdrBinding: HerdrTerminalBinding? { target.herdrBinding }
    var nativePaneID: PaneID? { target.nativePaneID }
    var daemonThreadID: UUID? { target.daemonThreadID }
}

struct AgentMessage: Equatable, Identifiable {
    let id: String
    let agent: AgentKind
    let title: String
    let body: String?
    let context: AgentTerminalContext
    let timestamp: Date
    var isUnread: Bool
    let target: AgentSessionTarget
    let recordID: String
    let revision: UInt64
    let state: AgentSessionDisplayState

    var herdrBinding: HerdrTerminalBinding? { target.herdrBinding }
    var nativePaneID: PaneID? { target.nativePaneID }
    var daemonThreadID: UUID? { target.daemonThreadID }
}

@MainActor
final class AgentSessionStore {
    static let didChangeNotification = Notification.Name("AgentSessionStore.didChangeNotification")
    private struct Record {
        let target: AgentSessionTarget
        var agent: AgentKind
        var word: String?
        var lastNotableKey: String?
        var title: String
        var cwd: String
        var message: String?
        var state: AgentSessionDisplayState
        var available: Bool
        var unread: Bool
        var revision: UInt64
        var updated: Date
    }
    private var records: [String: Record] = [:]
    private var revision: UInt64 = 0
    private(set) var messages: [AgentMessage] = []
    var onNotification: ((AgentMessage) -> Void)?
    var isTargetVisible: ((AgentSessionTarget) -> Bool)?
    var context: ((AgentSessionTarget) -> AgentTerminalContext?)?

    static func key(_ binding: HerdrTerminalBinding) -> String { binding.coreID + "/" + binding.address }
    static func nativeKey(_ paneID: PaneID) -> String { "native/" + paneID.uuidString }
    static func daemonKey(_ threadID: UUID, remoteCoreID: String? = nil) -> String {
        if let remoteCoreID {
            return "remote-daemon/" + remoteCoreID + "/" + threadID.uuidString
        }
        return "daemon/" + threadID.uuidString
    }
    private func key(_ binding: HerdrTerminalBinding, _ record: String) -> String {
        Self.key(binding) + "#" + record
    }

    var snapshots: [AgentSessionSnapshot] {
        records.filter { $0.value.state != .sessionEnded }.map { id, record in snapshot(id, record) }.sorted {
            if $0.isUnread != $1.isUnread { return $0.isUnread }
            if ($0.displayState == .waitingForUser || $0.displayState == .failed) != ($1.displayState == .waitingForUser || $1.displayState == .failed) {
                return $0.displayState == .waitingForUser || $0.displayState == .failed
            }
            return $0.lastEventAt == $1.lastEventAt ? $0.id < $1.id : $0.lastEventAt > $1.lastEventAt
        }
    }
    var messageSnapshots: [AgentSessionSnapshot] {
        messages.reversed().map { message in
            let live = context?(message.target)
            return .init(
                id: message.id, agent: message.agent, displayState: message.state,
                paneTitle: live?.paneName ?? message.context.paneName ?? message.context.location,
                location: live?.location ?? message.context.location, workingDirectory: nil,
                message: [message.title, message.body].compactMap { $0 }.joined(separator: ": "),
                lastEventAt: message.timestamp, isUnread: message.isUnread,
                backendStatusAvailable: records[message.recordID]?.available == true,
                target: message.target, revision: message.revision, recordID: message.recordID)
        }
    }
    var unreadCount: Int { messages.filter(\.isUnread).count }

    private func snapshot(_ id: String, _ record: Record) -> AgentSessionSnapshot {
        let live = context?(record.target)
        return .init(id: id, agent: record.agent, displayState: record.state,
                     paneTitle: live?.paneName ?? record.title, location: live?.location ?? "",
                     workingDirectory: record.cwd.isEmpty ? nil : record.cwd,
                     message: record.message, lastEventAt: record.updated, isUnread: record.unread,
                     backendStatusAvailable: record.available, target: record.target, revision: record.revision)
    }

    func replaceSnapshot(_ terminals: [(HerdrTerminalBinding, HerdrCoreTerminal)], now: Date = Date()) {
        let before = snapshots, oldMessages = messages
        let active = Set(terminals.map { Self.key($0.0) })
        for id in Array(records.keys) {
            guard case let .herdr(binding) = records[id]?.target else { continue }
            if !active.contains(Self.key(binding)) {
                records[id]?.available = false
            }
        }
        for (binding, terminal) in terminals { apply(terminal, binding: binding, baseline: true, now: now, publish: false) }
        publishIfChanged(before, oldMessages)
    }

    func apply(_ terminal: HerdrCoreTerminal, binding: HerdrTerminalBinding, baseline: Bool = false,
               now: Date = Date(), publish: Bool = true) {
        let before = publish ? snapshots : [], oldMessages = publish ? messages : []
        var reports = terminal.records ?? [:]
        if let status = terminal.status { reports[""] = status }
        let live = terminal.state == "live" && terminal.reason == nil
        let ids = Set(reports.keys.map { key(binding, $0) })
        for id in Array(records.keys) {
            guard case let .herdr(existingBinding) = records[id]?.target,
                  Self.key(existingBinding) == Self.key(binding),
                  (!live || !ids.contains(id)) else { continue }
            if records[id]?.state != .sessionEnded {
                revision += 1
                records[id]?.revision = revision
                records[id]?.updated = now
            }
            records[id]?.state = .sessionEnded
            records[id]?.word = nil
            records[id]?.available = live
        }
        if live {
            let target = AgentSessionTarget.herdr(binding)
            for (reportID, status) in reports {
                let id = key(binding, reportID), old = records[id]
                let app = status.app?.trimmingCharacters(in: .whitespacesAndNewlines)
                let kind = AgentKind(rawValue: app?.isEmpty == false ? app! : "agent")
                let changed = old?.word != status.state || old?.agent != kind
                if changed { revision += 1 }
                let state: AgentSessionDisplayState = switch status.state {
                case "working": .running
                case "blocked": .waitingForUser
                case "error": .failed
                case "done": old?.unread == true ? .turnCompleted : .idle
                case "idle": .idle
                default: .unknown
                }
                let title = [terminal.title.isEmpty ? nil : terminal.title, binding.routedAddress,
                             reportID.isEmpty ? nil : reportID].compactMap { $0 }.joined(separator: " · ")
                let summary = [status.title.map { String($0.prefix(4096)) }, status.msg.map { String($0.prefix(16384)) }]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
                var record = Record(target: target, agent: kind, word: status.state, lastNotableKey: old?.lastNotableKey,
                    title: title, cwd: terminal.foreground?.cwd ?? terminal.cwd,
                    message: summary.isEmpty ? nil : summary,
                    state: state, available: true, unread: old?.unread ?? false,
                    revision: changed ? revision : old?.revision ?? revision, updated: changed ? now : old?.updated ?? now)
                if !baseline, changed, ["blocked", "error", "done"].contains(status.state) {
                    let state: AgentSessionDisplayState = status.state == "blocked" ? .waitingForUser : status.state == "error" ? .failed : .turnCompleted
                    let verb = status.state == "done" ? "finished" : status.state == "error" ? "reported an error" : "needs attention"
                    let message = AgentMessage(id: UUID().uuidString, agent: record.agent,
                        title: record.agent.displayName + " " + verb, body: record.message,
                        context: context?(target) ?? AgentTerminalContext(paneName: nil, location: title),
                        timestamp: now, isUnread: true,
                        target: target, recordID: id, revision: record.revision, state: state)
                    record.unread = true
                    record.state = state
                    records[id] = record
                    messages.append(message)
                    if messages.count > 256 { messages.removeFirst(messages.count - 256) }
                    if isTargetVisible?(target) != true { onNotification?(message) }
                }
                records[id] = record
            }
        }
        evictEndedRecordsIfNeeded()
        if publish { publishIfChanged(before, oldMessages) }
    }

    func upsertNativeAgent(
        _ update: NativeAgentSessionUpdate,
        notableEvent: NativeAgentNotableEvent? = nil,
        baseline: Bool = false,
        now: Date = Date(),
        publish: Bool = true
    ) {
        let before = publish ? snapshots : [], oldMessages = publish ? messages : []
        let id = Self.nativeKey(update.paneID)
        let target = AgentSessionTarget.nativePane(update.paneID)
        let old = records[id]

        let resolvedState: AgentSessionDisplayState = {
            if let notableEvent, !baseline {
                return notableEvent.state
            }
            if update.state == .idle, old?.unread == true, old?.state == .turnCompleted {
                return .turnCompleted
            }
            return update.state
        }()

        let shouldEmitNotable = !baseline
            && notableEvent != nil
            && old?.lastNotableKey != notableEvent?.deduplicationKey
        let stateChanged = old == nil
            || old?.state != resolvedState
            || old?.agent != update.agent
            || old?.available != true
            || shouldEmitNotable
        if stateChanged { revision += 1 }

        let trimmedMessage = update.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMessage = trimmedMessage?.isEmpty == false ? String(trimmedMessage!.prefix(16384)) : nil
        let effectiveUpdatedAt: Date = {
            if shouldEmitNotable { return now }
            if let old, !stateChanged { return old.updated }
            if old == nil { return update.updatedAt }
            return now
        }()

        var record = Record(
            target: target,
            agent: update.agent,
            word: nil,
            lastNotableKey: shouldEmitNotable ? notableEvent?.deduplicationKey : old?.lastNotableKey,
            title: update.title,
            cwd: update.workingDirectory,
            message: normalizedMessage,
            state: resolvedState,
            available: true,
            unread: old?.unread ?? false,
            revision: stateChanged ? revision : old?.revision ?? revision,
            updated: effectiveUpdatedAt
        )

        if shouldEmitNotable, let notableEvent {
            let trimmedBody = notableEvent.body?.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = trimmedBody?.isEmpty == false ? String(trimmedBody!.prefix(16384)) : record.message
            let message = AgentMessage(
                id: UUID().uuidString,
                agent: record.agent,
                title: record.agent.displayName + " " + notableEvent.verb,
                body: body,
                context: context?(target) ?? AgentTerminalContext(paneName: update.title, location: ""),
                timestamp: now,
                isUnread: true,
                target: target,
                recordID: id,
                revision: record.revision,
                state: notableEvent.state
            )
            record.unread = true
            record.state = notableEvent.state
            if let body { record.message = body }
            records[id] = record
            messages.append(message)
            if messages.count > 256 { messages.removeFirst(messages.count - 256) }
            if isTargetVisible?(target) != true { onNotification?(message) }
        } else {
            records[id] = record
        }

        evictEndedRecordsIfNeeded()
        if publish { publishIfChanged(before, oldMessages) }
    }

    func removeNativeAgent(_ paneID: PaneID, now: Date = Date(), publish: Bool = true) {
        let id = Self.nativeKey(paneID)
        guard records[id] != nil else { return }
        let before = publish ? snapshots : []
        if records[id]?.state != .sessionEnded {
            revision += 1
            records[id]?.revision = revision
            records[id]?.updated = now
        }
        records[id]?.state = .sessionEnded
        records[id]?.available = false
        evictEndedRecordsIfNeeded()
        if publish { publishIfChanged(before, messages) }
    }

    func reconcileNativeAgents(
        _ updates: [NativeAgentSessionUpdate],
        now: Date = Date(),
        publish: Bool = true
    ) {
        let before = publish ? snapshots : [], oldMessages = publish ? messages : []
        let activeIDs = Set(updates.map(\.paneID))
        for id in Array(records.keys) {
            guard case let .nativePane(paneID) = records[id]?.target, !activeIDs.contains(paneID) else { continue }
            if records[id]?.state != .sessionEnded {
                revision += 1
                records[id]?.revision = revision
                records[id]?.updated = now
            }
            records[id]?.state = .sessionEnded
            records[id]?.available = false
        }
        for update in updates {
            upsertNativeAgent(update, notableEvent: nil, baseline: true, now: now, publish: false)
        }
        evictEndedRecordsIfNeeded()
        if publish { publishIfChanged(before, oldMessages) }
    }

    /// Reconciles active `santtyd` background sessions that do not currently have an open pane.
    func reconcileDaemonAgents(
        _ updates: [DaemonAgentSessionUpdate],
        remoteCoreID: String? = nil,
        baseline: Bool = false,
        now: Date = Date(),
        publish: Bool = true
    ) {
        if updates.isEmpty {
            let hasMatchingExisting = records.values.contains { record in
                switch record.target {
                case .daemonThread where remoteCoreID == nil:
                    return true
                case let .remoteDaemonThread(cid, _) where remoteCoreID == cid:
                    return true
                default:
                    return false
                }
            }
            if !hasMatchingExisting { return }
        }
        let before = publish ? snapshots : [], oldMessages = publish ? messages : []
        let activeIDs = Set(updates.map(\.threadID))
        for id in Array(records.keys) {
            let matchesScope: Bool
            let existingThreadID: UUID?
            switch records[id]?.target {
            case let .daemonThread(tid) where remoteCoreID == nil:
                matchesScope = true
                existingThreadID = tid
            case let .remoteDaemonThread(cid, tid) where remoteCoreID == cid:
                matchesScope = true
                existingThreadID = tid
            default:
                matchesScope = false
                existingThreadID = nil
            }
            guard matchesScope, let threadID = existingThreadID, !activeIDs.contains(threadID) else { continue }
            if records[id]?.state != .sessionEnded {
                revision += 1
                records[id]?.revision = revision
                records[id]?.updated = now
            }
            records[id]?.state = .sessionEnded
            records[id]?.available = false
        }
        for update in updates {
            let effectiveCoreID = update.remoteCoreID ?? remoteCoreID
            let id = Self.daemonKey(update.threadID, remoteCoreID: effectiveCoreID)
            let target: AgentSessionTarget = effectiveCoreID.map {
                .remoteDaemonThread(coreID: $0, threadID: update.threadID)
            } ?? .daemonThread(update.threadID)
            let old = records[id]

            let notableEvent = update.notableEvent
            let shouldEmitNotable = !baseline
                && notableEvent != nil
                && old?.lastNotableKey != notableEvent?.deduplicationKey
            let resolvedState: AgentSessionDisplayState = {
                if let notableEvent, shouldEmitNotable {
                    return notableEvent.state
                }
                if update.state == .idle, old?.unread == true, old?.state == .turnCompleted {
                    return .turnCompleted
                }
                return update.state
            }()
            let stateChanged = old == nil
                || old?.state != resolvedState
                || old?.agent != update.agent
                || old?.available != true
                || shouldEmitNotable
            if stateChanged { revision += 1 }

            let trimmedMessage = update.message?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedMessage = trimmedMessage?.isEmpty == false ? String(trimmedMessage!.prefix(16384)) : nil
            let effectiveUpdatedAt: Date = {
                if shouldEmitNotable { return now }
                if let old, !stateChanged { return old.updated }
                if old == nil { return update.updatedAt }
                return now
            }()

            var record = Record(
                target: target,
                agent: update.agent,
                word: nil,
                lastNotableKey: shouldEmitNotable ? notableEvent?.deduplicationKey : (old?.lastNotableKey ?? (baseline ? notableEvent?.deduplicationKey : nil)),
                title: update.title,
                cwd: update.workingDirectory,
                message: normalizedMessage,
                state: resolvedState,
                available: true,
                unread: old?.unread ?? false,
                revision: stateChanged ? revision : old?.revision ?? revision,
                updated: effectiveUpdatedAt
            )

            if shouldEmitNotable, let notableEvent {
                let trimmedBody = notableEvent.body?.trimmingCharacters(in: .whitespacesAndNewlines)
                let body = trimmedBody?.isEmpty == false ? String(trimmedBody!.prefix(16384)) : record.message
                let message = AgentMessage(
                    id: UUID().uuidString,
                    agent: record.agent,
                    title: record.agent.displayName + " " + notableEvent.verb,
                    body: body,
                    context: context?(target) ?? AgentTerminalContext(paneName: update.title, location: "Background · santtyd"),
                    timestamp: now,
                    isUnread: true,
                    target: target,
                    recordID: id,
                    revision: record.revision,
                    state: notableEvent.state
                )
                record.unread = true
                record.state = notableEvent.state
                if let body { record.message = body }
                records[id] = record
                messages.append(message)
                if messages.count > 256 { messages.removeFirst(messages.count - 256) }
                if isTargetVisible?(target) != true { onNotification?(message) }
            } else {
                records[id] = record
            }
        }
        evictEndedRecordsIfNeeded()
        if publish { publishIfChanged(before, oldMessages) }
    }

    func markUnavailable(coreID: String? = nil) {
        guard records.values.contains(where: {
            guard $0.available, case let .herdr(binding) = $0.target else { return false }
            return coreID == nil || binding.coreID == coreID
        }) else { return }
        let before = snapshots
        for id in Array(records.keys) {
            guard case let .herdr(binding) = records[id]?.target,
                  coreID == nil || binding.coreID == coreID else { continue }
            records[id]?.available = false
        }
        publishIfChanged(before, messages)
    }

    func remove(_ binding: HerdrTerminalBinding) {
        let before = snapshots
        for id in Array(records.keys) {
            guard case let .herdr(existingBinding) = records[id]?.target,
                  Self.key(existingBinding) == Self.key(binding) else { continue }
            records[id]?.state = .sessionEnded
            records[id]?.available = false
        }
        publishIfChanged(before, messages)
    }

    private func evictEndedRecordsIfNeeded() {
        // Retain unread and live entries; only evict old ended records.
        if records.count > 1024 {
            let ended = records.filter { $0.value.state == .sessionEnded && !$0.value.unread }.sorted { $0.value.updated < $1.value.updated }
            for (id, _) in ended.prefix(records.count - 1024) { records.removeValue(forKey: id) }
        }
    }

    func markViewed(_ observed: [AgentSessionSnapshot]) {
        let before = snapshots, oldMessages = messages
        for item in observed {
            guard var record = records[item.id], record.available, record.revision == item.revision else { continue }
            record.unread = false
            if record.state == .turnCompleted { record.state = .idle }
            records[item.id] = record
            for i in messages.indices where messages[i].recordID == item.id && messages[i].revision <= item.revision { messages[i].isUnread = false }
        }
        publishIfChanged(before, oldMessages)
    }

    func acknowledge(_ item: AgentSessionSnapshot) {
        let before = snapshots, oldMessages = messages
        if let index = messages.firstIndex(where: { $0.id == item.id && $0.revision == item.revision }) {
            messages[index].isUnread = false
            let message = messages[index]
            if var record = records[message.recordID] {
                record.unread = messages.contains { $0.recordID == message.recordID && $0.isUnread }
                if !record.unread, record.state == .turnCompleted { record.state = .idle }
                records[message.recordID] = record
            }
        } else if var record = records[item.id], record.revision == item.revision {
            record.unread = false
            if record.state == .turnCompleted { record.state = .idle }
            records[item.id] = record
            for index in messages.indices where messages[index].recordID == item.id && messages[index].revision <= item.revision {
                messages[index].isUnread = false
            }
        }
        publishIfChanged(before, oldMessages)
    }

    func clearEnded() {
        let before = snapshots, oldMessages = messages
        records = records.filter { $0.value.state != .sessionEnded || $0.value.unread }
        messages.removeAll { !$0.isUnread }
        publishIfChanged(before, oldMessages)
    }

    private func publishIfChanged(_ before: [AgentSessionSnapshot], _ oldMessages: [AgentMessage]) {
        if before != snapshots || oldMessages != messages {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
}
