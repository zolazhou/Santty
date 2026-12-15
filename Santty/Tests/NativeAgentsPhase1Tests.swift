import Foundation
import XCTest
@testable import Santty

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }
}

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
    func testOpenCodeSelectsModelThroughAdvertisedConfigOption() async throws {
        let transport = InMemoryLineTransport()
        transport.setOnSend { [weak transport] line in
            guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = request["id"] else { return }
            var result: [String: Any] = [:]
            if request["method"] as? String == "session/new" {
                result = [
                    "sessionId": "s1",
                    "configOptions": [[
                        "id": "modelSelector", "category": "model", "type": "select", "currentValue": "a",
                        "options": [["value": "a"], ["value": "provider/b", "name": "Model B"]],
                    ]],
                ]
            }
            try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": result])
        }
        let adapter = ACPAdapter(providerID: .opencode) { _ in transport }
        let result = try await adapter.startSession(.init(workingDirectory: "/tmp", modelID: "provider/b"))
        XCTAssertEqual(result.selectedModelID, "provider/b")
        let call = transport.recordedSentJSON().last
        XCTAssertEqual(call?["method"] as? String, "session/set_config_option")
        XCTAssertEqual(call?["params"] as? [String: String], ["sessionId": "s1", "configId": "modelSelector", "value": "provider/b"])
        await adapter.stop()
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
                            "toolCall": [
                                "toolCallId": "edit-1",
                                "title": "Edit foo.swift",
                                "kind": "edit",
                                "locations": [["path": "/tmp/foo.swift"]],
                            ],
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

        let eventCollector = Task { () -> (Bool, Bool) in
            var sawApprovalRequested = false
            var sawAutoApproved = false
            for await event in adapter.events {
                if case .approvalRequested = event { sawApprovalRequested = true }
                if case .approvalAutoApproved = event { sawAutoApproved = true }
            }
            return (sawApprovalRequested, sawAutoApproved)
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp", permissionMode: .autoEdit))
        await fulfillment(of: [autoResponded], timeout: 3.0)
        await adapter.stop()
        let (sawApprovalRequested, sawAutoApproved) = await eventCollector.value

        XCTAssertFalse(sawApprovalRequested, "Auto-approved requests must never emit .approvalRequested")
        XCTAssertTrue(sawAutoApproved)
    }

    func testACPAutoEditPromptsForOutOfWorkspaceSymlinkAndMissingPaths() async throws {
        let fm = FileManager.default
        let workspaceDir = fm.temporaryDirectory.appendingPathComponent("santty-acp-ws-\(UUID().uuidString)", isDirectory: true)
        let outsideDir = fm.temporaryDirectory.appendingPathComponent("santty-acp-out-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: workspaceDir)
            try? fm.removeItem(at: outsideDir)
        }

        let escapeLink = workspaceDir.appendingPathComponent("escape")
        try fm.createSymbolicLink(at: escapeLink, withDestinationURL: outsideDir)

        // Direct containment checks (including symlink + `..` traversal)
        XCTAssertTrue(NativeAgentWorkspacePathPolicy.isWithinWorkspace(path: "sub/new.swift", workingDirectory: workspaceDir.path))
        XCTAssertFalse(NativeAgentWorkspacePathPolicy.isWithinWorkspace(path: outsideDir.appendingPathComponent("secret.txt").path, workingDirectory: workspaceDir.path))
        XCTAssertFalse(NativeAgentWorkspacePathPolicy.isWithinWorkspace(path: "escape/secret.txt", workingDirectory: workspaceDir.path))
        XCTAssertFalse(NativeAgentWorkspacePathPolicy.isWithinWorkspace(path: "escape/../outside.txt", workingDirectory: workspaceDir.path))
        XCTAssertFalse(NativeAgentWorkspacePathPolicy.isWithinWorkspace(path: "~/outside.txt", workingDirectory: workspaceDir.path))

        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }
        let promptedOutside = expectation(description: "outside edit prompts")
        let promptedMissingPath = expectation(description: "missing path edit prompts")

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int
            else { return }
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
                    "result": ["sessionId": "sess-guard"],
                ])
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": 81,
                    "method": "session/request_permission",
                    "params": [
                        "sessionId": "sess-guard",
                        "toolCall": [
                            "toolCallId": "edit-out",
                            "title": "Edit outside",
                            "kind": "edit",
                            "locations": [["path": escapeLink.appendingPathComponent("secret.txt").path]],
                        ],
                        "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
                    ],
                ])
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": 82,
                    "method": "session/request_permission",
                    "params": [
                        "sessionId": "sess-guard",
                        "toolCall": ["toolCallId": "edit-no-path", "title": "Edit unknown", "kind": "edit"],
                        "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
                    ],
                ])
            default:
                break
            }
        }

        let collector = Task {
            for await event in adapter.events {
                if case let .approvalRequested(req) = event {
                    if req.toolCallID == "edit-out" { promptedOutside.fulfill() }
                    if req.toolCallID == "edit-no-path" { promptedMissingPath.fulfill() }
                    try? await adapter.respondToApproval(requestID: req.id, decision: .cancelled)
                }
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: workspaceDir.path, permissionMode: .autoEdit))
        await fulfillment(of: [promptedOutside, promptedMissingPath], timeout: 3.0)
        await adapter.stop()
        _ = await collector.value
    }

    func testACPSessionModesSyncConfigOptionAndNativeAutoAsksOnEscalation() async throws {
        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }

        let setAutoCalled = expectation(description: "set_config_option mode=auto")
        let setAcceptEditsCalled = expectation(description: "set_config_option mode=accept-edits")
        let setDefaultForFullAccessCalled = expectation(description: "set_config_option mode=default")
        let autoEscalationPrompted = expectation(description: "native auto escalation asks user")

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int
            else { return }
            let params = obj["params"] as? [String: Any]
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
                    "result": [
                        "sessionId": "sess-modes",
                        "modes": [
                            "currentModeId": "default",
                            "availableModes": [
                                ["id": "default", "name": "Default"],
                                ["id": "accept-edits", "name": "Accept edits"],
                                ["id": "auto", "name": "Auto"],
                                ["id": "plan", "name": "Plan"],
                            ],
                        ],
                        "configOptions": [
                            [
                                "id": "mode",
                                "name": "Mode",
                                "category": "mode",
                                "type": "select",
                                "currentValue": "default",
                                "options": [
                                    ["value": "default", "name": "Default"],
                                    ["value": "accept-edits", "name": "Accept edits"],
                                    ["value": "auto", "name": "Auto"],
                                    ["value": "plan", "name": "Plan"],
                                ],
                            ],
                        ],
                    ],
                ])
            case "session/set_config_option":
                let val = params?["value"] as? String ?? "default"
                if val == "auto" { setAutoCalled.fulfill() }
                if val == "accept-edits" { setAcceptEditsCalled.fulfill() }
                if val == "default" { setDefaultForFullAccessCalled.fulfill() }
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "configOptions": [
                            [
                                "id": "mode",
                                "name": "Mode",
                                "category": "mode",
                                "type": "select",
                                "currentValue": val,
                                "options": [
                                    ["value": "default", "name": "Default"],
                                    ["value": "accept-edits", "name": "Accept edits"],
                                    ["value": "auto", "name": "Auto"],
                                    ["value": "plan", "name": "Plan"],
                                ],
                            ],
                        ],
                    ],
                ])
            default:
                break
            }
        }

        let collector = Task {
            for await event in adapter.events {
                if case let .approvalRequested(req) = event, req.toolCallID == "auto-escalated" {
                    autoEscalationPrompted.fulfill()
                    try? await adapter.respondToApproval(requestID: req.id, decision: .selected(optionID: "allow"))
                }
            }
        }

        let start = try await adapter.startSession(.init(workingDirectory: "/tmp", permissionMode: .auto))
        XCTAssertEqual(start.capabilities.supportedPermissionModes, [.ask, .autoEdit, .auto, .fullAccess])
        await fulfillment(of: [setAutoCalled], timeout: 3.0)

        // An escalated permission request during native Auto must prompt the user, never auto-approve.
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": 91,
            "method": "session/request_permission",
            "params": [
                "sessionId": "sess-modes",
                "toolCall": [
                    "toolCallId": "auto-escalated",
                    "title": "Run rm -rf",
                    "kind": "execute",
                ],
                "options": [["optionId": "allow", "name": "Allow", "kind": "allow_once"]],
            ],
        ])
        await fulfillment(of: [autoEscalationPrompted], timeout: 3.0)

        try await adapter.setPermissionMode(.autoEdit)
        await fulfillment(of: [setAcceptEditsCalled], timeout: 3.0)

        try await adapter.setPermissionMode(.fullAccess)
        await fulfillment(of: [setDefaultForFullAccessCalled], timeout: 3.0)

        await adapter.stop()
        _ = await collector.value
    }

    @MainActor
    func testACPMissingNativeAutoExcludesAutoAndDowngradesThreadState() async throws {
        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }
        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/tmp", permissionMode: .auto)

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int
            else { return }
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
                    "result": [
                        "sessionId": "sess-no-auto",
                        "modes": [
                            "currentModeId": "default",
                            "availableModes": [["id": "default", "name": "Default"]],
                        ],
                    ],
                ])
            default:
                break
            }
        }

        let ready = expectation(description: "session ready applied")
        let collector = Task { @MainActor in
            for await event in adapter.events {
                state.apply(event)
                if case .sessionReady = event { ready.fulfill() }
            }
        }
        defer { collector.cancel() }

        let start = try await adapter.startSession(.init(workingDirectory: "/tmp", permissionMode: .auto))
        await fulfillment(of: [ready], timeout: 3.0)

        XCTAssertEqual(start.capabilities.supportedPermissionModes, [.ask, .autoEdit, .fullAccess])
        XCTAssertEqual(state.availablePermissionModes, [.ask, .autoEdit, .fullAccess])
        XCTAssertEqual(state.permissionMode, .ask)

        await adapter.stop()
    }

    func testACPv1SetModeFallbackWhenConfigOptionsAbsent() async throws {
        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .gemini) { _ in transport }
        let setModeCalled = expectation(description: "session/set_mode called for auto")

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int
            else { return }
            let params = obj["params"] as? [String: Any]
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
                    "result": [
                        "sessionId": "sess-v1",
                        "modes": [
                            "currentModeId": "default",
                            "availableModes": [
                                ["id": "default", "name": "Default"],
                                ["id": "auto", "name": "Auto"],
                            ],
                        ],
                    ],
                ])
            case "session/set_mode":
                if (params?["modeId"] as? String) == "auto" {
                    setModeCalled.fulfill()
                }
                try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": [:]])
            default:
                break
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp", permissionMode: .ask))
        try await adapter.setPermissionMode(.auto)
        await fulfillment(of: [setModeCalled], timeout: 3.0)
        await adapter.stop()
    }

    func testACPSetPermissionModeToAutoWhileConnectingSyncsAfterHandshake() async throws {
        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }

        let sessionNewReceived = expectation(description: "session/new received")
        let setAutoCalled = expectation(description: "session/set_config_option auto called after handshake")
        let pendingSessionNewID = LockedBox<Int?>(nil)

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int
            else { return }
            let params = obj["params"] as? [String: Any]
            switch method {
            case "initialize":
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["protocolVersion": 1, "agentCapabilities": [:]],
                ])
            case "session/new":
                pendingSessionNewID.withLock { $0 = id }
                sessionNewReceived.fulfill()
            case "session/set_config_option":
                if (params?["configId"] as? String) == "mode",
                   (params?["value"] as? String) == "auto"
                {
                    setAutoCalled.fulfill()
                }
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "configOptions": [
                            [
                                "id": "mode",
                                "category": "mode",
                                "type": "select",
                                "currentValue": params?["value"] as? String ?? "auto",
                                "options": [
                                    ["value": "default", "name": "Default"],
                                    ["value": "accept-edits", "name": "Accept edits"],
                                    ["value": "auto", "name": "Auto"],
                                ],
                            ],
                        ],
                    ],
                ])
            default:
                break
            }
        }

        let startTask = Task {
            try await adapter.startSession(.init(workingDirectory: "/tmp", permissionMode: .ask))
        }

        await fulfillment(of: [sessionNewReceived], timeout: 3.0)

        // User switches to Auto before `session/new` has responded (modeState is still `.empty`).
        try await adapter.setPermissionMode(.auto)

        let sessionNewID = try XCTUnwrap(pendingSessionNewID.withLock { $0 })
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": sessionNewID,
            "result": [
                "sessionId": "sess-connecting-race",
                "configOptions": [
                    [
                        "id": "mode",
                        "category": "mode",
                        "type": "select",
                        "currentValue": "default",
                        "options": [
                            ["value": "default", "name": "Default"],
                            ["value": "accept-edits", "name": "Accept edits"],
                            ["value": "auto", "name": "Auto"],
                        ],
                    ],
                ],
            ],
        ])

        let startResult = try await startTask.value
        XCTAssertEqual(startResult.capabilities.supportedPermissionModes, [.ask, .autoEdit, .auto, .fullAccess])
        await fulfillment(of: [setAutoCalled], timeout: 3.0)
        await adapter.stop()
    }

    func testACPConcurrentSetPermissionModeConvergesToLatestMode() async throws {
        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }

        let firstSyncSent = expectation(description: "first sync (auto) sent")
        let secondSyncSent = expectation(description: "second sync (accept-edits) sent")
        let pendingAutoSyncID = LockedBox<Int?>(nil)

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int
            else { return }
            let params = obj["params"] as? [String: Any]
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
                    "result": [
                        "sessionId": "sess-converge",
                        "configOptions": [
                            [
                                "id": "mode",
                                "category": "mode",
                                "type": "select",
                                "currentValue": "default",
                                "options": [
                                    ["value": "default", "name": "Default"],
                                    ["value": "accept-edits", "name": "Accept edits"],
                                    ["value": "auto", "name": "Auto"],
                                ],
                            ],
                        ],
                    ],
                ])
            case "session/set_config_option":
                let val = params?["value"] as? String ?? ""
                if val == "auto" {
                    pendingAutoSyncID.withLock { $0 = id }
                    firstSyncSent.fulfill()
                } else if val == "accept-edits" {
                    secondSyncSent.fulfill()
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": [
                            "configOptions": [
                                [
                                    "id": "mode",
                                    "category": "mode",
                                    "type": "select",
                                    "currentValue": "accept-edits",
                                    "options": [
                                        ["value": "default", "name": "Default"],
                                        ["value": "accept-edits", "name": "Accept edits"],
                                        ["value": "auto", "name": "Auto"],
                                    ],
                                ],
                            ],
                        ],
                    ])
                }
            default:
                break
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp", permissionMode: .ask))

        let firstTask = Task { try await adapter.setPermissionMode(.auto) }
        await fulfillment(of: [firstSyncSent], timeout: 3.0)

        // Second mode change arrives while the first `session/set_config_option` is still in flight.
        try await adapter.setPermissionMode(.autoEdit)

        let autoID = try XCTUnwrap(pendingAutoSyncID.withLock { $0 })
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": autoID,
            "result": [
                "configOptions": [
                    [
                        "id": "mode",
                        "category": "mode",
                        "type": "select",
                        "currentValue": "auto",
                        "options": [
                            ["value": "default", "name": "Default"],
                            ["value": "accept-edits", "name": "Accept edits"],
                            ["value": "auto", "name": "Auto"],
                        ],
                    ],
                ],
            ],
        ])

        await fulfillment(of: [secondSyncSent], timeout: 3.0)
        try await firstTask.value
        await adapter.stop()
    }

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

    func testACPCommandPrefixExtractionSafetyAndSubcommands() {
        // Quoted regex with pipe and escape stays a single safe command
        XCTAssertEqual(
            ACPProtocol.CommandPrefix.extract(from: #"rg -n "handle_data_event|next_app\." pixcall_uix/src/app/application/tests.rs"#)?.displayText,
            "rg"
        )
        XCTAssertEqual(
            ACPProtocol.CommandPrefix.extract(from: #"rg -n 'foo|bar$(baz)' src/main.rs"#)?.displayText,
            "rg"
        )
        XCTAssertEqual(
            ACPProtocol.CommandPrefix.extract(from: "find . -name '*.swift'")?.displayText,
            "find"
        )

        // Subcommand CLIs preserve the subcommand so approving `git status` never allows `git push`
        XCTAssertEqual(ACPProtocol.CommandPrefix.extract(from: "git status --short")?.displayText, "git status")
        XCTAssertEqual(ACPProtocol.CommandPrefix.extract(from: "swift test --filter NativeAgents")?.displayText, "swift test")
        XCTAssertEqual(ACPProtocol.CommandPrefix.extract(from: "cargo clippy --all-targets")?.displayText, "cargo clippy")
        XCTAssertEqual(ACPProtocol.CommandPrefix.extract(from: "pnpm run typecheck")?.displayText, "pnpm run typecheck")
        XCTAssertEqual(ACPProtocol.CommandPrefix.extract(from: "mise run terminal:prepare")?.displayText, "mise run terminal:prepare")
        XCTAssertEqual(ACPProtocol.CommandPrefix.extract(from: "/opt/homebrew/bin/rg foo src/")?.displayText, "/opt/homebrew/bin/rg")

        // Compound/chained/redirected/substituted commands fail closed
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "rg foo src/ && rm -rf /"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "rg foo src/ | sh"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "rg foo src/; id"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "rg foo src/ > out.txt"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: #"rg "$(whoami)" src/"#))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "rg `id` src/"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "rg foo\nrm -rf /"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "rg \"unterminated"))

        // Wrappers, env assignments, destructive utilities, flag-before-subcommand, and unsafe find flags fail closed
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "bash -c 'rg foo'"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "sudo rg foo"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "env rg foo"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "PATH=/tmp/evil rg foo"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "rm -rf build"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "git -c core.sshCommand=evil status"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "npm run"))
        XCTAssertNil(ACPProtocol.CommandPrefix.extract(from: "find . -exec rm {} +"))
    }

    func testACPAdapterInjectsSessionPrefixOptionAndAutoApprovesMatchingCommands() async throws {
        let transport = InMemoryLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }

        let wireResponses = LockedBox<[Int: String]>([:])
        let req1Answered = expectation(description: "first rg answered with real allow option")
        let req2AutoAnswered = expectation(description: "queued second rg auto-resolved with real allow option")
        let req3AutoAnswered = expectation(description: "subsequent rg auto-approved with real allow option")
        let req4CompoundPrompted = expectation(description: "compound rg command still prompts")
        let req5OtherPrefixPrompted = expectation(description: "git status still prompts with git status prefix")
        let req6ServerAllowAlwaysPreserved = expectation(description: "server allow_always does not duplicate synthetic option")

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
                        "result": ["sessionId": "sess-prefix"],
                    ])
                default:
                    break
                }
            } else if let responseID = obj["id"] as? Int,
                      let outcome = (obj["result"] as? [String: Any])?["outcome"] as? [String: Any],
                      let optionID = outcome["optionId"] as? String
            {
                wireResponses.withLock { $0[responseID] = optionID }
                switch responseID {
                case 101: req1Answered.fulfill()
                case 102: req2AutoAnswered.fulfill()
                case 103: req3AutoAnswered.fulfill()
                default: break
                }
            }
        }

        let captured = LockedBox<(requested: [AgentApprovalRequest], autoApproved: [AgentApprovalRequest], resolved: [(String, AgentApprovalDecision)])>(([], [], []))
        let firstTwoRequested = expectation(description: "first two rg requests queued")

        let collector = Task {
            var rgPromptCount = 0
            for await event in adapter.events {
                switch event {
                case let .approvalRequested(req):
                    captured.withLock { $0.requested.append(req) }
                    if req.toolCallID == "tc-rg-1" || req.toolCallID == "tc-rg-2" {
                        rgPromptCount += 1
                        if rgPromptCount == 2 {
                            firstTwoRequested.fulfill()
                        }
                    } else if req.toolCallID == "tc-rg-compound" {
                        req4CompoundPrompted.fulfill()
                        try? await adapter.respondToApproval(requestID: req.id, decision: .selected(optionID: "deny"))
                    } else if req.toolCallID == "tc-git-status" {
                        req5OtherPrefixPrompted.fulfill()
                        try? await adapter.respondToApproval(requestID: req.id, decision: .selected(optionID: "deny"))
                    } else if req.toolCallID == "tc-server-always" {
                        req6ServerAllowAlwaysPreserved.fulfill()
                        try? await adapter.respondToApproval(requestID: req.id, decision: .selected(optionID: "deny"))
                    }
                case let .approvalAutoApproved(req, _):
                    captured.withLock { $0.autoApproved.append(req) }
                case let .approvalResolved(reqID, decision, _):
                    captured.withLock { $0.resolved.append((reqID, decision)) }
                default:
                    break
                }
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp", permissionMode: .ask))

        // Push two concurrent `rg` permission requests with only Allow / Deny from the server
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": 101,
            "method": "session/request_permission",
            "params": [
                "sessionId": "sess-prefix",
                "toolCall": [
                    "toolCallId": "tc-rg-1",
                    "title": #"rg -n "handle_data_event|next_app\." tests.rs"#,
                    "kind": "execute",
                    "rawInput": ["CommandLine": #"rg -n "handle_data_event|next_app\." tests.rs"#],
                ],
                "options": [
                    ["optionId": "allow", "name": "Allow", "kind": "allow_once"],
                    ["optionId": "deny", "name": "Deny", "kind": "reject_once"],
                ],
            ],
        ])
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": 102,
            "method": "session/request_permission",
            "params": [
                "sessionId": "sess-prefix",
                "toolCall": [
                    "toolCallId": "tc-rg-2",
                    "title": "rg foo src/",
                    "kind": "execute",
                    "rawInput": ["CommandLine": "rg foo src/"],
                ],
                "options": [
                    ["optionId": "allow-2", "name": "Allow", "kind": "allow_once"],
                    ["optionId": "deny-2", "name": "Deny", "kind": "reject_once"],
                ],
            ],
        ])
        await fulfillment(of: [firstTwoRequested], timeout: 3.0)

        let firstRequest = try XCTUnwrap(captured.withLock { $0.requested.first(where: { $0.toolCallID == "tc-rg-1" }) })
        XCTAssertEqual(firstRequest.options.map(\.label), ["Allow", "Allow 'rg' for this session", "Deny"])
        XCTAssertEqual(firstRequest.options[1].kind, .allowAlways)

        // Selecting the synthetic session option sends real "allow" over the wire and resolves queued rg #2 too
        try await adapter.respondToApproval(
            requestID: firstRequest.id,
            decision: .selected(optionID: firstRequest.options[1].id)
        )
        await fulfillment(of: [req1Answered, req2AutoAnswered], timeout: 3.0)

        // Subsequent matching `rg` command auto-approves immediately without prompting
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": 103,
            "method": "session/request_permission",
            "params": [
                "sessionId": "sess-prefix",
                "toolCall": [
                    "toolCallId": "tc-rg-3",
                    "title": "rg --files src/",
                    "kind": "execute",
                    "rawInput": ["command": "rg --files src/"],
                ],
                "options": [
                    ["optionId": "allow-3", "name": "Allow", "kind": "allow_once"],
                    ["optionId": "deny-3", "name": "Deny", "kind": "reject_once"],
                ],
            ],
        ])
        await fulfillment(of: [req3AutoAnswered], timeout: 3.0)

        // Compound command starting with `rg` must NOT auto-approve and must NOT get a synthetic session option
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": 104,
            "method": "session/request_permission",
            "params": [
                "sessionId": "sess-prefix",
                "toolCall": [
                    "toolCallId": "tc-rg-compound",
                    "title": "rg foo src/ && rm -rf /",
                    "kind": "execute",
                    "rawInput": ["command": "rg foo src/ && rm -rf /"],
                ],
                "options": [
                    ["optionId": "allow", "name": "Allow", "kind": "allow_once"],
                    ["optionId": "deny", "name": "Deny", "kind": "reject_once"],
                ],
            ],
        ])
        // Different command prefix still prompts with its own subcommand-scoped synthetic option
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": 105,
            "method": "session/request_permission",
            "params": [
                "sessionId": "sess-prefix",
                "toolCall": [
                    "toolCallId": "tc-git-status",
                    "title": "git status --short",
                    "kind": "execute",
                    "rawInput": ["command": "git status --short"],
                ],
                "options": [
                    ["optionId": "allow", "name": "Allow", "kind": "allow_once"],
                    ["optionId": "deny", "name": "Deny", "kind": "reject_once"],
                ],
            ],
        ])
        // When server already supplies `allow_always`, Santty preserves server options without duplicating
        try transport.pushIncoming([
            "jsonrpc": "2.0",
            "id": 106,
            "method": "session/request_permission",
            "params": [
                "sessionId": "sess-prefix",
                "toolCall": [
                    "toolCallId": "tc-server-always",
                    "title": "ls -la",
                    "kind": "execute",
                    "rawInput": ["command": "ls -la"],
                ],
                "options": [
                    ["optionId": "allow", "name": "Allow once", "kind": "allow_once"],
                    ["optionId": "always", "name": "Always allow ls", "kind": "allow_always"],
                    ["optionId": "deny", "name": "Deny", "kind": "reject_once"],
                ],
            ],
        ])
        await fulfillment(of: [req4CompoundPrompted, req5OtherPrefixPrompted, req6ServerAllowAlwaysPreserved], timeout: 3.0)

        await adapter.stop()
        _ = await collector.value

        let wires = wireResponses.withLock { $0 }
        XCTAssertEqual(wires[101], "allow")
        XCTAssertEqual(wires[102], "allow-2")
        XCTAssertEqual(wires[103], "allow-3")

        let results = captured.withLock { $0 }
        XCTAssertFalse(results.requested.contains(where: { $0.toolCallID == "tc-rg-3" }))
        XCTAssertTrue(results.autoApproved.contains(where: { $0.toolCallID == "tc-rg-3" }))

        let compoundReq = try XCTUnwrap(results.requested.first(where: { $0.toolCallID == "tc-rg-compound" }))
        XCTAssertEqual(compoundReq.options.map(\.label), ["Allow", "Deny"])

        let gitReq = try XCTUnwrap(results.requested.first(where: { $0.toolCallID == "tc-git-status" }))
        XCTAssertEqual(gitReq.options.map(\.label), ["Allow", "Allow 'git status' for this session", "Deny"])

        let serverAlwaysReq = try XCTUnwrap(results.requested.first(where: { $0.toolCallID == "tc-server-always" }))
        XCTAssertEqual(serverAlwaysReq.options.map(\.label), ["Allow once", "Always allow ls", "Deny"])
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
