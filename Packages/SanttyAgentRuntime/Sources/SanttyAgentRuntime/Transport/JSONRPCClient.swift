import Foundation

public enum JSONRPCRequestID: Codable, Sendable, Equatable, Hashable {
    case int(Int64)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "JSON-RPC id must be int or string")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .int(val): try container.encode(val)
        case let .string(val): try container.encode(val)
        }
    }
}

public struct JSONRPCErrorObject: Codable, Sendable, Equatable, Error, LocalizedError {
    public let code: Int
    public let message: String
    public let data: AgentJSONValue?

    public var errorDescription: String? { message }

    public init(code: Int, message: String, data: AgentJSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct JSONRPCNotification: Sendable, Equatable {
    public let method: String
    public let params: AgentJSONValue?
}

public struct JSONRPCIncomingRequest: Sendable, Equatable {
    public let id: JSONRPCRequestID
    public let method: String
    public let params: AgentJSONValue?
}

/// Bidirectional JSON-RPC 2.0 client over an `AgentLineTransport`.
/// Supports concurrent outgoing requests, outgoing notifications, incoming server
/// notifications, and incoming server-to-client requests (such as permission approvals).
public actor JSONRPCClient {
    public typealias NotificationHandler = @Sendable (JSONRPCNotification) async -> Void
    public typealias ServerRequestHandler = @Sendable (JSONRPCIncomingRequest) async -> Result<AgentJSONValue, JSONRPCErrorObject>
    public typealias DiagnosticHandler = @Sendable (String) async -> Void

    private struct OutgoingRequest: Encodable {
        public let jsonrpc = "2.0"
        public let id: JSONRPCRequestID
        public let method: String
        public let params: AgentJSONValue?
    }

    private struct OutgoingNotification: Encodable {
        public let jsonrpc = "2.0"
        public let method: String
        public let params: AgentJSONValue?
    }

    private struct OutgoingSuccessResponse: Encodable {
        public let jsonrpc = "2.0"
        public let id: JSONRPCRequestID
        public let result: AgentJSONValue
    }

    private struct OutgoingErrorResponse: Encodable {
        public let jsonrpc = "2.0"
        public let id: JSONRPCRequestID
        public let error: JSONRPCErrorObject
    }

    private struct IncomingEnvelope: Decodable {
        public let id: JSONRPCRequestID?
        public let method: String?
        public let params: AgentJSONValue?
        public let result: AgentJSONValue?
        public let error: JSONRPCErrorObject?
    }

    private let transport: any AgentLineTransport
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var nextID: Int64 = 0
    private var pendingRequests: [JSONRPCRequestID: CheckedContinuation<AgentJSONValue, Error>] = [:]
    private var notificationHandler: NotificationHandler?
    private var serverRequestHandler: ServerRequestHandler?
    private var diagnosticHandler: DiagnosticHandler?
    private var readerTask: Task<Void, Never>?
    private var inFlightServerRequests: Set<Task<Void, Never>> = []
    private var isClosed = false
    private var closeError: AgentTransportError?

    public init(
        transport: any AgentLineTransport,
        onNotification: NotificationHandler? = nil,
        onServerRequest: ServerRequestHandler? = nil,
        onDiagnostic: DiagnosticHandler? = nil
    ) {
        self.transport = transport
        self.notificationHandler = onNotification
        self.serverRequestHandler = onServerRequest
        self.diagnosticHandler = onDiagnostic
    }

    public func setHandlers(
        onNotification: NotificationHandler? = nil,
        onServerRequest: ServerRequestHandler? = nil,
        onDiagnostic: DiagnosticHandler? = nil
    ) {
        if let onNotification { self.notificationHandler = onNotification }
        if let onServerRequest { self.serverRequestHandler = onServerRequest }
        if let onDiagnostic { self.diagnosticHandler = onDiagnostic }
    }

    public func start() {
        guard readerTask == nil, !isClosed else { return }
        let stream = transport.incomingLines
        readerTask = Task { [weak self] in
            for await line in stream {
                guard let self else { break }
                await self.handleIncomingLine(line)
            }
            guard let self else { return }
            await self.handleTransportEOF()
        }
    }

    public func call(
        method: String,
        params: AgentJSONValue? = nil,
        timeout: Duration? = .seconds(60)
    ) async throws -> AgentJSONValue {
        if let closeError { throw closeError }
        if isClosed { throw AgentTransportError("JSON-RPC client is closed", kind: .closed) }
        if readerTask == nil { start() }

        nextID += 1
        let requestID = JSONRPCRequestID.int(nextID)
        let payload: Data
        do {
            payload = try encoder.encode(OutgoingRequest(id: requestID, method: method, params: params))
        } catch {
            throw AgentTransportError("Failed encoding JSON-RPC request '\(method)': \(error.localizedDescription)", kind: .protocolError)
        }

        let timeoutTask: Task<Void, Never>? = timeout.map { duration in
            Task { [weak self] in
                do {
                    try await Task.sleep(for: duration)
                } catch {
                    return
                }
                await self?.failPending(
                    id: requestID,
                    error: AgentTransportError("JSON-RPC request '\(method)' timed out", kind: .timeout)
                )
            }
        }
        defer { timeoutTask?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let closeError {
                    continuation.resume(throwing: closeError)
                    return
                }
                pendingRequests[requestID] = continuation
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.transport.sendLine(payload)
                    } catch {
                        await self.failPending(id: requestID, error: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPending(id: requestID, error: CancellationError())
            }
        }
    }

    public func notify(method: String, params: AgentJSONValue? = nil) async throws {
        if let closeError { throw closeError }
        if isClosed { throw AgentTransportError("JSON-RPC client is closed", kind: .closed) }
        if readerTask == nil { start() }

        let payload = try encoder.encode(OutgoingNotification(method: method, params: params))
        try await transport.sendLine(payload)
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        let error = AgentTransportError("JSON-RPC session closed", kind: .closed)
        closeError = error
        failAllPending(with: error)

        for task in inFlightServerRequests {
            task.cancel()
        }
        inFlightServerRequests.removeAll()

        await transport.close()
        readerTask?.cancel()
        readerTask = nil
    }

    public func recentStderr() async -> String {
        await transport.recentStderr()
    }

    private func handleIncomingLine(_ line: Data) async {
        let envelope: IncomingEnvelope
        do {
            envelope = try decoder.decode(IncomingEnvelope.self, from: line)
        } catch {
            if let text = String(data: line, encoding: .utf8), let diagnosticHandler {
                await diagnosticHandler("Ignored non-JSON-RPC stdout line: \(text)")
            }
            return
        }

        if let method = envelope.method, let id = envelope.id {
            // Bidirectional server -> client request
            let request = JSONRPCIncomingRequest(id: id, method: method, params: envelope.params)
            dispatchServerRequest(request)
        } else if let method = envelope.method {
            // Server -> client notification
            if let notificationHandler {
                await notificationHandler(JSONRPCNotification(method: method, params: envelope.params))
            }
        } else if let id = envelope.id {
            // Response to a client -> server request
            guard let continuation = pendingRequests.removeValue(forKey: id) else { return }
            if let rpcError = envelope.error {
                continuation.resume(
                    throwing: AgentTransportError(rpcError.message, kind: .remoteError, code: rpcError.code)
                )
            } else {
                continuation.resume(returning: envelope.result ?? .null)
            }
        }
    }

    private func dispatchServerRequest(_ request: JSONRPCIncomingRequest) {
        let handler = serverRequestHandler
        let task = Task { [weak self] in
            guard let self else { return }
            let outcome: Result<AgentJSONValue, JSONRPCErrorObject>
            if let handler {
                outcome = await handler(request)
            } else {
                outcome = .failure(
                    JSONRPCErrorObject(code: -32601, message: "Client does not handle method '\(request.method)'")
                )
            }
            await self.sendServerResponse(id: request.id, outcome: outcome)
        }
        inFlightServerRequests.insert(task)
        Task { [weak self] in
            await task.value
            await self?.removeServerRequestTask(task)
        }
    }

    private func removeServerRequestTask(_ task: Task<Void, Never>) {
        inFlightServerRequests.remove(task)
    }

    private func sendServerResponse(
        id: JSONRPCRequestID,
        outcome: Result<AgentJSONValue, JSONRPCErrorObject>
    ) async {
        guard !isClosed else { return }
        do {
            let payload: Data
            switch outcome {
            case let .success(result):
                payload = try encoder.encode(OutgoingSuccessResponse(id: id, result: result))
            case let .failure(error):
                payload = try encoder.encode(OutgoingErrorResponse(id: id, error: error))
            }
            try await transport.sendLine(payload)
        } catch {
            if let diagnosticHandler {
                await diagnosticHandler("Failed sending JSON-RPC response for id \(id): \(error.localizedDescription)")
            }
        }
    }

    private func handleTransportEOF() async {
        guard !isClosed else { return }
        isClosed = true
        let stderr = await transport.recentStderr().trimmingCharacters(in: .whitespacesAndNewlines)
        let message = stderr.isEmpty
            ? "Agent process exited unexpectedly."
            : "Agent process exited: \(stderr.suffix(400))"
        let error = AgentTransportError(message, kind: .closed)
        closeError = error
        failAllPending(with: error)
    }

    private func failPending(id: JSONRPCRequestID, error: Error) {
        guard let continuation = pendingRequests.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    private func failAllPending(with error: Error) {
        let all = pendingRequests.values
        pendingRequests.removeAll()
        for continuation in all {
            continuation.resume(throwing: error)
        }
    }
}
