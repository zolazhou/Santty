import Foundation
import SanttyAgentClient

/// Uses the CLI's private target file. Only its name and pinned identities go in workspace.json.
struct HerdrRelayTarget: Sendable {
    let hostID: String
    let client: SanttyDaemonClient

    static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /[a-zA-Z0-9_-]{1,250}/) != nil && !["local", "daemon"].contains(name)
    }

    init(name: String, pinnedHostID: String? = nil, home: URL = SanttyHomePaths.homeDirectory()) throws {
        struct Profile: Decodable {
            let url: String
            let key: String
            let token: String
            let relayToken: String?
            let ssh: String?
        }
        let invalid = HerdrCoreError("Check the paired Relay target and its private file permissions.", kind: "invalid_target")
        guard Self.validName(name) else { throw invalid }
        let dir = open(home.appendingPathComponent("targets").path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw invalid }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw invalid }
        let fd = openat(dir, name + ".json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65536,
              let data = try? file.read(upToCount: 65537), data.count <= 65536,
              let profile = try? JSONDecoder().decode(Profile.self, from: data),
              profile.ssh == nil, !profile.token.isEmpty,
              let id = RelayHostIdentity.deriveRelayHostID(fromPublicKeyBase64URL: profile.key),
              let url = RelayURLBuilder.clientConnectURL(baseURL: profile.url, relayHostID: id),
              url.user == nil, url.password == nil,
              url.scheme == "wss" || ["localhost", "127.0.0.1", "[::1]"].contains(url.host)
        else { throw invalid }
        guard pinnedHostID == nil || pinnedHostID == id else {
            throw HerdrCoreError("The Relay target now points to a different host.", kind: "identity_changed")
        }
        hostID = id
        client = SanttyDaemonClient(relayURL: profile.url, relayHostID: id, hostPubKey: profile.key,
                                    bearerToken: profile.token, relayToken: profile.relayToken, displayName: name)
    }

    func remote(name: String) async throws -> HerdrRemote {
        let status = try await client.herdrStatus()
        guard status.available, let core = status.coreID, core.wholeMatch(of: /[a-zA-Z0-9_-]{1,128}/) != nil else {
            throw HerdrCoreError("Install hc on the Relay host and make it available to santtyd.", kind: "unavailable")
        }
        _ = try await client.relayBindings(core: core, paneID: UUID())
        return HerdrRemote(id: core, name: name, relayHostID: hostID)
    }
}

extension SanttyDaemonClient {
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
            throw HerdrCoreError("Unexpected Relay terminal identity.", kind: "identity_changed")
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
final class HerdrRelayStream: HerdrTerminalStream {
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
            } catch { receive(.failure(HerdrCoreError("Lost Relay connection."))) }
        }
        writer = Task.detached { [viewer, outgoing] in
            do {
                for await frame in outgoing.stream {
                    guard !Task.isCancelled else { return }
                    try await viewer.send(kind: frame.kind, payload: frame.payload)
                }
                if !Task.isCancelled { receive(.failure(HerdrCoreError("Relay input queue full."))) }
            } catch { receive(.failure(HerdrCoreError("Relay write failed."))) }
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
