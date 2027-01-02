import Foundation
import SanttyAgentClient

@MainActor
final class HerdrTerminalSession {
    enum State: Equatable { case connecting, live, disconnected, failed(String), finished }
    private(set) var binding: HerdrTerminalBinding?
    private(set) var record: HerdrCoreTerminal?
    private(set) var state: State = .connecting
    var onChange: (() -> Void)?
    var onReset: (() -> Void)?
    var beforeRun: (() async throws -> Void)?
    private let observerID = UUID()
    private let paneID: UUID
    let viewerOnly: Bool
    let remote: HerdrRemote?
    private var remoteReady = false
    private var machine: HerdrMachine?
    private let cwd: String?
    private let client: HerdrCoreClient
    private var viewport: TerminalStreamViewport?
    private var surfaceReady = false
    private var requested = false
    private var stopped = false
    private var task: Task<Void, Never>?
    private var connection: (any HerdrTerminalStream)?
    private var machineEvents: Task<Void, Never>?
    private var channel: UInt32?
    private var consumer: HerdrTerminalOutput?
    private var focused = false
    private var sentSize: [UInt16]?
    private var sentFacts: Data?
    private(set) var createResultUnknown = false
    private nonisolated let inputSink = HerdrTerminalInput()
    typealias OutputFactory = @MainActor (
        @escaping @Sendable (Data) -> Void,
        @escaping @Sendable (TerminalStreamViewport) -> Void
    ) -> any TerminalStreamEndpoint
    private let outputFactory: OutputFactory
    private let controlSocketPath: String?
    private let navigatorSocketPath: String?
    private let displayColors: @MainActor () -> [String: String]
    private(set) lazy var output: any TerminalStreamEndpoint = outputFactory({ [inputSink] data in
        inputSink.write(data)
    }, { [weak self] viewport in
        Task { @MainActor [weak self] in self?.updateViewport(viewport) }
    })

    init(paneID: UUID, cwd: String?, binding: HerdrTerminalBinding?, remote: HerdrRemote? = nil,
         runPending: Bool = false, viewerOnly: Bool = false, client: HerdrCoreClient = .shared,
         outputFactory: @escaping OutputFactory, controlSocketPath: String? = nil,
         navigatorSocketPath: String? = nil,
         displayColors: @escaping @MainActor () -> [String: String] = { [:] }) {
        self.paneID = paneID; self.cwd = cwd; self.binding = binding; self.client = client
        self.remote = remote; self.createResultUnknown = runPending; self.viewerOnly = viewerOnly
        self.outputFactory = outputFactory; self.controlSocketPath = controlSocketPath
        self.navigatorSocketPath = navigatorSocketPath
        self.displayColors = displayColors
    }

    /// Synchronous routing to the channel current at this call; never queues
    /// input on the main actor for delivery after a reconnect.
    @discardableResult
    nonisolated func writeInput(_ data: Data) -> Bool { inputSink.write(data) }

    func start() {
        guard !requested else { return }
        requested = true
        if remote?.pairedID != nil {
            remoteReady = true
        } else if let remote {
            client.observeMachine(remote.id, token: observerID) { [weak self] in self?.machineChanged($0) }
        }
        connectIfNeeded()
    }

    private func machineChanged(_ machine: HerdrMachine?) {
        guard !stopped, state != .finished else { return }
        let changed = self.machine != machine
        self.machine = machine
        remoteReady = machine?.state == "connected"
        if !remoteReady {
            let nextState = State.failed(machine?.status ?? "Remote machine unavailable. Check Settings → Machines.")
            guard state != nextState else { return }
            onReset?()
            disconnectViewer()
            state = nextState
            onChange?()
        } else if channel == nil, changed || state == .disconnected {
            state = .connecting
            onChange?()
            connectIfNeeded()
        }
    }
    func surfaceAttached() { surfaceReady = true; connectIfNeeded() }
    func surfaceDetached() { surfaceReady = false; disconnectViewer() }

    func retry() {
        guard !stopped, state != .finished else { return }
        state = .disconnected
        connectIfNeeded()
    }

    private func connectIfNeeded() {
        guard requested, surfaceReady, viewport != nil, task == nil, channel == nil, !stopped,
              state != .finished, remote == nil || remoteReady else { return }
        state = .connecting
        onChange?()
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.task = nil
                if self.state == .connecting, self.channel == nil { self.connectIfNeeded() }
            }
            do {
                if viewerOnly, binding == nil { throw HerdrCoreError("An external viewer requires its original terminal binding", kind: "invalid_terminal") }
                if let remote, remote.pairedID != nil {
                    try await connectMachine(remote)
                } else {
                    try await connectCore()
                }
            } catch is CancellationError { }
            catch {
                guard !stopped else { return }
                let error = error as? HerdrCoreError ?? HerdrCoreError(error.localizedDescription)
                if remote?.pairedID == nil, binding == nil, !["connection", "unavailable", "protocol", "ambiguous_run", "timeout"].contains(error.kind) {
                    createResultUnknown = false
                }
                if error.kind == "connection", !createResultUnknown { state = .disconnected; onChange?(); scheduleReconnect() }
                else { fail(error) }
            }
        }
    }

    private func resolveBinding(
        lookup: () async throws -> [HerdrTerminalBinding],
        run: () async throws -> HerdrTerminalBinding
    ) async throws {
        guard binding == nil else { return }
        let matches = try await lookup()
        guard matches.count <= 1 else { throw HerdrCoreError("Multiple terminals have this pane label.", kind: "ambiguous_run") }
        if let match = matches.first {
            binding = match
        } else {
            guard !createResultUnknown else {
                throw HerdrCoreError("The previous run result is unknown. Retry checks for its pane label; it will not start a duplicate shell.", kind: "ambiguous_run")
            }
            guard !stopped, surfaceReady, remote == nil || remoteReady else { return }
            createResultUnknown = true
            onChange?()
            do { try await beforeRun?() }
            catch { createResultUnknown = false; onChange?(); throw error }
            guard !stopped, surfaceReady, remote == nil || remoteReady else {
                createResultUnknown = false
                onChange?()
                return
            }
            // Keep a successful binding even when close raced the run.
            binding = try await run()
        }
        createResultUnknown = false
        onChange?()
    }

    private struct Attached: Decodable, Sendable { let channel: UInt32; let terminal: HerdrCoreTerminal }

    private func connectCore() async throws {
        let connection = try await client.connection()
        try Task.checkCancellation()
        guard !stopped, surfaceReady, remote == nil || remoteReady else { return }
        try await resolveBinding {
            struct List: Decodable, Sendable { let terminals: [HerdrCoreTerminal] }
            let existing: List = try await HerdrCoreClient.request(connection, "terminal.list",
                ["all": true, "labels": ["santty-pane": paneID.uuidString]])
            return existing.terminals.compactMap { client.binding(for: $0, remote: remote, connection: connection) }
        } run: {
            var environment = ["TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "Santty",
                               "SANTTY_PANE_ID": paneID.uuidString]
            if remote != nil { environment["SANTTY_TARGET"] = "app:" + CLIControlServer.appID.uuidString }
            if remote == nil, let controlSocketPath { environment["SANTTY_CONTROL_SOCKET"] = controlSocketPath }
            if remote == nil, let navigatorSocketPath {
                environment["SANTTY_NAV_SOCK"] = navigatorSocketPath
            }
            var params: [String: Any] = ["keep": true, "no_parent": true,
                "labels": ["santty-pane": paneID.uuidString], "env": environment]
            if let remote {
                params["on"] = remote.id
                if let cwd { params["cwd"] = cwd }
            } else { params["cwd"] = cwd ?? FileManager.default.homeDirectoryForCurrentUser.path }
            let created: HerdrCoreTerminal = try await HerdrCoreClient.request(connection, "terminal.run", params)
            guard let createdBinding = client.binding(for: created, remote: remote, connection: connection) else {
                throw HerdrCoreError("Core returned a terminal on an unexpected machine", kind: "protocol")
            }
            return createdBinding
        }
        guard let binding, !stopped else { return }
        try client.check(binding, connection: connection)
        client.observe(binding, id: observerID) { [weak self] record, error in
            guard let self, !self.stopped else { return }
            if let error { self.streamEnded(error) }
            else if let record {
                self.apply(record)
                if record.state == "live", record.reason == nil, self.channel == nil { self.connectIfNeeded() }
            } else if self.remote != nil { self.streamEnded(nil) }
            else { self.fail(HerdrCoreError("This terminal is no longer available.", kind: "not_found")) }
        }
        let current = try await client.terminal(binding)
        apply(current)
        guard current.state == "live", !stopped, surfaceReady, let viewport else { return }
        let attached: Attached = try await HerdrCoreClient.request(connection, "terminal.attach",
            ["terminal": binding.routedAddress, "cols": viewport.columns, "rows": viewport.rows,
             "history": client.settings.historyLines, "resumed": true, "display": displayFacts()])
        guard !stopped, surfaceReady, remote == nil || remoteReady else { connection.detach(channel: attached.channel); return }
        guard client.binding(for: attached.terminal, remote: remote, connection: connection) == binding else {
            connection.detach(channel: attached.channel)
            throw HerdrCoreError("Core attached a different terminal identity", kind: "identity_changed")
        }
        install(attached, connection: connection)
    }

    private func connectMachine(_ remote: HerdrRemote) async throws {
        let daemon = try SanttyAgentServiceRegistry.shared.machineClient(for: remote)
        try await resolveBinding {
            try await daemon.relayBindings(core: remote.id, paneID: paneID)
        } run: {
            let result = try await daemon.herdrTerminalRun(workingDirectory: cwd, paneID: paneID, expectedCoreID: remote.id)
            return try result.terminal.relayBinding(core: remote.id)
        }
        guard let binding, !stopped, surfaceReady, let viewport else { return }
        guard binding.coreID == remote.id, binding.remote == true else {
            throw HerdrCoreError("Unexpected machine binding.", kind: "identity_changed")
        }
        let list = try await daemon.herdrTerminalList(includeFinished: true)
        guard list.coreID == remote.id,
              let current = list.terminals.first(where: { $0.address == binding.address && !$0.remote }),
              try current.relayBinding(core: remote.id) == binding else {
            throw HerdrCoreError("The saved remote terminal is unavailable.", kind: "identity_changed")
        }
        apply(current.record)
        guard current.state == "live", !stopped, surfaceReady else { return }
        let display = try JSONDecoder().decode([String: AgentJSONValue].self, from: JSONSerialization.data(withJSONObject: displayFacts()))
        let viewer = try await daemon.openHerdrViewer(.init(coreID: remote.id, address: binding.address,
            remote: false, cols: viewport.columns, rows: viewport.rows, historyLines: client.settings.historyLines, display: display))
        let attached = viewer.attachment
        guard (try? attached.terminal.relayBinding(core: remote.id)) == binding else {
            await daemon.detachHerdrViewer(viewer)
            throw HerdrCoreError("Remote terminal identity changed.", kind: "identity_changed")
        }
        guard !stopped, surfaceReady else { await daemon.detachHerdrViewer(viewer); return }
        let stream = HerdrMachineStream(client: daemon, viewer: viewer)
        install(.init(channel: attached.channel, terminal: attached.terminal.record), connection: stream)
        machineEvents = Task { [weak self, weak stream] in
            for await event in await daemon.subscribeHerdrEvents() {
                guard !Task.isCancelled, let self, let stream, self.connection === stream else { break }
                if event.kind == .disconnected { self.streamEnded(nil); break }
                guard event.coreID == remote.id else { continue }
                if event.removedRoutedAddress == binding.address { self.streamEnded(nil); break }
                if let item = event.terminal ?? event.terminals?.first(where: { !$0.remote && $0.address == binding.address }),
                   (try? item.relayBinding(core: remote.id)) == binding {
                    self.apply(item.record)
                }
            }
        }
    }

    private func install(_ attached: Attached, connection: any HerdrTerminalStream) {
        onReset?()
        output.reset()
        self.connection = connection
        channel = attached.channel
        let consumer = HerdrTerminalOutput(output: output, connection: connection, channel: attached.channel) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.connection === connection, self.channel == attached.channel else { return }
                self.streamEnded(error)
            }
        }
        self.consumer = consumer
        // Restore data may already contain queries. Bind replies before
        // registering the stream, not after its first frames can parse.
        inputSink.attach(connection: connection, channel: attached.channel)
        connection.register(channel: attached.channel) { result in consumer.receive(result) }
        state = .live
        apply(attached.terminal)
        if let latest = self.viewport { updateViewport(latest) }
        setFocused(focused)
        onChange?()
    }

    private func apply(_ record: HerdrCoreTerminal) {
        self.record = record
        if record.state == "finished" { state = .finished; disconnectViewer() }
        onChange?()
    }

    func updateViewport(_ viewport: TerminalStreamViewport) {
        guard viewport.columns > 0, viewport.rows > 0 else { return }
        self.viewport = viewport
        if let channel, let connection {
            let size = [viewport.columns, viewport.rows]
            if sentSize != size {
                sentSize = size
                connection.send(channel: channel, kind: 3,
                    payload: HerdrCoreFrame.little(viewport.columns) + HerdrCoreFrame.little(viewport.rows))
            }
            updateDisplay()
        } else { connectIfNeeded() }
    }

    func setFocused(_ focused: Bool) {
        self.focused = focused
        // Ghostty sends requested focus reports through DATA. FACTS claims size ownership
        // without asking core to inject a duplicate focus report into the program.
        if focused, let channel, let connection {
            if let facts = try? JSONSerialization.data(withJSONObject: displayFacts(), options: .sortedKeys) {
                connection.send(channel: channel, kind: 5, payload: facts)
                sentFacts = facts
            }
        }
    }

    private func displayFacts() -> [String: Any] {
        var facts: [String: Any] = displayColors().mapValues { $0 as Any }
        if let viewport, viewport.cellWidthPixels > 0, viewport.cellHeightPixels > 0 {
            facts["cell"] = [viewport.cellWidthPixels, viewport.cellHeightPixels]
        }
        return facts
    }
    func updateDisplay() {
        guard let channel, let connection,
              let facts = try? JSONSerialization.data(withJSONObject: displayFacts(), options: .sortedKeys),
              facts != sentFacts else { return }
        sentFacts = facts
        connection.send(channel: channel, kind: 5, payload: facts)
    }

    private func streamEnded(_ error: HerdrCoreError?) {
        guard !stopped else { return }
        if remote != nil { onReset?() }
        disconnectViewer()
        if state == .finished { return }
        state = .disconnected
        onChange?()
        scheduleReconnect()
    }
    private func scheduleReconnect() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled, self.state == .disconnected else { return }
            self.connectIfNeeded()
        }
    }
    private func fail(_ error: HerdrCoreError) {
        disconnectViewer()
        state = .failed(error.localizedDescription)
        onChange?()
    }
    private func disconnectViewer() {
        machineEvents?.cancel(); machineEvents = nil
        inputSink.detach()
        consumer?.invalidate(); consumer = nil
        if let channel { connection?.detach(channel: channel) }
        channel = nil; connection = nil; sentSize = nil; sentFacts = nil
    }
    /// Synchronous close admission fence; no new viewer attach/input while a
    /// multi-pane close waits for its peers. Does not kill a program.
    func beginViewerClose() {
        stopped = true
        disconnectViewer()
        client.removeObserver(observerID)
        // Keep the machine observer until cleanup succeeds. A failed remote
        // close must still observe recovery and reconnect the original binding.
    }

    /// Final viewer detach for window/app closure, not transient view hiding.
    /// Await a pending run so its binding/ambiguity can still be saved, but
    /// never kill the program or reconnect this viewer afterwards.
    func detachViewer() async {
        surfaceReady = false
        beginViewerClose()
        client.removeMachineObserver(observerID)
        if let task { await task.value }
        if state != .finished { state = .disconnected }
        onChange?()
    }

    func closeTerminal() async throws {
        beginViewerClose()
        if let task { await task.value }
        if viewerOnly {
            client.removeMachineObserver(observerID)
            state = .finished
            return
        }
        do {
            if let remote, remote.pairedID != nil {
                if binding != nil || createResultUnknown {
                    let daemon = try SanttyAgentServiceRegistry.shared.machineClient(for: remote)
                    if binding == nil {
                        let matches = try await daemon.relayBindings(core: remote.id, paneID: paneID)
                        guard matches.count == 1 else { throw HerdrCoreError("Cannot uniquely identify the pending shell.", kind: "ambiguous_run") }
                        binding = matches[0]
                        createResultUnknown = false
                    }
                    guard let binding, binding.coreID == remote.id, binding.remote == true else {
                        throw HerdrCoreError("Unexpected machine binding.", kind: "identity_changed")
                    }
                    try await daemon.herdrTerminalKill(coreID: remote.id, address: binding.address, remote: false)
                }
            } else if let binding { try await client.kill(binding) }
            else if createResultUnknown {
                struct List: Decodable, Sendable { let terminals: [HerdrCoreTerminal] }
                let connection = try await client.connection()
                let list: List = try await HerdrCoreClient.request(connection, "terminal.list", ["all": true, "labels": ["santty-pane": paneID.uuidString]])
                let matches = list.terminals.compactMap { client.binding(for: $0, remote: remote, connection: connection) }
                guard !matches.isEmpty else { throw HerdrCoreError("The run result is still unknown; keep this pane until its terminal can be reconciled.", kind: "ambiguous_run") }
                for binding in matches { try await client.kill(binding) }
            }
            state = .finished
            client.removeMachineObserver(observerID)
        } catch let error as HerdrCoreError where ["not_found", "finished"].contains(error.kind) {
            state = .finished
            client.removeMachineObserver(observerID)
        } catch {
            stopped = false
            if remote != nil, let coreError = error as? HerdrCoreError,
               ["connection", "unavailable"].contains(coreError.kind) {
                state = .disconnected
                scheduleReconnect()
            } else { state = .failed(error.localizedDescription) }
            onChange?()
            throw error
        }
    }
    deinit {
        MainActor.assumeIsolated {
            task?.cancel()
            machineEvents?.cancel()
            inputSink.detach()
            consumer?.invalidate()
            if let channel { connection?.detach(channel: channel) }
            client.removeObserver(observerID)
            client.removeMachineObserver(observerID)
        }
    }
}

/// Bind bytes to the connection/channel at callback time, not a later MainActor
/// task. A queued key must never cross a disconnect and land on a new stream.
private final class HerdrTerminalInput: @unchecked Sendable {
    private let lock = NSLock()
    private var target: (any HerdrTerminalStream, UInt32)?

    func attach(connection: any HerdrTerminalStream, channel: UInt32) {
        lock.withLock { target = (connection, channel) }
    }
    func detach() { lock.withLock { target = nil } }
    @discardableResult
    func write(_ data: Data) -> Bool {
        lock.withLock {
            guard let (connection, channel) = target else { return false }
            for start in stride(from: 0, to: data.count, by: 16 * 1024) {
                let lower = data.index(data.startIndex, offsetBy: start)
                let upper = data.index(data.startIndex, offsetBy: min(start + 16 * 1024, data.count))
                connection.send(channel: channel, kind: 0, payload: Data(data[lower..<upper]))
            }
            return true
        }
    }
}

/// Runs on one transport stream queue. Credit follows parsing, not receive() enqueue.
private final class HerdrTerminalOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private let output: any TerminalStreamEndpoint
    private let connection: any HerdrTerminalStream
    private let channel: UInt32
    private let ended: @Sendable (HerdrCoreError?) -> Void
    init(output: any TerminalStreamEndpoint, connection: any HerdrTerminalStream, channel: UInt32,
         ended: @escaping @Sendable (HerdrCoreError?) -> Void) {
        self.output = output; self.connection = connection; self.channel = channel; self.ended = ended
    }
    func invalidate() { lock.withLock { active = false } }
    func receive(_ result: Result<HerdrCoreFrame, HerdrCoreError>) {
        switch result {
        case let .failure(error): if lock.withLock({ active }) { ended(error) }
        case let .success(frame):
            if frame.kind == 2 { if lock.withLock({ active }) { ended(nil) }; return }
            guard frame.kind == 0 else { return }
            let enqueued = lock.withLock {
                guard active else { return false }
                output.receive(frame.payload)
                return true
            }
            guard enqueued, output.waitForPendingOutput(), lock.withLock({ active }) else { return }
            connection.credit(channel: channel, bytes: frame.payload.count)
        }
    }
}
