import Darwin
import Foundation
import os

enum NvimNavigatorCommand: Equatable, Sendable {
    case focus(pane: UUID, direction: PaneFocusDirection)
    case setVim(pane: UUID, isVim: Bool, hold: Bool)

    private struct RawMessage: Decodable {
        let cmd: String
        let dir: String?
        let pane: String?
        let vim: Bool?
        let hold: Bool?
    }

    static func parse(_ line: Data) -> NvimNavigatorCommand? {
        guard !line.isEmpty,
            let raw = try? JSONDecoder().decode(RawMessage.self, from: line),
            let paneString = raw.pane,
            let paneID = UUID(uuidString: paneString)
        else {
            return nil
        }

        switch raw.cmd {
        case "focus":
            guard let dir = raw.dir else { return nil }
            let direction: PaneFocusDirection
            switch dir {
            case "left": direction = .left
            case "right": direction = .right
            case "up": direction = .above
            case "down": direction = .below
            default: return nil
            }
            return .focus(pane: paneID, direction: direction)

        case "setvim":
            let isVim = raw.vim ?? false
            let hold = isVim ? (raw.hold ?? false) : false
            return .setVim(pane: paneID, isVim: isVim, hold: hold)

        default:
            return nil
        }
    }
}

/// Unix socket server (`$SANTTY_NAV_SOCK` / `$SANTTY_PANE_ID`) that coordinates
/// seamless directional navigation across Neovim splits and Santty panes via
/// newline-delimited JSON `setvim` (held or latched) and `focus` commands.
@MainActor
final class NvimNavigatorServer {
    static let shared = NvimNavigatorServer()
    nonisolated static let maximumLineBytes = 64 * 1024

    static var defaultSocketPath: String {
        let raw = Bundle.main.bundleIdentifier ?? "local"
        let flavor = String(raw.map { character -> Character in
            character.isASCII
                && (character.isLetter || character.isNumber || character == "."
                    || character == "-" || character == "_")
                ? character
                : "_"
        })
        return CLITransport.directory
            .appendingPathComponent("nav.\(flavor).sock").path
    }

    let socketPath: String
    weak var workspace: WorkspaceViewController?
    var onFocus: ((UUID, PaneFocusDirection) -> Void)?

    private let presence = PresenceStore()
    private let engine: Engine
    private var started = false

    init(socketPath: String = NvimNavigatorServer.defaultSocketPath, idleTimeout: TimeInterval = 5) {
        self.socketPath = socketPath
        self.engine = Engine(
            socketPath: socketPath,
            idleTimeout: idleTimeout,
            presence: presence
        )
    }

    func start() {
        guard !started else { return }
        do {
            try engine.start { [weak self] paneID, direction in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let onFocus = self.onFocus {
                        onFocus(paneID, direction)
                    } else {
                        self.workspace?.handleNvimNavigatorFocus(
                            paneID: paneID,
                            direction: direction
                        )
                    }
                }
            }
            started = true
        } catch {
            NSLog("Santty NvimNavigator: %@", error.localizedDescription)
        }
    }

    func stop() {
        guard started else { return }
        started = false
        engine.stop()
        presence.reset()
    }

    func isVimActive(for paneID: UUID) -> Bool {
        presence.isVimActive(paneID: paneID)
    }

    func clearPane(for paneID: UUID) {
        presence.clearPane(paneID: paneID)
    }

    #if DEBUG
        func debugSetVim(for paneID: UUID, isVim: Bool) {
            presence.setVim(
                pane: paneID,
                isVim: isVim,
                hold: false,
                connectionID: 0
            )
        }
    #endif
}

private final class PresenceStore: Sendable {
    private struct State {
        var holders: [UUID: Set<UInt64>] = [:]
        var connectionPanes: [UInt64: Set<UUID>] = [:]
        var latched: Set<UUID> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setVim(pane: UUID, isVim: Bool, hold: Bool, connectionID: UInt64) {
        state.withLock { state in
            if isVim {
                if hold {
                    state.holders[pane, default: []].insert(connectionID)
                    state.connectionPanes[connectionID, default: []].insert(pane)
                } else {
                    state.latched.insert(pane)
                }
            } else {
                if var paneHolders = state.holders[pane] {
                    paneHolders.remove(connectionID)
                    if paneHolders.isEmpty {
                        state.holders.removeValue(forKey: pane)
                    } else {
                        state.holders[pane] = paneHolders
                    }
                }
                if var heldPanes = state.connectionPanes[connectionID] {
                    heldPanes.remove(pane)
                    if heldPanes.isEmpty {
                        state.connectionPanes.removeValue(forKey: connectionID)
                    } else {
                        state.connectionPanes[connectionID] = heldPanes
                    }
                }
                state.latched.remove(pane)
            }
        }
    }

    func connectionClosed(_ connectionID: UInt64) {
        state.withLock { state in
            guard let heldPanes = state.connectionPanes.removeValue(forKey: connectionID) else {
                return
            }
            for pane in heldPanes {
                guard var paneHolders = state.holders[pane] else { continue }
                paneHolders.remove(connectionID)
                if paneHolders.isEmpty {
                    state.holders.removeValue(forKey: pane)
                } else {
                    state.holders[pane] = paneHolders
                }
            }
        }
    }

    func isVimActive(paneID: UUID) -> Bool {
        state.withLock { state in
            !(state.holders[paneID]?.isEmpty ?? true) || state.latched.contains(paneID)
        }
    }

    func clearPane(paneID: UUID) {
        state.withLock { state in
            if let paneHolders = state.holders.removeValue(forKey: paneID) {
                for connectionID in paneHolders {
                    guard var heldPanes = state.connectionPanes[connectionID] else { continue }
                    heldPanes.remove(paneID)
                    if heldPanes.isEmpty {
                        state.connectionPanes.removeValue(forKey: connectionID)
                    } else {
                        state.connectionPanes[connectionID] = heldPanes
                    }
                }
            }
            state.latched.remove(paneID)
        }
    }

    func reset() {
        state.withLock { state in
            state.holders.removeAll()
            state.connectionPanes.removeAll()
            state.latched.removeAll()
        }
    }
}

private final class Engine: @unchecked Sendable {
    private final class Client {
        let id: UInt64
        let fd: CInt
        var buffer = Data()
        var isHolding = false
        var isClosed = false
        var readSource: DispatchSourceRead?
        var idleTimer: DispatchSourceTimer?

        init(id: UInt64, fd: CInt) {
            self.id = id
            self.fd = fd
        }
    }

    private let socketPath: String
    private let idleTimeout: TimeInterval
    private let presence: PresenceStore
    private let queue = DispatchQueue(label: "santty.nvim-nav")
    private var listenerSource: DispatchSourceRead?
    private var clients: [UInt64: Client] = [:]
    private var nextConnectionID: UInt64 = 1
    private var onFocus: (@Sendable (UUID, PaneFocusDirection) -> Void)?

    init(socketPath: String, idleTimeout: TimeInterval, presence: PresenceStore) {
        self.socketPath = socketPath
        self.idleTimeout = idleTimeout
        self.presence = presence
    }

    func start(onFocus: @escaping @Sendable (UUID, PaneFocusDirection) -> Void) throws {
        let directoryPath = (socketPath as NSString).deletingLastPathComponent
        if directoryPath == CLITransport.directory.path {
            try CLITransport.prepareDirectory()
        } else if mkdir(directoryPath, 0o700) != 0 && errno != EEXIST {
            throw CLITransport.systemError("Create navigator socket directory")
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CLITransport.systemError("Create navigator socket") }
        var installed = false
        defer { if !installed { close(fd) } }

        Self.configureNonBlocking(fd)
        unlink(socketPath)
        try CLITransport.withAddress(socketPath) { address, length in
            guard bind(fd, address, length) == 0 else {
                throw CLITransport.systemError("Bind navigator socket")
            }
        }
        guard chmod(socketPath, 0o600) == 0, listen(fd, 16) == 0 else {
            unlink(socketPath)
            throw CLITransport.systemError("Listen on navigator socket")
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPending(listenerFD: fd)
        }
        source.setCancelHandler {
            close(fd)
        }
        queue.sync {
            self.onFocus = onFocus
            self.listenerSource = source
        }
        installed = true
        source.resume()
    }

    func stop() {
        unlink(socketPath)
        queue.sync {
            listenerSource?.cancel()
            listenerSource = nil
            onFocus = nil
            let activeIDs = Array(clients.keys)
            for id in activeIDs {
                closeClient(id: id)
            }
        }
    }

    private static func configureNonBlocking(_ fd: CInt) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: CInt = 1
        setsockopt(
            fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
            socklen_t(MemoryLayout<CInt>.size)
        )
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private func acceptPending(listenerFD: CInt) {
        while true {
            let clientFD = accept(listenerFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                return
            }
            Self.configureNonBlocking(clientFD)
            do {
                try CLITransport.verifyPeer(clientFD)
            } catch {
                close(clientFD)
                continue
            }
            registerClient(fd: clientFD)
        }
    }

    private func registerClient(fd: CInt) {
        let id = nextConnectionID
        nextConnectionID &+= 1
        if nextConnectionID == 0 { nextConnectionID = 1 }

        let client = Client(id: id, fd: fd)
        clients[id] = client

        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setEventHandler { [weak self] in
            self?.readFromClient(id: id)
        }
        readSource.setCancelHandler {
            close(fd)
        }
        client.readSource = readSource

        if idleTimeout > 0 {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + idleTimeout)
            timer.setEventHandler { [weak self] in
                guard let self, let current = self.clients[id], !current.isHolding else { return }
                self.closeClient(id: id)
            }
            client.idleTimer = timer
            timer.resume()
        }

        readSource.resume()
    }

    private func readFromClient(id: UInt64) {
        guard let client = clients[id], !client.isClosed else { return }
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let count = Darwin.read(client.fd, &chunk, chunk.count)
            if count > 0 {
                client.buffer.append(contentsOf: chunk.prefix(count))
                if !drainLines(for: client) {
                    closeClient(id: id)
                    return
                }
            } else if count == 0 {
                closeClient(id: id)
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                closeClient(id: id)
                return
            }
        }
    }

    private func drainLines(for client: Client) -> Bool {
        while let newlineIndex = client.buffer.firstIndex(of: 0x0A) {
            var line = Data(client.buffer[client.buffer.startIndex..<newlineIndex])
            client.buffer.removeSubrange(client.buffer.startIndex...newlineIndex)

            if line.count > NvimNavigatorServer.maximumLineBytes {
                return false
            }
            if line.last == 0x0D {
                line.removeLast()
            }
            handleLine(line, client: client)
        }

        if client.buffer.count > NvimNavigatorServer.maximumLineBytes {
            return false
        }
        return true
    }

    private func handleLine(_ line: Data, client: Client) {
        guard let command = NvimNavigatorCommand.parse(line) else { return }
        switch command {
        case let .setVim(pane, isVim, hold):
            if isVim && hold {
                client.isHolding = true
                client.idleTimer?.cancel()
                client.idleTimer = nil
            }
            presence.setVim(pane: pane, isVim: isVim, hold: hold, connectionID: client.id)

        case let .focus(pane, direction):
            onFocus?(pane, direction)
        }
    }

    private func closeClient(id: UInt64) {
        guard let client = clients.removeValue(forKey: id), !client.isClosed else { return }
        client.isClosed = true
        client.idleTimer?.cancel()
        client.idleTimer = nil
        client.readSource?.cancel()
        client.readSource = nil
        presence.connectionClosed(id)
    }
}
