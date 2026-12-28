import Foundation

/// Line-delimited bidirectional NDJSON stream abstraction shared by local Unix sockets,
/// remote SSH/stdio `santtyd --connect` bridges, and mobile WebSocket connections.
public protocol SanttyDaemonLineStream: AnyObject, Sendable {
    var incomingLines: AsyncStream<Data> { get }
    func sendLine(_ data: Data) async throws
    func close()
    func diagnosticStderr() async -> String
}

/// Optional multiplexed binary frame capability supported by WebSocket daemon connections
/// (used for zero-Base64 Herdr terminal streams and parse-completion credit backpressure).
public protocol SanttyDaemonBinaryStream: SanttyDaemonLineStream {
    var incomingBinaryFrames: AsyncStream<Data> { get }
    func sendBinaryFrame(_ data: Data) async throws
}

/// Connection factory passed to `SanttyDaemonClient` so platform-specific transports
/// (Unix sockets / SSH stdio on macOS & Linux; WebSocket on iOS & macOS) stay decoupled.
public struct SanttyDaemonConnector: Sendable {
    public let socketPath: String
    public let isRemoteTransport: Bool
    public let autoDrainOnVersionMismatch: Bool
    public let helloTimeout: Duration
    public let remoteLabel: String?
    public let sshTarget: String?
    public let connect: @Sendable () async throws -> any SanttyDaemonLineStream

    public init(
        socketPath: String,
        isRemoteTransport: Bool,
        autoDrainOnVersionMismatch: Bool = true,
        helloTimeout: Duration = .seconds(10),
        remoteLabel: String? = nil,
        sshTarget: String? = nil,
        connect: @escaping @Sendable () async throws -> any SanttyDaemonLineStream
    ) {
        self.socketPath = socketPath
        self.isRemoteTransport = isRemoteTransport
        self.autoDrainOnVersionMismatch = autoDrainOnVersionMismatch
        self.helloTimeout = helloTimeout
        self.remoteLabel = remoteLabel
        self.sshTarget = sshTarget
        self.connect = connect
    }
}
