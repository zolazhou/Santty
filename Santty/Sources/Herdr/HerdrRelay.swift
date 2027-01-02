import Foundation
import SanttyAgentClient

extension SanttyDaemonClient {
    func machineCoreID() async throws -> String {
        let status = try await herdrStatus()
        guard status.available, let core = status.coreID, core.wholeMatch(of: /[a-zA-Z0-9_-]{1,128}/) != nil else {
            throw HerdrCoreError("Make hc available to santtyd on the remote machine.", kind: "unavailable")
        }
        _ = try await relayBindings(core: core, paneID: UUID())
        return core
    }

    func relayBindings(core: String, paneID: UUID) async throws -> [HerdrTerminalBinding] {
        let result = try await herdrTerminalList(includeFinished: true, coreID: core, paneID: paneID)
        // Older servers ignore unknown filters and return unrelated terminals.
        guard result.paneID == paneID else {
            throw HerdrCoreError("Update the remote santtyd to 1.5.20 or later.", kind: "needs_update")
        }
        guard result.coreID == core else { throw HerdrCoreError("Remote core changed.", kind: "identity_changed") }
        return try result.terminals.map { try $0.relayBinding(core: core) }
    }
}

extension HerdrBridgeTerminal {
    func relayBinding(core: String) throws -> HerdrTerminalBinding {
        guard !remote, coreID == core, address.wholeMatch(of: /t[0-9a-z]+/) != nil else {
            throw HerdrCoreError("Unexpected remote terminal identity.", kind: "identity_changed")
        }
        return .init(coreID: core, address: address, remote: true)
    }

    var record: HerdrCoreTerminal {
        .init(address: coreID + "/" + address, pid: pid, title: title, cwd: cwd, state: state, reason: reason,
              foreground: foreground.map { .init(pid: $0.pid, name: $0.name, cwd: $0.cwd) },
              cols: cols, rows: rows, exit_code: exitCode)
    }
}

protocol HerdrTerminalStream: AnyObject, Sendable {
    func send(channel: UInt32, kind: UInt8, payload: Data)
    func credit(channel: UInt32, bytes: Int)
    @MainActor func register(channel: UInt32, receive: @escaping @Sendable (Result<HerdrCoreFrame, HerdrCoreError>) -> Void)
    @MainActor func detach(channel: UInt32)
}

extension HerdrCoreTransport: HerdrTerminalStream {}

@MainActor
final class HerdrMachineStream: HerdrTerminalStream {
    private let client: SanttyDaemonClient
    private let viewer: SanttyDaemonClient.HerdrViewer
    private let outgoing = AsyncStream<HerdrCoreFrame>.makeStream(bufferingPolicy: .bufferingOldest(1024))
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?

    init(client: SanttyDaemonClient, viewer: SanttyDaemonClient.HerdrViewer) {
        self.client = client
        self.viewer = viewer
    }

    func register(channel: UInt32, receive: @escaping @Sendable (Result<HerdrCoreFrame, HerdrCoreError>) -> Void) {
        reader = Task.detached { [viewer] in
            do {
                for try await frame in viewer.frames {
                    guard !Task.isCancelled else { return }
                    receive(.success(.init(channel: channel, kind: frame.kind, payload: frame.payload)))
                    if frame.kind == HerdrBridgeFrame.Kind.detach { return }
                }
            } catch { receive(.failure(HerdrCoreError("Lost machine connection."))) }
        }
        writer = Task.detached { [viewer, outgoing] in
            do {
                for await frame in outgoing.stream {
                    guard !Task.isCancelled else { return }
                    try await viewer.send(kind: frame.kind, payload: frame.payload)
                }
                if !Task.isCancelled { receive(.failure(HerdrCoreError("Remote input queue full."))) }
            } catch { receive(.failure(HerdrCoreError("Remote write failed."))) }
        }
    }

    nonisolated func send(channel: UInt32, kind: UInt8, payload: Data) {
        if case .dropped = outgoing.continuation.yield(.init(channel: channel, kind: kind, payload: payload)) {
            outgoing.continuation.finish()
        }
    }

    nonisolated func credit(channel: UInt32, bytes: Int) {
        send(channel: channel, kind: HerdrBridgeFrame.Kind.credit, payload: HerdrBridgeFrame.creditPayload(bytes: bytes))
    }

    func detach(channel: UInt32) {
        reader?.cancel()
        writer?.cancel()
        outgoing.continuation.finish()
        Task { [client, viewer] in await client.detachHerdrViewer(viewer) }
    }
}
