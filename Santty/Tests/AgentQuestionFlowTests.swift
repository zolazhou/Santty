import AppKit
import Foundation
import XCTest
@testable import Santty

private final class QuestionMockLineTransport: AgentLineTransport, @unchecked Sendable {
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

final class AgentQuestionFlowTests: XCTestCase {

    // MARK: - Codex `item/tool/requestUserInput`

    @MainActor
    func testCodexRequestUserInputEndToEndAndWireFormat() async throws {
        let transport = QuestionMockLineTransport()
        let adapter = CodexAppServerAdapter { _ in transport }
        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp/repo")

        let questionArrived = expectation(description: "codex question arrived")
        let turnCompleted = expectation(description: "codex turn completed")

        let collector = Task { @MainActor in
            for await event in adapter.events {
                state.apply(event)
                if case .questionRequested = event { questionArrived.fulfill() }
                if case .turnCompleted = event { turnCompleted.fulfill() }
            }
        }
        defer { collector.cancel() }

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            if let method = obj["method"] as? String, let id = obj["id"] as? Int {
                switch method {
                case "initialize":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["userAgent": "codex/1.0"]])
                case "model/list":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["data": []]])
                case "thread/start":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["thread": ["id": "thr-q"]]])
                case "skills/list":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["data": []]])
                case "turn/start":
                    try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": ["turn": ["id": "turn-q"]]])
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": 901,
                        "method": "item/tool/requestUserInput",
                        "params": [
                            "threadId": "thr-q",
                            "turnId": "turn-q",
                            "itemId": "call-q1",
                            "questions": [
                                [
                                    "id": "signin",
                                    "header": "Auth",
                                    "question": "How should users sign in?",
                                    "isOther": true,
                                    "options": [
                                        ["label": "Passkeys", "description": "Face ID or Touch ID, no passwords"],
                                        ["label": "Magic link", "description": "A one-time link sent to their inbox"],
                                    ],
                                ],
                                [
                                    "id": "api_key",
                                    "question": "Provide optional token",
                                    "isSecret": true,
                                ],
                            ],
                        ],
                    ])
                default:
                    break
                }
                return
            }

            // Server receives client's response to request id 901
            if let respID = obj["id"] as? Int, respID == 901, obj["result"] != nil {
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "method": "turn/completed",
                    "params": ["turn": ["id": "turn-q", "status": "completed"]],
                ])
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        state.beginUserTurn(turnID: "t1", text: "Add login")
        let promptTask = Task { try await adapter.sendPrompt(.init(turnID: "t1", text: "Add login")) }

        await fulfillment(of: [questionArrived], timeout: 3.0)
        XCTAssertEqual(state.pendingQuestions.count, 1)
        let req = try XCTUnwrap(state.pendingQuestions.first)
        XCTAssertEqual(req.questions.count, 2)
        XCTAssertEqual(req.questions[0].prompt, "How should users sign in?")
        XCTAssertEqual(req.questions[0].options.count, 2)
        XCTAssertEqual(req.questions[0].options[0].description, "Face ID or Touch ID, no passwords")
        XCTAssertTrue(req.questions[0].allowsOther)
        XCTAssertEqual(req.questions[1].inputKind, .text)
        XCTAssertTrue(req.questions[1].isSecret)

        try await adapter.respondToQuestion(
            requestID: req.id,
            resolution: .answered([
                AgentQuestionAnswer(
                    questionID: "signin",
                    selectedOptionIDs: ["Passkeys"],
                    displayValues: ["Passkeys"]
                ),
                AgentQuestionAnswer(
                    questionID: "api_key",
                    customText: "sk-super-secret",
                    displayValues: ["sk-super-secret"]
                ),
            ])
        )

        await fulfillment(of: [turnCompleted], timeout: 3.0)
        try await promptTask.value
        XCTAssertTrue(state.pendingQuestions.isEmpty)

        // Verify wire payload sent to Codex has exact `{ answers: { id: { answers: [...] } } }` format
        let sentResponse = transport.recordedSentJSON().first { ($0["id"] as? Int) == 901 }
        let resultObj = try XCTUnwrap(sentResponse?["result"] as? [String: Any])
        let answersObj = try XCTUnwrap(resultObj["answers"] as? [String: Any])
        let signinAns = try XCTUnwrap((answersObj["signin"] as? [String: Any])?["answers"] as? [String])
        let secretAns = try XCTUnwrap((answersObj["api_key"] as? [String: Any])?["answers"] as? [String])
        XCTAssertEqual(signinAns, ["Passkeys"])
        XCTAssertEqual(secretAns, ["sk-super-secret"])

        // Verify thread state sanitized secret answer for display & persistence
        let persisted = state.snapshotForPersistence()
        let restored = AgentThreadState(providerID: .codex, workingDirectory: "/tmp/repo")
        restored.restore(from: persisted)
        guard case let .question(_, resolved?) = restored.turns.first?.items.first else {
            return XCTFail("Expected restored question item")
        }
        let entries = AgentQuestionFeedbackCellView.resolvedEntries(request: req, resolution: resolved)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].answer, "Passkeys")
        XCTAssertEqual(entries[1].answer, "••••••••")

        await adapter.stop()
    }

    @MainActor
    func testCodexMCPToolApprovalIsAutomaticOnlyWithFullAccess() async throws {
        let transport = QuestionMockLineTransport()
        let adapter = CodexAppServerAdapter { _ in transport }
        transport.setOnSend { [weak transport] data in
            guard let call = try? JSONDecoder().decode(AgentJSONValue.self, from: data),
                  let id = call["id"]?.intValue else { return }
            let result = call["method"] == "thread/start" ? ["thread": ["id": "thr-mcp"]] : [:]
            try? transport?.pushIncoming(["jsonrpc": "2.0", "id": id, "result": result])
        }
        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo", permissionMode: .fullAccess))

        let accepted: AgentJSONValue = ["action": "accept", "content": .object([:])]
        let cases: [(mode: NativeAgentPermissionMode, decision: AgentApprovalDecision, result: AgentJSONValue)] = [
            (.fullAccess, .selected(optionID: "accept"), accepted),
            (.ask, .selected(optionID: "accept"), accepted),
            (.autoEdit, .selected(optionID: "decline"), ["action": "decline"]),
            (.auto, .cancelled, ["action": "cancel"]),
            (.fullAccess, .selected(optionID: "accept"), accepted),
        ]
        let collector = Task { @MainActor in
            var decisions = cases.makeIterator()
            for await event in adapter.events {
                switch event {
                case .approvalRequested(let request):
                    XCTAssertEqual(request.kind, .mcp)
                    XCTAssertTrue(request.title.contains("Cape"))
                    XCTAssertTrue(request.title.contains("write_frame"))
                    XCTAssertEqual(request.options.map(\.kind), [.allowOnce, .rejectOnce])
                    XCTAssertTrue(request.detail?.contains("Santty") == true)
                    XCTAssertFalse(request.detail?.contains("raw-only") == true)
                    let test = try XCTUnwrap(decisions.next())
                    XCTAssertNotEqual(test.mode, .fullAccess)
                    try await adapter.respondToApproval(requestID: request.id, decision: test.decision)
                case .questionRequested(let request):
                    XCTAssertEqual(request.questions.map(\.id), ["comment"])
                    try await adapter.respondToQuestion(requestID: request.id, resolution: .cancelled)
                case let .approvalAutoApproved(request, decision):
                    let test = try XCTUnwrap(decisions.next())
                    XCTAssertEqual(test.mode, .fullAccess)
                    XCTAssertEqual(request.kind, .mcp)
                    XCTAssertEqual(decision, test.decision)
                default: break
                }
            }
            XCTAssertNil(decisions.next())
        }
        defer { collector.cancel() }

        var params: [String: Any] = [
            "threadId": "thr-mcp", "serverName": "Cape", "mode": "form",
            "message": "Allow the Cape MCP server to run tool \"write_frame\"?",
            "_meta": [
                "codex_approval_kind": "mcp_tool_call", "tool_name": "write_frame",
                "tool_params": ["html": "raw-only"],
                "tool_params_display": [["name": "project", "display_name": "Project", "value": "Santty"]],
            ] as [String: Any],
            "requestedSchema": ["type": "object", "properties": [:]] as [String: Any],
        ]
        func send(_ id: Int) async throws -> AgentJSONValue {
            let replied = expectation(description: "MCP response \(id)")
            transport.setOnSend { data in
                let reply = try? JSONDecoder().decode(AgentJSONValue.self, from: data)
                if reply?["id"]?.intValue == id { replied.fulfill() }
            }
            try transport.pushIncoming([
                "jsonrpc": "2.0", "id": id, "method": "mcpServer/elicitation/request", "params": params,
            ])
            await fulfillment(of: [replied], timeout: 3)
            let reply = try XCTUnwrap(transport.recordedSentJSON().first { ($0["id"] as? Int) == id })
            return try JSONDecoder().decode(AgentJSONValue.self, from: JSONSerialization.data(withJSONObject: reply))
        }
        for (index, test) in cases.enumerated() {
            try await adapter.setPermissionMode(test.mode)
            let reply = try await send(900 + index)
            XCTAssertEqual(reply["result"], test.result)
        }
        params["_meta"] = nil
        let invalid = try await send(905)
        XCTAssertEqual(invalid["error"]?["code"]?.intValue, -32602)
        params["requestedSchema"] = ["type": "object", "properties": ["comment": ["type": "string"]]] as [String: Any]
        let form = try await send(906)
        XCTAssertEqual(form["result"], ["action": "cancel"])
        await adapter.stop()
        try await collector.value
    }

    // MARK: - ACP `elicitation/create`

    @MainActor
    func testACPElicitationCapabilityAndFormRoundTrip() async throws {
        // Verify initializeParams advertises clientCapabilities.elicitation.form
        let initParams = ACPProtocol.initializeParams()
        XCTAssertNotNil(initParams["clientCapabilities"]?["elicitation"]?["form"])

        let transport = QuestionMockLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }
        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/tmp/repo")

        let questionArrived = expectation(description: "acp elicitation arrived")
        let turnCompleted = expectation(description: "acp turn completed")

        let collector = Task { @MainActor in
            for await event in adapter.events {
                state.apply(event)
                if case .questionRequested = event { questionArrived.fulfill() }
                if case .turnCompleted = event { turnCompleted.fulfill() }
            }
        }
        defer { collector.cancel() }

        let promptRPCIDBox = LockedIntBox()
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
                        "result": ["sessionId": "sess-elicit"],
                    ])
                case "session/prompt":
                    promptRPCIDBox.set(id)
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": 77,
                        "method": "elicitation/create",
                        "params": [
                            "sessionId": "sess-elicit",
                            "mode": "form",
                            "message": "Configure refactoring",
                            "requestedSchema": [
                                "type": "object",
                                "properties": [
                                    "strategy": [
                                        "type": "string",
                                        "title": "Refactoring Strategy",
                                        "oneOf": [
                                            ["const": "conservative", "title": "Conservative", "description": "Minimal edits"],
                                            ["const": "aggressive", "title": "Aggressive", "description": "Full rewrite"],
                                        ],
                                    ],
                                    "skipTests": [
                                        "type": "boolean",
                                        "title": "Skip existing tests?",
                                        "default": false,
                                    ],
                                ],
                                "required": ["strategy"],
                            ],
                        ],
                    ])
                default:
                    break
                }
                return
            }

            if let respID = obj["id"] as? Int, respID == 77, obj["result"] != nil,
               let promptID = promptRPCIDBox.get() {
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": promptID,
                    "result": ["stopReason": "end_turn"],
                ])
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        state.beginUserTurn(turnID: "t-acp", text: "Refactor")
        let promptTask = Task { try await adapter.sendPrompt(.init(turnID: "t-acp", text: "Refactor")) }

        await fulfillment(of: [questionArrived], timeout: 3.0)
        let req = try XCTUnwrap(state.pendingQuestions.first)
        XCTAssertEqual(req.questions.count, 2)
        // Required field ("strategy") ordered before optional ("skipTests")
        XCTAssertEqual(req.questions[0].id, "strategy")
        XCTAssertEqual(req.questions[0].options.map(\.label), ["Conservative", "Aggressive"])
        XCTAssertEqual(req.questions[1].id, "skipTests")
        XCTAssertEqual(req.questions[1].options.map(\.label), ["Yes", "No"])

        try await adapter.respondToQuestion(
            requestID: req.id,
            resolution: .answered([
                AgentQuestionAnswer(questionID: "strategy", selectedOptionIDs: ["conservative"], displayValues: ["Conservative"]),
                AgentQuestionAnswer(questionID: "skipTests", selectedOptionIDs: ["false"], displayValues: ["No"]),
            ])
        )

        await fulfillment(of: [turnCompleted], timeout: 3.0)
        try await promptTask.value

        let sentResp = transport.recordedSentJSON().first { ($0["id"] as? Int) == 77 }
        let res = try XCTUnwrap(sentResp?["result"] as? [String: Any])
        XCTAssertEqual(res["action"] as? String, "accept")
        let content = try XCTUnwrap(res["content"] as? [String: Any])
        XCTAssertEqual(content["strategy"] as? String, "conservative")
        XCTAssertEqual(content["skipTests"] as? Bool, false)

        await adapter.stop()
    }

    @MainActor
    func testACPElicitationFoldsCompanionOtherFieldsAndEncodesBackToOtherKeys() async throws {
        let transport = QuestionMockLineTransport()
        let adapter = ACPAdapter(providerID: .antigravity) { _ in transport }
        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/tmp/repo")

        let questionArrived = expectation(description: "acp paired-other elicitation arrived")
        let turnCompleted = expectation(description: "acp paired-other turn completed")

        let collector = Task { @MainActor in
            for await event in adapter.events {
                state.apply(event)
                if case .questionRequested = event { questionArrived.fulfill() }
                if case .turnCompleted = event { turnCompleted.fulfill() }
            }
        }
        defer { collector.cancel() }

        let promptRPCIDBox = LockedIntBox()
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
                        "result": ["sessionId": "sess-other"],
                    ])
                case "session/prompt":
                    promptRPCIDBox.set(id)
                    try? transport?.pushIncoming([
                        "jsonrpc": "2.0",
                        "id": 88,
                        "method": "elicitation/create",
                        "params": [
                            "sessionId": "sess-other",
                            "mode": "form",
                            "message": "The agent has 3 questions.",
                            "requestedSchema": [
                                "type": "object",
                                "properties": [
                                    "q1": [
                                        "type": "string",
                                        "title": "Delivery scope?",
                                        "oneOf": [
                                            ["const": "1", "title": "Phase 0 + Phase 1"],
                                            ["const": "2", "title": "Phase 0 only"],
                                        ],
                                    ],
                                    "q1_other": [
                                        "type": "string",
                                        "title": "Other",
                                        "description": "Optional free-form answer to: Delivery scope?",
                                    ],
                                    "q2": [
                                        "type": "string",
                                        "title": "Close running pane behavior?",
                                        "oneOf": [
                                            ["const": "1", "title": "Ask before closing"],
                                            ["const": "2", "title": "Detach automatically"],
                                        ],
                                    ],
                                    "q2_other": [
                                        "type": "string",
                                        "title": "Other",
                                        "description": "Optional free-form answer to: Close running pane behavior?",
                                    ],
                                    "q3": [
                                        "type": "array",
                                        "title": "Targets to include?",
                                        "items": [
                                            "oneOf": [
                                                ["const": "1", "title": "Desktop"],
                                                ["const": "2", "title": "CLI"],
                                            ],
                                        ],
                                    ],
                                    "q3_other": [
                                        "type": "string",
                                        "title": "Other",
                                        "description": "Optional free-form answer to: Targets to include?",
                                    ],
                                ],
                            ],
                        ],
                    ])
                default:
                    break
                }
                return
            }

            if let respID = obj["id"] as? Int, respID == 88, obj["result"] != nil,
               let promptID = promptRPCIDBox.get() {
                try? transport?.pushIncoming([
                    "jsonrpc": "2.0",
                    "id": promptID,
                    "result": ["stopReason": "end_turn"],
                ])
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        state.beginUserTurn(turnID: "t-other", text: "Plan")
        let promptTask = Task { try await adapter.sendPrompt(.init(turnID: "t-other", text: "Plan")) }

        await fulfillment(of: [questionArrived], timeout: 3.0)
        let req = try XCTUnwrap(state.pendingQuestions.first)
        XCTAssertEqual(req.title, "The agent has 3 questions.")
        XCTAssertEqual(req.questions.map(\.id), ["q1", "q2", "q3"])
        XCTAssertTrue(req.questions.allSatisfy(\.allowsOther))
        XCTAssertNil(req.questions[0].placeholder, "Redundant 'Optional free-form answer to:' description should fall back to default placeholder")
        XCTAssertEqual(req.questions[2].inputKind, .multiSelect)

        try await adapter.respondToQuestion(
            requestID: req.id,
            resolution: .answered([
                AgentQuestionAnswer(questionID: "q1", selectedOptionIDs: ["1"], displayValues: ["Phase 0 + Phase 1"]),
                AgentQuestionAnswer(questionID: "q2", customText: "Keep alive for 5m", displayValues: ["Keep alive for 5m"]),
                AgentQuestionAnswer(questionID: "q3", selectedOptionIDs: ["1"], customText: "iOS", displayValues: ["Desktop", "iOS"]),
            ])
        )

        await fulfillment(of: [turnCompleted], timeout: 3.0)
        try await promptTask.value

        let sentResp = transport.recordedSentJSON().first { ($0["id"] as? Int) == 88 }
        let res = try XCTUnwrap(sentResp?["result"] as? [String: Any])
        XCTAssertEqual(res["action"] as? String, "accept")
        let content = try XCTUnwrap(res["content"] as? [String: Any])
        XCTAssertEqual(content["q1"] as? String, "1")
        XCTAssertNil(content["q1_other"])
        XCTAssertNil(content["q2"], "Single-select custom answer should encode under q2_other, not q2")
        XCTAssertEqual(content["q2_other"] as? String, "Keep alive for 5m")
        XCTAssertEqual(content["q3"] as? [String], ["1"])
        XCTAssertEqual(content["q3_other"] as? String, "iOS")

        await adapter.stop()
    }

    func testFormElicitationSingleQuestionWithCompanionOtherPreservesQuestionPrompt() throws {
        let params: AgentJSONValue = .object([
            "mode": .string("form"),
            "message": .string("The agent has 1 question."),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "q1": .object([
                        "type": .string("string"),
                        "title": .string("Which database should we use?"),
                        "oneOf": .array([
                            .object(["const": .string("1"), "title": .string("SQLite")]),
                            .object(["const": .string("2"), "title": .string("PostgreSQL")]),
                        ]),
                    ]),
                    "q1_other": .object([
                        "type": .string("string"),
                        "title": .string("Other"),
                        "description": .string("Specify another database"),
                    ]),
                ]),
            ]),
        ])

        let parsed = try XCTUnwrap(AgentQuestionProtocol.parseFormElicitation(requestID: "req-single", params: params))
        XCTAssertEqual(parsed.request.questions.count, 1)
        XCTAssertNil(parsed.request.title)
        XCTAssertEqual(parsed.request.questions[0].id, "q1")
        XCTAssertEqual(parsed.request.questions[0].prompt, "Which database should we use?")
        XCTAssertEqual(parsed.request.questions[0].header, "The agent has 1 question.")
        XCTAssertTrue(parsed.request.questions[0].allowsOther)
        XCTAssertEqual(parsed.request.questions[0].placeholder, "Specify another database")
        XCTAssertEqual(parsed.otherFieldKeys, ["q1": "q1_other"])
    }

    // MARK: - Pi RPC `extension_ui_request` (`select` & `input`)

    @MainActor
    func testPiDialogDeadlinesSurviveReconnectAndRejectLateReplies() async throws {
        let transport = QuestionMockLineTransport()
        let adapter = PiRPCAdapter { _ in transport }
        transport.setOnSend { [weak transport] data in
            guard let command = try? JSONDecoder().decode(AgentJSONValue.self, from: data),
                  command["type"] != "extension_ui_response", let id = command["id"]?.stringValue else { return }
            try? transport?.pushIncoming(["type": "response", "id": id, "success": true, "data": [:]])
        }
        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        let state = AgentThreadState(providerID: .pi, workingDirectory: "/tmp/repo")
        state.beginUserTurn(turnID: "pi-dialogs", text: "test")
        let arrived = expectation(description: "Dialogs arrived")
        arrived.expectedFulfillmentCount = 5
        let expired = expectation(description: "Only unanswered timed dialogs expire")
        expired.expectedFulfillmentCount = 3
        let cancelled = expectation(description: "Turn cancellation clears untimed dialog")
        let collector = Task { @MainActor in
            for await event in adapter.events {
                let wire = try SanttyDaemonWireCodec.encodeValue(event)
                state.apply(try SanttyDaemonWireCodec.decodeValue(AgentSessionEvent.self, from: wire))
                switch event {
                case .approvalRequested, .questionRequested: arrived.fulfill()
                case .approvalResolved(_, _, true), .questionResolved(_, _, true): expired.fulfill()
                case .questionResolved("untimed", .cancelled, _): cancelled.fulfill()
                default: break
                }
            }
        }
        defer { collector.cancel() }
        for method in ["confirm", "select", "input", "early", "untimed"] {
            var obj: [String: Any] = [
                "type": "extension_ui_request", "id": method, "title": method,
                "method": method == "early" ? "confirm" : method == "untimed" ? "input" : method,
                "options": ["A", "B"],
            ]
            if method != "untimed" { obj["timeout"] = 500 }
            try transport.pushIncoming(obj)
        }
        await fulfillment(of: [arrived], timeout: 3)
        let snapshot = try SanttyDaemonWireCodec.encodeValue(state.core)
        let restored = try SanttyDaemonWireCodec.decodeValue(AgentThreadCoreState.self, from: snapshot)
        XCTAssertEqual(restored.pendingApprovals, state.pendingApprovals)
        XCTAssertEqual(restored.pendingQuestions, state.pendingQuestions)
        XCTAssertNotNil(restored.pendingApprovals.first?.expiresAt)
        XCTAssertNotNil(restored.pendingQuestions.first?.expiresAt)
        XCTAssertNil(restored.pendingQuestions.last?.expiresAt)
        try await adapter.respondToApproval(requestID: "early", decision: .selected(optionID: "confirm"))
        await fulfillment(of: [expired], timeout: 3)
        XCTAssertTrue(state.pendingApprovals.isEmpty)
        XCTAssertEqual(state.pendingQuestions.map(\.id), ["untimed"])
        try await adapter.respondToApproval(requestID: "confirm", decision: .selected(optionID: "confirm"))
        try await adapter.respondToQuestion(requestID: "input", resolution: .cancelled)
        let replies = transport.recordedSentJSON().filter { $0["type"] as? String == "extension_ui_response" }
        XCTAssertEqual(replies.compactMap { $0["id"] as? String }, ["early"])
        XCTAssertEqual(replies.first?["confirmed"] as? Bool, true)
        try await adapter.cancelTurn()
        await fulfillment(of: [cancelled], timeout: 3)
        XCTAssertTrue(state.pendingQuestions.isEmpty)
        let saved = state.snapshotForPersistence()
        state.restore(from: saved)
        let notices = state.turns.flatMap(\.items).compactMap { item -> String? in
            if case let .notice(_, text) = item { return text }
            return nil
        }
        XCTAssertEqual(Set(notices), ["Timed out · confirm", "Timed out · select", "Timed out · input"])
        await adapter.stop()
        try await collector.value
    }

    @MainActor
    func testPiHandledPromptClosesDialogsWithoutAgentEnd() async throws {
        let transport = QuestionMockLineTransport()
        let adapter = PiRPCAdapter { _ in transport }
        transport.setOnSend { [weak transport] data in
            guard let command = try? JSONDecoder().decode(AgentJSONValue.self, from: data),
                  let id = command["id"]?.stringValue else { return }
            if command["type"] == "prompt" {
                try? transport?.pushIncoming([
                    "type": "extension_ui_request", "method": "confirm", "id": "dialog", "timeout": 60000,
                ])
            }
            try? transport?.pushIncoming(["type": "response", "id": id, "success": true, "data": ["disposition": "handled"]])
        }
        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        let closed = expectation(description: "Pending dialog cancelled")
        let completed = expectation(description: "Handled prompt completed")
        let collector = Task { @MainActor in
            for await event in adapter.events {
                if case .approvalResolved("dialog", .cancelled, false) = event { closed.fulfill() }
                if case .turnCompleted("extension", .endTurn, _) = event { completed.fulfill() }
            }
        }
        let prompt = Task { try await adapter.sendPrompt(.init(turnID: "extension", text: "/extension")) }
        await fulfillment(of: [closed, completed], timeout: 3, enforceOrder: true)
        await adapter.stop()
        try await prompt.value
        await collector.value
    }

    @MainActor
    func testPiCountdownInApprovalAndQuestionHeaders() {
        let approval = AgentApprovalPanelView()
        let question = AgentQuestionPanelView()
        let deadline = Date().addingTimeInterval(9.9)
        approval.update(pendingApprovals: [.init(
            id: "a", toolCallID: nil, title: "Confirm", detail: nil, kind: .other,
            options: [.init(id: "confirm", label: "Allow", kind: .allowOnce)], expiresAt: deadline
        )])
        question.update(pendingQuestions: [.init(
            id: "q", questions: [.init(id: "input", prompt: "Name", inputKind: .text)],
            expiresAt: Date().addingTimeInterval(27.9)
        )])
        XCTAssertEqual(approval.countdown.stringValue, "10s")
        XCTAssertEqual(approval.countdown.textColor, .systemOrange)
        XCTAssertEqual(question.countdown.stringValue, "28s")
        XCTAssertNotEqual(question.countdown.textColor, .systemOrange)
        approval.update(pendingApprovals: [])
        question.update(pendingQuestions: [])
        XCTAssertEqual(approval.countdown.stringValue, "")
        XCTAssertEqual(question.countdown.stringValue, "")
    }

    @MainActor
    func testPiRPCSelectAndInputQuestions() async throws {
        let transport = QuestionMockLineTransport()
        let adapter = PiRPCAdapter { _ in transport }
        let state = AgentThreadState(providerID: .pi, workingDirectory: "/tmp/repo")

        let selectArrived = expectation(description: "pi select arrived")
        let turnCompleted = expectation(description: "pi turn completed")

        let collector = Task { @MainActor in
            for await event in adapter.events {
                state.apply(event)
                if case .questionRequested = event { selectArrived.fulfill() }
                if case .turnCompleted = event { turnCompleted.fulfill() }
            }
        }
        defer { collector.cancel() }

        transport.setOnSend { [weak transport] data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String
            else { return }

            switch type {
            case "get_state":
                try? transport?.pushIncoming([
                    "type": "response",
                    "id": obj["id"] ?? "",
                    "success": true,
                    "data": ["sessionId": "pi-s1"],
                ])
            case "get_available_models":
                try? transport?.pushIncoming(["type": "response", "id": obj["id"] ?? "", "success": true, "data": ["models": []]])
            case "get_commands":
                try? transport?.pushIncoming(["type": "response", "id": obj["id"] ?? "", "success": true, "data": ["commands": []]])
            case "prompt":
                try? transport?.pushIncoming(["type": "response", "id": obj["id"] ?? "", "success": true, "data": [:]])
                try? transport?.pushIncoming([
                    "type": "extension_ui_request",
                    "id": "ui-select-1",
                    "method": "select",
                    "title": "Choose deployment target",
                    "options": ["staging", "production"],
                ])
            case "extension_ui_response":
                try? transport?.pushIncoming(["type": "agent_end", "messages": []])
            default:
                break
            }
        }

        _ = try await adapter.startSession(.init(workingDirectory: "/tmp/repo"))
        state.beginUserTurn(turnID: "t-pi", text: "Deploy")
        let promptTask = Task { try await adapter.sendPrompt(.init(turnID: "t-pi", text: "Deploy")) }

        await fulfillment(of: [selectArrived], timeout: 3.0)
        let req = try XCTUnwrap(state.pendingQuestions.first)
        XCTAssertEqual(req.id, "ui-select-1")
        XCTAssertEqual(req.questions.first?.options.map(\.label), ["staging", "production"])

        try await adapter.respondToQuestion(
            requestID: req.id,
            resolution: .answered([
                AgentQuestionAnswer(questionID: "selection", selectedOptionIDs: ["staging"], displayValues: ["staging"]),
            ])
        )

        await fulfillment(of: [turnCompleted], timeout: 3.0)
        try await promptTask.value

        let reply = transport.recordedSentJSON().first { ($0["type"] as? String) == "extension_ui_response" }
        XCTAssertEqual(reply?["id"] as? String, "ui-select-1")
        XCTAssertEqual(reply?["value"] as? String, "staging")

        await adapter.stop()
    }

    // MARK: - Timeline Flattening (Q&A Card Stays Visible Between Activity Groups)

    func testTimelineFlatteningKeepsResolvedQuestionVisibleBetweenWorkSegments() {
        let req = AgentQuestionRequest(
            id: "q-card",
            questions: [
                AgentQuestionItem(id: "q1", prompt: "First question?", options: [AgentQuestionOption(id: "a", label: "Option A")]),
                AgentQuestionItem(id: "q2", prompt: "Second question?", options: [AgentQuestionOption(id: "b", label: "Option B")]),
            ]
        )
        let res = AgentQuestionResolution.answered([
            AgentQuestionAnswer(questionID: "q1", selectedOptionIDs: ["a"], displayValues: ["Option A"]),
            AgentQuestionAnswer(questionID: "q2", selectedOptionIDs: ["b"], displayValues: ["Option B"]),
        ])

        let turn = AgentTurn(
            id: "turn-1",
            userText: "Add Native Agent settings",
            status: .completed(.endTurn),
            items: [
                .toolCall(AgentToolCallSnapshot(id: "c1", title: "Read file", kind: .read, status: .completed)),
                .toolCall(AgentToolCallSnapshot(id: "c2", title: "Run tests", kind: .execute, status: .completed)),
                .question(request: req, resolution: res),
                .toolCall(AgentToolCallSnapshot(id: "c3", title: "Generate project", kind: .execute, status: .completed)),
                .assistantText(id: "msg-1", text: "All done!", isStreaming: false),
            ]
        )

        let rows = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [])
        let questionIndex = rows.firstIndex {
            if case .question = $0 { return true }
            return false
        }
        XCTAssertNotNil(questionIndex, "Resolved Q&A card must remain visible at top level even after turn completion")
        if let qIdx = questionIndex {
            // Activity group before question + question card + step/group after question + final assistant text
            XCTAssertGreaterThan(qIdx, 1)
            XCTAssertLessThan(qIdx, rows.count - 1)
        }
    }

    // MARK: - Interactive Panel UI (Image 2 Layout, Multi-Step, Skip, No Close Button)

    @MainActor
    func testQuestionPanelStepperSelectionSkipAndSubmit() throws {
        let request = AgentQuestionRequest(
            id: "req-ui-1",
            questions: [
                AgentQuestionItem(
                    id: "q1",
                    prompt: "How should users sign in?",
                    inputKind: .singleSelect,
                    options: [
                        AgentQuestionOption(id: "passkeys", label: "Passkeys", description: "Face ID or Touch ID, no passwords"),
                        AgentQuestionOption(id: "magic", label: "Magic link", description: "A one-time link sent to their inbox"),
                        AgentQuestionOption(id: "oauth", label: "Google or GitHub", description: "One click with an account they have"),
                    ]
                ),
                AgentQuestionItem(
                    id: "q2",
                    prompt: "Enable session persistence?",
                    inputKind: .singleSelect,
                    options: [
                        AgentQuestionOption(id: "yes", label: "Yes"),
                        AgentQuestionOption(id: "no", label: "No"),
                    ]
                ),
                AgentQuestionItem(
                    id: "q3",
                    prompt: "Custom redirect URL",
                    inputKind: .text,
                    placeholder: "https://app.example.com/callback"
                ),
            ]
        )

        let panel = AgentQuestionPanelView(frame: NSRect(x: 0, y: 0, width: 760, height: 320), presentationMode: .embedded)
        var capturedResolution: AgentQuestionResolution?
        panel.onResolution = { _, resolution in
            capturedResolution = resolution
        }

        panel.update(pendingQuestions: [request])
        panel.layoutSubtreeIfNeeded()

        XCTAssertTrue(panel.hasPendingQuestion)
        XCTAssertEqual(panel.promptText, "How should users sign in?")
        XCTAssertTrue(panel.isProgressVisible)
        XCTAssertEqual(panel.progressCounterText, "1/3")
        XCTAssertEqual(panel.primaryButtonTitle, "Continue")
        XCTAssertFalse(panel.isPrimaryButtonEnabled, "Continue should stay disabled until an option is selected")
        XCTAssertEqual(panel.skipButtonLabelAlignment, .center)
        XCTAssertEqual(panel.primaryButtonLabelAlignment, .center)
        XCTAssertEqual(panel.optionRowFrames.count, 3)

        // Verify centered label alignment survives typography zoom updates
        panel.applyTypography(AgentPaneTypography(baseFontSize: 18))
        panel.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.skipButtonLabelAlignment, .center)
        XCTAssertEqual(panel.primaryButtonLabelAlignment, .center)

        // Select option 0 -> Continue becomes enabled -> advance to 2/3
        panel.selectOption(at: 0)
        XCTAssertTrue(panel.isPrimaryButtonEnabled)
        panel.continueOrSubmit()

        XCTAssertEqual(panel.currentQuestionIndex, 1)
        XCTAssertEqual(panel.progressCounterText, "2/3")
        XCTAssertEqual(panel.primaryButtonTitle, "Continue")

        // Skip question 2 -> advances to 3/3 (last question shows "Submit")
        panel.skipCurrentOrCancel()
        XCTAssertEqual(panel.currentQuestionIndex, 2)
        XCTAssertEqual(panel.progressCounterText, "3/3")
        XCTAssertEqual(panel.primaryButtonTitle, "Submit")
        XCTAssertFalse(panel.isPrimaryButtonEnabled)

        // Enter text for question 3 and submit
        panel.setCustomText("https://santty.dev/auth")
        XCTAssertTrue(panel.isPrimaryButtonEnabled)
        panel.continueOrSubmit()

        guard case let .answered(answers) = capturedResolution else {
            return XCTFail("Expected answered resolution")
        }
        XCTAssertEqual(answers.count, 3)
        XCTAssertEqual(answers[0].selectedOptionIDs, ["passkeys"])
        XCTAssertEqual(answers[0].displayValues, ["Passkeys"])
        XCTAssertTrue(answers[1].isEmpty, "Skipped middle question should remain empty")
        XCTAssertEqual(answers[2].customText, "https://santty.dev/auth")
    }

    @MainActor
    func testQuestionPanelOptionWrappingFitsFullCJKAndMultiLineText() {
        let twoLineCJKOption = "(Recommended) 弹层/面板内支持：勾选文件、留空自动生成或先“生成预览再编辑”、切换 Commit / Push / PR 与新建分支"
        let multiLineCJKOption = "(Recommended) 弹层/面板内支持：勾选文件、留空自动生成或先“生成预览再编辑”、切换 Commit / Push / PR 与新建分支，并在提交后自动刷新状态与 Diff，同时保留手动编辑能力与自定义分支名称设置"
        let multiLineDescription = "详细说明：当选项说明文本较长并超过两行时，也应当完整换行展示，避免在容器内被静默裁切或隐藏最后一行文字。"

        let request = AgentQuestionRequest(
            id: "req-wrap",
            title: "The agent has 4 questions.",
            questions: [
                AgentQuestionItem(
                    id: "q1",
                    prompt: "提交交互更偏好哪种方式？这是一个用来确认较长中文问题标题也能按真实行高完整换行的测试标题。",
                    inputKind: .singleSelect,
                    options: [
                        AgentQuestionOption(id: "opt1", label: twoLineCJKOption),
                        AgentQuestionOption(id: "opt2", label: multiLineCJKOption, description: multiLineDescription),
                    ],
                    allowsOther: true
                ),
            ]
        )

        let panel = AgentQuestionPanelView(frame: NSRect(x: 0, y: 0, width: 720, height: 420), presentationMode: .embedded)
        panel.applyTypography(AgentPaneTypography(baseFontSize: 16))
        panel.update(pendingQuestions: [request])
        let preferredH = panel.preferredHeight(forWidth: 720)
        panel.frame = NSRect(x: 0, y: 0, width: 720, height: preferredH)
        panel.layoutSubtreeIfNeeded()

        XCTAssertEqual(panel.optionTitleLabels.count, 3)

        // Prompt label must be tall enough for its actual NSTextFieldCell layout height.
        let promptLabel = panel.promptTextField
        let requiredPromptH = ceil(
            promptLabel.cell!.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: promptLabel.bounds.width, height: .greatestFiniteMagnitude)
            ).height
        )
        XCTAssertGreaterThanOrEqual(promptLabel.frame.height, requiredPromptH)

        // Option 0: 2-line CJK option must fit its full cellSize (preventing AppKit from dropping line 2).
        let firstTitle = panel.optionTitleLabels[0]
        XCTAssertEqual(firstTitle.maximumNumberOfLines, 0)
        let firstRequiredH = ceil(
            firstTitle.cell!.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: firstTitle.bounds.width, height: .greatestFiniteMagnitude)
            ).height
        )
        XCTAssertGreaterThan(firstRequiredH, 24, "Expected first CJK option to wrap onto at least 2 lines")
        XCTAssertGreaterThanOrEqual(
            firstTitle.frame.height,
            firstRequiredH,
            "Option title frame must be at least as tall as NSTextFieldCell's wrapping height"
        )

        // Option 1: 3+ line title and multi-line description must not be clamped to 2 lines.
        let secondTitle = panel.optionTitleLabels[1]
        XCTAssertEqual(secondTitle.maximumNumberOfLines, 0)
        let secondRequiredH = ceil(
            secondTitle.cell!.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: secondTitle.bounds.width, height: .greatestFiniteMagnitude)
            ).height
        )
        XCTAssertGreaterThan(secondRequiredH, firstRequiredH, "Longer option should wrap beyond 2 lines")
        XCTAssertGreaterThanOrEqual(secondTitle.frame.height, secondRequiredH)

        let secondDesc = panel.optionDescriptionLabels[1]
        XCTAssertFalse(secondDesc.isHidden)
        XCTAssertEqual(secondDesc.maximumNumberOfLines, 0)
        let secondDescRequiredH = ceil(
            secondDesc.cell!.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: secondDesc.bounds.width, height: .greatestFiniteMagnitude)
            ).height
        )
        XCTAssertGreaterThanOrEqual(secondDesc.frame.height, secondDescRequiredH)
        XCTAssertGreaterThanOrEqual(
            panel.optionRowFrames[1].height,
            secondTitle.frame.height + secondDesc.frame.height + 16
        )
    }

    // MARK: - Timeline Feedback Card Cell (Image 1 Layout)

    @MainActor
    func testQuestionFeedbackCellRendersHeaderAndQuestions() {
        let req = AgentQuestionRequest(
            id: "fb-1",
            questions: [
                AgentQuestionItem(id: "q1", prompt: "First question?", options: []),
                AgentQuestionItem(id: "q2", prompt: "Second question?", options: []),
            ]
        )
        let res = AgentQuestionResolution.answered([
            AgentQuestionAnswer(questionID: "q1", selectedOptionIDs: ["a"], displayValues: ["(Recommended) Choice A"]),
            AgentQuestionAnswer(questionID: "q2", selectedOptionIDs: ["b"], displayValues: ["(Recommended) Choice B"]),
        ])

        let cell = AgentQuestionFeedbackCellView(frame: NSRect(x: 0, y: 0, width: 720, height: 220))
        cell.configure(request: req, resolution: res)
        cell.layoutSubtreeIfNeeded()

        XCTAssertEqual(cell.headerTitleText, "2 questions")
        XCTAssertEqual(cell.sectionCount, 2)
        let height = AgentQuestionFeedbackCellView.requiredHeight(request: req, resolution: res, width: 720)
        XCTAssertGreaterThan(height, 120)

        let skippedTitle = AgentQuestionFeedbackCellView.headerTitle(for: req, resolution: .cancelled)
        XCTAssertEqual(skippedTitle, "2 questions · Skipped")
    }
}

private final class LockedIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int?

    func set(_ newValue: Int) {
        lock.withLock { value = newValue }
    }

    func get() -> Int? {
        lock.withLock { value }
    }
}
