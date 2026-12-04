import Foundation

struct AgentTransportError: Error, LocalizedError, Sendable, Equatable {
    enum Kind: String, Sendable, Equatable {
        case notInstalled
        case invalidExecutable
        case launchFailed
        case closed
        case timeout
        case protocolError
        case remoteError
        case unsupported
    }

    let kind: Kind
    let message: String
    let code: Int?

    var errorDescription: String? { message }

    init(_ message: String, kind: Kind = .protocolError, code: Int? = nil) {
        self.message = message
        self.kind = kind
        self.code = code
    }
}

/// Abstract LF-delimited byte-line transport for native agent protocols.
/// Phase 1 provides `StdioLineTransport` (local Process + Pipe) and `InMemoryLineTransport` (tests).
/// Future remote Herdr support can supply a `HerdrPipeTransport` without touching protocol/UI layers.
protocol AgentLineTransport: AnyObject, Sendable {
    var incomingLines: AsyncStream<Data> { get }
    func sendLine(_ line: Data) async throws
    func recentStderr() async -> String
    func close() async
}
