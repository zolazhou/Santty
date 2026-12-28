import AppKit
import Foundation
import XCTest
@testable import Santty

final class AgentQuestionFlowTests: XCTestCase {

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
