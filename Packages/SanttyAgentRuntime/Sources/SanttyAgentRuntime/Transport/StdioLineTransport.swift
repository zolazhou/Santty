import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Launches a local agent process using raw stdin/stdout/stderr pipes (never a PTY).
/// All blocking I/O runs on dedicated GCD queues so the Swift cooperative thread pool
/// and `@MainActor` are never blocked.
public final class StdioLineTransport: AgentLineTransport, @unchecked Sendable {
    public struct Configuration: Sendable {
        public let executableURL: URL
        public let arguments: [String]
        public let workingDirectoryURL: URL?
        public let environment: [String: String]
        public let maxLineBytes: Int
        public let maxStderrBytes: Int
        public let gracefulShutdownTimeout: Duration

        public init(
            executableURL: URL,
            arguments: [String],
            workingDirectoryURL: URL? = nil,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            maxLineBytes: Int = 32 * 1024 * 1024,
            maxStderrBytes: Int = 64 * 1024,
            gracefulShutdownTimeout: Duration = .milliseconds(500)
        ) {
            self.executableURL = executableURL
            self.arguments = arguments
            self.workingDirectoryURL = workingDirectoryURL
            self.environment = environment
            self.maxLineBytes = maxLineBytes
            self.maxStderrBytes = maxStderrBytes
            self.gracefulShutdownTimeout = gracefulShutdownTimeout
        }
    }

    public let incomingLines: AsyncStream<Data>
    public let configuration: Configuration

    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private let continuation: AsyncStream<Data>.Continuation
    private let writerQueue = DispatchQueue(label: "Santty.nativeAgents.stdio.writer", qos: .userInitiated)
    private let stdoutQueue = DispatchQueue(label: "Santty.nativeAgents.stdio.stdout", qos: .userInitiated)
    private let stderrQueue = DispatchQueue(label: "Santty.nativeAgents.stdio.stderr", qos: .utility)

    private let lock = NSLock()
    private var isClosed = false
    private var stdinClosed = false
    private var stderrBuffer = Data()
    private var exitWaiters: [UUID: CheckedContinuation<Int32?, Never>] = [:]
    private var terminationStatus: Int32?

    public init(configuration: Configuration) throws {
        self.configuration = configuration
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = stream
        self.continuation = continuation

        let process = Process()
        process.executableURL = configuration.executableURL
        process.arguments = configuration.arguments
        process.currentDirectoryURL = configuration.workingDirectoryURL
        process.environment = configuration.environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        self.process = process
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        self.stderrHandle = stderrPipe.fileHandleForReading

        process.terminationHandler = { [weak self] terminated in
            self?.handleTermination(status: terminated.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            continuation.finish()
            throw AgentTransportError(
                "Failed to launch \(configuration.executableURL.lastPathComponent): \(error.localizedDescription)",
                kind: .launchFailed
            )
        }

        // Close child-side pipe ends in parent immediately after spawn.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        startStdoutReader()
        startStderrReader()
    }

    deinit {
        let remaining = lock.withLock { () -> [CheckedContinuation<Int32?, Never>] in
            let copy = Array(exitWaiters.values)
            exitWaiters.removeAll()
            return copy
        }
        for waiter in remaining {
            waiter.resume(returning: nil)
        }
    }

    public var processIdentifier: Int32 {
        process.processIdentifier
    }

    public func sendLine(_ line: Data) async throws {
        guard !line.contains(10) else {
            throw AgentTransportError("Outgoing NDJSON line must not contain embedded newlines", kind: .protocolError)
        }
        var mutablePayload = line
        mutablePayload.append(10) // LF
        let payload = mutablePayload

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writerQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: AgentTransportError("Agent process transport was deallocated", kind: .closed))
                    return
                }
                let closed = self.lock.withLock { self.isClosed || self.stdinClosed }
                if closed {
                    cont.resume(throwing: AgentTransportError("Agent process stdin is closed", kind: .closed))
                    return
                }
                do {
                    try self.stdinHandle.write(contentsOf: payload)
                    cont.resume()
                } catch {
                    cont.resume(throwing: AgentTransportError("Failed writing to agent stdin: \(error.localizedDescription)", kind: .closed))
                }
            }
        }
    }

    public func recentStderr() async -> String {
        let data = lock.withLock { stderrBuffer }
        return String(data: data, encoding: .utf8) ?? ""
    }

    public func close() async {
        let alreadyClosed = lock.withLock { () -> Bool in
            if isClosed { return true }
            isClosed = true
            return false
        }
        guard !alreadyClosed else {
            _ = await waitForExitIfRunning(timeout: configuration.gracefulShutdownTimeout)
            return
        }

        // 1. Close stdin first so well-behaved stdio servers exit cleanly on EOF.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writerQueue.async { [weak self] in
                guard let self else { cont.resume(); return }
                let shouldClose = self.lock.withLock { () -> Bool in
                    if self.stdinClosed { return false }
                    self.stdinClosed = true
                    return true
                }
                if shouldClose {
                    try? self.stdinHandle.close()
                }
                cont.resume()
            }
        }

        // 2. Finite escalating shutdown: wait EOF -> SIGTERM -> SIGKILL.
        if await waitForExitIfRunning(timeout: configuration.gracefulShutdownTimeout) == nil, process.isRunning {
            process.terminate()
            if await waitForExitIfRunning(timeout: configuration.gracefulShutdownTimeout) == nil, process.isRunning {
                PlatformPOSIX.kill(pid: process.processIdentifier, signal: SIGKILL)
                _ = await waitForExitIfRunning(timeout: .milliseconds(300))
            }
        }

        try? stdoutHandle.close()
        try? stderrHandle.close()
        continuation.finish()
    }

    private func startStdoutReader() {
        let maxLineBytes = configuration.maxLineBytes
        stdoutQueue.async { [weak self] in
            guard let self else { return }
            let fd = self.stdoutHandle.fileDescriptor
            var pending = Data()
            var chunk = [UInt8](repeating: 0, count: 16_384)

            while true {
                let count = PlatformPOSIX.read(fd: fd, buffer: &chunk, count: chunk.count)
                if count > 0 {
                    pending.append(contentsOf: chunk[0..<count])
                    while let newlineIndex = pending.firstIndex(of: 10) {
                        var line = Data(pending[..<newlineIndex])
                        if line.last == 13 { // Strip optional CR before LF
                            line.removeLast()
                        }
                        pending.removeSubrange(...newlineIndex)
                        if !line.isEmpty {
                            self.continuation.yield(line)
                        }
                    }
                    if pending.count > maxLineBytes {
                        // Drop oversized corrupted frame to protect memory.
                        pending.removeAll(keepingCapacity: false)
                        break
                    }
                } else if count == 0 {
                    // EOF
                    if !pending.isEmpty {
                        if pending.last == 13 { pending.removeLast() }
                        if !pending.isEmpty {
                            self.continuation.yield(pending)
                        }
                    }
                    break
                } else {
                    if PlatformPOSIX.currentErrno() == EINTR { continue }
                    break
                }
            }
            self.continuation.finish()
        }
    }

    private func startStderrReader() {
        let maxBytes = configuration.maxStderrBytes
        stderrQueue.async { [weak self] in
            guard let self else { return }
            let fd = self.stderrHandle.fileDescriptor
            var chunk = [UInt8](repeating: 0, count: 4_096)

            while true {
                let count = PlatformPOSIX.read(fd: fd, buffer: &chunk, count: chunk.count)
                if count > 0 {
                    self.lock.withLock {
                        self.stderrBuffer.append(contentsOf: chunk[0..<count])
                        if self.stderrBuffer.count > maxBytes {
                            let overflow = self.stderrBuffer.count - maxBytes
                            self.stderrBuffer.removeFirst(overflow)
                        }
                    }
                } else if count == 0 {
                    break
                } else {
                    if PlatformPOSIX.currentErrno() == EINTR { continue }
                    break
                }
            }
        }
    }

    private func handleTermination(status: Int32) {
        let waiters = lock.withLock { () -> [CheckedContinuation<Int32?, Never>] in
            terminationStatus = status
            let copy = Array(exitWaiters.values)
            exitWaiters.removeAll()
            return copy
        }
        for waiter in waiters {
            waiter.resume(returning: status)
        }
    }

    private func waitForExitIfRunning(timeout: Duration) async -> Int32? {
        if let status = lock.withLock({ terminationStatus }) {
            return status
        }
        if !process.isRunning {
            return process.terminationStatus
        }

        let waiterID = UUID()
        let (seconds, attoseconds) = timeout.components
        let timeoutInterval = max(0.01, Double(seconds) + Double(attoseconds) / 1e18)

        return await withCheckedContinuation { (cont: CheckedContinuation<Int32?, Never>) in
            let immediate: Int32? = lock.withLock {
                if let status = terminationStatus {
                    return status
                }
                if !process.isRunning {
                    let status = process.terminationStatus
                    terminationStatus = status
                    return status
                }
                exitWaiters[waiterID] = cont
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutInterval) { [weak self] in
                guard let self else { return }
                let timedOut = self.lock.withLock { self.exitWaiters.removeValue(forKey: waiterID) }
                timedOut?.resume(returning: nil)
            }
        }
    }
}
