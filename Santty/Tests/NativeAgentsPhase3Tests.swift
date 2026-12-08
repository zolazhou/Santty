import Foundation
import XCTest
@testable import Santty

private final class Phase3MockLineTransport: AgentLineTransport, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var sentLines: [Data] = []
    private var closed = false
    private var onSend: (@Sendable (Data) -> Void)?

    init() {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incomingLines = stream
        self.continuation = continuation
    }

    func setOnSend(_ handler: @escaping @Sendable (Data) -> Void) {
        lock.withLock { onSend = handler }
    }

    func pushIncoming(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        continuation.yield(data)
    }

    func recordedSentJSON() -> [[String: Any]] {
        let copy = lock.withLock { sentLines }
        return copy.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func sendLine(_ line: Data) async throws {
        let handler = try lock.withLock { () -> (@Sendable (Data) -> Void)? in
            if closed { throw AgentTransportError("Closed", kind: .closed) }
            sentLines.append(line)
            return onSend
        }
        handler?(line)
    }

    func recentStderr() async -> String { "" }

    func close() async {
        lock.withLock { closed = true }
        continuation.finish()
    }
}

final class NativeAgentsPhase3Tests: XCTestCase {

    // MARK: - CodexAppServerAdapter

    @MainActor
    func testCodexAppServerFullTurnStreamingApprovalAndThreadState() async throws {
        let transport = Phase3MockLineTransport()
        let adapter = CodexAppServerAdapter { _ in transport }
        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp/repo", permissionMode: .ask)

        let approvalArrived = expectation(description: "codex approval arrived")
        let turnCompleted = expectation(description: "codex turn completed")

        let collector = Task { @MainActor in
            for await event in adapter.events {
                state.apply(event)
                if case .approvalRequested = event { approvalArrived.fulfill() }
                if case .turnCompleted = event { turnCompleted.fulfill() }
            }
        }
        defer { collector.cancel() }

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            if let method = obj["method"] as? String, let id = obj["id"] as? Int {
                switch method {
                case "initialize":
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": ["userAgent": "codex-cli/0.172.0"],
                    ])
                case "model/list":
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": [
                            "data": [
                                ["id": "gpt-5.4", "displayName": "GPT-5.4", "isDefault": true],
                                ["id": "o3", "displayName": "o3", "isDefault": false],
                            ],
                        ],
                    ])
                case "thread/start":
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": ["thread": ["id": "thr_abc"]],
                    ])
                case "turn/start":
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": ["turn": ["id": "srv_turn_1"]],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "item/reasoning/summaryTextDelta",
                        "params": ["threadId": "thr_abc", "turnId": "srv_turn_1", "itemId": "rsn_1", "delta": "Inspecting tests..."],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "item/started",
                        "params": [
                            "threadId": "thr_abc",
                            "turnId": "srv_turn_1",
                            "startedAtMs": 1,
                            "item": [
                                "id": "cmd_1",
                                "type": "commandExecution",
                                "command": "swift test",
                                "cwd": "/tmp/repo",
                                "status": "inProgress",
                            ],
                        ],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": 500,
                        "method": "item/commandExecution/requestApproval",
                        "params": [
                            "threadId": "thr_abc",
                            "turnId": "srv_turn_1",
                            "itemId": "cmd_1",
                            "startedAtMs": 2,
                            "command": "swift test",
                        ],
                    ])
                default:
                    break
                }
            } else if let responseID = obj["id"] as? Int, responseID == 500 {
                let decision = (obj["result"] as? [String: Any])?["decision"] as? String
                if decision == "accept" {
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "item/commandExecution/outputDelta",
                        "params": ["threadId": "thr_abc", "turnId": "srv_turn_1", "itemId": "cmd_1", "delta": "422 tests passed\n"],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "item/completed",
                        "params": [
                            "threadId": "thr_abc",
                            "turnId": "srv_turn_1",
                            "completedAtMs": 3,
                            "item": [
                                "id": "cmd_1",
                                "type": "commandExecution",
                                "command": "swift test",
                                "status": "completed",
                            ],
                        ],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": "thr_abc", "turnId": "srv_turn_1", "itemId": "msg_1", "delta": "All green!"],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "thread/tokenUsage/updated",
                        "params": [
                            "tokenUsage": [
                                "last": ["inputTokens": 120, "outputTokens": 45],
                            ],
                        ],
                    ])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "method": "turn/completed",
                        "params": [
                            "threadId": "thr_abc",
                            "turn": ["id": "srv_turn_1", "status": "completed"],
                        ],
                    ])
                }
            }
        }

        let started = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        XCTAssertEqual(started.sessionID, "thr_abc")
        XCTAssertEqual(started.selectedModelID, "gpt-5.4")
        XCTAssertEqual(started.models.map(\.id), ["gpt-5.4", "o3"])

        state.beginUserTurn(turnID: "client-turn-1", text: "Run tests")
        let promptTask = Task {
            try await adapter.sendPrompt(.init(turnID: "client-turn-1", text: "Run tests"))
        }

        await fulfillment(of: [approvalArrived], timeout: 3.0)
        let approval = try XCTUnwrap(state.pendingApprovals.first)
        XCTAssertEqual(approval.detail, "swift test")

        try await adapter.respondToApproval(requestID: approval.id, decision: .selected(optionID: "accept"))
        try await promptTask.value
        await fulfillment(of: [turnCompleted], timeout: 3.0)

        let turn = try XCTUnwrap(state.turns.first)
        XCTAssertEqual(turn.status, .completed(.endTurn))
        XCTAssertEqual(turn.usage?.inputTokens, 120)
        XCTAssertEqual(turn.usage?.outputTokens, 45)
        XCTAssertTrue(turn.items.contains {
            if case let .assistantText(_, text, false) = $0 { return text == "All green!" }
            return false
        })
        XCTAssertTrue(turn.items.contains {
            if case let .toolCall(call) = $0 {
                return call.id == "cmd_1" && call.status == .completed && call.outputText == "422 tests passed\n"
            }
            return false
        })

        await adapter.stop()
    }

    func testRealCodexAppServerInitializeAndModelList() async throws {
        let resolved: (url: URL, environment: [String: String])
        do {
            resolved = try LoginShellEnvironment.resolveExecutable(named: "codex", allowShellProbe: false)
        } catch {
            throw XCTSkip("codex CLI is not installed on this machine")
        }

        let transport = try StdioLineTransport(
            configuration: .init(
                executableURL: resolved.url,
                arguments: ["app-server", "--stdio"],
                workingDirectoryURL: URL(fileURLWithPath: "/tmp"),
                environment: resolved.environment
            )
        )
        let client = JSONRPCClient(transport: transport)
        defer { Task { await client.close() } }

        let initReply = try await client.call(
            method: "initialize",
            params: CodexAppServerProtocol.initializeParams(),
            timeout: .seconds(15)
        )
        XCTAssertNotNil(initReply.objectValue)
        try await client.notify(method: "initialized", params: .object([:]))

        let modelsRaw = try await client.call(method: "model/list", params: .object([:]), timeout: .seconds(15))
        let parsed = CodexAppServerProtocol.parseModels(modelsRaw)
        XCTAssertFalse(parsed.models.isEmpty, "Real codex app-server should report available models")
        await client.close()
    }

    // MARK: - PiRPCAdapter

    @MainActor
    func testPiRPCAdapterStreamingToolsConfirmAndModelSwitch() async throws {
        let transport = Phase3MockLineTransport()
        let adapter = PiRPCAdapter { _ in transport }
        let state = AgentThreadState(providerID: .pi, workingDirectory: "/tmp/pi-repo")

        let approvalArrived = expectation(description: "pi extension confirm arrived")
        let turnFinished = expectation(description: "pi turn finished")

        let collector = Task { @MainActor in
            for await event in adapter.events {
                state.apply(event)
                if case .approvalRequested = event { approvalArrived.fulfill() }
                if case .turnCompleted = event { turnFinished.fulfill() }
            }
        }
        defer { collector.cancel() }

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String
            else { return }
            let id = obj["id"] as? String ?? ""

            switch type {
            case "get_state":
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": id,
                    "command": "get_state",
                    "success": true,
                    "data": [
                        "sessionId": "pi-sess-1",
                        "sessionFile": "/tmp/pi-sess-1.jsonl",
                        "model": ["provider": "anthropic", "id": "claude-sonnet-4-5"],
                    ],
                ])
            case "get_available_models":
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": id,
                    "command": "get_available_models",
                    "success": true,
                    "data": [
                        "models": [
                            ["provider": "anthropic", "id": "claude-sonnet-4-5", "name": "Claude Sonnet 4.5"],
                            ["provider": "openai", "id": "gpt-5", "name": "GPT-5"],
                        ],
                    ],
                ])
            case "set_model":
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": id,
                    "command": "set_model",
                    "success": true,
                    "data": [:],
                ])
            case "set_thinking_level":
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": id,
                    "command": "set_thinking_level",
                    "success": true,
                    "data": [:],
                ])
            case "prompt":
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": id,
                    "command": "prompt",
                    "success": true,
                    "data": [:],
                ])
                try? transport?.pushIncoming([
                    "type": "message_update",
                    "assistantMessageEvent": ["type": "thinking_delta", "delta": "Reading file..."],
                ])
                try? transport?.pushIncoming([
                    "type": "tool_execution_start",
                    "toolCallId": "pi-tc-1",
                    "toolName": "read",
                    "args": ["path": "README.md"],
                ])
                try? transport?.pushIncoming([
                    "type": "extension_ui_request",
                    "id": "ui-req-1",
                    "method": "confirm",
                    "title": "Allow bash?",
                    "message": "rm -rf build",
                ])
            case "extension_ui_response":
                if (obj["id"] as? String) == "ui-req-1", (obj["confirmed"] as? Bool) == true {
                    try? transport?.pushIncoming([
                        "type": "tool_execution_end",
                        "toolCallId": "pi-tc-1",
                        "toolName": "read",
                        "isError": false,
                        "result": ["content": [["type": "text", "text": "# README"]]],
                    ])
                    try? transport?.pushIncoming([
                        "type": "message_update",
                        "assistantMessageEvent": ["type": "text_delta", "delta": "Read complete."],
                    ])
                    try? transport?.pushIncoming([
                        "type": "agent_end",
                        "messages": [
                            ["role": "assistant", "usage": ["input": 50, "output": 12, "cost": ["total": 0.002]]],
                        ],
                    ])
                }
            default:
                break
            }
        }

        let start = try await adapter.startSession(.init(workingDirectory: "/tmp/pi-repo"))
        XCTAssertEqual(start.sessionID, "/tmp/pi-sess-1.jsonl")
        XCTAssertEqual(start.selectedModelID, "anthropic/claude-sonnet-4-5")
        XCTAssertEqual(start.models.count, 2)

        try await adapter.setModel("openai/gpt-5", reasoningEffort: "high")
        let setModelCmd = transport.recordedSentJSON().first { ($0["type"] as? String) == "set_model" }
        XCTAssertEqual(setModelCmd?["provider"] as? String, "openai")
        XCTAssertEqual(setModelCmd?["modelId"] as? String, "gpt-5")
        let setThinkingCmd = transport.recordedSentJSON().first { ($0["type"] as? String) == "set_thinking_level" }
        XCTAssertEqual(setThinkingCmd?["level"] as? String, "high")

        state.beginUserTurn(turnID: "pi-turn-1", text: "Read README")
        let promptTask = Task {
            try await adapter.sendPrompt(.init(turnID: "pi-turn-1", text: "Read README"))
        }

        await fulfillment(of: [approvalArrived], timeout: 3.0)
        let approval = try XCTUnwrap(state.pendingApprovals.first)
        try await adapter.respondToApproval(requestID: approval.id, decision: .selected(optionID: "confirm"))

        try await promptTask.value
        await fulfillment(of: [turnFinished], timeout: 3.0)

        let turn = try XCTUnwrap(state.turns.first)
        XCTAssertEqual(turn.status, .completed(.endTurn))
        XCTAssertEqual(turn.usage?.inputTokens, 50)
        XCTAssertEqual(turn.usage?.outputTokens, 12)
        XCTAssertTrue(turn.items.contains {
            if case let .assistantText(_, text, false) = $0 { return text == "Read complete." }
            return false
        })

        await adapter.stop()
    }

    // MARK: - Factory & Notifications

    @MainActor
    func testDefaultAdapterFactorySupportsAllThreePrimaryAgentsAndNotifierRoundTrip() throws {
        XCTAssertNotNil(AgentSessionPaneController.defaultAdapterFactory(for: .antigravity))
        XCTAssertNotNil(AgentSessionPaneController.defaultAdapterFactory(for: .codex))
        XCTAssertNotNil(AgentSessionPaneController.defaultAdapterFactory(for: .pi))

        let paneID = UUID()
        let message = AgentMessage(
            id: UUID().uuidString,
            agent: .codex,
            title: "Codex needs attention",
            body: "Approval required: Run swift test",
            context: AgentTerminalContext(paneName: "Codex · Santty", location: "Default › Tab 1"),
            timestamp: Date(),
            isUnread: true,
            target: .nativePane(paneID),
            recordID: AgentSessionStore.nativeKey(paneID),
            revision: 1,
            state: .waitingForUser
        )
        let request = try XCTUnwrap(AgentNotifier.shared.request(for: message))
        XCTAssertEqual(request.identifier, "native.agent." + message.id)
        XCTAssertEqual(AgentNotifier.nativeAgentPaneID(from: request.content.userInfo), paneID)
        XCTAssertEqual(AgentNotifier.sessionTarget(from: request.content.userInfo), .nativePane(paneID))
        XCTAssertNil(AgentNotifier.target(from: request.content.userInfo), "Native pane notifications must not collide with Herdr bindings")
    }

    func testCodexPermissionModePolicySyncAndAutoEscalation() async throws {
        let askPolicy = CodexAppServerProtocol.policyConfig(for: .ask)
        XCTAssertEqual(askPolicy.approvalPolicy, .string("untrusted"))
        XCTAssertEqual(askPolicy.approvalsReviewer, "user")
        XCTAssertEqual(askPolicy.threadSandbox, "read-only")
        XCTAssertEqual(askPolicy.turnSandboxPolicy, .object(["type": .string("readOnly")]))

        let autoEditPolicy = CodexAppServerProtocol.policyConfig(for: .autoEdit)
        XCTAssertEqual(autoEditPolicy.approvalPolicy, .string("on-request"))
        XCTAssertEqual(autoEditPolicy.approvalsReviewer, "user")
        XCTAssertEqual(autoEditPolicy.threadSandbox, "workspace-write")
        XCTAssertEqual(autoEditPolicy.turnSandboxPolicy, .object(["type": .string("workspaceWrite")]))

        let autoPolicy = CodexAppServerProtocol.policyConfig(for: .auto)
        XCTAssertEqual(autoPolicy.approvalPolicy, .string("on-request"))
        XCTAssertEqual(autoPolicy.approvalsReviewer, "auto_review")
        XCTAssertEqual(autoPolicy.threadSandbox, "workspace-write")
        XCTAssertEqual(autoPolicy.turnSandboxPolicy, .object(["type": .string("workspaceWrite")]))

        let fullPolicy = CodexAppServerProtocol.policyConfig(for: .fullAccess)
        XCTAssertEqual(fullPolicy.approvalPolicy["granular"]?["mcp_elicitations"]?.boolValue, true)
        XCTAssertEqual(fullPolicy.approvalPolicy["granular"]?["sandbox_approval"]?.boolValue, false)
        XCTAssertEqual(fullPolicy.approvalsReviewer, "user")
        XCTAssertEqual(fullPolicy.threadSandbox, "danger-full-access")
        XCTAssertEqual(fullPolicy.turnSandboxPolicy, .object(["type": .string("dangerFullAccess")]))

        let transport = Phase3MockLineTransport()
        let adapter = CodexAppServerAdapter { _ in transport }
        let autoEscalated = expectation(description: "codex auto mode prompts on escalated approval")
        let turnFinished = expectation(description: "turn finished")

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if let method = obj["method"] as? String, let id = obj["id"] as? Int {
                switch method {
                case "initialize":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["userAgent": "codex-cli/0.174.0"]])
                case "model/list":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["data": []]])
                case "thread/start":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["thread": ["id": "thr_pol"]]])
                case "skills/list":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["data": []]])
                case "turn/start":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["turn": ["id": "srv_turn_pol"]]])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": 600,
                        "method": "item/commandExecution/requestApproval",
                        "params": ["threadId": "thr_pol", "turnId": "srv_turn_pol", "itemId": "cmd_pol", "command": "rm -rf /tmp/x"],
                    ])
                default:
                    break
                }
            } else if let responseID = obj["id"] as? Int, responseID == 600 {
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "method": "turn/completed",
                    "params": ["turn": ["id": "srv_turn_pol", "status": "completed"]],
                ])
            }
        }

        let collector = Task {
            for await event in adapter.events {
                if case let .approvalRequested(req) = event, req.toolCallID == "cmd_pol" {
                    autoEscalated.fulfill()
                    try? await adapter.respondToApproval(requestID: req.id, decision: .selected(optionID: "accept"))
                }
                if case .turnCompleted = event {
                    turnFinished.fulfill()
                }
            }
        }

        let start = try await adapter.startSession(.init(workingDirectory: "/tmp/repo", permissionMode: .ask))
        XCTAssertEqual(start.capabilities.supportedPermissionModes, [.ask, .autoEdit, .auto, .fullAccess])

        try await adapter.setPermissionMode(.auto)
        try await adapter.sendPrompt(.init(turnID: "t-auto", text: "Check policy"))
        await fulfillment(of: [autoEscalated, turnFinished], timeout: 3.0)

        let sent = transport.recordedSentJSON()
        let turnStartParams = sent.first(where: { ($0["method"] as? String) == "turn/start" })?["params"] as? [String: Any]
        XCTAssertEqual(turnStartParams?["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual(turnStartParams?["approvalsReviewer"] as? String, "auto_review")
        let sandboxPolicy = turnStartParams?["sandboxPolicy"] as? [String: Any]
        XCTAssertEqual(sandboxPolicy?["type"] as? String, "workspaceWrite")

        await adapter.stop()
        _ = await collector.value
    }
}
