import Foundation
import XCTest
@testable import Santty

/// Deterministic in-memory transport for unit testing `JSONRPCClient` and `ACPAdapter`.
private final class InMemoryLineTransport: AgentLineTransport, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>
    private let incomingContinuation: AsyncStream<Data>.Continuation

    private let lock = NSLock()
    private var sentLines: [Data] = []
    private var closed = false
    private var stderrText = ""
    private var onSend: (@Sendable (Data) -> Void)?

    init(onSend: (@Sendable (Data) -> Void)? = nil) {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = stream
        self.incomingContinuation = continuation
        self.onSend = onSend
    }

    func setOnSend(_ handler: @escaping @Sendable (Data) -> Void) {
        lock.withLock { onSend = handler }
    }

    func pushIncoming(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        incomingContinuation.yield(data)
    }

    func pushRawLine(_ text: String) {
        incomingContinuation.yield(Data(text.utf8))
    }

    func finishIncoming(stderr: String = "") {
        lock.withLock { stderrText = stderr }
        incomingContinuation.finish()
    }

    func recordedSentJSON() -> [[String: Any]] {
        let lines = lock.withLock { sentLines }
        return lines.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func sendLine(_ line: Data) async throws {
        let handler = try lock.withLock { () -> (@Sendable (Data) -> Void)? in
            if closed { throw AgentTransportError("Closed", kind: .closed) }
            sentLines.append(line)
            return onSend
        }
        handler?(line)
    }

    func recentStderr() async -> String {
        lock.withLock { stderrText }
    }

    func close() async {
        lock.withLock { closed = true }
        incomingContinuation.finish()
    }
}

final class NativeAgentsPhase1Tests: XCTestCase {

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

    func testJSONRPCClientBidirectionalRequestsNotificationsAndMalformedLines() async throws {
        let transport = InMemoryLineTransport()
        let serverRequestReceived = expectation(description: "server request received")
        let notificationReceived = expectation(description: "notification received")
        let diagnosticReceived = expectation(description: "diagnostic received")

        let client = JSONRPCClient(
            transport: transport,
            onNotification: { notification in
                if notification.method == "session/update",
                   notification.params?["delta"]?.stringValue == "hi" {
                    notificationReceived.fulfill()
                }
            },
            onServerRequest: { request in
                if request.method == "session/request_permission",
                   request.id == .string("srv-1") {
                    serverRequestReceived.fulfill()
                    return .success(.object(["approved": .bool(true)]))
                }
                return .failure(JSONRPCErrorObject(code: -32601, message: "Unknown"))
            },
            onDiagnostic: { message in
                if message.contains("not json") {
                    diagnosticReceived.fulfill()
                }
            }
        )

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int
            else { return }
            if method == "ping" {
                transport?.pushRawLine("not json banner")
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": ["delta": "hi"],
                ])
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": "srv-1",
                    "method": "session/request_permission",
                    "params": ["tool": "bash"],
                ])
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["pong": true],
                ])
            }
        }

        let reply = try await client.call(method: "ping", params: .object([:]), timeout: .seconds(5))
        XCTAssertEqual(reply["pong"]?.boolValue, true)

        await fulfillment(of: [serverRequestReceived, notificationReceived, diagnosticReceived], timeout: 3.0)

        // Allow async server response write to flush
        try await Task.sleep(for: .milliseconds(50))
        let sent = transport.recordedSentJSON()
        let serverResponse = sent.first { ($0["id"] as? String) == "srv-1" }
        XCTAssertNotNil(serverResponse)
        let resultObj = serverResponse?["result"] as? [String: Any]
        XCTAssertEqual(resultObj?["approved"] as? Bool, true)

        await client.close()
    }

    func testJSONRPCClientFailsPendingRequestsOnEOF() async throws {
        let transport = InMemoryLineTransport()
        let client = JSONRPCClient(transport: transport)
        transport.setOnSend { [weak transport] _ in
            transport?.finishIncoming(stderr: "fatal crash")
        }

        do {
            _ = try await client.call(method: "slow", params: .object([:]), timeout: .seconds(5))
            XCTFail("Expected pending RPC to fail on EOF")
        } catch let error as AgentTransportError {
            XCTAssertEqual(error.kind, .closed)
            XCTAssertTrue(error.message.contains("fatal crash"))
        }
    }

    // MARK: - ACPProtocol & ACPAdapter

    func testACPParseAntigravityInitializeResponse() throws {
        let rawJSON = """
        {
          "protocolVersion": 1,
          "agentCapabilities": {
            "loadSession": true,
            "load_session": true,
            "promptCapabilities": { "image": true, "audio": false, "embeddedContext": true },
            "sessionCapabilities": { "resume": {}, "close": {}, "load": {}, "list": {} }
          },
          "agentInfo": { "name": "Antigravity ACP Server", "version": "1.5.22" },
          "authMethods": [{ "id": "oauth-personal", "name": "Log in with Google" }]
        }
        """
        let value = try JSONDecoder().decode(AgentJSONValue.self, from: Data(rawJSON.utf8))
        let parsed = try ACPProtocol.parseInitializeResult(value)

        XCTAssertEqual(parsed.protocolVersion, 1)
        XCTAssertEqual(parsed.serverName, "Antigravity ACP Server")
        XCTAssertEqual(parsed.serverVersion, "1.5.22")
        XCTAssertTrue(parsed.capabilities.supportsResume)
        XCTAssertTrue(parsed.capabilities.supportsSessionList)
        XCTAssertTrue(parsed.capabilities.supportsImageInput)
        XCTAssertEqual(parsed.authMethodNames, ["Log in with Google"])
    }

    @MainActor
    func testACPAdapterFullTurnStreamingApprovalAndThreadState() async throws {
        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }
        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/tmp/work", permissionMode: .ask)

        var transitions: [AgentNotableTransition] = []
        state.onNotableTransition = { transitions.append($0) }

        let approvalArrived = expectation(description: "approval arrived in thread state")
        let turnFinished = expectation(description: "turn completed in thread state")

        let eventCollector = Task { @MainActor in
            for await event in adapter.events {
                state.apply(event)
                if case .approvalRequested = event {
                    approvalArrived.fulfill()
                }
                if case .turnCompleted = event {
                    turnFinished.fulfill()
                }
            }
        }
        defer { eventCollector.cancel() }

        final class LockedIDBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int?
            func set(_ newValue: Int) { lock.withLock { value = newValue } }
            func get() -> Int? { lock.withLock { value } }
        }
        let promptRPCIDBox = LockedIDBox()

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            if let method = obj["method"] as? String, let id = obj["id"] as? Int {
                switch method {
                case "initialize":
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": [
                            "protocolVersion": 1,
                            "agentInfo": ["name": "Antigravity ACP Server", "version": "1.5.22"],
                            "agentCapabilities": [
                                "loadSession": true,
                                "promptCapabilities": ["image": true],
                            ],
                        ],
                    ])
                case "session/new":
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": [
                            "sessionId": "sess-42",
                            "models": [
                                "currentModelId": "gemini-pro",
                                "availableModels": [
                                    ["modelId": "gemini-pro", "name": "Gemini Pro"],
                                ],
                            ],
                        ],
                    ])
                case "session/prompt":
                    promptRPCIDBox.set(id)
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": "sess-42",
                            "update": [
                                "sessionUpdate": "agent_thought_chunk",
                                "content": ["type": "text", "text": "Checking files..."],
                            ],
                        ],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": "sess-42",
                            "update": [
                                "sessionUpdate": "tool_call",
                                "toolCallId": "tc-1",
                                "title": "Run tests",
                                "kind": "execute",
                                "status": "pending",
                                "rawInput": ["command": "swift test"],
                            ],
                        ],
                    ])
                    // Server requests user permission before completing tool & turn
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": 900,
                        "method": "session/request_permission",
                        "params": [
                            "sessionId": "sess-42",
                            "toolCall": [
                                "toolCallId": "tc-1",
                                "title": "Run swift test",
                                "kind": "execute",
                                "rawInput": ["command": "swift test"],
                            ],
                            "options": [
                                ["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"],
                                ["optionId": "reject-once", "name": "Reject", "kind": "reject_once"],
                            ],
                        ],
                    ])
                default:
                    break
                }
            } else if let responseID = obj["id"] as? Int, responseID == 900 {
                // Client answered permission request; finish tool call, stream final answer, complete prompt.
                let outcome = (obj["result"] as? [String: Any])?["outcome"] as? [String: Any]
                if (outcome?["optionId"] as? String) == "allow-once" {
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": "sess-42",
                            "update": [
                                "sessionUpdate": "tool_call_update",
                                "toolCallId": "tc-1",
                                "status": "completed",
                                "content": [
                                    ["type": "diff", "path": "App.swift", "oldText": "a", "newText": "b"],
                                    ["type": "text", "text": "All tests passed"],
                                ],
                            ],
                        ],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": "sess-42",
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "Done! "],
                            ],
                        ],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": "sess-42",
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "Tests pass."],
                            ],
                        ],
                    ])
                    if let promptID = promptRPCIDBox.get() {
                        try? transport?.pushIncoming([
                            "jsonrpc": "2.0",
                            "id": promptID,
                            "result": ["stopReason": "end_turn"],
                        ])
                    }
                }
            }
        }

        let startResult = try await adapter.startSession(.init(workingDirectory: "/tmp/work"))
        XCTAssertEqual(startResult.sessionID, "sess-42")
        XCTAssertEqual(startResult.models.map(\.id), ["gemini-pro"])

        state.beginUserTurn(turnID: "turn-1", text: "Run tests")
        let promptTask = Task {
            try await adapter.sendPrompt(.init(turnID: "turn-1", text: "Run tests"))
        }

        await fulfillment(of: [approvalArrived], timeout: 3.0)
        XCTAssertEqual(state.pendingApprovals.count, 1)
        let approval = try XCTUnwrap(state.pendingApprovals.first)
        XCTAssertEqual(approval.title, "Run swift test")
        XCTAssertEqual(approval.detail, "swift test")
        XCTAssertEqual(state.turns.last?.status, .waitingApproval)

        try await adapter.respondToApproval(requestID: approval.id, decision: .selected(optionID: "allow-once"))

        try await promptTask.value
        await fulfillment(of: [turnFinished], timeout: 3.0)

        XCTAssertTrue(state.pendingApprovals.isEmpty)
        let turn = try XCTUnwrap(state.turns.first)
        XCTAssertEqual(turn.status, .completed(.endTurn))

        // Verify coalesced text, thinking, updated tool call with diff, and resolved approval
        let thinking = turn.items.compactMap { item -> String? in
            if case let .thinking(_, text, isStreaming, _, _) = item {
                XCTAssertFalse(isStreaming)
                return text
            }
            return nil
        }
        XCTAssertEqual(thinking, ["Checking files..."])

        let finalTexts = turn.items.compactMap { item -> String? in
            if case let .assistantText(_, text, isStreaming) = item {
                XCTAssertFalse(isStreaming)
                return text
            }
            return nil
        }
        XCTAssertEqual(finalTexts, ["Done! Tests pass."])

        let toolCall = turn.items.compactMap { item -> AgentToolCallSnapshot? in
            if case let .toolCall(snapshot) = item { return snapshot }
            return nil
        }.first
        XCTAssertEqual(toolCall?.status, .completed)
        XCTAssertEqual(toolCall?.outputText, "All tests passed")
        XCTAssertEqual(toolCall?.diffs, [AgentFileDiff(path: "App.swift", oldText: "a", newText: "b")])

        XCTAssertTrue(transitions.contains {
            if case .waitingApproval = $0 { return true }
            return false
        })
        XCTAssertTrue(transitions.contains(.turnCompleted(turnID: "turn-1", stopReason: .endTurn)))

        await adapter.stop()
    }

    func testACPAdapterAutoEditApprovesEditsAutomatically() async throws {
        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }

        let autoResponded = expectation(description: "auto-approved edit request")

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if let method = obj["method"] as? String, let id = obj["id"] as? Int {
                switch method {
                case "initialize":
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": ["protocolVersion": 1, "agentCapabilities": [:]],
                    ])
                case "session/new":
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": ["sessionId": "sess-auto"],
                    ])
                    // Immediately issue an edit permission request from server
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": 77,
                        "method": "session/request_permission",
                        "params": [
                            "sessionId": "sess-auto",
                            "toolCall": ["toolCallId": "edit-1", "title": "Edit foo.swift", "kind": "edit"],
                            "options": [
                                ["optionId": "opt-allow", "name": "Allow once", "kind": "allow_once"],
                                ["optionId": "opt-deny", "name": "Deny", "kind": "reject_once"],
                            ],
                        ],
                    ])
                default:
                    break
                }
            } else if let responseID = obj["id"] as? Int, responseID == 77 {
                let outcome = (obj["result"] as? [String: Any])?["outcome"] as? [String: Any]
                if (outcome?["optionId"] as? String) == "opt-allow" {
                    autoResponded.fulfill()
                }
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp", permissionMode: .autoEdit))
        await fulfillment(of: [autoResponded], timeout: 3.0)
        await adapter.stop()
    }

    // MARK: - Real Local `agy acp` Handshake Smoke Test

    func testRealAntigravityACPInitializeHandshake() async throws {
        let resolved: (url: URL, environment: [String: String])
        do {
            resolved = try LoginShellEnvironment.resolveExecutable(named: "agy", allowShellProbe: false)
        } catch {
            throw XCTSkip("agy CLI is not installed on this machine")
        }

        let transport = try StdioLineTransport(
            configuration: .init(
                executableURL: resolved.url,
                arguments: ["acp", "--stdio"],
                workingDirectoryURL: URL(fileURLWithPath: "/tmp"),
                environment: resolved.environment
            )
        )
        let client = JSONRPCClient(transport: transport)
        defer { Task { await client.close() } }

        let raw = try await client.call(
            method: "initialize",
            params: ACPProtocol.initializeParams(),
            timeout: .seconds(15)
        )
        let initResult = try ACPProtocol.parseInitializeResult(raw)
        XCTAssertEqual(initResult.protocolVersion, 1)
        XCTAssertEqual(initResult.serverName, "Antigravity ACP Server")
        XCTAssertTrue(initResult.capabilities.supportsResume)
        await client.close()
    }
}
