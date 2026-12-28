import Foundation
import SanttyAgentClient
import XCTest

final class GitProgressTests: XCTestCase {
    func testCompletionNotificationAfterActionReply() async throws {
        let url = TestDaemon.repoRootURL().appendingPathComponent("contracts/corpus/rpc/methods.json")
        let methods = try JSONDecoder().decode(AgentJSONValue.self, from: Data(contentsOf: url))["methods"]
        let action = try XCTUnwrap(methods?[SanttyDaemonMethod.gitRunStackedAction])
        let request = try SanttyDaemonWireCodec.decodeValue(GitRunStackedActionRequest.self, from: action["params"])
        let finished = GitActionProgressEvent(
            actionID: request.actionID, workingDirectory: request.workingDirectory,
            action: request.action, kind: .actionFinished
        )
        func line(_ value: some Encodable) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        let client = SanttyDaemonClient(transport: .customStdio(
            executablePath: "/bin/sh",
            arguments: ["-c", """
                read -r request && printf '%s\\n' "$1"
                read -r request && printf '%s\\n' "$2"
                sleep 0.05
                printf '%s\\n' "$3"
                read -r request
                """, "fixture",
                try line(SanttyDaemonRPCResponse(id: 1, result: methods?[SanttyDaemonMethod.daemonHello]?["result"])),
                try line(SanttyDaemonRPCResponse(id: 2, result: action["result"])),
                try line(SanttyDaemonRPCNotification(
                    method: SanttyDaemonMethod.notifyGitProgress, params: SanttyDaemonWireCodec.encodeValue(finished)
                ))]
        ))
        defer { Task { await client.disconnect() } }
        let received = expectation(description: "Received the daemon's final Git progress event")
        _ = try await client.gitRunStackedAction(request) { event in
            XCTAssertEqual(event, finished)
            received.fulfill()
        }
        await fulfillment(of: [received], timeout: 1)
    }
}
