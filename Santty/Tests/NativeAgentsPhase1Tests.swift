import Darwin
import Foundation
import XCTest
@testable import Santty

final class NativeAgentsPhase1Tests: XCTestCase {

    func testDetachedDaemonLaunchUnblocksChildExitNotifications() async throws {
        let status = try await Task.detached {
            var blocked = sigset_t()
            sigaddset(&blocked, SIGCHLD)
            var previous = sigset_t()
            let rc = pthread_sigmask(SIG_BLOCK, &blocked, &previous)
            guard rc == 0 else { throw UnixSocketError.system(operation: "pthread_sigmask", errnoValue: rc) }
            defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }

            let probe = """
            import signal, sys
            sys.exit(1 if signal.SIGCHLD in signal.pthread_sigmask(signal.SIG_BLOCK, []) else 0)
            """
            let pid = try UnixSocketSupport.spawnDetached(
                executablePath: "/usr/bin/python3", arguments: ["-I", "-c", probe]
            )
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 {
                if errno != EINTR { throw UnixSocketError.system(operation: "waitpid", errnoValue: errno) }
            }
            return status
        }.value
        XCTAssertEqual(status, 0)
    }

    // MARK: - StdioLineTransport

    func testStdioLineTransportEchoStderrAndFiniteShutdown() async throws {
        let script = """
        echo 'stderr-hello' >&2
        while IFS= read -r line; do
            printf '%s\\r\\n' "$line"
        done
        """
        let transport = try StdioLineTransport(
            configuration: .init(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script],
                gracefulShutdownTimeout: .milliseconds(300)
            )
        )

        let line1 = Data("{\"hello\":1}".utf8)
        let line2 = Data("{\"hello\":2}".utf8)
        try await transport.sendLine(line1)
        try await transport.sendLine(line2)

        var received: [Data] = []
        var iterator = transport.incomingLines.makeAsyncIterator()
        if let first = await iterator.next() { received.append(first) }
        if let second = await iterator.next() { received.append(second) }

        XCTAssertEqual(received, [line1, line2])
        let stderr = await transport.recentStderr()
        XCTAssertTrue(stderr.contains("stderr-hello"))

        await transport.close()
        let afterClose = await iterator.next()
        XCTAssertNil(afterClose)
    }

    func testStdioLineTransportEscalatesToSIGKILLWhenProcessIgnoresSIGTERM() async throws {
        let transport = try StdioLineTransport(
            configuration: .init(
                executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: ["-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"],
                gracefulShutdownTimeout: .milliseconds(120)
            )
        )

        let start = ContinuousClock.now
        await transport.close()
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(3), "Finite shutdown must escalate to SIGKILL without hanging")
    }

    // MARK: - JSONRPCClient
    @MainActor
    func testAutoApprovedEventNeverEntersWaitingApprovalAndDuplicateIDResolvesLatestTurn() {
        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/tmp", permissionMode: .fullAccess)
        var transitions: [AgentNotableTransition] = []
        state.onNotableTransition = { transitions.append($0) }

        // Turn 1: auto-approved request never enters `.waitingApproval` or emits notification.
        state.beginUserTurn(turnID: "t1", text: "First turn")
        let req1 = AgentApprovalRequest(
            id: "acp-perm-1",
            toolCallID: "tc-1",
            title: "Run tests",
            detail: "swift test",
            kind: .execute,
            options: [AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce)]
        )
        state.apply(.approvalAutoApproved(req1, decision: .selected(optionID: "allow")))
        XCTAssertEqual(state.turns.last?.status, .running)
        XCTAssertTrue(state.pendingApprovals.isEmpty)
        XCTAssertTrue(transitions.isEmpty)
        state.apply(.turnCompleted(turnID: "t1", stopReason: .endTurn, usage: nil))

        // Turn 2: even if a resumed/reconnected adapter ever reuses an earlier approval ID ("acp-perm-1"),
        // resolving it updates Turn 2 and resets Turn 2's status from `.waitingApproval` back to `.running`.
        state.beginUserTurn(turnID: "t2", text: "Second turn")
        let req2 = AgentApprovalRequest(
            id: "acp-perm-1",
            toolCallID: "tc-2",
            title: "Run build",
            detail: "swift build",
            kind: .execute,
            options: [AgentApprovalOption(id: "allow", label: "Allow", kind: .allowOnce)]
        )
        state.apply(.approvalRequested(req2))
        XCTAssertEqual(state.turns.last?.status, .waitingApproval)
        state.apply(.approvalResolved(requestID: "acp-perm-1", decision: .selected(optionID: "allow")))
        XCTAssertTrue(state.pendingApprovals.isEmpty)
        XCTAssertEqual(state.turns.last?.status, .running)
    }
}
