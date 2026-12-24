import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Low-level stdio-framed connection to the local `hc connect` transport,
/// used inside `santtyd` so mobile clients can share one WebSocket for both NativeAgents and Herdr terminals.
final class HerdrDaemonTransport: @unchecked Sendable {
    struct Hello: Decodable, Sendable {
        struct Identity: Codable, Sendable, Equatable { let id: String; let name: String }
        let generation: Int
        let framed: Bool
        let core: Identity
        let methods: [String]
        let version: String?
    }

    struct Reply<Value: Decodable & Sendable>: Decodable, Sendable {
        struct Failure: Decodable, Sendable {
            struct Details: Decodable, Sendable { let kind: String? }
            let message: String
            let data: Details?
        }
        let result: Value?
        let error: Failure?

        func get() throws -> Value {
            if let error {
                throw AgentTransportError(error.message, kind: .remoteError)
            }
            guard let result else {
                throw AgentTransportError("herdr-core returned no result", kind: .protocolError)
            }
            return result
        }
    }

    private final class StreamBox: @unchecked Sendable {
        let queue = DispatchQueue(label: "Santty.herdrbridge.stream", qos: .userInitiated)
        let receive: @Sendable (Result<HerdrBridgeFrame, AgentTransportError>) -> Void
        init(receive: @escaping @Sendable (Result<HerdrBridgeFrame, AgentTransportError>) -> Void) {
            self.receive = receive
        }
        func deliver(_ result: Result<HerdrBridgeFrame, AgentTransportError>) {
            queue.async { [receive] in receive(result) }
        }
    }

    let hello: Hello
    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let writer = DispatchQueue(label: "Santty.herdrbridge.writer", qos: .userInitiated)
    private let lock = NSLock()
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var streams: [UInt32: StreamBox] = [:]
    private var early: [UInt32: [HerdrBridgeFrame]] = [:]
    private var earlyBytes = 0
    private var retired: Set<UInt32> = []
    private var closed: AgentTransportError?

    static func locateExecutable(
        overridePath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        if let overridePath, !overridePath.isEmpty {
            if FileManager.default.isExecutableFile(atPath: overridePath) {
                return URL(fileURLWithPath: overridePath)
            }
            throw AgentTransportError("Configured hc executable not found at \(overridePath)", kind: .notInstalled)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        for dir in paths where !dir.isEmpty {
            let candidate = (dir as NSString).appendingPathComponent("hc")
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        throw AgentTransportError("hc (herdr-core) is not installed on this host.", kind: .notInstalled)
    }

    static func connect(
        executable: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> HerdrDaemonTransport {
        let process = Process()
        process.executableURL = try executable ?? locateExecutable(environment: environment)
        process.arguments = ["connect"]
        process.environment = environment
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()

        do {
            let helloLine = Data("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"hello\",\"params\":{\"generation\":1,\"framed\":true}}\n".utf8)
            try inputPipe.fileHandleForWriting.write(contentsOf: helloLine)
            let timeout = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
            defer { timeout.cancel() }

            var line = Data()
            while line.last != 10 {
                guard line.count < 1024 * 1024 else {
                    throw AgentTransportError("Oversized herdr-core hello", kind: .protocolError)
                }
                line.append(try readExact(outputPipe.fileHandleForReading, count: 1))
            }
            let hello = try JSONDecoder().decode(Reply<Hello>.self, from: line).get()
            let required = ["terminal.run", "terminal.attach", "terminal.get", "terminal.kill", "events.subscribe"]
            guard hello.generation == 1, hello.framed, required.allSatisfy(hello.methods.contains) else {
                throw AgentTransportError("Incompatible herdr-core version; update hc.", kind: .unsupported)
            }
            let conn = HerdrDaemonTransport(
                process: process,
                input: inputPipe.fileHandleForWriting,
                output: outputPipe.fileHandleForReading,
                hello: hello
            )
            DispatchQueue.global(qos: .userInitiated).async { conn.readLoop() }
            return conn
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    private init(process: Process, input: FileHandle, output: FileHandle, hello: Hello) {
        self.process = process
        self.input = input
        self.output = output
        self.hello = hello
    }

    func request<Value: Decodable & Sendable>(_ method: String, params: [String: Any]) async throws -> Value {
        let paramsData = try JSONSerialization.data(withJSONObject: params)
        let raw = try await call(method: method, params: paramsData)
        return try JSONDecoder().decode(Reply<Value>.self, from: raw).get()
    }

    func call(method: String, params: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let id: Int? = lock.withLock {
                if let closed {
                    continuation.resume(throwing: closed)
                    return nil
                }
                nextID += 1
                pending[nextID] = continuation
                return nextID
            }
            guard let id else { return }
            do {
                let name = try JSONEncoder().encode(method)
                let payload = Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":".utf8)
                    + name + Data(",\"params\":".utf8) + params + Data("}".utf8)
                send(channel: 0, kind: 0, payload: payload)
                DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [weak self] in
                    self?.failRequest(id, error: AgentTransportError("herdr-core request timed out", kind: .timeout))
                }
            } catch {
                failRequest(id, error: error)
            }
        }
    }

    func register(channel: UInt32, receive: @escaping @Sendable (Result<HerdrBridgeFrame, AgentTransportError>) -> Void) {
        let box = StreamBox(receive: receive)
        lock.withLock {
            if let closed {
                box.deliver(.failure(closed))
                return
            }
            streams[channel] = box
            for frame in early.removeValue(forKey: channel) ?? [] {
                earlyBytes -= frame.payload.count
                box.deliver(.success(frame))
            }
        }
    }

    func detach(channel: UInt32) {
        lock.withLock {
            retired.insert(channel)
            streams.removeValue(forKey: channel)
            for frame in early.removeValue(forKey: channel) ?? [] {
                earlyBytes -= frame.payload.count
            }
        }
        send(channel: channel, kind: HerdrBridgeFrame.Kind.detach)
    }

    func send(channel: UInt32, kind: UInt8, payload: Data = Data()) {
        guard payload.count <= HerdrBridgeFrame.maximumPayload else {
            fail(AgentTransportError("Oversized outgoing Herdr frame", kind: .protocolError))
            return
        }
        let encoded = HerdrBridgeFrame(channel: channel, kind: kind, payload: payload).encoded()
        writer.async { [self] in
            guard lock.withLock({ closed == nil }) else { return }
            do {
                try input.write(contentsOf: encoded)
            } catch {
                fail(AgentTransportError("Lost herdr-core connection: \(error.localizedDescription)", kind: .closed))
            }
        }
    }

    func close() {
        fail(AgentTransportError("herdr-core bridge closed", kind: .closed))
    }

    private func readLoop() {
        do {
            while lock.withLock({ closed == nil }) {
                #if canImport(ObjectiveC)
                try autoreleasepool {
                    try readOneFrame()
                }
                #else
                try readOneFrame()
                #endif
            }
        } catch {
            fail(AgentTransportError("Lost herdr-core connection: \(error.localizedDescription)", kind: .closed))
        }
    }

    private func readOneFrame() throws {
        let headerData = try Self.readExact(output, count: HerdrBridgeFrame.headerByteCount)
        let (channel, kind, length) = try HerdrBridgeFrame.decodeHeader(headerData)
        let payload = length == 0 ? Data() : try Self.readExact(output, count: length)
        if channel == 0 {
            let reply = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
            guard let id = reply?["id"] as? Int else { return }
            let cont = lock.withLock { pending.removeValue(forKey: id) }
            cont?.resume(returning: payload)
        } else {
            let frame = HerdrBridgeFrame(channel: channel, kind: kind, payload: payload)
            let overflow = lock.withLock {
                if retired.contains(channel) { return false }
                if let stream = streams[channel] {
                    stream.deliver(.success(frame))
                    return false
                }
                if earlyBytes + payload.count > HerdrBridgeFrame.maximumPayload { return true }
                early[channel, default: []].append(frame)
                earlyBytes += payload.count
                return early.count > 1024
            }
            if overflow {
                throw AgentTransportError("Unclaimed herdr-core streams exceeded buffer", kind: .protocolError)
            }
        }
    }

    private static func readExact(_ handle: FileHandle, count: Int) throws -> Data {
        var bytes = Data()
        bytes.reserveCapacity(count)
        while bytes.count < count {
            guard let chunk = try handle.read(upToCount: count - bytes.count), !chunk.isEmpty else {
                throw AgentTransportError("herdr-core stream ended", kind: .closed)
            }
            bytes.append(chunk)
        }
        return bytes
    }

    private func failRequest(_ id: Int, error: Error) {
        let cont = lock.withLock { pending.removeValue(forKey: id) }
        cont?.resume(throwing: error)
    }

    private func fail(_ error: AgentTransportError) {
        let state: ([CheckedContinuation<Data, Error>], [StreamBox])? = lock.withLock {
            guard closed == nil else { return nil }
            closed = error
            let result = (Array(pending.values), Array(streams.values))
            pending.removeAll()
            streams.removeAll()
            early.removeAll()
            earlyBytes = 0
            return result
        }
        guard let state else { return }
        state.0.forEach { $0.resume(throwing: error) }
        state.1.forEach { $0.deliver(.failure(error)) }
        if process.isRunning { process.terminate() }
    }
}

/// Multiplexes mobile client terminal RPCs, binary PTY frames (with parse-completion credit),
/// and OSC 7501 events over a single local `hc connect` transport inside `santtyd`.
public actor HerdrBridge {
    private static let logger = AgentRuntimeLogger(category: "HerdrBridge")

    private struct WireTerminal: Decodable, Sendable {
        struct Foreground: Decodable, Sendable {
            let pid: Int32
            let name: String
            let cwd: String
        }
        let address: String
        let pid: Int32?
        let title: String
        let cwd: String
        let state: String
        let reason: String?
        let foreground: Foreground?
        let cols: UInt16
        let rows: UInt16
        let exit_code: Int32?
        let status: HerdrBridgeProgramStatus?
        let records: [String: HerdrBridgeProgramStatus]?
        let reported: Bool?
        let turn: UInt64?
        let status_ms: UInt64?
        let parent: String?
        let template: String?
    }

    private struct WireSnapshot: Decodable, Sendable {
        let seq: Int
        let channel: UInt32
        let terminals: [WireTerminal]
    }

    private struct WireMachineList: Decodable, Sendable {
        let machines: [HerdrBridgeMachine]
    }

    private struct WireTerminalList: Decodable, Sendable {
        let terminals: [WireTerminal]
    }

    private struct WireAttachReply: Decodable, Sendable {
        let channel: UInt32
        let terminal: WireTerminal
    }

    private let executableOverride: String?
    private let environment: [String: String]
    private var transport: HerdrDaemonTransport?
    private var connectingTask: Task<HerdrDaemonTransport, Error>?
    private var eventTask: Task<Void, Never>?
    private var eventChannel: UInt32?
    private var eventSequence: Int = 0
    private var machines: [HerdrBridgeMachine] = []
    private var machineAliases: [String: String] = [:] // alias -> coreID
    private var terminals: [String: HerdrBridgeTerminal] = [:] // routedAddress -> terminal
    private var eventSubscribers: [UUID: AsyncStream<HerdrBridgeEventPayload>.Continuation] = [:]

    public init(
        executableOverride: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.executableOverride = executableOverride
        self.environment = environment
    }

    public func stop() {
        eventTask?.cancel()
        eventTask = nil
        if let transport, let eventChannel {
            transport.detach(channel: eventChannel)
        }
        eventChannel = nil
        transport?.close()
        transport = nil
        connectingTask?.cancel()
        connectingTask = nil
        for cont in eventSubscribers.values {
            cont.finish()
        }
        eventSubscribers.removeAll()
    }

    public func status() async -> HerdrBridgeStatusResult {
        do {
            let conn = try await ensureConnection()
            if let list: WireMachineList = try? await conn.request("machine.list", params: [:]) {
                updateMachines(list.machines)
            }
            return HerdrBridgeStatusResult(
                available: true,
                coreID: conn.hello.core.id,
                coreName: conn.hello.core.name,
                version: conn.hello.version,
                error: nil,
                machines: machines
            )
        } catch {
            return HerdrBridgeStatusResult(
                available: false,
                coreID: nil,
                coreName: nil,
                version: nil,
                error: error.localizedDescription,
                machines: []
            )
        }
    }

    public func listTerminals(includeFinished: Bool, coreID filterCoreID: String?) async throws -> HerdrBridgeTerminalListResult {
        let conn = try await ensureConnection()
        var params: [String: Any] = ["all": includeFinished]
        if let filterCoreID, filterCoreID != conn.hello.core.id {
            params["on"] = filterCoreID
        }
        let response: WireTerminalList = try await conn.request("terminal.list", params: params)
        let mapped = response.terminals.map { convert($0, localCoreID: conn.hello.core.id) }
        let filtered = filterCoreID == nil ? mapped : mapped.filter { $0.coreID == filterCoreID }
        return HerdrBridgeTerminalListResult(coreID: conn.hello.core.id, terminals: filtered)
    }

    public func runTerminal(_ params: HerdrBridgeTerminalRunParams) async throws -> HerdrBridgeTerminalRunResult {
        let conn = try await ensureConnection()
        var env: [String: String] = [
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "TERM_PROGRAM": "Santty",
        ]
        var labels: [String: String] = [:]
        if let paneID = params.paneID {
            env["SANTTY_PANE_ID"] = paneID.uuidString
            labels["santty-pane"] = paneID.uuidString
        }
        var request: [String: Any] = [
            "keep": true,
            "no_parent": true,
            "env": env,
        ]
        if !labels.isEmpty {
            request["labels"] = labels
        }
        let isRemote = params.remoteCoreID != nil && params.remoteCoreID != conn.hello.core.id
        if isRemote, let remoteID = params.remoteCoreID {
            request["on"] = remoteID
            if let cwd = params.workingDirectory, !cwd.isEmpty {
                request["cwd"] = cwd
            }
        } else {
            let defaultHome = FileManager.default.homeDirectoryForCurrentUser.path
            request["cwd"] = (params.workingDirectory?.isEmpty == false ? params.workingDirectory! : defaultHome)
        }
        let created: WireTerminal = try await conn.request("terminal.run", params: request)
        let terminal = convert(created, localCoreID: conn.hello.core.id)
        terminals[terminal.routedAddress] = terminal
        broadcast(.init(kind: .terminalUpdated, coreID: conn.hello.core.id, coreName: conn.hello.core.name, terminal: terminal))
        return HerdrBridgeTerminalRunResult(terminal: terminal)
    }

    public func attachTerminal(
        _ params: HerdrBridgeTerminalAttachParams,
        onFrame: @escaping @Sendable (Result<HerdrBridgeFrame, AgentTransportError>) -> Void
    ) async throws -> (hcChannel: UInt32, terminal: HerdrBridgeTerminal) {
        let conn = try await ensureConnection()
        if !params.remote, params.coreID != conn.hello.core.id {
            throw AgentTransportError("Local herdr-core identity mismatch", kind: .remoteError)
        }
        let routed = params.remote ? "\(params.coreID)/\(params.address)" : params.address
        var req: [String: Any] = [
            "terminal": routed,
            "cols": max(UInt16(20), params.cols),
            "rows": max(UInt16(5), params.rows),
            "history": max(0, min(params.historyLines, 10_000)),
            "resumed": true,
            "observe": params.observe,
        ]
        if !params.observe, let display = params.display,
           let raw = try? JSONEncoder().encode(display),
           let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
            req["display"] = obj
        }
        let attached: WireAttachReply = try await conn.request("terminal.attach", params: req)
        let mapped = convert(attached.terminal, localCoreID: conn.hello.core.id)
        conn.register(channel: attached.channel, receive: onFrame)
        return (attached.channel, mapped)
    }

    public func forwardFrame(hcChannel: UInt32, kind: UInt8, payload: Data) {
        guard let transport else { return }
        if kind == HerdrBridgeFrame.Kind.detach {
            transport.detach(channel: hcChannel)
        } else {
            transport.send(channel: hcChannel, kind: kind, payload: payload)
        }
    }

    public func detachChannel(_ hcChannel: UInt32) {
        transport?.detach(channel: hcChannel)
    }

    public func killTerminal(coreID: String, address: String, remote: Bool) async throws {
        let conn = try await ensureConnection()
        if !remote, coreID != conn.hello.core.id {
            throw AgentTransportError("Local herdr-core identity mismatch", kind: .remoteError)
        }
        let routed = remote ? "\(coreID)/\(address)" : address
        struct Empty: Decodable, Sendable {}
        let _: Empty? = try? await conn.request("terminal.kill", params: ["terminal": routed])
        terminals.removeValue(forKey: routed)
        broadcast(.init(kind: .terminalRemoved, coreID: conn.hello.core.id, coreName: conn.hello.core.name, removedRoutedAddress: routed))
    }

    public func subscribeEvents() async -> (snapshot: HerdrBridgeEventPayload, stream: AsyncStream<HerdrBridgeEventPayload>) {
        let subID = UUID()
        let (stream, cont) = AsyncStream<HerdrBridgeEventPayload>.makeStream(bufferingPolicy: .bufferingNewest(64))
        eventSubscribers[subID] = cont
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeEventSubscriber(subID) }
        }

        let snapshot: HerdrBridgeEventPayload
        do {
            let conn = try await ensureConnection()
            snapshot = HerdrBridgeEventPayload(
                kind: .snapshot,
                coreID: conn.hello.core.id,
                coreName: conn.hello.core.name,
                terminals: Array(terminals.values),
                machines: machines
            )
        } catch {
            snapshot = HerdrBridgeEventPayload(
                kind: .disconnected,
                error: error.localizedDescription
            )
        }
        return (snapshot, stream)
    }

    private func removeEventSubscriber(_ id: UUID) {
        eventSubscribers.removeValue(forKey: id)
    }

    private func ensureConnection() async throws -> HerdrDaemonTransport {
        if let transport { return transport }
        if let connectingTask { return try await connectingTask.value }

        let override = executableOverride
        let env = environment
        let task = Task<HerdrDaemonTransport, Error> {
            let executable = try HerdrDaemonTransport.locateExecutable(overridePath: override, environment: env)
            let conn = try await Task.detached {
                try HerdrDaemonTransport.connect(executable: executable, environment: env)
            }.value
            return conn
        }
        connectingTask = task
        do {
            let conn = try await task.value
            connectingTask = nil
            try await installConnection(conn)
            return conn
        } catch {
            connectingTask = nil
            throw error
        }
    }

    private func installConnection(_ conn: HerdrDaemonTransport) async throws {
        do {
            let snapshot: WireSnapshot = try await conn.request("events.subscribe", params: [:])
            let machineList: WireMachineList = (try? await conn.request("machine.list", params: [:])) ?? WireMachineList(machines: [])
            self.transport = conn
            self.eventChannel = snapshot.channel
            self.eventSequence = snapshot.seq
            updateMachines(machineList.machines)
            terminals = Dictionary(
                uniqueKeysWithValues: snapshot.terminals.map {
                    let mapped = convert($0, localCoreID: conn.hello.core.id)
                    return (mapped.routedAddress, mapped)
                }
            )

            let (eventsStream, eventsCont) = AsyncStream<Result<HerdrBridgeFrame, AgentTransportError>>.makeStream()
            conn.register(channel: snapshot.channel) { result in
                eventsCont.yield(result)
            }
            eventTask?.cancel()
            eventTask = Task { [weak self, weak conn] in
                var buffer = Data()
                for await result in eventsStream {
                    guard !Task.isCancelled, let self, let conn else { break }
                    switch result {
                    case let .failure(err):
                        await self.handleTransportDisconnected(conn, error: err)
                        return
                    case let .success(frame):
                        if frame.kind == HerdrBridgeFrame.Kind.data {
                            buffer.append(frame.payload)
                            while let nl = buffer.firstIndex(of: 10) {
                                let line = Data(buffer[..<nl])
                                buffer.removeSubrange(...nl)
                                if !line.isEmpty {
                                    await self.handleEventLine(line, localCoreID: conn.hello.core.id, localCoreName: conn.hello.core.name)
                                }
                            }
                            if !frame.payload.isEmpty {
                                conn.send(
                                    channel: snapshot.channel,
                                    kind: HerdrBridgeFrame.Kind.credit,
                                    payload: HerdrBridgeFrame.creditPayload(bytes: frame.payload.count)
                                )
                            }
                        } else if frame.kind == HerdrBridgeFrame.Kind.detach {
                            await self.handleTransportDisconnected(conn, error: AgentTransportError("herdr-core event stream closed", kind: .closed))
                            return
                        }
                    }
                }
            }
        } catch {
            conn.close()
            throw error
        }
    }

    private func handleTransportDisconnected(_ conn: HerdrDaemonTransport, error: AgentTransportError) {
        guard transport === conn else { return }
        transport = nil
        eventChannel = nil
        eventSequence = 0
        eventTask?.cancel()
        eventTask = nil
        broadcast(.init(kind: .disconnected, error: error.localizedDescription))
    }

    /// Parses one NDJSON line from `herdr-core`'s `events.subscribe` stream
    /// (`{"method": "event"|"missed"|"heartbeat", "params": {...}}`), mirroring `HerdrCoreClient.event(_:)`.
    internal func handleEventLine(_ line: Data, localCoreID: String, localCoreName: String) {
        guard let envelope = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let params = envelope["params"] as? [String: Any],
              let seq = (params["seq"] as? NSNumber)?.intValue else { return }

        let method = envelope["method"] as? String
        if method == "heartbeat" { return }

        if method == "missed", let snapshotObj = params["terminals"],
           let raw = try? JSONSerialization.data(withJSONObject: snapshotObj),
           let records = try? JSONDecoder().decode([WireTerminal].self, from: raw) {
            eventSequence = seq
            terminals = Dictionary(
                uniqueKeysWithValues: records.map {
                    let mapped = convert($0, localCoreID: localCoreID)
                    return (mapped.routedAddress, mapped)
                }
            )
            broadcast(.init(
                kind: .snapshot,
                coreID: localCoreID,
                coreName: localCoreName,
                terminals: Array(terminals.values),
                machines: machines
            ))
            return
        }

        guard seq > eventSequence else { return }
        eventSequence = seq

        guard let rawAddress = params["terminal"] as? String,
              let kind = params["type"] as? String else { return }

        let address = canonicalRoutedAddress(rawAddress, localCoreID: localCoreID)
        let body = params["data"] as? [String: Any] ?? [:]

        switch kind {
        case "created", "restarted":
            guard let raw = try? JSONSerialization.data(withJSONObject: body),
                  let wire = try? JSONDecoder().decode(WireTerminal.self, from: raw) else { return }
            let mapped = convert(wire, localCoreID: localCoreID)
            terminals[mapped.routedAddress] = mapped
            broadcast(.init(kind: .terminalUpdated, coreID: localCoreID, coreName: localCoreName, terminal: mapped))

        case "removed":
            terminals.removeValue(forKey: address)
            broadcast(.init(kind: .terminalRemoved, coreID: localCoreID, coreName: localCoreName, removedRoutedAddress: address))

        case "title", "foreground", "status", "turn", "size", "finished", "lost":
            guard let existing = terminals[address] else { return }
            let updated = applyIncrementalEvent(
                kind: kind,
                body: body,
                rawData: params["data"],
                to: existing
            )
            terminals[address] = updated
            broadcast(.init(kind: .terminalUpdated, coreID: localCoreID, coreName: localCoreName, terminal: updated))

        default:
            break
        }
    }

    private func applyIncrementalEvent(
        kind: String,
        body: [String: Any],
        rawData: Any?,
        to existing: HerdrBridgeTerminal
    ) -> HerdrBridgeTerminal {
        var title = existing.title
        var cwd = existing.cwd
        var state = existing.state
        var reason = existing.reason
        var foreground = existing.foreground
        var cols = existing.cols
        var rows = existing.rows
        var exitCode = existing.exitCode
        var status = existing.status
        var records = existing.records
        var reported = existing.reported
        var turn = existing.turn

        switch kind {
        case "title":
            if let nextTitle = body["title"] as? String {
                title = nextTitle
            }
        case "foreground":
            if rawData is NSNull {
                foreground = nil
            } else if let raw = try? JSONSerialization.data(withJSONObject: body),
                      let fg = try? JSONDecoder().decode(WireTerminal.Foreground.self, from: raw) {
                foreground = HerdrBridgeTerminalForeground(pid: fg.pid, name: fg.name, cwd: fg.cwd)
                cwd = fg.cwd
            }
        case "status":
            if let value = body["status"], !(value is NSNull),
               let raw = try? JSONSerialization.data(withJSONObject: value),
               let decoded = try? JSONDecoder().decode(HerdrBridgeProgramStatus.self, from: raw) {
                status = decoded
            } else {
                status = nil
            }
            if let value = body["records"] {
                if value is NSNull {
                    records = nil
                } else if let raw = try? JSONSerialization.data(withJSONObject: value),
                          let decoded = try? JSONDecoder().decode([String: HerdrBridgeProgramStatus].self, from: raw) {
                    records = decoded
                }
            }
            if let nextReported = body["reported"] as? Bool {
                reported = nextReported
            }
        case "turn":
            if let nextTurn = (body["turn"] as? NSNumber)?.uint64Value {
                turn = nextTurn
            }
        case "size":
            if let nextCols = (body["cols"] as? NSNumber)?.uint16Value { cols = nextCols }
            if let nextRows = (body["rows"] as? NSNumber)?.uint16Value { rows = nextRows }
        case "finished", "lost":
            state = kind == "finished" ? "finished" : "live"
            reason = body["reason"] as? String
            exitCode = (body["exit_code"] as? NSNumber)?.int32Value
            foreground = nil
        default:
            break
        }

        return HerdrBridgeTerminal(
            coreID: existing.coreID,
            address: existing.address,
            remote: existing.remote,
            pid: existing.pid,
            title: title,
            cwd: cwd,
            state: state,
            reason: reason,
            foreground: foreground,
            cols: cols,
            rows: rows,
            exitCode: exitCode,
            status: status,
            records: records,
            reported: reported,
            turn: turn,
            statusMs: existing.statusMs,
            parent: existing.parent,
            template: existing.template
        )
    }

    internal func cachedTerminalsForTesting() -> [String: HerdrBridgeTerminal] {
        terminals
    }

    private func applyRefreshedMachines(_ next: [HerdrBridgeMachine], localCoreID: String, localCoreName: String) {
        updateMachines(next)
        broadcast(.init(kind: .machinesUpdated, coreID: localCoreID, coreName: localCoreName, machines: next))
    }

    private func updateMachines(_ list: [HerdrBridgeMachine]) {
        machines = list
        for machine in list {
            machineAliases[machine.id] = machine.id
            machineAliases[machine.name] = machine.id
        }
    }

    private func canonicalRoutedAddress(_ rawAddress: String, localCoreID: String) -> String {
        if let slash = rawAddress.firstIndex(of: "/") {
            let prefix = String(rawAddress[..<slash])
            let leaf = String(rawAddress[rawAddress.index(after: slash)...])
            let coreID = machineAliases[prefix] ?? prefix
            return coreID == localCoreID ? leaf : "\(coreID)/\(leaf)"
        }
        return rawAddress
    }

    private func convert(_ wire: WireTerminal, localCoreID: String) -> HerdrBridgeTerminal {
        let coreID: String
        let address: String
        let isRemote: Bool
        if let slash = wire.address.firstIndex(of: "/") {
            let prefix = String(wire.address[..<slash])
            let leaf = String(wire.address[wire.address.index(after: slash)...])
            coreID = machineAliases[prefix] ?? prefix
            address = leaf
            isRemote = coreID != localCoreID
        } else {
            coreID = localCoreID
            address = wire.address
            isRemote = false
        }
        return HerdrBridgeTerminal(
            coreID: coreID,
            address: address,
            remote: isRemote,
            pid: wire.pid,
            title: wire.title,
            cwd: wire.cwd,
            state: wire.state,
            reason: wire.reason,
            foreground: wire.foreground.map { HerdrBridgeTerminalForeground(pid: $0.pid, name: $0.name, cwd: $0.cwd) },
            cols: wire.cols,
            rows: wire.rows,
            exitCode: wire.exit_code,
            status: wire.status,
            records: wire.records,
            reported: wire.reported,
            turn: wire.turn,
            statusMs: wire.status_ms,
            parent: wire.parent,
            template: wire.template
        )
    }

    private func broadcast(_ payload: HerdrBridgeEventPayload) {
        for cont in eventSubscribers.values {
            cont.yield(payload)
        }
    }
}
