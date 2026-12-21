import Foundation

public struct AgentTransportError: Error, LocalizedError, Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case notInstalled
        case invalidExecutable
        case launchFailed
        case closed
        case timeout
        case protocolError
        case remoteError
        case unsupported
        case unauthorized
    }

    public let kind: Kind
    public let message: String
    public let code: Int?

    public var errorDescription: String? { message }

    public init(_ message: String, kind: Kind = .protocolError, code: Int? = nil) {
        self.message = message
        self.kind = kind
        self.code = code
    }
}

/// Abstract LF-delimited byte-line transport for native agent protocols.
/// Phase 1 provides `StdioLineTransport` (local Process + Pipe) and `InMemoryLineTransport` (tests).
/// Future remote Herdr support can supply a `HerdrPipeTransport` without touching protocol/UI layers.
public protocol AgentLineTransport: AnyObject, Sendable {
    var incomingLines: AsyncStream<Data> { get }
    func sendLine(_ line: Data) async throws
    func recentStderr() async -> String
    func close() async
}
