import Foundation
import XCTest
@testable import SanttyAgentClient

final class GitWorkflowRuntimeTests: XCTestCase {
    // MARK: - Prompt & Sanitization Tests
    func testDaemonUnixSocketGitRPCEndToEndWithProgressStreaming() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-git-rpc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repo = tempDir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git(["init", "-b", "main"], in: repo)
        try await git(["config", "user.name", "Santty RPC Test"], in: repo)
        try await git(["config", "user.email", "rpc@santty.dev"], in: repo)
        try "hello\n".write(to: repo.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)

        let fakeClaude = tempDir.appendingPathComponent("claude")
        let script = #"""
        #!/bin/sh
        cat >/dev/null
        echo '{"type":"result","structured_output":{"subject":"feat: add hello file","body":"- initial hello.txt"}}'
        """#
        try script.write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let socketPath = tempDir.appendingPathComponent("git.sock").path
        let server = try await TestDaemon(
            home: tempDir, socket: socketPath
        )
        defer { server.stop() }

        let client = SanttyDaemonClient(socketPath: socketPath, autoLaunch: false)
        let info = try await client.daemonInfo()
        XCTAssertEqual(info.protocolVersion, 2)

        let statusBefore = try await client.gitStatus(workingDirectory: repo.path)
        XCTAssertTrue(statusBefore.isGitRepository)
        XCTAssertEqual(statusBefore.branch, "main")
        XCTAssertTrue(statusBefore.isUnbornHead)
        XCTAssertEqual(statusBefore.files.map(\.path), ["hello.txt"])

        let suggestion = try await client.gitGenerateCommitMessage(
            GitGenerateCommitRequest(
                workingDirectory: repo.path,
                settings: GitWritingSettings(writerCLI: .claude, executableOverridePath: fakeClaude.path)
            )
        )
        XCTAssertEqual(suggestion.subject, "feat: add hello file")

        let progressEvents = ProgressBox()
        let commitResult = try await client.gitRunStackedAction(
            GitRunStackedActionRequest(
                workingDirectory: repo.path,
                action: .commit,
                commitMessage: suggestion.commitMessage,
                expectedBranch: "main"
            ),
            onProgress: { event in progressEvents.append(event) }
        )
        XCTAssertEqual(commitResult.commit.status, .created)
        XCTAssertEqual(commitResult.commit.subject, "feat: add hello file")

        let head = try await git(["rev-parse", "HEAD"], in: repo)
        XCTAssertEqual(commitResult.commit.commitSha, head.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertTrue(progressEvents.events.contains(where: { $0.kind == .actionStarted }))
        XCTAssertTrue(progressEvents.events.contains(where: { $0.kind == .actionFinished }))

        let statusAfter = try await client.gitStatus(workingDirectory: repo.path)
        XCTAssertTrue(statusAfter.files.isEmpty)
        XCTAssertFalse(statusAfter.isUnbornHead)
    }

    // MARK: - Helpers

    private final class LineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ line: String) { lock.withLock { storage.append(line) } }
        var lines: [String] { lock.withLock { storage } }
    }

    private final class ProgressBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [GitActionProgressEvent] = []
        func append(_ event: GitActionProgressEvent) { lock.withLock { storage.append(event) } }
        var events: [GitActionProgressEvent] { lock.withLock { storage } }
    }

    private func makeTempGitRepo() async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-git-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await git(["init", "-b", "main"], in: dir)
        try await git(["config", "user.name", "Santty Test"], in: dir)
        try await git(["config", "user.email", "test@santty.dev"], in: dir)
        return dir
    }

    @discardableResult
    private func git(_ args: [String], in directory: URL) async throws -> String {
        try runTestGit(args, in: directory)
    }
}
