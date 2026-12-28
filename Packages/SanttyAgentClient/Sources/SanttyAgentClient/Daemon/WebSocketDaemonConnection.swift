import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if !os(Linux)
/// Persistent bidirectional WebSocket stream to `santtyd` for iOS and macOS clients.
/// Text frames carry JSON-RPC 2.0 lines; Binary frames carry multiplexed `HerdrBridgeFrame` payloads.
public final class WebSocketDaemonConnection: SanttyDaemonBinaryStream, @unchecked Sendable {
    public let incomingLines: AsyncStream<Data>
    public let incomingBinaryFrames: AsyncStream<Data>

    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lineContinuation: AsyncStream<Data>.Continuation
    private let binaryContinuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var isClosed = false
    private var lastErrorMessage = ""
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    public init(
        url: URL,
        bearerToken: String,
        maxMessageSize: Int = 64 * 1024 * 1024,
        requestTimeout: TimeInterval = 15,
        additionalHeaders: [String: String] = [:]
    ) {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = 0
        self.session = URLSession(configuration: config)

        var request = URLRequest(url: url)
        request.timeoutInterval = requestTimeout
        if !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        for (header, value) in additionalHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
        let wsTask = session.webSocketTask(with: request)
        wsTask.maximumMessageSize = maxMessageSize
        self.task = wsTask

        let (lineStream, lineCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let (binaryStream, binaryCont) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = lineStream
        self.incomingBinaryFrames = binaryStream
        self.lineContinuation = lineCont
        self.binaryContinuation = binaryCont

        wsTask.resume()
        startLoops()
    }

    public func sendLine(_ data: Data) async throws {
        guard !isClosedSnapshot() else {
            throw AgentTransportError("WebSocket connection is closed", kind: .closed)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw AgentTransportError("Invalid UTF-8 JSON-RPC frame", kind: .protocolError)
        }
        do {
            try await task.send(.string(text))
        } catch {
            recordError(error)
            close()
            throw AgentTransportError("WebSocket send failed: \(error.localizedDescription)", kind: .closed)
        }
    }

    public func sendBinaryFrame(_ data: Data) async throws {
        guard !isClosedSnapshot() else {
            throw AgentTransportError("WebSocket connection is closed", kind: .closed)
        }
        do {
            try await task.send(.data(data))
        } catch {
            recordError(error)
            close()
            throw AgentTransportError("WebSocket binary send failed: \(error.localizedDescription)", kind: .closed)
        }
    }

    public func close() {
        let shouldClose = lock.withLock { () -> Bool in
            if isClosed { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
        lineContinuation.finish()
        binaryContinuation.finish()
    }

    public func diagnosticStderr() async -> String {
        lock.withLock { lastErrorMessage }
    }

    private func isClosedSnapshot() -> Bool {
        lock.withLock { isClosed }
    }

    private func recordError(_ error: Error) {
        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode
        lock.withLock {
            if lastErrorMessage.isEmpty {
                if httpStatus == 401 {
                    lastErrorMessage = "HTTP 401 Unauthorized"
                } else {
                    lastErrorMessage = error.localizedDescription
                }
            }
        }
    }

    private func startLoops() {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, !self.isClosedSnapshot() {
                do {
                    let message = try await self.task.receive()
                    switch message {
                    case let .string(text):
                        if let data = text.data(using: .utf8), !data.isEmpty {
                            self.lineContinuation.yield(data)
                        }
                    case let .data(data):
                        if !data.isEmpty {
                            self.binaryContinuation.yield(data)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    self.recordError(error)
                    self.close()
                    return
                }
            }
        }

        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, !Task.isCancelled, !self.isClosedSnapshot() else { return }
                let failed = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
                    self.task.sendPing { error in
                        cont.resume(returning: error)
                    }
                }
                if let failed {
                    self.recordError(failed)
                    self.close()
                    return
                }
            }
        }
    }
}

/// Performs one-time pairing over HTTP `POST /pair` on the same host/port as `santtyd`'s WebSocket gateway.
public enum SanttyMobilePairingClient {
    public static func normalizedWebSocketPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/ws" }
        return trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
    }

    public static func pairingPath(forWebSocketPath rawPath: String) -> String {
        let wsPath = normalizedWebSocketPath(rawPath)
        if wsPath == "/ws" {
            return "/pair"
        }
        if wsPath.hasSuffix("/ws") {
            let prefix = wsPath.dropLast(3)
            return "\(prefix)/pair"
        }
        return "/pair"
    }

    public static func pair(
        host: String,
        port: UInt16,
        pairingCode: String,
        deviceName: String,
        useTLS: Bool = false,
        path: String = "/ws"
    ) async throws -> MobilePairResponse {
        let scheme = useTLS ? "https" : "http"
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let pairPath = pairingPath(forWebSocketPath: path)
        guard let url = URL(string: "\(scheme)://\(formattedHost):\(port)\(pairPath)") else {
            throw AgentTransportError("Invalid host address: \(host)", kind: .protocolError)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            MobilePairRequest(pairingCode: pairingCode, deviceName: deviceName)
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AgentTransportError("Unexpected non-HTTP response during pairing", kind: .protocolError)
        }
        guard (200..<300).contains(http.statusCode) else {
            let detail = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AgentTransportError(
                detail.isEmpty ? "Pairing failed (HTTP \(http.statusCode))" : detail,
                kind: .remoteError,
                code: http.statusCode
            )
        }
        return try JSONDecoder().decode(MobilePairResponse.self, from: data)
    }

    public static func webSocketURL(
        host: String,
        port: UInt16,
        useTLS: Bool = false,
        path: String = "/ws"
    ) -> URL? {
        let scheme = useTLS ? "wss" : "ws"
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let normalizedPath = normalizedWebSocketPath(path)
        return URL(string: "\(scheme)://\(formattedHost):\(port)\(normalizedPath)")
    }
}
#endif
