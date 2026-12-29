#if os(macOS)
import Dispatch
import Foundation

import Darwin

public enum UnixSocketError: Error, LocalizedError, Sendable {
    case system(operation: String, errnoValue: Int32)
    case invalidPath(String)
    case unauthorizedPeer
    case closed
    case oversizedFrame

    public var errorDescription: String? {
        switch self {
        case let .system(op, code):
            return "\(op) failed: \(PlatformPOSIX.errorString(code)) (\(code))"
        case let .invalidPath(path):
            return "Invalid Unix socket path: \(path)"
        case .unauthorizedPeer:
            return "Rejected Unix socket connection from unauthorized peer UID"
        case .closed:
            return "Unix socket connection closed"
        case .oversizedFrame:
            return "Oversized daemon NDJSON frame"
        }
    }
}

public enum UnixSocketSupport {
    public static let maxLineBytes = 40 * 1024 * 1024

    public static func configureSocket(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func withSocketAddress<T>(
        _ path: String,
        _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T
    ) throws -> T {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= capacity else {
            throw UnixSocketError.invalidPath(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for idx in 0..<pathBytes.count {
                raw[idx] = UInt8(bitPattern: pathBytes[idx])
            }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        return try withUnsafePointer(to: &addr) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                try body(sockPtr, length)
            }
        }
    }

    public static func connectSocket(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketError.system(operation: "Create Unix socket", errnoValue: PlatformPOSIX.currentErrno())
        }
        configureSocket(fd)
        do {
            try withSocketAddress(path) { addr, len in
                guard connect(fd, addr, len) == 0 else {
                    throw UnixSocketError.system(operation: "Connect Unix socket", errnoValue: PlatformPOSIX.currentErrno())
                }
            }
            try verifySameUIDPeer(fd)
            return fd
        } catch {
            _ = PlatformPOSIX.close(fd: fd)
            throw error
        }
    }

    public static func verifySameUIDPeer(_ fd: Int32) throws {
        let myUID = PlatformPOSIX.getCurrentUID()
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else {
            throw UnixSocketError.system(operation: "getpeereid", errnoValue: PlatformPOSIX.currentErrno())
        }
        guard euid == myUID else {
            throw UnixSocketError.unauthorizedPeer
        }
    }

    /// Launches a detached background process in its own session / process group so it
    /// survives parent GUI exit, crash, SSH disconnect, or Sparkle upgrade.
    public static func spawnDetached(
        executablePath: String,
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> pid_t {
        func check(_ code: Int32, _ operation: String) throws {
            guard code == 0 else { throw UnixSocketError.system(operation: operation, errnoValue: code) }
        }

        var attr: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attr), "posix_spawnattr_init")
        defer { posix_spawnattr_destroy(&attr) }
        // Dispatch workers may block SIGCHLD. Only change the daemon's mask.
        var childMask = sigset_t()
        try check(pthread_sigmask(SIG_BLOCK, nil, &childMask), "pthread_sigmask")
        sigdelset(&childMask, SIGCHLD)
        try check(posix_spawnattr_setsigmask(&attr, &childMask), "posix_spawnattr_setsigmask")
        let flags = Int16(POSIX_SPAWN_SETSID) | Int16(POSIX_SPAWN_SETSIGMASK)
        try check(posix_spawnattr_setflags(&attr, flags), "posix_spawnattr_setflags")

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        let argvStrings = [executablePath] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }

        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnv { free(ptr) }
        }

        var childPID: pid_t = 0
        let rc = posix_spawn(&childPID, executablePath, &fileActions, &attr, cArgv, cEnv)
        try check(rc, "posix_spawn \(executablePath)")
        return childPID
    }
}

/// Persistent bidirectional LF-delimited NDJSON stream over an `AF_UNIX` socket descriptor.
/// Uses dedicated GCD reader/writer queues so Swift's cooperative thread pool is never blocked.
public final class UnixSocketLineConnection: SanttyDaemonLineStream, @unchecked Sendable {
    public let incomingLines: AsyncStream<Data>

    private let fd: Int32
    private let continuation: AsyncStream<Data>.Continuation
    private let readerQueue: DispatchQueue
    private let writerQueue: DispatchQueue
    private let lock = NSLock()
    private var isClosed = false

    public init(
        fd: Int32,
        labelPrefix: String = "Santty.daemon.conn",
        maxLineBytes: Int = UnixSocketSupport.maxLineBytes
    ) {
        self.fd = fd
        UnixSocketSupport.configureSocket(fd)
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = stream
        self.continuation = continuation
        self.readerQueue = DispatchQueue(label: "\(labelPrefix).reader", qos: .userInitiated)
        self.writerQueue = DispatchQueue(label: "\(labelPrefix).writer", qos: .userInitiated)
        startReader(maxLineBytes: maxLineBytes)
    }

    public func sendLine(_ line: Data) async throws {
        var payload = line
        payload.append(10)
        let bytesToSend = payload

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writerQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: UnixSocketError.closed)
                    return
                }
                let closed = self.lock.withLock { self.isClosed }
                if closed {
                    cont.resume(throwing: UnixSocketError.closed)
                    return
                }
                do {
                    try self.writeAll(bytesToSend)
                    cont.resume()
                } catch {
                    self.close()
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func close() {
        let shouldClose = lock.withLock { () -> Bool in
            if isClosed { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        _ = shutdown(fd, Int32(SHUT_RDWR))
        _ = PlatformPOSIX.close(fd: fd)
        continuation.finish()
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let written = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if written > 0 {
                    sent += written
                } else if written < 0 {
                    let err = PlatformPOSIX.currentErrno()
                    if err == EINTR { continue }
                    throw UnixSocketError.system(operation: "Socket write", errnoValue: err)
                } else {
                    throw UnixSocketError.closed
                }
            }
        }
    }

    private func startReader(maxLineBytes: Int) {
        readerQueue.async { [weak self] in
            guard let self else { return }
            PlatformPOSIX.readLines(fd: self.fd, maxLineBytes: maxLineBytes, into: self.continuation)
            self.close()
        }
    }

    public func diagnosticStderr() async -> String {
        ""
    }
}

/// Persistent bidirectional LF-delimited NDJSON stream over a subprocess's stdin/stdout
/// (e.g. `ssh -T <host> '~/.santty/bin/santtyd --connect'` or a local `santtyd --connect` bridge).
public final class ProcessStdioDaemonConnection: SanttyDaemonLineStream, @unchecked Sendable {
    public var incomingLines: AsyncStream<Data> {
        transport.incomingLines
    }

    private let transport: StdioLineTransport

    public init(configuration: StdioLineTransport.Configuration) throws {
        self.transport = try StdioLineTransport(configuration: configuration)
    }

    public func sendLine(_ data: Data) async throws {
        try await transport.sendLine(data)
    }

    public func close() {
        let transport = self.transport
        Task { await transport.close() }
    }

    public func diagnosticStderr() async -> String {
        await transport.recentStderr()
    }
}
#endif
