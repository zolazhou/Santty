import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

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

/// Exclusive advisory `flock` file lock preventing concurrent `santtyd` instances on the same socket.
public final class SanttyDaemonLock: @unchecked Sendable {
    private let fd: Int32
    public let path: String

    private init(fd: Int32, path: String) {
        self.fd = fd
        self.path = path
    }

    public static func tryAcquire(at path: String) throws -> SanttyDaemonLock? {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw UnixSocketError.system(operation: "Open daemon lock", errnoValue: PlatformPOSIX.currentErrno())
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = PlatformPOSIX.currentErrno()
            _ = PlatformPOSIX.close(fd: fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return nil
            }
            throw UnixSocketError.system(operation: "Lock daemon file", errnoValue: err)
        }
        // Write current PID for diagnostics.
        _ = ftruncate(fd, 0)
        let pidStr = "\(ProcessInfo.processInfo.processIdentifier)\n"
        pidStr.utf8.withContiguousStorageIfAvailable { buf in
            if let base = buf.baseAddress {
                _ = PlatformPOSIX.write(fd: fd, buffer: base, count: buf.count)
            }
        }
        return SanttyDaemonLock(fd: fd, path: path)
    }

    /// Returns true if another process currently holds an exclusive `flock` on `path`.
    public static func isLocked(at path: String) -> Bool {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { _ = PlatformPOSIX.close(fd: fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        let err = PlatformPOSIX.currentErrno()
        return err == EWOULDBLOCK || err == EAGAIN
    }

    /// Reads the daemon PID recorded inside `path`, if readable and valid.
    public static func readLockPID(at path: String) -> Int32? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        guard let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else {
            return nil
        }
        return pid
    }

    deinit {
        _ = flock(fd, LOCK_UN)
        _ = PlatformPOSIX.close(fd: fd)
    }
}

public enum UnixSocketSupport {
    public static let maxLineBytes = 40 * 1024 * 1024

    public static func prepareDirectory(for socketPath: String) throws {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
    }

    public static func configureSocket(_ fd: Int32) {
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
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
        #if canImport(Darwin)
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        #else
        let length = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + pathBytes.count)
        #endif
        return try withUnsafePointer(to: &addr) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                try body(sockPtr, length)
            }
        }
    }

    public static func createListeningSocket(at path: String, backlog: Int32 = 32) throws -> Int32 {
        try prepareDirectory(for: path)
        #if canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        let sockType = SOCK_STREAM
        #endif
        let fd = socket(AF_UNIX, sockType, 0)
        guard fd >= 0 else {
            throw UnixSocketError.system(operation: "Create Unix socket", errnoValue: PlatformPOSIX.currentErrno())
        }
        configureSocket(fd)
        unlink(path)
        do {
            try withSocketAddress(path) { addr, len in
                guard bind(fd, addr, len) == 0 else {
                    throw UnixSocketError.system(operation: "Bind Unix socket", errnoValue: PlatformPOSIX.currentErrno())
                }
            }
            guard chmod(path, 0o600) == 0 else {
                throw UnixSocketError.system(operation: "Chmod Unix socket", errnoValue: PlatformPOSIX.currentErrno())
            }
            guard listen(fd, backlog) == 0 else {
                throw UnixSocketError.system(operation: "Listen Unix socket", errnoValue: PlatformPOSIX.currentErrno())
            }
            return fd
        } catch {
            _ = PlatformPOSIX.close(fd: fd)
            unlink(path)
            throw error
        }
    }

    public static func connectSocket(to path: String) throws -> Int32 {
        #if canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        let sockType = SOCK_STREAM
        #endif
        let fd = socket(AF_UNIX, sockType, 0)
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
            return fd
        } catch {
            _ = PlatformPOSIX.close(fd: fd)
            throw error
        }
    }

    public static func verifySameUIDPeer(_ fd: Int32) throws {
        let myUID = PlatformPOSIX.getCurrentUID()
        #if canImport(Darwin)
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else {
            throw UnixSocketError.system(operation: "getpeereid", errnoValue: PlatformPOSIX.currentErrno())
        }
        guard euid == myUID else {
            throw UnixSocketError.unauthorizedPeer
        }
        #else
        // Linux ABI struct ucred { pid_t pid; uid_t uid; gid_t gid; } — defined directly so
        // static musl builds never depend on _GNU_SOURCE header macros.
        struct LinuxPeerCred {
            var pid: Int32 = 0
            var uid: UInt32 = 0
            var gid: UInt32 = 0
        }
        var cred = LinuxPeerCred()
        var len = socklen_t(MemoryLayout<LinuxPeerCred>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &len) == 0 else {
            throw UnixSocketError.system(operation: "SO_PEERCRED", errnoValue: PlatformPOSIX.currentErrno())
        }
        guard cred.uid == myUID else {
            throw UnixSocketError.unauthorizedPeer
        }
        #endif
    }

    /// Launches a detached background process in its own session / process group so it
    /// survives parent GUI exit, crash, SSH disconnect, or Sparkle upgrade.
    public static func spawnDetached(
        executablePath: String,
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> pid_t {
        #if canImport(Darwin)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        #else
        var attr = posix_spawnattr_t()
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        var fileActions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        #endif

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
        guard rc == 0 else {
            throw UnixSocketError.system(operation: "posix_spawn \(executablePath)", errnoValue: rc)
        }
        return childPID
    }
}

/// Line-delimited bidirectional NDJSON stream abstraction shared by local Unix sockets
/// and remote SSH/stdio `santtyd --connect` bridges.
public protocol SanttyDaemonLineStream: AnyObject, Sendable {
    var incomingLines: AsyncStream<Data> { get }
    func sendLine(_ data: Data) async throws
    func close()
    func diagnosticStderr() async -> String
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

    public init(fd: Int32, labelPrefix: String = "Santty.daemon.conn") {
        self.fd = fd
        UnixSocketSupport.configureSocket(fd)
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = stream
        self.continuation = continuation
        self.readerQueue = DispatchQueue(label: "\(labelPrefix).reader", qos: .userInitiated)
        self.writerQueue = DispatchQueue(label: "\(labelPrefix).writer", qos: .userInitiated)
        startReader()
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
                #if canImport(Darwin)
                let written = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                #else
                let written = send(fd, base.advanced(by: sent), raw.count - sent, Int32(MSG_NOSIGNAL))
                #endif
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

    private func startReader() {
        readerQueue.async { [weak self] in
            guard let self else { return }
            var pending = Data()
            var chunk = [UInt8](repeating: 0, count: 16_384)

            while true {
                let count = PlatformPOSIX.read(fd: self.fd, buffer: &chunk, count: chunk.count)
                if count > 0 {
                    pending.append(contentsOf: chunk[0..<count])
                    while let nl = pending.firstIndex(of: 10) {
                        var line = Data(pending[..<nl])
                        if line.last == 13 { line.removeLast() }
                        pending.removeSubrange(...nl)
                        if !line.isEmpty {
                            self.continuation.yield(line)
                        }
                    }
                    if pending.count > UnixSocketSupport.maxLineBytes {
                        pending.removeAll(keepingCapacity: false)
                        break
                    }
                } else if count == 0 {
                    if !pending.isEmpty {
                        if pending.last == 13 { pending.removeLast() }
                        if !pending.isEmpty { self.continuation.yield(pending) }
                    }
                    break
                } else {
                    if PlatformPOSIX.currentErrno() == EINTR { continue }
                    break
                }
            }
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
