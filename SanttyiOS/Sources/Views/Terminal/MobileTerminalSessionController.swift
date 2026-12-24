import Foundation
import Observation
import SanttyAgentClient

@MainActor
@Observable
final class MobileTerminalSessionController {
    enum State: Equatable {
        case idle
        case connecting
        case live
        case disconnected(String?)
        case finished

        var isLive: Bool { self == .live }
        var statusText: String {
            switch self {
            case .idle: "Idle"
            case .connecting: "Connecting…"
            case .live: "Live"
            case let .disconnected(msg): msg ?? "Disconnected"
            case .finished: "Finished"
            }
        }
    }

    let hostController: HostConnectionController
    let binding: MobileWorkspaceHerdrBinding
    let driver: GhosttyVTDriver
    let output: NativeTerminalOutput

    private(set) var state: State = .idle
    private(set) var record: HerdrBridgeTerminal?
    private(set) var observeMode: Bool
    private(set) var viewportCols: UInt16 = 80
    private(set) var viewportRows: UInt16 = 24
    private(set) var presentationRevision: UInt64 = 0

    var onPresentation: ((Bool) -> Void)?
    var onReset: (() -> Void)?

    private let parseQueue = DispatchQueue(label: "Santty.ios.terminal.parse", qos: .userInitiated)
    private let inputLock = NSLock()
    private nonisolated(unsafe) var activeClient: SanttyDaemonClient?
    private nonisolated(unsafe) var activeChannel: UInt32?
    private nonisolated(unsafe) var activeObserve: Bool = false
    private let inputSendContinuation: AsyncStream<(SanttyDaemonClient, HerdrBridgeFrame)>.Continuation
    private let inputSendTask: Task<Void, Never>
    private var attachTask: Task<Void, Never>?
    private var lastViewport: TerminalStreamViewport?
    private var attachedConnectionGen = -1

    init(
        hostController: HostConnectionController,
        binding: MobileWorkspaceHerdrBinding,
        observeMode: Bool = false
    ) {
        self.hostController = hostController
        self.binding = binding
        self.observeMode = observeMode
        let (sendStream, sendCont) = AsyncStream<(SanttyDaemonClient, HerdrBridgeFrame)>.makeStream()
        self.inputSendContinuation = sendCont
        self.inputSendTask = Task.detached(priority: .userInitiated) {
            for await (client, frame) in sendStream {
                try? await client.sendBinaryFrame(frame)
            }
        }
        let vtDriver = try! GhosttyVTDriver(columns: 80, rows: 24)
        self.driver = vtDriver

        final class Relay: @unchecked Sendable {
            weak var owner: MobileTerminalSessionController?
        }
        let relay = Relay()
        let termOutput = NativeTerminalOutput(driver: vtDriver) { reset in
            relay.owner?.handleParsedOutput(reset: reset)
        }
        self.output = termOutput
        relay.owner = self

        termOutput.bindChecked { [weak self] data in
            self?.writeInput(data) ?? false
        }
    }

    deinit {
        inputSendContinuation.finish()
        inputSendTask.cancel()
    }

    private func handleParsedOutput(reset: Bool) {
        presentationRevision &+= 1
        onPresentation?(reset)
    }

    nonisolated func writeInput(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let target: (SanttyDaemonClient, UInt32)? = inputLock.withLock {
            guard !activeObserve, let client = activeClient, let channel = activeChannel else { return nil }
            return (client, channel)
        }
        guard let (client, channel) = target else { return false }
        let frame = HerdrBridgeFrame(channel: channel, kind: HerdrBridgeFrame.Kind.data, payload: data)
        inputSendContinuation.yield((client, frame))
        return true
    }

    func updateViewport(_ viewport: TerminalStreamViewport) {
        guard viewport.columns > 0, viewport.rows > 0 else { return }
        lastViewport = viewport
        if !observeMode {
            applyLocalDriverSize(viewport)
            sendResizeAndFactsIfLive(viewport)
        }
        attachIfNeeded()
    }

    func setObserveMode(_ observe: Bool) {
        guard observeMode != observe else { return }
        observeMode = observe
        if observe {
            // Re-attach cleanly in watch-only observe mode and adopt remote cols/rows.
            output.setInputEnabled(false)
            if let record {
                let remoteVP = TerminalStreamViewport(
                    columns: max(20, record.cols),
                    rows: max(5, record.rows),
                    widthPixels: lastViewport?.widthPixels ?? 0,
                    heightPixels: lastViewport?.heightPixels ?? 0,
                    cellWidthPixels: lastViewport?.cellWidthPixels ?? 8,
                    cellHeightPixels: lastViewport?.cellHeightPixels ?? 16
                )
                applyLocalDriverSize(remoteVP)
            }
        } else {
            // Re-attach in interactive mode so herdr-core accepts input and viewport resizes.
            if let viewport = lastViewport {
                applyLocalDriverSize(viewport)
            }
        }
        reconnect()
    }

    func attachIfNeeded() {
        let gen = hostController.connectionGeneration
        guard hostController.client != nil else {
            if state != .idle {
                state = .disconnected("Host disconnected")
            }
            return
        }
        if attachedConnectionGen == gen, state == .live || state == .connecting {
            return
        }
        attachedConnectionGen = gen
        performAttach()
    }

    func reconnect() {
        detach()
        attachedConnectionGen = -1
        attachIfNeeded()
    }

    func detach() {
        attachTask?.cancel()
        attachTask = nil
        output.setInputEnabled(false)
        let prev: (SanttyDaemonClient, UInt32)? = inputLock.withLock {
            guard let c = activeClient, let ch = activeChannel else { return nil }
            activeClient = nil
            activeChannel = nil
            activeObserve = false
            return (c, ch)
        }
        if let (client, channel) = prev {
            Task { await client.herdrTerminalDetach(channel: channel) }
        }
        if state == .live || state == .connecting {
            state = .disconnected(nil)
        }
    }

    func killTerminal() async throws {
        guard let client = hostController.client else { return }
        detach()
        try await client.herdrTerminalKill(
            coreID: binding.coreID,
            address: binding.address,
            remote: binding.remote
        )
        state = .finished
    }

    private func performAttach() {
        attachTask?.cancel()
        guard let client = hostController.client else {
            state = .disconnected("Not connected to host")
            return
        }
        state = .connecting
        let vp = lastViewport ?? TerminalStreamViewport(columns: 80, rows: 24)
        let currentObserve = observeMode

        attachTask = Task { [weak self] in
            guard let self else { return }
            do {
                let displayDict = currentObserve ? nil : self.buildDisplayFactsJSON(viewport: vp)
                let attached = try await client.herdrTerminalAttach(
                    HerdrBridgeTerminalAttachParams(
                        coreID: binding.coreID,
                        address: binding.address,
                        remote: binding.remote,
                        cols: vp.columns,
                        rows: vp.rows,
                        historyLines: 2000,
                        observe: currentObserve,
                        display: displayDict
                    )
                )
                if Task.isCancelled {
                    await client.herdrTerminalDetach(channel: attached.channel)
                    return
                }

                self.record = attached.terminal
                let latestVP = self.lastViewport ?? vp
                let targetCols = currentObserve ? max(UInt16(20), attached.terminal.cols) : latestVP.columns
                let targetRows = currentObserve ? max(UInt16(5), attached.terminal.rows) : latestVP.rows
                let effectiveVP = TerminalStreamViewport(
                    columns: targetCols,
                    rows: targetRows,
                    widthPixels: latestVP.widthPixels,
                    heightPixels: latestVP.heightPixels,
                    cellWidthPixels: latestVP.cellWidthPixels,
                    cellHeightPixels: latestVP.cellHeightPixels
                )
                self.applyLocalDriverSize(effectiveVP)

                self.onReset?()
                self.output.reset()

                self.inputLock.withLock {
                    self.activeClient = client
                    self.activeChannel = attached.channel
                    self.activeObserve = currentObserve
                }

                let parseQueue = self.parseQueue
                let termOutput = self.output
                let channel = attached.channel
                await client.registerBinaryChannel(channel) { [weak self] result in
                    parseQueue.async {
                        switch result {
                        case let .success(frame):
                            if frame.kind == HerdrBridgeFrame.Kind.data {
                                if !frame.payload.isEmpty {
                                    // Synchronous VT parse on serial queue, then return exact byte credit.
                                    termOutput.receive(frame.payload)
                                    let credit = HerdrBridgeFrame(
                                        channel: channel,
                                        kind: HerdrBridgeFrame.Kind.credit,
                                        payload: HerdrBridgeFrame.creditPayload(bytes: frame.payload.count)
                                    )
                                    Task.detached(priority: .userInitiated) {
                                        try? await client.sendBinaryFrame(credit)
                                    }
                                }
                            } else if frame.kind == HerdrBridgeFrame.Kind.detach {
                                Task { @MainActor [weak self] in
                                    self?.handleStreamEnded(channel: channel, reason: "Terminal stream ended")
                                }
                            }
                        case let .failure(error):
                            Task { @MainActor [weak self] in
                                self?.handleStreamEnded(channel: channel, reason: error.localizedDescription)
                            }
                        }
                    }
                }

                self.output.setInputEnabled(!currentObserve && attached.terminal.isLive)
                self.state = attached.terminal.isLive ? .live : .finished
                if !currentObserve, let latest = self.lastViewport {
                    self.sendResizeAndFactsIfLive(latest)
                }
            } catch is CancellationError {
                return
            } catch {
                self.output.setInputEnabled(false)
                self.state = .disconnected(error.localizedDescription)
            }
        }
    }

    private func handleStreamEnded(channel: UInt32, reason: String?) {
        let matched: Bool = inputLock.withLock {
            guard activeChannel == channel else { return false }
            activeChannel = nil
            activeClient = nil
            activeObserve = false
            return true
        }
        guard matched else { return }
        output.setInputEnabled(false)
        if record?.state == "finished" {
            state = .finished
        } else {
            state = .disconnected(reason)
        }
    }

    private func applyLocalDriverSize(_ vp: TerminalStreamViewport) {
        viewportCols = vp.columns
        viewportRows = vp.rows
        let cw = max(UInt32(1), vp.cellWidthPixels == 0 ? 8 : vp.cellWidthPixels)
        let ch = max(UInt32(1), vp.cellHeightPixels == 0 ? 16 : vp.cellHeightPixels)
        _ = try? driver.resize(
            columns: Int(vp.columns),
            rows: Int(vp.rows),
            cellWidth: cw,
            cellHeight: ch
        )
    }

    private func sendResizeAndFactsIfLive(_ vp: TerminalStreamViewport) {
        let target: (SanttyDaemonClient, UInt32)? = inputLock.withLock {
            guard let c = activeClient, let ch = activeChannel else { return nil }
            return (c, ch)
        }
        guard let (client, channel) = target else { return }
        let resizeFrame = HerdrBridgeFrame(
            channel: channel,
            kind: HerdrBridgeFrame.Kind.resize,
            payload: HerdrBridgeFrame.resizePayload(columns: vp.columns, rows: vp.rows)
        )
        let factsDict = buildDisplayFactsRaw(viewport: vp)
        let factsData = try? JSONSerialization.data(withJSONObject: factsDict, options: .sortedKeys)
        Task.detached(priority: .userInitiated) {
            try? await client.sendBinaryFrame(resizeFrame)
            if let factsData {
                try? await client.sendBinaryFrame(
                    HerdrBridgeFrame(channel: channel, kind: HerdrBridgeFrame.Kind.displayFacts, payload: factsData)
                )
            }
        }
    }

    private func buildDisplayFactsRaw(viewport: TerminalStreamViewport) -> [String: Any] {
        var facts: [String: Any] = driver.displayColors.mapValues { $0 as Any }
        if viewport.cellWidthPixels > 0, viewport.cellHeightPixels > 0 {
            facts["cell"] = [viewport.cellWidthPixels, viewport.cellHeightPixels]
        }
        return facts
    }

    private func buildDisplayFactsJSON(viewport: TerminalStreamViewport) -> [String: AgentJSONValue] {
        var out: [String: AgentJSONValue] = [:]
        for (k, v) in driver.displayColors {
            out[k] = .string(v)
        }
        if viewport.cellWidthPixels > 0, viewport.cellHeightPixels > 0 {
            out["cell"] = .array([.int(Int64(viewport.cellWidthPixels)), .int(Int64(viewport.cellHeightPixels))])
        }
        return out
    }
}
