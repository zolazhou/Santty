import Foundation
import SanttyAgentClient
import XCTest

extension Process {
    // waitUntilExit can stall on a cooperative executor even after the child has exited.
    func stopTestProcess() {
        guard isRunning else { return }
        terminate()
        let deadline = Date().addingTimeInterval(5)
        while isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if isRunning {
            XCTFail("Test child did not exit on SIGTERM")
            kill(processIdentifier, SIGKILL)
        }
    }
}

struct TestDaemon: Sendable {
    let socketPath: String
    let dataDir: URL
    private let process: Process

    init(home: URL, socket: String? = nil, data: URL? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment) async throws {
        socketPath = socket ?? home.appendingPathComponent("run/santtyd.sock").path
        dataDir = data ?? home.appendingPathComponent("threads")
        let proc = Process()
        process = proc
        proc.executableURL = URL(fileURLWithPath: try Self.resolveDaemonBinary())
        proc.arguments = ["run", "--socket", socketPath, "--data-dir", dataDir.path]
        var env = environment
        env["HOME"] = home.path
        env["SANTTY_HOME"] = home.path
        env["HC_SOCKET"] = home.appendingPathComponent("core.sock").path
        env["SANTTY_DAEMON_SOCKET"] = socketPath
        env["SANTTY_DAEMON_DATA_DIR"] = dataDir.path
        env["HOSTNAME"] = "Santty-\(UUID().uuidString.prefix(8))"
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        let probe = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false, autoDrainOnVersionMismatch: false)
        defer { Task { await probe.disconnect() } }
        for _ in 0..<100 where proc.isRunning && !Task.isCancelled {
            if let info = try? await probe.daemonInfo(), info.pid == proc.processIdentifier {
                XCTAssertEqual(info.binaryVersion, SanttyDaemonVersion.binaryVersion)
                XCTAssertEqual(info.protocolVersion, SanttyDaemonVersion.protocolVersion)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        proc.stopTestProcess()
        XCTFail("External daemon failed to answer daemon.hello at \(socketPath)")
        throw CancellationError()
    }

    func stop() {
        process.stopTestProcess()
    }

    static func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static func locateSanttyRelayBinary() -> URL? {
        let root = repoRootURL()
        let candidates = [
            root.appendingPathComponent("target/debug/santty-relay"),
            root.appendingPathComponent("target/release/santty-relay"),
            root.appendingPathComponent("SanttyRelay/target/debug/santty-relay"),
            root.appendingPathComponent("SanttyRelay/target/release/santty-relay"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func startRelay(port: UInt16, hostToken: String, clientToken: String) async throws -> Process {
        guard let binary = locateSanttyRelayBinary() else {
            if ProcessInfo.processInfo.environment["SANTTYD_BIN"] != nil { throw CocoaError(.fileNoSuchFile) }
            throw XCTSkip("Build santty-relay before running Relay tests")
        }
        let relay = Process()
        relay.executableURL = binary
        relay.arguments = [
            "--listen", "127.0.0.1:\(port)", "--host-tokens", hostToken,
            "--client-tokens", clientToken, "--require-client-token", "--rate-limit-per-min", "0",
        ]
        try relay.run()
        let url = URL(string: "http://127.0.0.1:\(port)/health")!
        for _ in 0..<40 where relay.isRunning && !Task.isCancelled {
            if let (_, response) = try? await URLSession.shared.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200 { return relay }
            try? await Task.sleep(for: .milliseconds(100))
        }
        relay.stopTestProcess()
        XCTFail("santty-relay did not become healthy")
        throw CancellationError()
    }

    static func resolveDaemonBinary() throws -> String {
        if let override = ProcessInfo.processInfo.environment["SANTTYD_BIN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            guard FileManager.default.isExecutableFile(atPath: override) else {
                XCTFail("SANTTYD_BIN points to non-executable path: \(override)")
                throw CocoaError(.fileReadNoPermission)
            }
            return override
        }

        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/santtyd").path,
            repoRootURL().appendingPathComponent("target/debug/santtyd").path,
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        throw XCTSkip("No santtyd binary found (build `santtyd` or set SANTTYD_BIN)")
    }

    static func pickUnusedLocalPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { _ = close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return UInt16(bigEndian: bound.sin_port)
    }
}

@discardableResult
func runTestGit(_ arguments: [String], in directory: URL) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.currentDirectoryURL = directory
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0, "git \(arguments) failed")
    return String(decoding: data, as: UTF8.self)
}
