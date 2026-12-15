import AppKit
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

    // MARK: - Subscription usage

    @MainActor
    func testSingleSubscriptionWindowFitsWithoutScrolling() throws {
        let usage = try XCTUnwrap(AgentSubscriptionUsage.codex(.object([
            "rateLimits": .object(["planType": .string("pro"), "primary": .object([
                "usedPercent": .int(5), "windowDurationMins": .int(10080), "resetsAt": .int(1893456000)
            ])])
        ])))
        let view = AgentSubscriptionUsageView(frame: .zero)
        view.update(usage, typography: .init(baseFontSize: 20))
        let panel = AgentFloatingPanel(contentView: AgentFloatingPanelContainerView(contentView: view),
                                       initialSize: view.preferredSize)
        panel.setContentSize(view.preferredSize)
        panel.layoutIfNeeded()
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let rows = try XCTUnwrap(scroll.documentView)
        XCTAssertFalse(scroll.automaticallyAdjustsContentInsets)
        XCTAssertEqual(scroll.documentVisibleRect, rows.bounds)
        let labels = rows.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("Remaining quota · Pro"))
        XCTAssertTrue(labels.contains("95%"))
        let bars = rows.subviews.compactMap { $0 as? NSBox }
        let track = try XCTUnwrap(bars.first)
        let fill = try XCTUnwrap(bars.last)
        XCTAssertEqual(fill.frame.width, track.frame.width * 0.95, accuracy: 0.5)
        XCTAssertEqual(fill.fillColor, AgentContextUsageFormatter.ringColor(for: 0.05))
    }

    func testCodexQuotaMergesSparseUpdatesAndKeepsModelBucketsSeparate() throws {
        let initial = try XCTUnwrap(AgentSubscriptionUsage.codex(.object([
            "rateLimits": .object(["primary": .object(["usedPercent": .int(88)])]),
            "rateLimitsByLimitId": .object([
                "codex": .object([
                    "planType": .string("pro"),
                    "primary": .object(["usedPercent": .int(20), "windowDurationMins": .int(300)]),
                    "secondary": .object(["usedPercent": .int(80), "windowDurationMins": .int(10080)]),
                ]),
                "special": .object([
                    "normalModelSlug": .string("fast-model"),
                    "primary": .object(["usedPercent": .int(12), "windowDurationMins": .int(10080)]),
                ]),
            ]),
        ])))
        let update = try XCTUnwrap(AgentSubscriptionUsage.codex(.object([
            "rateLimits": .object([
                "limitId": .string("codex"), "planType": .null,
                "primary": .object(["usedPercent": .int(35)]), "secondary": .null,
            ]),
        ]), updating: initial))
        XCTAssertEqual(update.windows.count, 3)
        XCTAssertEqual(update.plan, "pro")
        XCTAssertEqual(update.primary(for: "gpt-5")?.usedPercent, 35)
        XCTAssertEqual(update.primary(for: "gpt-5")?.label, "5 hours")
        XCTAssertEqual(update.primary(for: "fast-model")?.label, "Weekly")
        XCTAssertTrue(update.windows.contains { $0.usedPercent == 80 })
        let event = AgentSessionEvent.subscriptionUsageUpdated(update)
        XCTAssertEqual(try JSONDecoder().decode(AgentSessionEvent.self, from: JSONEncoder().encode(event)), event)
    }

    func testACPQuotaReadsAfterSessionAndEmptyPushClearsSnapshot() async throws {
        let transport = Phase3MockLineTransport()
        let adapter = ACPAdapter(providerID: .init(rawValue: "test-acp")) { _ in transport }
        let read = expectation(description: "quota read")
        let cleared = expectation(description: "quota cleared")
        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? Int else { return }
            let result: [String: Any]
            switch obj["method"] as? String {
            case "initialize": result = ["protocolVersion": 1, "agentCapabilities": ["quota": [String: Any]()]]
            case "session/new": result = ["sessionId": "acp"]
            case "quota/status":
                result = ["pools": [["poolId": "plan", "meters": [
                    ["meterId": "weekly", "window": "P7D", "used": 3, "limit": 4],
                    ["meterId": "session", "window": "PT5H", "usedPercent": 22.5, "resetsAt": "2099-01-01T00:00:00.123Z"],
                ]]]]
            default: result = [:]
            }
            try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": result])
        }
        let collector = Task {
            for await event in adapter.events {
                guard case let .subscriptionUsageUpdated(usage) = event else { continue }
                if let usage {
                    XCTAssertEqual(usage.windows.first?.usedPercent, 75)
                    XCTAssertEqual(usage.primary(for: nil)?.usedPercent, 22.5)
                    XCTAssertNotNil(usage.primary(for: nil)?.resetsAt)
                    read.fulfill()
                } else {
                    cleared.fulfill()
                }
            }
        }
        _ = try await adapter.startSession(.init(workingDirectory: "/tmp"))
        await fulfillment(of: [read], timeout: 3)
        try transport.pushIncoming(["jsonrpc": "2.0", "method": "quota/status_update", "params": ["pools": []]])
        await fulfillment(of: [cleared], timeout: 3)
        await adapter.stop()
        await collector.value
    }

    @MainActor
    func testSubscriptionPillTracksAntigravityModelAndAvailableSpace() throws {
        let json = """
        {"command":{"data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.99,"reset_time":"1970-01-01T00:00:00Z"},
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.32,"reset_time":"2099-05-10T12:00:00Z"}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-5h","window":"5h","remaining_fraction":0.125},
            {"id":"3p-weekly","window":"weekly","remaining_fraction":-0.1}]}
        ]}}}
        """
        let usage = try XCTUnwrap(AgentSubscriptionUsage.antigravity(JSONDecoder().decode(AgentJSONValue.self, from: Data(json.utf8))))
        XCTAssertEqual(usage.windows.count, 3)
        XCTAssertNil(usage.windows.first?.resetsAt)
        XCTAssertEqual(usage.primary(for: "gemini-pro", providerID: .antigravity)?.usedPercent, 68)
        XCTAssertEqual(usage.primary(for: "gpt-5", providerID: .antigravity)?.usedPercent, 87.5)
        XCTAssertNil(usage.primary(for: "unknown", providerID: .antigravity))
        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/tmp")
        state.apply(.modelChanged(modelID: "gemini-pro", reasoningEffort: nil))
        state.apply(.contextUsageUpdated(.init(usedTokens: 100, contextWindow: 200)))
        state.apply(.subscriptionUsageUpdated(usage))
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 720, height: 120))
        let anchor = composer.subscriptionUsageAnchorView
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()
        XCTAssertFalse(anchor.isHidden)
        XCTAssertTrue(anchor.toolTip?.contains("Weekly · 32% remaining") == true)
        XCTAssertEqual(anchor.accessibilityLabel(), anchor.toolTip)
        XCTAssertGreaterThanOrEqual(anchor.frame.minX, composer.contextUsageFrame.maxX)
        let full = anchor.frame.width
        XCTAssertGreaterThan(full, anchor.frame.height)
        let panel = AgentSubscriptionUsageView(frame: .zero)
        panel.update(usage, typography: .default)
        XCTAssertGreaterThan(panel.preferredSize.height, 150)
        state.apply(.modelChanged(modelID: "claude-opus", reasoningEffort: nil))
        composer.update(state: state)
        XCTAssertTrue(anchor.toolTip?.contains("5 hours · 13% remaining") == true)
        var sawCompact = false
        for width in stride(from: 420, through: 140, by: -10) {
            composer.setFrameSize(NSSize(width: width, height: 120))
            composer.layoutSubtreeIfNeeded()
            if !anchor.isHidden && anchor.frame.width < full {
                sawCompact = true
                XCTAssertGreaterThanOrEqual(anchor.frame.minX, composer.contextUsageFrame.maxX)
            }
        }
        XCTAssertTrue(sawCompact)
        XCTAssertTrue(anchor.isHidden)
        state.prepareProviderSwitch(to: .pi)
        XCTAssertNil(state.subscriptionUsage)
    }

    // MARK: - Context Usage Reporting (ACP, Codex, Pi, State & Composer UI)

    func testACPUsageUpdateParsingAndReplaySuppressionPreservation() async throws {
        // Direct parser check including cost object
        let parsed = ACPProtocol.parseSessionUpdate(
            .object([
                "sessionId": .string("sess_1"),
                "update": .object([
                    "sessionUpdate": .string("usage_update"),
                    "used": .int(53_000),
                    "size": .int(200_000),
                    "cost": .object([
                        "amount": .double(0.12),
                        "currency": .string("USD"),
                    ]),
                ]),
            ]),
            activeTurnID: nil
        )
        XCTAssertEqual(
            parsed,
            .contextUsageUpdated(AgentContextUsage(usedTokens: 53_000, contextWindow: 200_000, costUSD: 0.12))
        )

        // End-to-end ACPAdapter: usage_update emitted during session/load with suppressHistoryReplay=true
        // must pass through without emitting a spurious replay turnCompleted.
        let transport = Phase3MockLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }
        let usageReceived = expectation(description: "usage_update preserved during load")
        let collector = Task { () -> [AgentSessionEvent] in
            var captured: [AgentSessionEvent] = []
            for await event in adapter.events {
                captured.append(event)
                if case let .contextUsageUpdated(usage) = event,
                   usage.usedTokens == 42_000,
                   usage.contextWindow == 200_000
                {
                    usageReceived.fulfill()
                }
            }
            return captured
        }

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
                    "result": [
                        "protocolVersion": 1,
                        "agentCapabilities": ["loadSession": true],
                    ],
                ])
            case "session/load":
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess_resumed",
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": ["type": "text", "text": "Old replayed message"],
                        ],
                    ],
                ])
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "sess_resumed",
                        "update": [
                            "sessionUpdate": "usage_update",
                            "used": 42_000,
                            "size": 200_000,
                        ],
                    ],
                ])
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["sessionId": "sess_resumed"],
                ])
            default:
                break
            }
        }

        _ = try await adapter.startSession(.init(
            workingDirectory: "/tmp/repo",
            resumeSessionID: "sess_resumed",
            suppressHistoryReplay: true
        ))
        await fulfillment(of: [usageReceived], timeout: 3.0)
        await adapter.stop()
        let events = await collector.value

        XCTAssertFalse(events.contains {
            if case .textDelta = $0 { return true }
            return false
        }, "Historical text replay should still be suppressed")
        XCTAssertFalse(events.contains {
            if case .turnCompleted = $0 { return true }
            return false
        }, "usage_update must not trigger a synthetic replay turnCompleted")
    }

    func testCodexTokenUsageNotificationEmitsContextUsage() async throws {
        let parsed = CodexAppServerProtocol.parseContextUsage(.object([
            "threadId": .string("thr_1"),
            "turnId": .string("turn_1"),
            "tokenUsage": .object([
                "modelContextWindow": .int(475_000),
                "last": .object([
                    "inputTokens": .int(12_500),
                    "cachedInputTokens": .int(8_000),
                    "outputTokens": .int(570),
                    "reasoningOutputTokens": .int(120),
                    "totalTokens": .int(13_070),
                ]),
            ]),
        ]))
        XCTAssertEqual(parsed, AgentContextUsage(usedTokens: 13_070, contextWindow: 475_000))

        let transport = Phase3MockLineTransport()
        let adapter = CodexAppServerAdapter { _ in transport }
        let contextUpdated = expectation(description: "codex emits contextUsageUpdated")
        let quotaRead = expectation(description: "initial subscription snapshot")
        let quotaUpdated = expectation(description: "subscription push")
        let quotaCleared = expectation(description: "account change clears subscription")
        let turnFinished = expectation(description: "codex turn finished")

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = obj["method"] as? String,
                  let id = obj["id"] as? Int
            else { return }
            switch method {
            case "initialize":
                try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["userAgent": "codex-cli/0.174.0"]])
            case "model/list":
                try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["data": []]])
            case "thread/start":
                try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["thread": ["id": "thr_ctx"]]])
            case "skills/list":
                try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["data": []]])
            case "account/rateLimits/read":
                try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": [
                    "rateLimits": ["primary": ["usedPercent": 20, "windowDurationMins": 300]],
                ]])
            case "turn/start":
                try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["turn": ["id": "srv_ctx"]]])
                try? transport?.pushIncoming(["jsonrpc": "2.0", "method": "account/rateLimits/updated",
                                              "params": ["rateLimits": ["primary": ["usedPercent": 40]]]])
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "method": "thread/tokenUsage/updated",
                    "params": [
                        "threadId": "thr_ctx",
                        "turnId": "srv_ctx",
                        "tokenUsage": [
                            "modelContextWindow": 475_000,
                            "last": [
                                "inputTokens": 95_000,
                                "cachedInputTokens": 40_000,
                                "outputTokens": 2_000,
                                "reasoningOutputTokens": 500,
                                "totalTokens": 97_000,
                            ],
                        ],
                    ],
                ])
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "method": "turn/completed",
                    "params": ["turn": ["id": "srv_ctx", "status": "completed"]],
                ])
            default:
                break
            }
        }

        let collector = Task {
            var receivedInitial = false
            for await event in adapter.events {
                if case let .subscriptionUsageUpdated(snapshot) = event {
                    if snapshot == nil { quotaCleared.fulfill() }
                    if !receivedInitial, snapshot?.windows.first?.usedPercent == 20 {
                        receivedInitial = true
                        quotaRead.fulfill()
                    }
                    if snapshot?.windows.first?.usedPercent == 40 { quotaUpdated.fulfill() }
                }
                if case let .contextUsageUpdated(usage) = event,
                   usage.usedTokens == 97_000,
                   usage.contextWindow == 475_000
                {
                    contextUpdated.fulfill()
                }
                if case .turnCompleted = event {
                    turnFinished.fulfill()
                }
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        await fulfillment(of: [quotaRead], timeout: 3)
        try await adapter.sendPrompt(.init(turnID: "t-ctx", text: "Hello"))
        await fulfillment(of: [contextUpdated, turnFinished, quotaUpdated], timeout: 3.0)
        try transport.pushIncoming(["jsonrpc": "2.0", "method": "account/updated", "params": [:]])
        await fulfillment(of: [quotaCleared], timeout: 3)
        await adapter.stop()
        _ = await collector.value
    }

    func testPiRPCAdapterFetchesSessionStatsContextUsage() async throws {
        // Direct parser check including null-tokens safety after compaction
        XCTAssertNil(PiRPCProtocol.parseSessionStatsContextUsage(.object([
            "contextUsage": .object([
                "tokens": .null,
                "contextWindow": .int(500_000),
                "percent": .null,
            ]),
        ])))
        XCTAssertEqual(
            PiRPCProtocol.parseSessionStatsContextUsage(.object([
                "cost": .double(0.08),
                "contextUsage": .object([
                    "tokens": .int(125_000),
                    "contextWindow": .int(500_000),
                    "percent": .double(25.0),
                ]),
            ])),
            AgentContextUsage(usedTokens: 125_000, contextWindow: 500_000, costUSD: 0.08)
        )

        let transport = Phase3MockLineTransport()
        let adapter = PiRPCAdapter { _ in transport }
        let initialContext = expectation(description: "pi initial context usage")
        let updatedContext = expectation(description: "pi post-turn context usage")
        let turnFinished = expectation(description: "pi turn finished")

        let statsCallCountLock = NSLock()
        nonisolated(unsafe) var statsCallCount = 0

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
                        "sessionId": "pi-ctx",
                        "model": ["provider": "openai-codex", "id": "gpt-6.2-sol", "contextWindow": 500_000],
                    ],
                ])
            case "get_available_models":
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": id,
                    "command": "get_available_models",
                    "success": true,
                    "data": ["models": []],
                ])
            case "get_commands":
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": id,
                    "command": "get_commands",
                    "success": true,
                    "data": ["commands": []],
                ])
            case "get_session_stats":
                let callNumber = statsCallCountLock.withLock { () -> Int in
                    statsCallCount += 1
                    return statsCallCount
                }
                let tokens = callNumber == 1 ? 0 : 85_000
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": id,
                    "command": "get_session_stats",
                    "success": true,
                    "data": [
                        "cost": callNumber == 1 ? 0.0 : 0.14,
                        "contextUsage": [
                            "tokens": tokens,
                            "contextWindow": 500_000,
                            "percent": Double(tokens) / 5000.0,
                        ],
                    ],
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
                    "type": "agent_end",
                    "messages": [],
                ])
            default:
                break
            }
        }

        let collector = Task {
            for await event in adapter.events {
                if case let .contextUsageUpdated(usage) = event {
                    if usage.usedTokens == 0, usage.contextWindow == 500_000 {
                        initialContext.fulfill()
                    } else if usage.usedTokens == 85_000, usage.contextWindow == 500_000 {
                        updatedContext.fulfill()
                    }
                }
                if case .turnCompleted = event {
                    turnFinished.fulfill()
                }
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        await fulfillment(of: [initialContext], timeout: 3.0)

        try await adapter.sendPrompt(.init(turnID: "t-pi-ctx", text: "Analyze"))
        await fulfillment(of: [turnFinished, updatedContext], timeout: 3.0)
        await adapter.stop()
        _ = await collector.value
    }

    @MainActor
    func testComposerDisplaysContextUsageRightOfModelSelector() {
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(0), "0")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(950), "950")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(1_250), "1.2k")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(53_000), "53k")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(200_000), "200k")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(1_000_000), "1M")

        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp/repo")
        state.apply(.sessionReady(
            sessionID: "thr-1",
            serverName: "Codex App Server",
            serverVersion: "0.174.0",
            capabilities: NativeAgentCapabilities(
                supportsModelSelection: true,
                supportsPermissionModes: true,
                supportedPermissionModes: NativeAgentPermissionMode.allCases
            ),
            models: [NativeAgentModelInfo(id: "gpt-5", displayName: "GPT-5")],
            selectedModelID: "gpt-5",
            selectedReasoningEffort: "high"
        ))

        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 720, height: 120))
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isContextUsageVisible, "Indicator stays hidden until backend reports context usage")

        state.apply(.contextUsageUpdated(AgentContextUsage(usedTokens: 53_000, contextWindow: 200_000, costUSD: 0.12)))
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()

        XCTAssertTrue(composer.isContextUsageVisible)
        XCTAssertEqual(composer.contextUsageSubviewCount, 1, "Context indicator should only render the circle chart without numeric text")
        XCTAssertEqual(
            composer.contextUsageFrame.width,
            composer.contextUsageFrame.height,
            accuracy: 0.5,
            "Context indicator button should be a square circle-chart button"
        )
        XCTAssertEqual(
            composer.contextUsageRingFrame.midX,
            composer.contextUsageFrame.width / 2,
            accuracy: 0.5,
            "Circle chart must be horizontally centered inside the button"
        )
        XCTAssertEqual(
            composer.contextUsageRingFrame.midY,
            composer.contextUsageFrame.height / 2,
            accuracy: 0.5,
            "Circle chart must be vertically centered inside the button"
        )
        XCTAssertEqual(
            composer.contextUsageToolTip,
            "Context: 53k / 200k (27%)\n53,000 / 200,000 tokens\nSession cost: $0.12"
        )
        XCTAssertGreaterThanOrEqual(
            composer.contextUsageFrame.minX,
            composer.modelPillFrame.maxX,
            "Context indicator must appear to the right of the model selector"
        )
        XCTAssertLessThanOrEqual(
            composer.contextUsageFrame.maxX,
            composer.permissionPillFrame.minX,
            "Context indicator must not overlap the permission selector"
        )

        var openedContextPopover = false
        composer.onOpenContextUsage = {
            openedContextPopover = true
        }
        composer.triggerContextUsagePress()
        XCTAssertTrue(openedContextPopover, "Clicking context usage circle button should open the details popover")

        let popoverContent = AgentContextUsageFormatter.popoverContent(
            for: AgentContextUsage(usedTokens: 53_000, contextWindow: 200_000, costUSD: 0.12)
        )
        XCTAssertEqual(popoverContent.title, "Context Window")
        XCTAssertEqual(popoverContent.percentText, "27%")
        XCTAssertEqual(popoverContent.summaryText, "53k / 200k tokens")
        XCTAssertEqual(
            popoverContent.rows,
            [
                .init(label: "Used", value: "53,000 tokens"),
                .init(label: "Limit", value: "200,000 tokens"),
                .init(label: "Remaining", value: "147,000 tokens"),
                .init(label: "Session cost", value: "$0.12"),
            ]
        )

        let noWindowContent = AgentContextUsageFormatter.popoverContent(
            for: AgentContextUsage(usedTokens: 12_345, contextWindow: 0)
        )
        XCTAssertEqual(noWindowContent.title, "Context Usage")
        XCTAssertNil(noWindowContent.percentText)
        XCTAssertNil(noWindowContent.summaryText)
        XCTAssertEqual(noWindowContent.rows, [.init(label: "Used", value: "12,345 tokens")])

        let popoverController = AgentContextUsagePopoverController(
            usage: AgentContextUsage(usedTokens: 53_000, contextWindow: 200_000, costUSD: 0.12),
            previousFirstResponder: nil
        )
        XCTAssertEqual(popoverController.displayedContent, popoverContent)
        let updatedUsage = AgentContextUsage(usedTokens: 89_049, contextWindow: 1_048_576)
        popoverController.update(usage: updatedUsage)
        XCTAssertEqual(
            popoverController.displayedContent,
            AgentContextUsageFormatter.popoverContent(for: updatedUsage)
        )

        // Switching provider clears stale context usage
        state.prepareProviderSwitch(to: .pi)
        XCTAssertNil(state.contextUsage)
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isContextUsageVisible)
    }
}
