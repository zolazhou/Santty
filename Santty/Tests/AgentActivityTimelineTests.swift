import AppKit
import Foundation
import XCTest
@testable import Santty

final class AgentActivityTimelineTests: XCTestCase {

    // MARK: - ACP Location & Line Range Extraction

    func testACPParseToolCallExtractsStartAndEndLineRangeFromRawInputAndLocations() throws {
        let params: AgentJSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-read-1"),
                "title": .string("Read purchase.server.ts"),
                "kind": .string("read"),
                "status": .string("completed"),
                "locations": .array([
                    .object(["path": .string("/repo/src/purchase.server.ts"), "line": .int(1)]),
                ]),
                "rawInput": .object([
                    "Path": .string("/repo/src/purchase.server.ts"),
                    "StartLine": .int(1),
                    "EndLine": .int(60),
                ]),
            ]),
        ])

        let event = ACPProtocol.parseSessionUpdate(params, activeTurnID: "turn-1")
        guard case let .toolCallStarted(_, call) = event else {
            return XCTFail("Expected toolCallStarted, got \(String(describing: event))")
        }
        XCTAssertEqual(call.locations, ["/repo/src/purchase.server.ts:1-60"])

        let presentation = AgentToolCallPresentation.format(call: call)
        guard case let .file(verb, ref, showChevron) = presentation.style else {
            return XCTFail("Expected file presentation style")
        }
        XCTAssertEqual(verb, "Analyzed")
        XCTAssertEqual(ref.displayName, "purchase.server.ts")
        XCTAssertEqual(ref.lineAnchor, "#L1-60")
        XCTAssertEqual(ref.iconKind, .typescript)
        XCTAssertFalse(showChevron, "Plain completed read rows stay clean without a trailing chevron")
        XCTAssertEqual(presentation.toolTip, "/repo/src/purchase.server.ts")
    }

    func testACPParseToolCallInfersOffsetAndLimitRangeWithoutExplicitLocations() {
        let params: AgentJSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-read-2"),
                "title": .string("Read workspace.tsx"),
                "kind": .string("read"),
                "status": .string("completed"),
                "rawInput": .object([
                    "file_path": .string("/repo/app/routes/workspace.tsx"),
                    "offset": .int(300),
                    "limit": .int(36),
                ]),
            ]),
        ])

        let event = ACPProtocol.parseSessionUpdate(params, activeTurnID: "turn-1")
        guard case let .toolCallStarted(_, call) = event else {
            return XCTFail("Expected toolCallStarted")
        }
        XCTAssertEqual(call.locations, ["/repo/app/routes/workspace.tsx:300-335"])

        let presentation = AgentToolCallPresentation.format(call: call)
        guard case let .file(verb, ref, _) = presentation.style else {
            return XCTFail("Expected file presentation")
        }
        XCTAssertEqual(verb, "Analyzed")
        XCTAssertEqual(ref.displayName, "workspace.tsx")
        XCTAssertEqual(ref.lineAnchor, "#L300-335")
        XCTAssertEqual(ref.iconKind, .react)
    }

    // MARK: - File Icon Resolution & Rendering

    @MainActor
    func testFileIconResolutionAndVectorRendering() {
        XCTAssertEqual(AgentFileIconKind.resolve(for: "purchase.server.ts"), .typescript)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "account.integration.test.ts"), .typescriptTest)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "package.json"), .nodePackage)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "vite.config.ts"), .vite)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "vitest.config.ts"), .vitest)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "settings.tsx"), .react)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "Dockerfile"), .docker)
        XCTAssertEqual(AgentFileIconKind.resolve(for: ".env.local"), .env)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "AppDelegate.swift"), .swift)
        XCTAssertEqual(AgentFileIconKind.resolve(for: "README.unknownext"), .generic)

        for kind: AgentFileIconKind in [.typescript, .typescriptTest, .nodePackage, .react, .vite, .vitest, .docker, .generic] {
            let image = AgentFileIconRenderer.image(for: kind, pointSize: 14)
            XCTAssertGreaterThan(image.size.width, 0)
            XCTAssertGreaterThan(image.size.height, 0)
        }
        let shield = AgentFileIconRenderer.shieldImage(pointSize: 12)
        XCTAssertGreaterThan(shield.size.width, 0)
    }

    // MARK: - Command Formatting & Group Header Titles

    func testCommandPresentationAndDynamicGroupHeaders() {
        let readCall = AgentToolCallSnapshot(
            id: "c1",
            title: "Read vitest.config.ts",
            kind: .read,
            status: .completed,
            locations: ["/repo/vitest.config.ts:1-8"]
        )
        let cmdCall = AgentToolCallSnapshot(
            id: "c2",
            title: "Run search captcha references in docs and tests",
            kind: .execute,
            status: .completed,
            rawInput: .object(["command": .string("rg captcha docs tests")]),
            outputText: "docs/auth.md:12"
        )

        let cmdPresentation = AgentToolCallPresentation.format(call: cmdCall)
        guard case let .action(verb, iconKind, summary, showShield, showChevron) = cmdPresentation.style else {
            return XCTFail("Expected action presentation for command")
        }
        XCTAssertEqual(verb, "Ran")
        XCTAssertEqual(iconKind, .search)
        XCTAssertEqual(summary, "search captcha references in docs and tests")
        XCTAssertTrue(showShield)
        XCTAssertTrue(showChevron)

        // While turn is active, group header shows present continuous summary of latest step
        XCTAssertEqual(
            AgentToolCallPresentation.groupHeaderTitle(
                for: [cmdCall, readCall],
                isTurnActive: true,
                isExpanded: false
            ),
            "Reading vitest.config.ts"
        )

        // Multi-line command titles collapse cleanly to a single line
        let multilineCmd = AgentToolCallSnapshot(
            id: "c-multi",
            title: "Run swift -e '\nimport AppKit\nprint(1)\n'",
            kind: .execute,
            status: .inProgress
        )
        let headline = AgentToolCallPresentation.presentContinuousHeadline(for: multilineCmd)
        XCTAssertFalse(headline.contains("\n"))
        XCTAssertFalse(headline.contains("\r"))
        XCTAssertEqual(headline, "Running swift -e ' import AppKit print(1) '")

        // When turn completes and group is collapsed, header shows compact summary
        XCTAssertEqual(
            AgentToolCallPresentation.groupHeaderTitle(for: [cmdCall, readCall], isTurnActive: false, isExpanded: false),
            "Analyzed 1 file, ran 1 command"
        )

        // Live summary tracks in-progress step and falls back to Working…
        let emptyActiveTurn = AgentTurn(id: "t-empty", userText: "Hi", status: .running, items: [])
        XCTAssertEqual(AgentToolCallPresentation.liveActivitySummary(for: emptyActiveTurn), "Working…")

        let thinkingTurn = AgentTurn(
            id: "t-think",
            userText: "Hi",
            status: .running,
            items: [.thinking(id: "th-1", text: "Planning", isStreaming: true)]
        )
        XCTAssertEqual(AgentToolCallPresentation.liveActivitySummary(for: thinkingTurn), "Thinking…")

        let toolTurn = AgentTurn(
            id: "t-tool",
            userText: "Hi",
            status: .running,
            items: [.toolCall(cmdCall), .toolCall(readCall)]
        )
        XCTAssertEqual(AgentToolCallPresentation.liveActivitySummary(for: toolTurn), "Reading vitest.config.ts")

        let streamingReplyTurn = AgentTurn(
            id: "t-prose",
            userText: "Hi",
            status: .running,
            items: [
                .toolCall(readCall),
                .assistantText(id: "txt-1", text: "Here is the summary", isStreaming: true),
            ]
        )
        XCTAssertEqual(AgentToolCallPresentation.liveActivitySummary(for: streamingReplyTurn), "Working…")

        let doneTurn = AgentTurn(
            id: "t-done",
            userText: "Hi",
            status: .completed(.endTurn),
            items: [.toolCall(readCall)]
        )
        XCTAssertNil(AgentToolCallPresentation.liveActivitySummary(for: doneTurn))
    }

    // MARK: - Timeline Flattening & Grouping

    func testFlattenGroupsContiguousToolCallsAndThinkingWithoutSplittingOnThought() {
        let approvalRequest = AgentApprovalRequest(
            id: "req-1",
            toolCallID: "tc-2",
            title: "list root and docs directories",
            detail: "ls -la . docs",
            kind: .execute,
            options: [AgentApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce)]
        )
        let turn = AgentTurn(
            id: "turn-1",
            userText: "Audit env checks",
            status: .running,
            items: [
                .toolCall(AgentToolCallSnapshot(id: "tc-1", title: "Read purchase.server.ts", kind: .read, status: .completed, locations: ["/repo/purchase.server.ts:1-60"])),
                .thinking(id: "th-1", text: "Need to inspect directory structure next.", isStreaming: false, startedAt: nil, durationSeconds: 28),
                .toolCall(AgentToolCallSnapshot(id: "tc-2", title: "list root and docs directories", kind: .execute, status: .completed, rawInput: .object(["command": .string("ls")]))),
                .approval(request: approvalRequest, resolution: .selected(optionID: "allow")),
                .thinking(id: "th-2", text: "Now check vitest config.", isStreaming: false, startedAt: nil, durationSeconds: 9),
                .toolCall(AgentToolCallSnapshot(id: "tc-3", title: "Read vitest.config.ts", kind: .read, status: .completed, locations: ["/repo/vitest.config.ts:1-8"])),
                .assistantText(id: "txt-1", text: "Checking build configuration next.", isStreaming: false),
                .toolCall(AgentToolCallSnapshot(id: "tc-4", title: "Read Dockerfile", kind: .read, status: .inProgress, locations: ["/repo/Dockerfile:1-28"])),
            ]
        )

        let rows = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [])
        let hasTurnStatusRow = rows.contains {
            if case .turnStatus = $0 { return true }
            return false
        }
        XCTAssertFalse(hasTurnStatusRow, "Active turn with work items must not append a trailing Working… status row")

        let headers = rows.compactMap { row -> (String, String, Bool, Bool, Int)? in
            if case let .activityGroupHeader(id, title, isActive, isExpanded, indentLevel) = row {
                return (id, title, isActive, isExpanded, indentLevel)
            }
            return nil
        }

        XCTAssertEqual(headers.count, 2, "Only intermediate assistant text splits activity groups; thinking stays inside")
        XCTAssertEqual(headers[0].0, "activity:turn-1:tc-1")
        XCTAssertEqual(headers[0].1, "Analyzed 2 files, ran 1 command")
        XCTAssertFalse(headers[0].2, "Earlier group before prose is not active")
        XCTAssertFalse(headers[0].3, "Earlier completed segment collapses by default")

        XCTAssertEqual(headers[1].0, "activity:turn-1:tc-4")
        XCTAssertEqual(headers[1].1, "Reading Dockerfile")
        XCTAssertTrue(headers[1].2, "Trailing group in an active turn carries active state")
        XCTAssertFalse(headers[1].3, "Active activity group defaults to collapsed")

        // Expanding both groups flattens each step into its own virtualized `.activityStep` row
        let expandedRows = AgentTimelineRow.flatten(
            turns: [turn],
            expandedRowIDs: ["activity:turn-1:tc-1", "activity:turn-1:tc-4"]
        )
        let firstGroupSteps = expandedRows.compactMap { row -> (String, Bool)? in
            if case let .activityStep(_, groupID, step, isApproved, _, _, false) = row,
               groupID == "activity:turn-1:tc-1" {
                return (step.id, isApproved)
            }
            return nil
        }
        XCTAssertEqual(
            firstGroupSteps.map(\.0),
            ["tool:tc-1", "th-1", "tool:tc-2", "th-2", "tool:tc-3"],
            "Thinking steps and selected approval stay absorbed inside the contiguous segment"
        )
        XCTAssertEqual(firstGroupSteps.filter(\.1).map(\.0), ["tool:tc-2"])

        let trailingSteps = expandedRows.compactMap { row -> String? in
            if case let .activityStep(_, groupID, step, _, _, _, false) = row,
               groupID == "activity:turn-1:tc-4" {
                return step.id
            }
            return nil
        }
        XCTAssertEqual(trailingSteps, ["tool:tc-4"])

        // Pure empty active turn (just sent message, no items yet) shows Working… placeholder
        let freshTurn = AgentTurn(id: "turn-fresh", userText: "Hello", status: .running, items: [])
        let freshRows = AgentTimelineRow.flatten(turns: [freshTurn], expandedRowIDs: [])
        XCTAssertEqual(freshRows.count, 2)
        if case .turnStatus("status:turn-fresh", .running) = freshRows[1] {
            // expected
        } else {
            XCTFail("Expected Working… status row while awaiting first event")
        }
    }

    func testCompletedMultiSegmentTurnWrapsWorkUnderWorkedForHeaderAndKeepsFinalReplyOutside() {
        let start = Date(timeIntervalSince1970: 1_000)
        let end = start.addingTimeInterval(9 * 60 + 12) // 9m 12s -> "Worked for 9m"
        let turn = AgentTurn(
            id: "turn-multi",
            userText: "Refactor admin shell",
            status: .completed(.endTurn),
            items: [
                .thinking(id: "th-1", text: "Plan changes", isStreaming: false, startedAt: nil, durationSeconds: 23),
                .toolCall(AgentToolCallSnapshot(id: "tc-1", title: "Read shell.tsx", kind: .read, status: .completed, locations: ["/repo/shell.tsx:1-40"])),
                .toolCall(AgentToolCallSnapshot(id: "tc-2", title: "Edit shell.tsx", kind: .edit, status: .completed, locations: ["/repo/shell.tsx"])),
                .assistantText(id: "txt-mid", text: "正在完成生产构建校验，构建完成后立即汇总结果。", isStreaming: false),
                .toolCall(AgentToolCallSnapshot(id: "tc-3", title: "Run verify Effect is excluded from client bundle", kind: .execute, status: .completed, rawInput: .object(["command": .string("pnpm verify")]))),
                .assistantText(id: "txt-final", text: "已按 Admin 风格重构了用户登录后的管理界面。", isStreaming: false),
            ],
            startedAt: start,
            finishedAt: end
        )

        // Default collapsed state: outer Worked for 9m header + final reply outside + turn footer
        let collapsed = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [])
        XCTAssertEqual(collapsed.count, 4)
        guard case .userMessage = collapsed[0] else { return XCTFail("Expected user message") }
        guard case let .turnWorkHeader(workID, title, isExpanded) = collapsed[1] else {
            return XCTFail("Expected outer turnWorkHeader, got \(collapsed[1])")
        }
        XCTAssertEqual(workID, "work:turn-multi")
        XCTAssertEqual(title, "Worked for 9m")
        XCTAssertFalse(isExpanded)
        guard case let .markdownProse(_, finalSource, true, finalIndent) = collapsed[2] else {
            return XCTFail("Expected final reply outside work group")
        }
        XCTAssertEqual(finalSource, "已按 Admin 风格重构了用户登录后的管理界面。")
        XCTAssertEqual(finalIndent, 0)
        guard case let .turnFooter(_, footerTurnID, footerCopyText, footerTime, _) = collapsed[3] else {
            return XCTFail("Expected turnFooter after final reply, got \(collapsed[3])")
        }
        XCTAssertEqual(footerTurnID, "turn-multi")
        XCTAssertEqual(footerTime, end)
        XCTAssertFalse(footerCopyText.contains("Inspect existing files"))
        XCTAssertFalse(footerCopyText.contains("Read MainView.swift"))

        // Expanded outer work group reveals indented segments + intermediate prose + turn footer
        let expanded = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [workID])
        XCTAssertEqual(expanded.count, 7)
        guard case .turnWorkHeader("work:turn-multi", "Worked for 9m", true) = expanded[1] else {
            return XCTFail("Expected expanded turnWorkHeader")
        }
        guard case let .activityGroupHeader(seg1ID, seg1Title, false, seg1Expanded, seg1Indent) = expanded[2] else {
            return XCTFail("Expected first indented activity segment header")
        }
        XCTAssertEqual(seg1ID, "activity:turn-multi:th-1")
        XCTAssertEqual(seg1Title, "Analyzed 1 file, edited 1 file")
        XCTAssertFalse(seg1Expanded, "Inner segments start collapsed when outer group expands")
        XCTAssertEqual(seg1Indent, 1)

        guard case let .markdownProse(_, midSource, true, midIndent) = expanded[3] else {
            return XCTFail("Expected indented intermediate narration")
        }
        XCTAssertEqual(midSource, "正在完成生产构建校验，构建完成后立即汇总结果。")
        XCTAssertEqual(midIndent, 1)

        // Single completed step inside an expanded multi-segment turn renders directly as one `.activityStep`
        guard case let .activityStep(_, _, seg2Step, _, seg2Expanded, seg2Indent, true) = expanded[4] else {
            return XCTFail("Expected second indented direct activity step")
        }
        XCTAssertEqual(seg2Step.id, "tool:tc-3")
        XCTAssertFalse(seg2Expanded)
        XCTAssertEqual(seg2Indent, 1)

        guard case let .markdownProse(_, finalSource2, true, finalIndent2) = expanded[5] else {
            return XCTFail("Expected final reply at indent 0")
        }
        XCTAssertEqual(finalSource2, "已按 Admin 风格重构了用户登录后的管理界面。")
        XCTAssertEqual(finalIndent2, 0)
    }

    func testCompletedSingleSegmentTurnMergesWorkedForTitleWithoutDoubleNesting() {
        let start = Date(timeIntervalSince1970: 2_000)
        let end = start.addingTimeInterval(42)
        let turn = AgentTurn(
            id: "turn-single",
            userText: "Inspect table view",
            status: .completed(.endTurn),
            items: [
                .thinking(id: "th-1", text: "Check scroll insets", isStreaming: false, startedAt: nil, durationSeconds: 12),
                .toolCall(AgentToolCallSnapshot(id: "tc-1", title: "Read AgentTimelineTableView.swift", kind: .read, status: .completed, locations: ["/repo/AgentTimelineTableView.swift:1-80"])),
                .assistantText(id: "txt-final", text: "Looks good.", isStreaming: false),
            ],
            startedAt: start,
            finishedAt: end
        )

        let rows = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [])
        XCTAssertEqual(rows.count, 4, "Single-segment completed turn avoids redundant outer turnWorkHeader")
        guard case let .activityGroupHeader(groupID, title, false, isExpanded, indentLevel) = rows[1] else {
            return XCTFail("Expected single merged activityGroupHeader")
        }
        guard case let .turnFooter(_, "turn-single", singleCopyText, singleTime, _) = rows[3] else {
            return XCTFail("Expected turnFooter as final row")
        }
        XCTAssertEqual(singleCopyText, "Looks good.")
        XCTAssertEqual(singleTime, end)
        XCTAssertEqual(groupID, "activity:turn-single:th-1")
        XCTAssertEqual(title, "Worked for 42s")
        XCTAssertFalse(isExpanded)
        XCTAssertEqual(indentLevel, 0)

        let expandedSingle = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [groupID])
        let stepIDs = expandedSingle.compactMap { row -> String? in
            if case let .activityStep(_, gID, step, _, _, _, false) = row, gID == groupID {
                return step.id
            }
            return nil
        }
        XCTAssertEqual(stepIDs, ["th-1", "tool:tc-1"])
    }

    func testPureSingleThinkingTurnStaysLightweightThinkingRow() {
        let turn = AgentTurn(
            id: "turn-thought-only",
            userText: "2+2?",
            status: .completed(.endTurn),
            items: [
                .thinking(id: "th-only", text: "Simple arithmetic.", isStreaming: false, startedAt: nil, durationSeconds: 3),
                .assistantText(id: "txt-only", text: "4", isStreaming: false),
            ]
        )

        let rows = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [])
        XCTAssertEqual(rows.count, 4)
        guard case let .thinking("th-only", "Simple arithmetic.", false, duration, false, 0) = rows[1] else {
            return XCTFail("Expected standalone thinking row, got \(rows[1])")
        }
        XCTAssertEqual(duration, 3)
        guard case .turnFooter(_, "turn-thought-only", "4", _, _) = rows[3] else {
            return XCTFail("Expected turnFooter copying only final answer without thinking")
        }
    }

    func testDurationFormatterAndLegacyThinkingPersistenceDecoding() throws {
        XCTAssertEqual(AgentDurationFormatter.format(0.2), "1s")
        XCTAssertEqual(AgentDurationFormatter.format(9.2), "9s")
        XCTAssertEqual(AgentDurationFormatter.format(28), "28s")
        XCTAssertEqual(AgentDurationFormatter.format(60), "1m")
        XCTAssertEqual(AgentDurationFormatter.format(75), "1m 15s")
        XCTAssertEqual(AgentDurationFormatter.format(540), "9m")
        XCTAssertEqual(AgentDurationFormatter.format(558), "9m")
        XCTAssertEqual(AgentDurationFormatter.format(3660), "1h 1m")

        XCTAssertEqual(AgentDurationFormatter.thinkingTitle(isStreaming: true, durationSeconds: nil), "Thinking…")
        XCTAssertEqual(AgentDurationFormatter.thinkingTitle(isStreaming: false, durationSeconds: 28), "Thought for 28s")
        XCTAssertEqual(AgentDurationFormatter.thinkingTitle(isStreaming: false, durationSeconds: nil), "Thought")

        // Legacy persisted thinking JSON without `durationSeconds` must decode cleanly
        let legacyJSON = #"{"thinking":{"id":"th-legacy","text":"old thought"}}"#
        let decodedLegacy = try JSONDecoder().decode(PersistedTimelineItem.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy, .thinking(id: "th-legacy", text: "old thought", durationSeconds: nil))

        // Round-trip with durationSeconds preserves timing
        let timed: PersistedTimelineItem = .thinking(id: "th-timed", text: "new thought", durationSeconds: 19.5)
        let encoded = try JSONEncoder().encode(timed)
        let decodedTimed = try JSONDecoder().decode(PersistedTimelineItem.self, from: encoded)
        XCTAssertEqual(decodedTimed, timed)
    }

    // MARK: - Virtualized Activity Rows, Sticky Header & Live Jump Pill

    @MainActor
    func testVirtualizedActivityGroupStickyHeaderAndLiveJumpToBottomPill() throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 720, height: 420))
        hostWindow.contentView = host

        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp")
        state.beginUserTurn(turnID: "t-long", text: "Audit the whole codebase")
        for i in 1...30 {
            state.apply(.toolCallStarted(
                turnID: "t-long",
                call: AgentToolCallSnapshot(
                    id: "tc-\(i)",
                    title: "Read file\(i).swift",
                    kind: .read,
                    status: i == 30 ? .inProgress : .completed,
                    locations: ["/repo/Sources/file\(i).swift:1-40"]
                )
            ))
        }

        host.composerView.update(state: state)
        host.timelineView.update(state: state, immediate: true)
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        // Default collapsed: 2 rows (userMessage + activityGroupHeader), no sticky header
        let scrollView = try XCTUnwrap(
            host.timelineView.subviews.first { $0 is NSScrollView } as? NSScrollView
        )
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        XCTAssertEqual(tableView.numberOfRows, 2)
        XCTAssertFalse(host.timelineView.isStickyActivityHeaderVisible)

        // Expand the activity group: all 30 steps become virtualized NSTableView rows
        let groupID = "activity:t-long:tc-1"
        host.timelineView.setRowExpanded(true, rowID: groupID)
        host.timelineView.layoutSubtreeIfNeeded()
        tableView.layoutSubtreeIfNeeded()
        XCTAssertEqual(tableView.numberOfRows, 32, "1 user row + 1 header row + 30 virtualized step rows")

        // When scrolled to bottom inside the 30-step expanded group, header row is off-screen above
        // so the sticky activity header locks below topDockInset with live summary
        host.timelineView.scrollToBottom(animated: false)
        XCTAssertTrue(host.timelineView.isStickyActivityHeaderVisible)
        XCTAssertTrue(host.timelineView.stickyActivityHeaderUsesFrostedGlass)
        XCTAssertEqual(host.timelineView.stickyActivityHeaderGroupID, groupID)
        XCTAssertTrue(host.timelineView.stickyActivityHeaderTitle.hasPrefix("Reading file30.swift"))
        XCTAssertEqual(host.timelineView.stickyActivityHeaderFrame.minY, host.timelineView.topDockInset, accuracy: 0.5)
        XCTAssertFalse(host.timelineView.isJumpToBottomVisible)

        // Scrolling back to the very top hides sticky header and shows live summary on jump-to-bottom pill
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: -host.timelineView.topDockInset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertFalse(host.timelineView.isStickyActivityHeaderVisible)
        XCTAssertTrue(host.timelineView.isJumpToBottomVisible)
        if #available(macOS 26.0, *) {
            XCTAssertTrue(host.timelineView.jumpToBottomUsesLiquidGlass)
            XCTAssertFalse(host.timelineView.jumpToBottomUsesFrostedGlass)
        } else {
            XCTAssertTrue(host.timelineView.jumpToBottomUsesFrostedGlass)
            XCTAssertFalse(host.timelineView.jumpToBottomUsesLiquidGlass)
        }
        XCTAssertEqual(
            host.timelineView.jumpToBottomCornerRadius,
            host.timelineView.jumpToBottomFrame.height / 2,
            accuracy: 0.5,
            "Jump-to-bottom pill corner radius should match a capsule"
        )
        XCTAssertEqual(
            host.timelineView.jumpToBottomFrame.midX,
            host.timelineView.bounds.midX,
            accuracy: 1.0,
            "Jump-to-bottom pill should be horizontally centered in the timeline"
        )
        XCTAssertEqual(host.timelineView.jumpToBottomTitle, "↓ Reading file30.swift")
        XCTAssertTrue(host.timelineView.isJumpToBottomShimmerActive)

        // Completing the turn switches jump-to-bottom pill back to static "↓ Latest"
        state.apply(.toolCallUpdated(
            turnID: "t-long",
            callID: "tc-30",
            title: nil,
            kind: nil,
            status: .completed,
            locations: nil,
            rawInput: nil,
            outputText: nil,
            diffs: nil
        ))
        state.apply(.turnCompleted(turnID: "t-long", stopReason: .endTurn, usage: nil))
        host.timelineView.update(state: state, immediate: true)
        XCTAssertEqual(host.timelineView.jumpToBottomTitle, "↓ Latest")
        XCTAssertFalse(host.timelineView.isJumpToBottomShimmerActive)
        XCTAssertEqual(
            host.timelineView.jumpToBottomFrame.midX,
            host.timelineView.bounds.midX,
            accuracy: 1.0,
            "Jump-to-bottom pill should remain centered when its title width changes"
        )
    }

    // MARK: - User Message Image Thumbnails & Lightbox Preview

    func testUserImageExtractorStripsQuotedAndRelativeImageMentionsOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("santty-img-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let spacedDir = dir.appendingPathComponent("Clean Shot")
        try FileManager.default.createDirectory(at: spacedDir, withIntermediateDirectories: true)
        let img1 = spacedDir.appendingPathComponent("CleanShot 2026-12-06.png")
        let swiftFile = dir.appendingPathComponent("Example.swift")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img1)
        try Data("let x = 1".utf8).write(to: swiftFile)

        let rawText = """
        @"\(img1.path)" @Example.swift
        本地开发模式下 disable 人机验证
        """
        let extracted = AgentUserImageExtractor.extract(from: rawText, workingDirectory: dir.path)
        XCTAssertEqual(extracted.imagePaths, [img1.standardizedFileURL.path])
        XCTAssertEqual(extracted.cleanedText, "@Example.swift\n本地开发模式下 disable 人机验证")
    }

    @MainActor
    func testPrepareUserSubmissionSeparatesImageThumbnailsFromBubbleText() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("santty-submit-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("shot.png")
        let codeURL = dir.appendingPathComponent("App.swift")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)
        try Data("struct App {}".utf8).write(to: codeURL)

        let attachments = [
            AgentPromptAttachment(url: imgURL, isImage: true),
            AgentPromptAttachment(url: codeURL, isImage: false),
        ]
        let submission = AgentSessionPaneController.prepareUserSubmission(
            trimmedText: "本地开发模式下 disable 人机验证",
            attachments: attachments,
            workingDirectory: dir.path
        )

        XCTAssertEqual(submission.imagePaths, [imgURL.standardizedFileURL.path])
        XCTAssertEqual(submission.displayText, "@App.swift\n本地开发模式下 disable 人机验证")
        XCTAssertFalse(submission.displayText.contains("shot.png"), "Image @path must not clutter the bubble text")
        XCTAssertEqual(submission.wireText, "@shot.png @App.swift\n本地开发模式下 disable 人机验证")
        XCTAssertEqual(submission.resolvedAttachments.count, 2)
    }

    func testPersistedAgentTurnRoundTripsUserImagesAndSupportsLegacyDecode() throws {
        let turn = AgentTurn(
            id: "t-img",
            userText: "Check this screenshot",
            userImages: ["/tmp/a.png", "/tmp/b.jpg"],
            status: .completed(.endTurn)
        )
        let persisted = PersistedAgentTurn(from: turn)
        let encoded = try JSONEncoder().encode(persisted)
        let decoded = try JSONDecoder().decode(PersistedAgentTurn.self, from: encoded)
        let restored = decoded.toDomain(defaultProviderID: .antigravity)

        XCTAssertEqual(restored.userText, "Check this screenshot")
        XCTAssertEqual(restored.userImages, ["/tmp/a.png", "/tmp/b.jpg"])

        // Legacy persisted turn without `userImages` key still decodes cleanly
        var dict = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        dict.removeValue(forKey: "userImages")
        let legacyData = try JSONSerialization.data(withJSONObject: dict)
        let legacyDecoded = try JSONDecoder().decode(PersistedAgentTurn.self, from: legacyData)
        XCTAssertEqual(legacyDecoded.toDomain(defaultProviderID: .antigravity).userImages, [])
    }

    @MainActor
    private func samplePNG() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 16,
            pixelsHigh: 16,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    @MainActor
    func testOutputImagesPreserveProseGroupNeighborsAndOpenOnlyThisTurn() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = try samplePNG()
        for name in ["before shot.png", "after.png", "other.png", "mid.png", "input.png"] {
            try data.write(to: dir.appendingPathComponent(name))
        }
        let state = AgentThreadState(providerID: .codex, workingDirectory: dir.path)
        state.beginUserTurn(turnID: "old", text: "Previous")
        state.apply(.textDelta(turnID: "old", itemID: "1", delta: "[Other](other.png)"))
        state.apply(.turnCompleted(turnID: "old", stopReason: .endTurn, usage: nil))
        state.beginUserTurn(turnID: "new", text: "Compare", imagePaths: [dir.appendingPathComponent("input.png").path])
        state.apply(.textDelta(turnID: "new", itemID: "mid", delta: "![Progress](mid.png)"))
        state.apply(.thinkingDelta(turnID: "new", itemID: "thought", delta: "Thinking"))
        let reply = "已修复。 **[修复前](before%20shot.png)** · ![修复后](after.png)\n\n[另一张](before%20shot.png)\n\n验证通过。"
        state.apply(.textDelta(turnID: "new", itemID: "1", delta: reply))
        state.apply(.turnCompleted(turnID: "new", stopReason: .endTurn, usage: nil))
        let result = AgentTimelineRow.flattenWithTurnAnchors(
            turns: state.turns, expandedRowIDs: [], outputImages: AgentOutputImageResolver(workingDirectory: dir.path)
        )
        let index = try XCTUnwrap(result.turnAnchors.last?.rowRange.first { row in
            if case .outputImages = result.rows[row] { return true }
            return false
        })
        guard case .markdownProse(_, "已修复。", _, _) = result.rows[index - 1],
              case let .outputImages(_, images, _) = result.rows[index],
              case .markdownProse(_, "验证通过。", _, _) = result.rows[index + 1] else {
            return XCTFail("Expected a single inline group between the surrounding paragraphs")
        }
        XCTAssertEqual(images.map(\.caption), ["修复前", "修复后", "另一张"])
        for anchor in result.turnAnchors {
            XCTAssertEqual(Set(result.rows[anchor.rowRange].map(\.id)).count, anchor.rowRange.count)
        }
        XCTAssertTrue(AgentTimelineRow.copyableAssistantText(for: state.turns[1]).contains(reply))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 680),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let timeline = AgentTimelineTableView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        window.contentView = timeline
        timeline.update(state: state, immediate: true)
        timeline.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(timeline.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: true) as? AgentOutputImagesCellView)
        cell.layoutSubtreeIfNeeded()
        let tiles = cell.subviews.compactMap { $0 as? AgentImageThumbnailTile }
        XCTAssertEqual(tiles.count, 3)
        XCTAssertEqual(Set(tiles.map { $0.frame.minY }).count, 1)
        defer { AgentImagePreviewController.shared.dismiss() }
        XCTAssertTrue(try XCTUnwrap(tiles.dropFirst().first).accessibilityPerformPress())
        let panel = try XCTUnwrap(window.childWindows?.first?.contentView)
        panel.layoutSubtreeIfNeeded()
        let sidebar = try XCTUnwrap(panel.subviews.compactMap { $0 as? NSScrollView }.first)
        let strip = try XCTUnwrap(sidebar.documentView).subviews.compactMap { $0 as? AgentImageThumbnailTile }
        XCTAssertEqual(strip.map { $0.accessibilityLabel() }, ["input.png", "Progress", "修复前", "修复后"])
        XCTAssertEqual(strip.filter(\.isSelected).first?.accessibilityLabel(), "修复后")
        XCTAssertTrue(try XCTUnwrap(strip.first).accessibilityPerformPress())
        XCTAssertEqual(strip.filter(\.isSelected).first?.accessibilityLabel(), "input.png")
        AgentImagePreviewController.shared.step(by: 1)
        XCTAssertEqual(strip.filter(\.isSelected).first?.accessibilityLabel(), "Progress")

        let height = AgentOutputImagesCellView.requiredHeight(count: 3, width: 420, typography: .default, indentLevel: 0)
        cell.frame.size = NSSize(width: 420, height: height)
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(Set(tiles.map { $0.frame.minY }).count, 2)
        XCTAssertTrue(tiles.allSatisfy { cell.bounds.contains($0.frame) })

        timeline.isRemote = true
        timeline.update(state: state, immediate: true)
        XCTAssertEqual(table.numberOfRows, AgentTimelineRow.flatten(turns: state.turns, expandedRowIDs: []).count)
    }

    func testOutputImagesLeaveCodeMissingFilesAndWebLinksAlone() {
        let text = "[Missing](absent.png) [web](https://example.org/a.png) `[example](a.png)`\n\n```\n![demo](a.png)\n```"
        let turn = AgentTurn(id: "a", userText: "", items: [.assistantText(id: "1", text: text, isStreaming: true)])
        let original = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [])
        let local = AgentTimelineRow.flattenWithTurnAnchors(
            turns: [turn], expandedRowIDs: [], outputImages: AgentOutputImageResolver(workingDirectory: "/absent")
        )
        XCTAssertEqual(local.rows, original)
    }

    @MainActor
    func testUserMessageCellHeightsAndLightboxDismissesOnEscape() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("santty-preview-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create a real 16x16 PNG image on disk
        let imgURL = dir.appendingPathComponent("sample.png")
        let pngData = try samplePNG()
        try pngData.write(to: imgURL)

        let textOnlyHeight = AgentUserMessageCellView.requiredHeight(
            text: "本地开发模式下 disable 人机验证",
            imagePaths: [],
            width: 640,
            typography: .default
        )
        let withImageHeight = AgentUserMessageCellView.requiredHeight(
            text: "本地开发模式下 disable 人机验证",
            imagePaths: [imgURL.path],
            width: 640,
            typography: .default
        )
        let imageOnlyHeight = AgentUserMessageCellView.requiredHeight(
            text: "",
            imagePaths: [imgURL.path],
            width: 640,
            typography: .default
        )

        XCTAssertGreaterThan(withImageHeight, textOnlyHeight + 60)
        XCTAssertGreaterThan(imageOnlyHeight, 76)

        // Flatten handles image-only turn without dropping userMessage row
        let imageOnlyTurn = AgentTurn(id: "t-only-img", userText: "", userImages: [imgURL.path], status: .completed(.endTurn))
        let rows = AgentTimelineRow.flatten(turns: [imageOnlyTurn], expandedRowIDs: [])
        XCTAssertEqual(rows.count, 2)
        guard case .turnFooter(_, "t-only-img", "", _, true) = rows.last else {
            return XCTFail("Image-only turns can fork without offering empty reply text to copy")
        }
        if case let .userMessage(_, text, paths, _) = rows[0] {
            XCTAssertEqual(text, "")
            XCTAssertEqual(paths, [imgURL.path])
        } else {
            XCTFail("Expected userMessage row for image-only turn")
        }

        // Lightbox presents over a window and dismisses cleanly on Esc
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        var dismissed = false
        AgentImagePreviewController.shared.present(
            imagePaths: [imgURL.path],
            initialIndex: 0,
            in: hostWindow,
            onDismiss: { dismissed = true }
        )
        XCTAssertTrue(AgentImagePreviewController.shared.isPresented)

        let escEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: hostWindow.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        hostWindow.childWindows?.first?.keyDown(with: escEvent)
        XCTAssertFalse(AgentImagePreviewController.shared.isPresented)
        XCTAssertTrue(dismissed)
    }

    // MARK: - Full-Height Timeline + Frosted Glass Composer Overlay

    @MainActor
    func testTimelineExtendsToPaneBottomWithComposerInsetAndWithinWindowGlass() {
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 1000, height: 640))
        host.layoutSubtreeIfNeeded()

        let expectedContent = host.bounds.insetBy(dx: 2, dy: 2)
        XCTAssertEqual(host.timelineView.frame, expectedContent, "Timeline should extend all the way to the pane bottom")
        XCTAssertEqual(host.composerView.frame.maxY, expectedContent.maxY)
        XCTAssertEqual(
            host.timelineView.bottomDockInset,
            ceil(host.composerView.frame.height),
            "Timeline dock inset should track composer height"
        )
        XCTAssertEqual(
            host.timelineView.bottomContentInset,
            ceil(host.composerView.frame.height) + host.timelineView.bottomScrollPadding,
            "Timeline scroll inset should reserve composer height plus bottom breathing padding"
        )

        // Composer card uses within-window frosted material strictly inside its rounded border (no NSGlassEffectView)
        let glassView = host.composerView.composerCardAnchorView.subviews.first { $0 is NSVisualEffectView } as? NSVisualEffectView
        XCTAssertNotNil(glassView)
        XCTAssertEqual(glassView?.blendingMode, .withinWindow)
        XCTAssertEqual(glassView?.state, .active)

        // Timeline reading column sits symmetrically inside Composer's outer card width so
        // scrolling content clears Composer's rounded top corners cleanly on both sides.
        let composerCol = AgentColumnMetrics.columnFrame(in: 1000, typography: .default)
        let timelineCol = AgentColumnMetrics.timelineColumnFrame(in: 1000, typography: .default)
        XCTAssertEqual(timelineCol.x, composerCol.x + AgentColumnMetrics.timelineHorizontalInset, accuracy: 0.5)
        XCTAssertEqual(
            timelineCol.width,
            composerCol.width - AgentColumnMetrics.timelineHorizontalInset * 2,
            accuracy: 0.5
        )
        let narrowComposerCol = AgentColumnMetrics.columnFrame(in: 420, typography: .default)
        let narrowTimelineCol = AgentColumnMetrics.timelineColumnFrame(in: 420, typography: .default)
        XCTAssertEqual(narrowTimelineCol.x, narrowComposerCol.x + AgentColumnMetrics.timelineHorizontalInset, accuracy: 0.5)
        XCTAssertEqual(
            narrowTimelineCol.x + narrowTimelineCol.width,
            narrowComposerCol.x + narrowComposerCol.width - AgentColumnMetrics.timelineHorizontalInset,
            accuracy: 0.5
        )

        // Transparent side margin outside the centered composer card passes hit-tests through to the timeline
        let leftMarginPoint = NSPoint(x: 10, y: host.composerView.frame.midY)
        XCTAssertNil(host.composerView.hitTest(leftMarginPoint))
        let centerCardPoint = NSPoint(x: host.bounds.midX, y: host.composerView.frame.midY)
        XCTAssertNotNil(host.composerView.hitTest(centerCardPoint))

        // Docking an approval card inside Composer's darker outer layer expands Composer and bottom scroll inset
        let composerHeightBeforeApproval = host.composerView.frame.height
        let approval = AgentApprovalRequest(
            id: "req-glass",
            toolCallID: "tc-glass",
            title: "Run tests",
            detail: "swift test",
            kind: .execute,
            options: [AgentApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce)]
        )
        host.approvalPanelView.update(pendingApprovals: [approval])
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(host.timelineView.frame, expectedContent)
        XCTAssertTrue(host.approvalPanelView.superview === host.composerView.overlayCardAnchorView)
        XCTAssertFalse(host.approvalPanelView.isHidden)
        XCTAssertGreaterThan(host.approvalPanelView.frame.height, 0)
        let approvalInHost = host.convert(host.approvalPanelView.bounds, from: host.approvalPanelView)
        let composerCardInHost = host.convert(host.composerView.composerCardAnchorView.bounds, from: host.composerView.composerCardAnchorView)
        XCTAssertLessThanOrEqual(approvalInHost.maxY, composerCardInHost.minY)
        XCTAssertGreaterThan(host.composerView.frame.height, composerHeightBeforeApproval)
        XCTAssertEqual(
            host.timelineView.bottomDockInset,
            ceil(host.composerView.frame.height)
        )
        XCTAssertEqual(
            host.timelineView.bottomContentInset,
            ceil(host.composerView.frame.height) + host.timelineView.bottomScrollPadding
        )
    }

    @MainActor
    func testTimelineVerticalScrollerSpansFullHeightToComposerBottom() throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        hostWindow.contentView = host

        let state = AgentThreadState(
            threadID: UUID(),
            providerID: .codex,
            workingDirectory: "/tmp"
        )
        for index in 0..<25 {
            state.beginUserTurn(turnID: "turn-\(index)", text: "Message \(index) with enough text to scroll past the viewport")
            state.apply(.textDelta(turnID: "turn-\(index)", itemID: "item-\(index)", delta: "Reply \(index)\nLine 2\nLine 3"))
            state.apply(.turnCompleted(turnID: "turn-\(index)", stopReason: .endTurn, usage: nil))
        }
        host.timelineView.update(state: state, immediate: true)
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        host.timelineView.scrollToBottom(animated: false)
        hostWindow.layoutIfNeeded()

        let scrollView = try XCTUnwrap(
            host.timelineView.subviews.first { $0 is NSScrollView } as? NSScrollView
        )
        let scroller = try XCTUnwrap(scrollView.verticalScroller)

        let expectedInset = host.timelineView.bottomContentInset
        XCTAssertGreaterThan(expectedInset, 0)
        XCTAssertEqual(scrollView.contentInsets.bottom, expectedInset, accuracy: 0.5)
        XCTAssertEqual(scrollView.scrollerInsets.bottom, -expectedInset, accuracy: 0.5)
        XCTAssertFalse(scroller.isHidden)
        XCTAssertEqual(
            scroller.frame.maxY,
            scrollView.bounds.maxY,
            accuracy: 0.5,
            "Vertical scroller should extend all the way to the bottom of the timeline / Composer"
        )
        XCTAssertEqual(scroller.doubleValue, 1.0, accuracy: 0.01)

        // Docking an approval panel expands bottomContentInset without shrinking the vertical scroller track
        let approval = AgentApprovalRequest(
            id: "req-scroller",
            toolCallID: "tc-scroller",
            title: "Run tests",
            detail: "swift test",
            kind: .execute,
            options: [AgentApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce)]
        )
        host.approvalPanelView.update(pendingApprovals: [approval])
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let expandedInset = host.timelineView.bottomContentInset
        XCTAssertGreaterThan(expandedInset, expectedInset)
        XCTAssertEqual(scrollView.contentInsets.bottom, expandedInset, accuracy: 0.5)
        XCTAssertEqual(scrollView.scrollerInsets.bottom, -expandedInset, accuracy: 0.5)
        XCTAssertEqual(
            scroller.frame.maxY,
            scrollView.bounds.maxY,
            accuracy: 0.5,
            "Vertical scroller should remain full-height when approval panel docks above Composer"
        )
    }

    @MainActor
    func testTimelineBottomBlurOverlayAppearsOnlyOnOverlapWithSmoothFadeAndColumnWidth() throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 1000, height: 520))
        hostWindow.contentView = host
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let scrollView = try XCTUnwrap(
            host.timelineView.subviews.first { $0 is NSScrollView } as? NSScrollView
        )

        // 1. Empty timeline -> hidden (opacity 0)
        XCTAssertEqual(host.timelineView.bottomBlurOverlayOpacity, 0, accuracy: 0.001)

        // 2. Short conversation that stops above Composer -> hidden (opacity 0)
        let shortState = AgentThreadState(
            threadID: UUID(),
            providerID: .codex,
            workingDirectory: "/tmp"
        )
        shortState.beginUserTurn(turnID: "short-1", text: "Hello")
        shortState.apply(.textDelta(turnID: "short-1", itemID: "item-1", delta: "Hi there!"))
        shortState.apply(.turnCompleted(turnID: "short-1", stopReason: .endTurn, usage: nil))
        host.timelineView.update(state: shortState, immediate: true)
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()
        XCTAssertEqual(host.timelineView.bottomBlurOverlayOpacity, 0, accuracy: 0.001)

        // 3. Long conversation scrolled to very bottom -> content clears Composer, so hidden
        let longState = AgentThreadState(
            threadID: UUID(),
            providerID: .codex,
            workingDirectory: "/tmp"
        )
        for index in 0..<25 {
            longState.beginUserTurn(turnID: "long-\(index)", text: "Message \(index)")
            longState.apply(.textDelta(turnID: "long-\(index)", itemID: "item-\(index)", delta: "Reply \(index)\nLine 2\nLine 3"))
            longState.apply(.turnCompleted(turnID: "long-\(index)", stopReason: .endTurn, usage: nil))
        }
        host.timelineView.update(state: longState, immediate: true)
        host.layoutSubtreeIfNeeded()
        host.timelineView.scrollToBottom(animated: false)
        hostWindow.layoutIfNeeded()

        XCTAssertEqual(
            host.timelineView.bottomBlurOverlayOpacity,
            0,
            accuracy: 0.001,
            "At the very bottom, content sits above Composer without overlapping"
        )
        XCTAssertFalse(host.timelineView.isBottomFadeMaskActive)

        // Bottom fade mask spans the full clip-view width (past both sides of Composer so no
        // text leaks on either side) while leaving the sibling vertical scroller unmasked.
        let expectedCol = AgentColumnMetrics.columnFrame(
            in: max(120, scrollView.contentSize.width),
            typography: host.timelineView.typography
        )
        let blurFrame = host.timelineView.bottomBlurOverlayFrame
        XCTAssertEqual(blurFrame.minX, 0, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(blurFrame.width, expectedCol.width)
        XCTAssertEqual(blurFrame.maxY, host.timelineView.bounds.maxY, accuracy: 0.5)

        // 4. Scrolling up inside the bottom breathing padding keeps the mask inactive;
        // once content crosses into the Composer dock, fade progresses smoothly proportional to overlap.
        let bottomOriginY = scrollView.contentView.bounds.origin.y
        let pad = host.timelineView.bottomScrollPadding
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, bottomOriginY - pad / 2)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertEqual(host.timelineView.bottomBlurOverlayOpacity, 0, accuracy: 0.001)
        XCTAssertFalse(host.timelineView.isBottomFadeMaskActive)

        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, bottomOriginY - pad - 8)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        let partialOpacity = host.timelineView.bottomBlurOverlayOpacity
        XCTAssertGreaterThan(partialOpacity, 0.05)
        XCTAssertLessThan(partialOpacity, 0.95)
        XCTAssertTrue(host.timelineView.isBottomFadeMaskActive)

        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, bottomOriginY - pad - 16)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        let deeperOpacity = host.timelineView.bottomBlurOverlayOpacity
        XCTAssertGreaterThan(deeperOpacity, partialOpacity)
        XCTAssertLessThan(deeperOpacity, 1.0)

        // 5. Scrolling further up reaches full fade: crisp right up to Composer, softly visible
        // entering Composer's frosted glass, and faded to 0 before the bottom edge gap
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, bottomOriginY - pad - 60)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertEqual(host.timelineView.bottomBlurOverlayOpacity, 1.0, accuracy: 0.001)
        XCTAssertTrue(host.timelineView.isBottomFadeMaskActive)
        let maskAlphas = host.timelineView.bottomFadeMaskColors.map(\.alpha)
        XCTAssertEqual(maskAlphas.count, 7)
        XCTAssertEqual(maskAlphas[0], 1.0, accuracy: 0.001)
        XCTAssertEqual(maskAlphas[1], 1.0, accuracy: 0.001)
        XCTAssertEqual(maskAlphas[2], AgentTimelineTableView.bottomFadeMidAlpha, accuracy: 0.01)
        XCTAssertEqual(maskAlphas[3], AgentTimelineTableView.bottomFadeCardTopAlpha, accuracy: 0.01)
        XCTAssertEqual(maskAlphas[4], AgentTimelineTableView.bottomFadeSettleAlpha, accuracy: 0.01)
        XCTAssertEqual(maskAlphas[5], AgentTimelineTableView.bottomFadeFloorAlpha, accuracy: 0.01)
        XCTAssertEqual(maskAlphas[6], AgentTimelineTableView.bottomFadeFloorAlpha, accuracy: 0.01)
        XCTAssertGreaterThan(maskAlphas[4], 0.0, "Content stays softly visible behind Composer's frosted glass")

        // Hit-testing in the feathered band above Composer (outside the centered jump-to-bottom pill)
        // passes straight through to the timeline
        let featherPointInTimeline = host.convert(
            NSPoint(x: expectedCol.x + 20, y: blurFrame.minY + 4),
            from: host.timelineView
        )
        let hitView = host.timelineView.hitTest(featherPointInTimeline)
        XCTAssertNotNil(hitView)
        XCTAssertTrue(hitView?.isDescendant(of: scrollView) == true)

        // 6. Docking an Approval panel expands the bottom fade zone upward to include Approval
        let frameBeforeApproval = host.timelineView.bottomBlurOverlayFrame
        let approval = AgentApprovalRequest(
            id: "req-blur",
            toolCallID: "tc-blur",
            title: "Run tests",
            detail: "swift test",
            kind: .execute,
            options: [AgentApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce)]
        )
        host.approvalPanelView.update(pendingApprovals: [approval])
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let frameWithApproval = host.timelineView.bottomBlurOverlayFrame
        XCTAssertLessThan(frameWithApproval.minY, frameBeforeApproval.minY)
        XCTAssertEqual(
            frameWithApproval.height - frameBeforeApproval.height,
            ceil(host.approvalPanelView.frame.height) + AgentComposerView.overlaySpacing,
            accuracy: 1.5
        )
        XCTAssertEqual(host.timelineView.bottomBlurOverlayOpacity, 1.0, accuracy: 0.001)

        // Scrolling back to bottom clears the clip-view mask again even with Approval docked
        host.timelineView.scrollToBottom(animated: false)
        hostWindow.layoutIfNeeded()
        XCTAssertEqual(host.timelineView.bottomBlurOverlayOpacity, 0, accuracy: 0.001)
        XCTAssertFalse(host.timelineView.isBottomFadeMaskActive)

        // 7. No extra vibrancy overlay exists inside timelineView (so floating & tiled modes never mismatch)
        let extraVibrancy = host.timelineView.subviews.contains { $0 is NSVisualEffectView }
        XCTAssertFalse(extraVibrancy)
        host.isFloating = true
        host.updateAppearance()
        XCTAssertFalse(host.timelineView.subviews.contains { $0 is NSVisualEffectView })
    }

    // MARK: - Active Status & Summary Text Shimmer

    @MainActor
    func testShimmerActivatesForInProgressStatusThinkingAndActivityAndSuspendsOnDetach() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        hostWindow.contentView = root

        // 1. Notice / Working… cell
        let noticeCell = AgentNoticeCellView(frame: NSRect(x: 0, y: 0, width: 640, height: 28))
        noticeCell.configure(text: "Working…", isError: false, isShimmering: true)
        XCTAssertTrue(noticeCell.isShimmerActive)
        XCTAssertFalse(noticeCell.isShimmerAnimating, "Detached view must not run CoreAnimation ticks")

        root.addSubview(noticeCell)
        noticeCell.layoutSubtreeIfNeeded()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(noticeCell.isShimmerAnimating, "Attached active status must animate shimmer")
        }

        // Detaching immediately stops animation
        noticeCell.removeFromSuperview()
        XCTAssertFalse(noticeCell.isShimmerAnimating)

        // Switching to error/completed turns off shimmer
        root.addSubview(noticeCell)
        noticeCell.configure(text: "✕ Failed", isError: true, isShimmering: true)
        XCTAssertFalse(noticeCell.isShimmerActive)
        XCTAssertFalse(noticeCell.isShimmerAnimating)

        // 2. Thinking cell
        let thinkingCell = AgentThinkingCellView(frame: NSRect(x: 0, y: 0, width: 640, height: 28))
        root.addSubview(thinkingCell)
        thinkingCell.configure(text: "Let me check", isStreaming: true, isExpanded: false)
        thinkingCell.layoutSubtreeIfNeeded()
        XCTAssertTrue(thinkingCell.isShimmerActive)

        thinkingCell.configure(text: "Let me check", isStreaming: false, isExpanded: false)
        XCTAssertFalse(thinkingCell.isShimmerActive)
        XCTAssertFalse(thinkingCell.isShimmerAnimating)

        // 3. Activity group summary header
        let groupHeaderCell = AgentActivityGroupHeaderCellView(frame: NSRect(x: 0, y: 0, width: 640, height: 30))
        root.addSubview(groupHeaderCell)
        groupHeaderCell.configure(
            title: "Reading vitest.config.ts",
            isActive: true,
            isExpanded: false,
            typography: .default
        )
        groupHeaderCell.layoutSubtreeIfNeeded()
        XCTAssertTrue(groupHeaderCell.isHeaderShimmerActive)

        groupHeaderCell.configure(
            title: "Analyzed 1 file",
            isActive: false,
            isExpanded: false,
            typography: .default
        )
        XCTAssertFalse(groupHeaderCell.isHeaderShimmerActive)
        XCTAssertFalse(groupHeaderCell.isHeaderShimmerAnimating)
    }

    @MainActor
    func testDisclosureChevronsUseCenteredRotatedIconAttachments() {
        let font = NSFont.systemFont(ofSize: AgentPaneTypography.default.toolHeaderFontSize, weight: .regular)
        let color = NSColor.white.withAlphaComponent(0.42)

        let collapsed = AgentFileIconRenderer.disclosureChevronAttributedString(
            isExpanded: false,
            font: font,
            color: color
        )
        let expanded = AgentFileIconRenderer.disclosureChevronAttributedString(
            isExpanded: true,
            font: font,
            color: color
        )

        func extractAttachment(_ attributed: NSAttributedString) -> NSTextAttachment? {
            var found: NSTextAttachment?
            attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, _, stop in
                if let attachment = value as? NSTextAttachment {
                    found = attachment
                    stop.pointee = true
                }
            }
            return found
        }

        let collapsedAttachment = try? XCTUnwrap(extractAttachment(collapsed))
        let expandedAttachment = try? XCTUnwrap(extractAttachment(expanded))
        XCTAssertNotNil(collapsedAttachment?.image)
        XCTAssertNotNil(expandedAttachment?.image)
        XCTAssertEqual(collapsedAttachment?.bounds, expandedAttachment?.bounds)
        XCTAssertEqual(collapsedAttachment?.image?.size, expandedAttachment?.image?.size)

        if let bounds = collapsedAttachment?.bounds {
            XCTAssertEqual(bounds.width, bounds.height, accuracy: 0.01)
            let centerY = bounds.origin.y + bounds.height * 0.5
            let targetCenterY = (font.xHeight + font.capHeight) * 0.25
            XCTAssertEqual(centerY, targetCenterY, accuracy: 0.5)
        }

        let thinkingCell = AgentThinkingCellView(frame: NSRect(x: 0, y: 0, width: 640, height: 28))
        thinkingCell.configure(text: "Let me check", isStreaming: false, durationSeconds: 3, isExpanded: false)
        let collapsedButton = thinkingCell.subviews.compactMap { $0 as? NSButton }.first
        XCTAssertNotNil(collapsedButton)
        if let attributed = collapsedButton?.attributedTitle {
            XCTAssertFalse(attributed.string.contains("›"))
            XCTAssertFalse(attributed.string.contains("⌄"))
            XCTAssertNotNil(extractAttachment(attributed))
        }

        thinkingCell.configure(text: "Let me check", isStreaming: false, durationSeconds: 3, isExpanded: true)
        if let attributed = collapsedButton?.attributedTitle {
            XCTAssertFalse(attributed.string.contains("›"))
            XCTAssertFalse(attributed.string.contains("⌄"))
            XCTAssertNotNil(extractAttachment(attributed))
        }
    }

    #if DEBUG
    @MainActor
    func testLargeTimelineReusesHeightsAcrossFocusAndFloating() throws {
        let workspace = WorkspaceViewController()
        workspace.nativeAgentAdapterFactoryForTesting = { _ in nil }
        workspace.debugLoadForTesting()
        let window = NSWindow(contentRect: workspace.view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = workspace.view
        workspace.newAgentSessionPane(nil)
        let other = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.newAgentSessionPane(nil)
        let pane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        let host = try XCTUnwrap(pane.hostView as? AgentSessionHostView)
        let timeline = host.timelineView
        workspace.view.layoutSubtreeIfNeeded()
        for i in 0..<68 {
            let id = "turn-\(i)"
            pane.state.beginUserTurn(turnID: id, text: "Review changes \(i)")
            let text = String(repeating: "Round **\(i)** 复核结果。Check the layout of `file.swift` when switching panes. ", count: 8)
            pane.state.apply(.textDelta(turnID: id, itemID: id, delta: text))
            pane.state.apply(.turnCompleted(turnID: id, stopReason: .endTurn, usage: nil))
        }
        timeline.update(state: pane.state, immediate: true)
        pane.fitToSize()
        let docked = timeline.heightMeasurementsForTesting
        XCTAssertGreaterThan(docked, 0)

        workspace.debugFocusPane(withID: other)
        workspace.debugFocusPane(withID: pane.id)
        pane.fitToSize()
        workspace.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(timeline.heightMeasurementsForTesting, docked)

        workspace.debugToggleFloatingPane()
        workspace.view.layoutSubtreeIfNeeded()
        let floating = timeline.heightMeasurementsForTesting
        let scroll = try XCTUnwrap(timeline.subviews.first { $0 is NSScrollView } as? NSScrollView)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        XCTAssertEqual(floating - docked, table.numberOfRows)

        workspace.debugToggleFloatingPane()
        workspace.view.layoutSubtreeIfNeeded()
        workspace.debugToggleFloatingPane()
        workspace.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(timeline.heightMeasurementsForTesting, floating)
        XCTAssertFalse(host.composerView.embeddedCommandPaletteView.frame.isEmpty)
    }
    #endif

    @MainActor
    func testZoomedNativeAgentRelayoutsTimelineRowsAndChromeAcrossFloatingAndDockedSwitch() throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 760))
        hostWindow.contentView = container

        let controller = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: "/tmp/very-long-workspace-directory-name-for-header-overlap-test",
            adapterFactory: { _ in nil }
        )
        let host = try XCTUnwrap(controller.hostView as? AgentSessionHostView)
        host.frame = NSRect(x: 0, y: 0, width: 1080, height: 700)
        container.addSubview(host)

        let longUserPrompt = String(
            repeating: "Please verify that floating and docked layout switches recalculate wrapped line heights cleanly. ",
            count: 4
        )
        let longAssistantReply = String(
            repeating: "When the pane font is zoomed up and the pane switches between a wide floating panel and a narrower docked split, every timeline row must recalculate its height so text never overlaps adjacent rows. ",
            count: 5
        )
        controller.state.beginUserTurn(turnID: "turn-relayout", text: longUserPrompt)
        controller.state.apply(.textDelta(turnID: "turn-relayout", itemID: "reply-relayout", delta: longAssistantReply))
        controller.state.apply(.turnCompleted(turnID: "turn-relayout", stopReason: .endTurn, usage: nil))
        host.timelineView.update(state: controller.state, immediate: true)

        // Start in wide floating mode and zoom font up to 22pt
        controller.updatePresentation(isFocused: true, isFloating: true)
        host.applyTypography(AgentPaneTypography(baseFontSize: 22))
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let scrollView = try XCTUnwrap(
            host.timelineView.subviews.first { $0 is NSScrollView } as? NSScrollView
        )
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        XCTAssertGreaterThanOrEqual(tableView.numberOfRows, 2)

        let floatingUserHeight = tableView.rect(ofRow: 0).height
        let floatingReplyHeight = tableView.rect(ofRow: 1).height

        // Switch from wide floating (1080pt) to narrower docked split (420pt)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 640)
        controller.updatePresentation(isFocused: true, isFloating: false)
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let dockedUserRect = tableView.rect(ofRow: 0)
        let dockedReplyRect = tableView.rect(ofRow: 1)

        XCTAssertGreaterThan(
            dockedUserRect.height,
            floatingUserHeight + 20,
            "User message row must grow when switching from wide floating to narrow docked at zoomed font"
        )
        XCTAssertGreaterThan(
            dockedReplyRect.height,
            floatingReplyHeight + 40,
            "Assistant markdown row must grow when switching from wide floating to narrow docked at zoomed font"
        )
        XCTAssertLessThanOrEqual(
            dockedUserRect.maxY,
            dockedReplyRect.minY + 0.5,
            "Adjacent timeline rows must never overlap after switching from floating to docked"
        )

        // Verify visible cell internal bubble fits inside its row height
        if let userCell = tableView.view(atColumn: 0, row: 0, makeIfNecessary: false) as? AgentUserMessageCellView,
           let bubble = userCell.subviews.first(where: { !$0.isHidden && $0.layer?.cornerRadius == 16 }) {
            XCTAssertLessThanOrEqual(
                bubble.frame.maxY,
                userCell.bounds.height + 1,
                "User message bubble must fit inside its recalculated row height"
            )
        }

        // Verify header title fits cleanly at narrow docked width with zoomed font
        host.frame = NSRect(x: 0, y: 0, width: 260, height: 500)
        controller.fitToSize()
        hostWindow.layoutIfNeeded()

        if let titleField = host.headerView.subviews.compactMap({ $0 as? NSTextField }).first, !titleField.isHidden {
            XCTAssertLessThanOrEqual(
                titleField.frame.maxX,
                host.headerView.bounds.width,
                "Header title must fit inside header bounds at narrow width with enlarged font"
            )
        }

        // Switch back to wide floating (1080pt) and verify row heights shrink cleanly again
        host.frame = NSRect(x: 0, y: 0, width: 1080, height: 700)
        controller.updatePresentation(isFocused: true, isFloating: true)
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let restoredFloatingUserHeight = tableView.rect(ofRow: 0).height
        let restoredFloatingReplyHeight = tableView.rect(ofRow: 1).height
        XCTAssertEqual(restoredFloatingUserHeight, floatingUserHeight, accuracy: 1.0)
        XCTAssertEqual(restoredFloatingReplyHeight, floatingReplyHeight, accuracy: 1.0)
    }

    func testAgentTurnGitTrackerComputesNetDiffWithoutTouchingRealIndex() async throws {
        let fm = FileManager.default
        let nonGitDir = fm.temporaryDirectory.appendingPathComponent("santty-nongit-\(UUID().uuidString)")
        try fm.createDirectory(at: nonGitDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: nonGitDir) }

        let nonGitBaseline = await AgentTurnGitTracker.captureBaseline(workingDirectory: nonGitDir.path)
        XCTAssertNil(nonGitBaseline, "Non-Git directory must return nil baseline")

        let repoDir = fm.temporaryDirectory.appendingPathComponent("santty-git-turn-\(UUID().uuidString)")
        try fm.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: repoDir) }

        func runGit(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", repoDir.path] + args
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_NAME"] = "Test"
            env["GIT_AUTHOR_EMAIL"] = "test@example.com"
            env["GIT_COMMITTER_NAME"] = "Test"
            env["GIT_COMMITTER_EMAIL"] = "test@example.com"
            process.environment = env
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
            return String(decoding: data, as: UTF8.self)
        }

        _ = try runGit(["init"])
        try "line 1\nline 2\nline 3\n".write(to: repoDir.appendingPathComponent("existing.swift"), atomically: true, encoding: .utf8)
        try "to delete\n".write(to: repoDir.appendingPathComponent("obsolete.txt"), atomically: true, encoding: .utf8)
        try "unchanged\n".write(to: repoDir.appendingPathComponent("roundtrip.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "."])
        _ = try runGit(["commit", "-m", "initial"])

        // Pre-stage a user change before the turn starts; shadow index must NOT alter real staging.
        try "user staged\n".write(to: repoDir.appendingPathComponent("staged.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "staged.txt"])
        let stagedBefore = try runGit(["diff", "--cached", "--name-only"])
        XCTAssertEqual(stagedBefore.trimmingCharacters(in: .whitespacesAndNewlines), "staged.txt")

        let capturedBaseline = await AgentTurnGitTracker.captureBaseline(workingDirectory: repoDir.path)
        let baseline = try XCTUnwrap(capturedBaseline)

        // No changes yet -> nil summary
        let emptySummary = await AgentTurnGitTracker.computeSummary(from: baseline)
        XCTAssertNil(emptySummary)

        // Simulate agent turn edits: modify, add untracked, delete, binary add, and round-trip revert
        try "line 1\nline 2 edited\nline 3\nline 4\n".write(to: repoDir.appendingPathComponent("existing.swift"), atomically: true, encoding: .utf8)
        let subDir = repoDir.appendingPathComponent("Sources")
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "struct NewFeature {}\n".write(to: subDir.appendingPathComponent("Feature.swift"), atomically: true, encoding: .utf8)
        try fm.removeItem(at: repoDir.appendingPathComponent("obsolete.txt"))
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(to: repoDir.appendingPathComponent("icon.bin"))

        // Modify then revert roundtrip.txt within the same turn -> net zero diff
        try "temporary edit\n".write(to: repoDir.appendingPathComponent("roundtrip.txt"), atomically: true, encoding: .utf8)
        try "unchanged\n".write(to: repoDir.appendingPathComponent("roundtrip.txt"), atomically: true, encoding: .utf8)

        let computedSummary = await AgentTurnGitTracker.computeSummary(from: baseline)
        let summary = try XCTUnwrap(computedSummary)
        XCTAssertEqual(summary.fileCount, 4)

        let byPath = Dictionary(uniqueKeysWithValues: summary.files.map { ($0.path, $0) })
        XCTAssertNil(byPath["roundtrip.txt"], "Reverted file must not appear in net turn summary")
        XCTAssertNil(byPath["staged.txt"], "Pre-existing staged file must not appear in turn summary")

        let modified = try XCTUnwrap(byPath["existing.swift"])
        XCTAssertEqual(modified.kind, .modified)
        XCTAssertEqual(modified.addedLines, 2)
        XCTAssertEqual(modified.removedLines, 1)
        XCTAssertFalse(modified.isBinary)
        XCTAssertTrue(modified.unifiedPatch?.contains("+line 2 edited") == true)

        let added = try XCTUnwrap(byPath["Sources/Feature.swift"])
        XCTAssertEqual(added.kind, .added)
        XCTAssertEqual(added.addedLines, 1)
        XCTAssertEqual(added.removedLines, 0)
        XCTAssertTrue(added.unifiedPatch?.contains("+struct NewFeature {}") == true)

        let deleted = try XCTUnwrap(byPath["obsolete.txt"])
        XCTAssertEqual(deleted.kind, .deleted)
        XCTAssertEqual(deleted.addedLines, 0)
        XCTAssertEqual(deleted.removedLines, 1)

        let binary = try XCTUnwrap(byPath["icon.bin"])
        XCTAssertEqual(binary.kind, .added)
        XCTAssertTrue(binary.isBinary)
        XCTAssertNil(binary.unifiedPatch)

        XCTAssertEqual(summary.totalAddedLines, 3)
        XCTAssertEqual(summary.totalRemovedLines, 2)

        // Confirm real Git staging area was never polluted by shadow snapshots
        let stagedAfter = try runGit(["diff", "--cached", "--name-only"])
        XCTAssertEqual(stagedAfter, stagedBefore)
    }

    @MainActor
    func testTurnChangesSummaryShowsFullLabelsWhenWidthAllows() throws {
        let fileName = "AppAppearanceDefaults.swift"
        let summary = AgentTurnChangesSummary(
            files: [AgentTurnFileChange(
                path: "Santty/Sources/Settings/\(fileName)",
                kind: .modified,
                addedLines: 1,
                removedLines: 1
            )],
            repoRootPath: "/tmp/repo"
        )
        let cell = AgentTurnChangesSummaryCellView()
        let typography = AgentPaneTypography(baseFontSize: 16, bodyFontFamily: "Helvetica Neue", codeFontFamily: "Menlo")
        let height = AgentTurnChangesSummaryCellView.requiredHeight(summary: summary, typography: typography)
        cell.setFrameSize(NSSize(width: 900, height: height))
        cell.configure(summary: summary, typography: typography)
        cell.layoutSubtreeIfNeeded()

        let card = try XCTUnwrap(cell.subviews.first)
        let labels = card.subviews.flatMap(\.subviews).compactMap { $0 as? NSTextField }
        func renderedText(_ label: NSTextField) throws -> Data {
            let bitmap = try XCTUnwrap(label.bitmapImageRepForCachingDisplay(in: label.bounds))
            label.cacheDisplay(in: label.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }

        for text in ["1 file changed", fileName] {
            let label = try XCTUnwrap(labels.first { $0.stringValue == text })
            let textCell = try XCTUnwrap(label.cell)
            XCTAssertGreaterThanOrEqual(label.bounds.width, ceil(textCell.cellSize.width), text)
            let rendered = try renderedText(label)
            label.lineBreakMode = .byClipping
            XCTAssertEqual(rendered, try renderedText(label), "Unexpected ellipsis in \(text)")
        }
    }

    @MainActor
    func testTurnChangesSummaryRendersLastPersistsAndOpensMultiFileDiffReviewPanel() throws {
        let summary = AgentTurnChangesSummary(
            files: [
                AgentTurnFileChange(
                    path: "Santty/Sources/Alpha.swift",
                    kind: .modified,
                    addedLines: 3,
                    removedLines: 1,
                    unifiedPatch: """
                    diff --git a/Santty/Sources/Alpha.swift b/Santty/Sources/Alpha.swift
                    --- a/Santty/Sources/Alpha.swift
                    +++ b/Santty/Sources/Alpha.swift
                    @@ -1,3 +1,5 @@
                     let a = 1
                    -let b = 2
                    +let b = 20
                    +let c = 30
                    +let d = 40
                     let z = 9
                    """
                ),
                AgentTurnFileChange(
                    path: "Santty/Sources/Beta.swift",
                    kind: .added,
                    addedLines: 2,
                    removedLines: 0,
                    unifiedPatch: """
                    diff --git a/Santty/Sources/Beta.swift b/Santty/Sources/Beta.swift
                    new file mode 100644
                    --- /dev/null
                    +++ b/Santty/Sources/Beta.swift
                    @@ -0,0 +1,2 @@
                    +struct Beta {}
                    +let beta = Beta()
                    """
                ),
                AgentTurnFileChange(
                    path: "Santty/Resources/logo.png",
                    kind: .modified,
                    addedLines: 0,
                    removedLines: 0,
                    isBinary: true,
                    unifiedPatch: nil
                ),
                AgentTurnFileChange(path: "Santty/Sources/C.swift", kind: .modified, addedLines: 1, removedLines: 0),
                AgentTurnFileChange(path: "Santty/Sources/D.swift", kind: .modified, addedLines: 1, removedLines: 0),
                AgentTurnFileChange(path: "Santty/Sources/E.swift", kind: .deleted, addedLines: 0, removedLines: 5),
            ],
            repoRootPath: "/tmp/repo"
        )

        // Running turn hides summary card until completion; completed turn places it strictly last.
        let runningTurn = AgentTurn(
            id: "turn-summary",
            userText: "Update files",
            status: .running,
            items: [
                .toolCall(AgentToolCallSnapshot(id: "tc-1", title: "Edit Alpha.swift", kind: .edit, status: .completed)),
                .assistantText(id: "reply-1", text: "Done updating.", isStreaming: false),
            ],
            usage: AgentTokenUsage(inputTokens: 100, outputTokens: 50, cachedTokens: nil, costUSD: nil),
            changesSummary: summary
        )
        let runningRows = AgentTimelineRow.flatten(turns: [runningTurn], expandedRowIDs: [])
        XCTAssertFalse(runningRows.contains {
            if case .turnChangesSummary = $0 { return true }
            return false
        })

        var completedTurn = runningTurn
        completedTurn.status = AgentTurnStatus.completed(.endTurn)
        completedTurn.finishedAt = Date()
        let completedRows = AgentTimelineRow.flatten(turns: [completedTurn], expandedRowIDs: [])
        XCTAssertFalse(
            completedRows.contains {
                if case .turnStatus = $0 { return true }
                return false
            },
            "Completed turn with token usage must not emit a token counter status row"
        )
        guard case let .turnChangesSummary(_, turnID, rowSummary) = completedRows.last else {
            return XCTFail("Expected turnChangesSummary to be the very last row of the completed turn")
        }
        XCTAssertEqual(turnID, "turn-summary")
        XCTAssertEqual(rowSummary, summary)

        // Verify persistence round-trip preserves changesSummary
        let persistedTurn = PersistedAgentTurn(from: completedTurn)
        let encoded = try JSONEncoder().encode(persistedTurn)
        let decoded = try JSONDecoder().decode(PersistedAgentTurn.self, from: encoded)
        let restored = decoded.toDomain(defaultProviderID: .codex)
        XCTAssertEqual(restored.changesSummary, summary)

        // Verify summary cell renders header, max visible rows + overflow indicator, and opens Review panel
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let controller = AgentSessionPaneController(
            providerID: .codex,
            workingDirectory: "/tmp/repo",
            adapterFactory: { _ in nil }
        )
        let host = try XCTUnwrap(controller.hostView as? AgentSessionHostView)
        host.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        hostWindow.contentView = host

        controller.state.beginUserTurn(turnID: "turn-ui", text: "Edit multiple files")
        controller.state.apply(.textDelta(turnID: "turn-ui", itemID: "a-1", delta: "All edits complete."))
        controller.state.apply(.turnCompleted(turnID: "turn-ui", stopReason: .endTurn, usage: nil))
        controller.state.setTurnChangesSummary(summary, forTurnID: "turn-ui")
        host.timelineView.update(state: controller.state, immediate: true)
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let scrollView = try XCTUnwrap(host.timelineView.subviews.first { $0 is NSScrollView } as? NSScrollView)
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        let lastRowIndex = tableView.numberOfRows - 1
        XCTAssertGreaterThanOrEqual(lastRowIndex, 2)
        let summaryCell = try XCTUnwrap(
            tableView.view(atColumn: 0, row: lastRowIndex, makeIfNecessary: true) as? AgentTurnChangesSummaryCellView
        )
        XCTAssertEqual(summaryCell.displayedHeaderTitle, "6 files changed")
        XCTAssertEqual(summaryCell.visibleFileRowCount, AgentTurnChangesSummaryCellView.maxVisibleFileRows)
        XCTAssertTrue(summaryCell.isOverflowButtonVisible)

        // Trigger Review panel jumped straight to file index 1 (Beta.swift)
        summaryCell.triggerReview(fileIndex: 1)
        let review = try XCTUnwrap(controller.activeDiffReviewController)
        XCTAssertTrue(review.isShown)
        XCTAssertEqual(review.panelFrameForTesting, hostWindow.frame)
        XCTAssertEqual(review.selectedFileIndex, 1)
        XCTAssertTrue(review.contentView.isDiffViewerVisible)
        XCTAssertFalse(review.contentView.isEmptyPlaceholderVisible)

        // Step down in folder-tree order: Beta.swift (1) -> C.swift (3) inside Santty/Sources
        review.stepSelection(by: 1)
        XCTAssertEqual(review.selectedFileIndex, 3)

        // Select binary file (index 2, Santty/Resources/logo.png) -> shows placeholder cleanly
        review.selectFile(at: 2)
        XCTAssertEqual(review.selectedFileIndex, 2)
        XCTAssertFalse(review.contentView.isDiffViewerVisible)
        XCTAssertTrue(review.contentView.isEmptyPlaceholderVisible)

        // Step down from Santty/Resources/logo.png (2) -> Santty/Sources/Alpha.swift (0)
        review.stepSelection(by: 1)
        XCTAssertEqual(review.selectedFileIndex, 0)
        XCTAssertTrue(review.contentView.isDiffViewerVisible)

        // Zoom works inside Review panel
        let beforeFontSize = review.contentView.currentTypography.baseFontSize
        review.zoom(by: 2)
        XCTAssertEqual(review.contentView.currentTypography.baseFontSize, beforeFontSize + 2)
        review.zoom(by: nil)
        XCTAssertEqual(review.contentView.currentTypography.baseFontSize, AgentPaneTypography.defaultBaseFontSize)

        // Closing panel cleans up controller state
        review.close(restoreFocus: true)
        XCTAssertFalse(review.isShown)
        XCTAssertNil(controller.activeDiffReviewController)
    }

    @MainActor
    func testUserMessageListFitsBubbleAtFinalWidth() throws {
        let typography = AgentPaneTypography(baseFontSize: 19)
        let list = "1. OK\n2. 删除"
        for source in [list, list + "\n\n先写计划文档，之后我们另起会话推进。", "- 先写计划文档\n- 之后我们另起会话推进"] {
            for width: CGFloat in [280, 400, 517, 680] {
                let height = AgentUserMessageCellView.requiredHeight(text: source, width: width, typography: typography)
                let cell = AgentUserMessageCellView(frame: NSRect(x: 0, y: 0, width: width, height: height))
                cell.configure(text: source, typography: typography)
                cell.layoutSubtreeIfNeeded()
                let view = try XCTUnwrap(cell.subviews.flatMap(\.subviews).compactMap { $0 as? SelectableDisplayTextView }.first)
                let layout = try XCTUnwrap(view.layoutManager)
                let container = try XCTUnwrap(view.textContainer)
                layout.ensureLayout(for: container)
                let used = layout.usedRect(for: container)
                XCTAssertEqual(view.bounds.height, ceil(used.maxY), "\(source) at \(width), \(view.bounds) vs \(used)")
                XCTAssertLessThanOrEqual(cell.footerFrame.maxY, height)
            }
        }
        let text = AgentUserMessageCellView.attributedText(list, typography: typography)
        let first = try XCTUnwrap(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let second = try XCTUnwrap(text.attribute(.paragraphStyle, at: text.length - 1, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertLessThanOrEqual(first.paragraphSpacing + second.paragraphSpacingBefore, first.lineSpacing)
    }

    @MainActor
    func testUserMessageRendersMarkdownInsideBubble() throws {
        let source = """
        **检查** `status` 和 [文档](https://example.com)
        git log --oneline <branch>

        - [文件](Sources/App.swift#L2)

        ```swift
        let count = 1
        ```

        | Field | Value |
        | --- | --- |
        | count | 1 |
        """
        let width: CGFloat = 360
        let height = AgentUserMessageCellView.requiredHeight(text: source, width: width)
        let cell = AgentUserMessageCellView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        cell.configure(text: source)
        cell.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(cell.subviews.flatMap(\.subviews).compactMap { $0 as? SelectableDisplayTextView }.first)
        let rendered = view.attributedString()
        func attributes(at label: String) throws -> [NSAttributedString.Key: Any] {
            let range = try XCTUnwrap(rendered.string.range(of: label))
            return rendered.attributes(at: NSRange(range, in: rendered.string).location, effectiveRange: nil)
        }
        XCTAssertTrue(rendered.string.hasPrefix("检查 status 和 文档\u{2028}git log --oneline <branch>"))
        XCTAssertTrue(rendered.string.contains("let count = 1"))
        XCTAssertEqual(try (attributes(at: "文档")[.link] as? URL)?.absoluteString, "https://example.com")
        XCTAssertEqual(try (attributes(at: "文件")[.santtyFileLink] as? MarkdownFileLink)?.filePath, "Sources/App.swift")
        let style = try XCTUnwrap(attributes(at: "Field")[.paragraphStyle] as? NSParagraphStyle)
        XCTAssertTrue(style.textBlocks.first is NSTextTableBlock)
        XCTAssertLessThanOrEqual(cell.footerFrame.maxY, height)
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        XCTAssertLessThanOrEqual(layout.usedRect(for: container).maxX, view.bounds.width + 1)
        XCTAssertLessThanOrEqual(layout.usedRect(for: container).maxY, view.bounds.height + 1)
    }

    @MainActor
    func testUserMessageHoverFooterTimestampAndCopy() throws {
        let messageText = "在**用户消息**下方增加复制按钮和时间"
        let timestamp = Date()
        let width: CGFloat = 680
        let height = AgentUserMessageCellView.requiredHeight(
            text: messageText,
            imagePaths: [],
            width: width,
            typography: .default
        )

        let cell = AgentUserMessageCellView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        cell.configure(text: messageText, imagePaths: [], timestamp: timestamp, typography: .default)
        cell.layoutSubtreeIfNeeded()

        // Hidden by default until hovered
        XCTAssertEqual(cell.footerAlphaValue, 0, accuracy: 0.001)
        XCTAssertFalse(cell.isFooterHovered)
        XCTAssertEqual(cell.timestampDisplayText, AgentUserMessageCellView.formattedTimestamp(for: timestamp))

        // Footer sits cleanly below the bubble and within cell height
        let bubble = try XCTUnwrap(
            cell.subviews.first(where: { !$0.isHidden && $0.layer?.cornerRadius == 16 })
        )
        XCTAssertGreaterThan(cell.footerFrame.minY, bubble.frame.maxY)
        XCTAssertLessThanOrEqual(cell.footerFrame.maxY, height + 0.5)
        XCTAssertLessThanOrEqual(cell.footerFrame.maxX, bubble.frame.maxX + 0.5)
        XCTAssertGreaterThan(cell.copyButtonFrameInCell.width, 16)

        // Hover reveals footer, exit hides it
        cell.setHoveredForTesting(true, animated: false)
        XCTAssertTrue(cell.isFooterHovered)
        XCTAssertEqual(cell.footerAlphaValue, 1, accuracy: 0.001)

        cell.setHoveredForTesting(false, animated: false)
        XCTAssertFalse(cell.isFooterHovered)
        XCTAssertEqual(cell.footerAlphaValue, 0, accuracy: 0.001)

        // Copy writes text to pasteboard and keeps footer visible during copied feedback
        let previousPasteboard = NSPasteboard.general.string(forType: .string)
        defer {
            NSPasteboard.general.clearContents()
            if let previousPasteboard {
                NSPasteboard.general.setString(previousPasteboard, forType: .string)
            }
        }
        cell.triggerCopyForTesting()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), messageText)
        XCTAssertTrue(cell.isShowingCopiedFeedbackForTesting)
        XCTAssertEqual(cell.footerAlphaValue, 1, accuracy: 0.001)

        // Reuse clears hover & copied state immediately
        cell.prepareForReuse()
        XCTAssertFalse(cell.isFooterHovered)
        XCTAssertFalse(cell.isShowingCopiedFeedbackForTesting)
        XCTAssertEqual(cell.footerAlphaValue, 0, accuracy: 0.001)
    }

    @MainActor
    func testManagedImageArchivingDeduplicationAndCopyRoundTrip() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-img-archive-\(UUID().uuidString)", isDirectory: true)
        let externalDir = rootDir.appendingPathComponent("Clean Shot", isDirectory: true)
        let repoDir = rootDir.appendingPathComponent("repo", isDirectory: true)
        let storeDir = rootDir.appendingPathComponent("Application Support/Santty/AgentThreads/attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let imageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x42, 0x43])
        let img1 = externalDir.appendingPathComponent("CleanShot 2026-12-10.png")
        let img2Duplicate = externalDir.appendingPathComponent("duplicate copy.png")
        let codeFile = repoDir.appendingPathComponent("App.swift")
        try imageBytes.write(to: img1)
        try imageBytes.write(to: img2Duplicate)
        try Data("struct App {}".utf8).write(to: codeFile)

        let imageStore = AgentImageAttachmentStore(directory: storeDir)
        let submission = AgentSessionPaneController.prepareUserSubmission(
            trimmedText: "参考图片修复布局",
            attachments: [
                AgentPromptAttachment(url: img1, isImage: true),
                AgentPromptAttachment(url: codeFile, isImage: false),
            ],
            workingDirectory: repoDir.path,
            imageStore: imageStore
        )

        XCTAssertEqual(submission.imagePaths.count, 1)
        let managedPath = try XCTUnwrap(submission.imagePaths.first)
        XCTAssertTrue(imageStore.isManagedPath(managedPath))
        XCTAssertNotEqual(managedPath, img1.standardizedFileURL.path)
        XCTAssertEqual(submission.displayText, "@App.swift\n参考图片修复布局")
        XCTAssertEqual(submission.resolvedAttachments.first(where: \.isImage)?.url.path, managedPath)

        // Identical content from a different external filename deduplicates to the exact same managed file
        let duplicateArchived = imageStore.archiveImage(at: img2Duplicate)
        XCTAssertEqual(duplicateArchived?.path, managedPath)

        // Deleting the original CleanShot file must NOT break the managed copy
        try FileManager.default.removeItem(at: img1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: img1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: managedPath))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: managedPath)), imageBytes)

        // Strict safety guard: removeManagedImage never deletes external files
        XCTAssertFalse(imageStore.removeManagedImage(atPath: img2Duplicate.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: img2Duplicate.path))

        // Copying the user message outputs @"..." managed image mention + text and round-trips cleanly
        let previousPasteboard = NSPasteboard.general.string(forType: .string)
        defer {
            NSPasteboard.general.clearContents()
            if let previousPasteboard {
                NSPasteboard.general.setString(previousPasteboard, forType: .string)
            }
        }
        let cell = AgentUserMessageCellView(frame: NSRect(x: 0, y: 0, width: 680, height: 140))
        cell.configure(
            text: submission.displayText,
            imagePaths: submission.imagePaths,
            timestamp: Date(),
            typography: .default
        )
        cell.triggerCopyForTesting()
        let copied = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
        XCTAssertTrue(copied.contains("@\"\(managedPath)\""))
        XCTAssertTrue(copied.contains("@App.swift\n参考图片修复布局"))

        // Pasting the copied text back into composer and re-submitting preserves the exact managed image
        let roundTripped = AgentSessionPaneController.prepareUserSubmission(
            trimmedText: copied,
            attachments: [],
            workingDirectory: repoDir.path,
            imageStore: imageStore
        )
        XCTAssertEqual(roundTripped.imagePaths, [managedPath])
        XCTAssertEqual(roundTripped.displayText, "@App.swift\n参考图片修复布局")
        XCTAssertEqual(roundTripped.resolvedAttachments.map(\.url.path), [managedPath])
    }

    func testThreadStorePersistsUserImagesAndGCsOrphanManagedAttachments() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-store-img-gc-\(UUID().uuidString)", isDirectory: true)
        let storeBase = rootDir.appendingPathComponent("AgentThreads", isDirectory: true)
        let externalDir = rootDir.appendingPathComponent("External", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = AgentThreadStore(baseDirectory: storeBase)
        let sourceImage = externalDir.appendingPathComponent("shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02]).write(to: sourceImage)
        let managedURL = try XCTUnwrap(store.imageAttachmentStore.archiveImage(at: sourceImage))

        let thread1ID = UUID()
        let thread2ID = UUID()
        let turn1 = PersistedAgentTurn(from: AgentTurn(
            id: "t-1",
            userText: "First thread with screenshot",
            userImages: [managedURL.path],
            status: .completed(.endTurn)
        ))
        let turn2 = PersistedAgentTurn(from: AgentTurn(
            id: "t-2",
            userText: "Second thread sharing same screenshot",
            userImages: [managedURL.path],
            status: .completed(.endTurn)
        ))
        let now = Date()
        let thread1 = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: thread1ID,
                title: "Thread 1",
                workingDirectory: "/tmp",
                activeProviderID: .codex,
                activeModelID: nil,
                activeReasoningEffort: nil,
                turnCount: 1,
                lastPreview: "First thread",
                createdAt: now,
                updatedAt: now,
                isPinned: false,
                isArchived: false
            ),
            providerBindings: [:],
            turns: [turn1]
        )
        let thread2 = PersistedAgentThread(
            summary: AgentThreadSummary(
                id: thread2ID,
                title: "Thread 2",
                workingDirectory: "/tmp",
                activeProviderID: .codex,
                activeModelID: nil,
                activeReasoningEffort: nil,
                turnCount: 1,
                lastPreview: "Second thread",
                createdAt: now,
                updatedAt: now,
                isPinned: false,
                isArchived: false
            ),
            providerBindings: [:],
            turns: [turn2]
        )

        try await store.saveThread(thread1)
        try await store.saveThread(thread2)

        // Cold reopen verifies SQLite persistence of user_images_json
        let reopenedStore = AgentThreadStore(baseDirectory: storeBase)
        let loadedOptional = await reopenedStore.loadThread(id: thread1ID)
        let loadedThread1 = try XCTUnwrap(loadedOptional)
        XCTAssertEqual(loadedThread1.turns.first?.userImages, [managedURL.path])

        // Deleting thread 1 keeps shared managed image because thread 2 still references it
        try await reopenedStore.deleteThread(id: thread1ID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: managedURL.path))

        // Deleting thread 2 removes the now-unreferenced managed image (and leaves external file intact)
        try await reopenedStore.deleteThread(id: thread2ID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: managedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceImage.path))
    }

    @MainActor
    func testAssistantTurnHoverFooterExcludesToolCallsAndThinking() throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 720, height: 520))
        hostWindow.contentView = host

        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp")
        var forked: [String] = []
        host.timelineView.onFork = { forked.append($0) }
        state.beginUserTurn(turnID: "t-reply", text: "Run tests and summarize")
        state.apply(.thinkingDelta(turnID: "t-reply", itemID: "th-1", delta: "Internal reasoning chain that must not be copied"))
        state.apply(.toolCallStarted(
            turnID: "t-reply",
            call: AgentToolCallSnapshot(
                id: "tc-1",
                title: "Run flowdeck test",
                kind: .execute,
                status: .completed,
                outputText: "Executed 77 tests, with 0 failures"
            )
        ))
        state.apply(.textDelta(turnID: "t-reply", itemID: "a-1", delta: "## 验证结果\n\n- 全部通过 (77/77)。"))

        // While running, no turn footer is emitted yet
        host.timelineView.update(state: state, immediate: true)
        host.layoutSubtreeIfNeeded()
        let scrollView = try XCTUnwrap(host.timelineView.subviews.first { $0 is NSScrollView } as? NSScrollView)
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        XCTAssertFalse(
            AgentTimelineRow.flatten(turns: state.turns, expandedRowIDs: []).contains {
                if case .turnFooter = $0 { return true }
                return false
            }
        )

        // Complete the turn -> footer row appears with assistant text only (no thinking / tool call)
        state.apply(.turnCompleted(turnID: "t-reply", stopReason: .endTurn, usage: nil))
        host.timelineView.update(state: state, immediate: true)
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let rows = AgentTimelineRow.flatten(turns: state.turns, expandedRowIDs: [])
        let footerRowIndex = try XCTUnwrap(rows.firstIndex {
            if case .turnFooter = $0 { return true }
            return false
        })
        let proseRowIndex = try XCTUnwrap(rows.firstIndex {
            if case .markdownProse = $0 { return true }
            return false
        })
        XCTAssertGreaterThan(footerRowIndex, proseRowIndex)

        let footerCell = try XCTUnwrap(
            tableView.view(atColumn: 0, row: footerRowIndex, makeIfNecessary: true) as? AgentTurnFooterCellView
        )
        footerCell.layoutSubtreeIfNeeded()

        // Hidden until hovered
        XCTAssertEqual(footerCell.footerAlphaValue, 0, accuracy: 0.001)
        XCTAssertFalse(footerCell.isTurnHovered)
        XCTAssertEqual(footerCell.copyTextForTesting, "## 验证结果\n\n- 全部通过 (77/77)。")
        XCTAssertFalse(footerCell.copyTextForTesting.contains("Internal reasoning"))
        XCTAssertFalse(footerCell.copyTextForTesting.contains("flowdeck test"))
        XCTAssertFalse(footerCell.timestampDisplayText.isEmpty)

        // Left-aligned: copy button sits at left edge of footer before timestamp
        let col = AgentColumnMetrics.timelineColumnFrame(in: footerCell.bounds.width, typography: .default)
        XCTAssertEqual(footerCell.footerFrame.minX, col.x, accuracy: 1.0)
        XCTAssertEqual(footerCell.copyButtonFrameInCell.minX, col.x, accuracy: 1.0)

        // Hovering the assistant's markdown prose row reveals the turn's footer
        host.timelineView.hoverTimelineRowForTesting(proseRowIndex, animated: false)
        XCTAssertEqual(host.timelineView.hoveredAssistantTurnIDForTesting, "t-reply")
        XCTAssertTrue(footerCell.isTurnHovered)
        XCTAssertEqual(footerCell.footerAlphaValue, 1, accuracy: 0.001)

        // Hovering the user message row (row 0) hides the assistant turn footer
        host.timelineView.hoverTimelineRowForTesting(0, animated: false)
        XCTAssertNil(host.timelineView.hoveredAssistantTurnIDForTesting)
        XCTAssertFalse(footerCell.isTurnHovered)
        XCTAssertEqual(footerCell.footerAlphaValue, 0, accuracy: 0.001)

        // Hovering the footer row itself also keeps it revealed
        host.timelineView.hoverTimelineRowForTesting(footerRowIndex, animated: false)
        XCTAssertEqual(host.timelineView.hoveredAssistantTurnIDForTesting, "t-reply")
        XCTAssertEqual(footerCell.footerAlphaValue, 1, accuracy: 0.001)

        footerCell.forkReply()
        host.timelineView.isForking = true
        footerCell.forkReply()
        XCTAssertEqual(forked, ["t-reply"])
        host.timelineView.isForking = false

        // Triggering copy writes only assistant text to pasteboard and keeps footer visible during feedback
        let previousPasteboard = NSPasteboard.general.string(forType: .string)
        defer {
            NSPasteboard.general.clearContents()
            if let previousPasteboard {
                NSPasteboard.general.setString(previousPasteboard, forType: .string)
            }
        }
        host.timelineView.hoverTimelineRowForTesting(nil, animated: false)
        footerCell.triggerCopyForTesting()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "## 验证结果\n\n- 全部通过 (77/77)。")
        XCTAssertTrue(footerCell.isShowingCopiedFeedbackForTesting)
        XCTAssertEqual(footerCell.footerAlphaValue, 1, accuracy: 0.001)
    }

    @MainActor
    func testStreamingPartialUpdatesCollapseAndScrollNeverLeaveOverlappingOrAnimatedRowViews() throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 920, height: 640))
        hostWindow.contentView = host
        hostWindow.orderBack(nil)

        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp/layout-overlap-regression")
        // Seed prior turns including legacy duplicate item IDs ("text:1") across turns.
        for turnIndex in 0..<4 {
            let turnID = "turn-prior-\(turnIndex)"
            state.beginUserTurn(turnID: turnID, text: "Prior question \(turnIndex)")
            state.apply(.textDelta(
                turnID: turnID,
                itemID: "1",
                delta: """
                ### \(turnIndex + 1). Section Heading \(turnIndex)

                - First detailed point explaining layout invariants and row height synchronization across multiple wrapped lines.
                  - Nested detail line explaining scrolling, row reuse, and CoreAnimation suppression.

                ```swift
                let step\(turnIndex) = \(turnIndex)
                print("line 2")
                print("line 3")
                ```

                Trailing summary paragraph for turn \(turnIndex).
                """
            ))
            state.apply(.turnCompleted(turnID: turnID, stopReason: .endTurn, usage: nil))
        }

        host.timelineView.update(state: state, immediate: true)
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let scrollView = try XCTUnwrap(host.timelineView.subviews.first { $0 is NSScrollView } as? NSScrollView)
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        func assertNoRowOverlapOrAnimations(file: StaticString = #filePath, line: UInt = #line) {
            let visibleRowViews = tableView.subviews
                .compactMap { $0 as? NSTableRowView }
                .filter { !$0.isHidden }
            for i in 0..<visibleRowViews.count {
                let rv = visibleRowViews[i]
                let rowIdx = tableView.row(for: rv)
                XCTAssertGreaterThanOrEqual(rowIdx, 0, "Visible NSTableRowView must map to a valid row index", file: file, line: line)
                if rowIdx >= 0 && rowIdx < tableView.numberOfRows {
                    let expected = tableView.rect(ofRow: rowIdx)
                    XCTAssertEqual(rv.frame.minY, expected.minY, accuracy: 1.0, "Row \(rowIdx) Y must match rect(ofRow:)", file: file, line: line)
                    XCTAssertEqual(rv.frame.height, expected.height, accuracy: 1.0, "Row \(rowIdx) height must match rect(ofRow:)", file: file, line: line)
                }
                let animKeys = rv.layer?.animationKeys() ?? []
                XCTAssertTrue(animKeys.isEmpty, "Row \(rowIdx) must not carry residual animations: \(animKeys)", file: file, line: line)
                for j in (i + 1)..<visibleRowViews.count {
                    XCTAssertFalse(
                        rv.frame.intersects(visibleRowViews[j].frame),
                        "Rows \(tableView.row(for: rv)) (\(rv.frame)) and \(tableView.row(for: visibleRowViews[j])) (\(visibleRowViews[j].frame)) must never overlap",
                        file: file,
                        line: line
                    )
                }
            }
        }

        assertNoRowOverlapOrAnimations()

        // Start a live turn with tool calls + rapidly growing streaming markdown prose (triggers partial reload + noteHeightOfRows).
        let liveTurnID = "turn-live"
        state.beginUserTurn(turnID: liveTurnID, text: "Stream a multi-section response")
        for toolIndex in 0..<5 {
            let callID = "tc-\(toolIndex)"
            state.apply(.toolCallStarted(turnID: liveTurnID, call: AgentToolCallSnapshot(
                id: callID,
                title: "Read File\(toolIndex).swift",
                kind: .read,
                status: .completed
            )))
        }
        host.timelineView.update(state: state, immediate: true)
        assertNoRowOverlapOrAnimations()

        for chunk in 0..<10 {
            let line = "- Bullet line \(chunk) with enough text to wrap across multiple lines inside the reading column.\n"
            state.apply(.textDelta(turnID: liveTurnID, itemID: "1", delta: line))
            host.timelineView.update(state: state, immediate: true)
            assertNoRowOverlapOrAnimations()
        }

        // Complete turn (collapses work phase rows into single "Worked" header) and sweep-scroll top to bottom.
        state.apply(.turnCompleted(turnID: liveTurnID, stopReason: .endTurn, usage: nil))
        host.timelineView.update(state: state, immediate: true)
        assertNoRowOverlapOrAnimations()

        let maxScroll = max(0, tableView.bounds.height - scrollView.contentView.bounds.height)
        for y in stride(from: maxScroll, through: 0, by: -220) {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, y)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            tableView.layoutSubtreeIfNeeded()
            assertNoRowOverlapOrAnimations()
        }
    }

    @MainActor
    func testExpandAndCollapseActivityStepToolCallKeepsCellViewVisible() throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 920, height: 640))
        hostWindow.contentView = host
        hostWindow.orderBack(nil)

        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/tmp/collapse-bug")
        let turnID = "turn-collapse"
        state.beginUserTurn(turnID: turnID, text: "Edit two files")
        state.apply(.thinkingDelta(turnID: turnID, itemID: "th-1", delta: "Planning edits"))
        state.apply(.toolCallStarted(turnID: turnID, call: AgentToolCallSnapshot(
            id: "edit-1",
            title: "Edit PiRPCModels.swift",
            kind: .edit,
            status: .completed,
            locations: ["PiRPCModels.swift"],
            diffs: [AgentFileDiff(path: "PiRPCModels.swift", oldText: "let a = 1\n", newText: "let a = 2\nlet b = 3\n")]
        )))
        state.apply(.toolCallStarted(turnID: turnID, call: AgentToolCallSnapshot(
            id: "edit-2",
            title: "Edit PiRPCAdapter.swift",
            kind: .edit,
            status: .completed,
            locations: ["PiRPCAdapter.swift"],
            diffs: [AgentFileDiff(path: "PiRPCAdapter.swift", oldText: "diffs: nil\n", newText: "diffs: diffs\n")]
        )))
        state.apply(.thinkingDelta(turnID: turnID, itemID: "th-2", delta: "Verifying edits"))
        state.apply(.textDelta(turnID: turnID, itemID: "msg-final", delta: "Done editing both files."))
        state.apply(.turnCompleted(turnID: turnID, stopReason: .endTurn, usage: nil))

        host.timelineView.update(state: state, immediate: true)
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let scrollView = try XCTUnwrap(host.timelineView.subviews.first { $0 is NSScrollView } as? NSScrollView)
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        // Expand the "Worked" group header so individual activity steps become visible.
        let groupRow = try XCTUnwrap((0..<tableView.numberOfRows).first { rowIdx in
            tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) is AgentActivityGroupHeaderCellView
        })
        let groupHeaderCell = try XCTUnwrap(
            tableView.view(atColumn: 0, row: groupRow, makeIfNecessary: false) as? AgentActivityGroupHeaderCellView
        )
        groupHeaderCell.onToggle?()
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        // Find the first Edited AgentActivityStepCellView.
        let stepRows = (0..<tableView.numberOfRows).filter { rowIdx in
            tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) is AgentActivityStepCellView
        }
        XCTAssertGreaterThanOrEqual(stepRows.count, 4, "Expected thinking + 2 edits + thinking step rows")
        let editRow = stepRows[1]

        // Expand then collapse the Edited step row (reproduces user action).
        let editCellBefore = try XCTUnwrap(
            tableView.view(atColumn: 0, row: editRow, makeIfNecessary: false) as? AgentActivityStepCellView
        )
        let collapsedHeightBefore = tableView.rect(ofRow: editRow).height
        editCellBefore.onToggle?()
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let expandedHeight = tableView.rect(ofRow: editRow).height
        XCTAssertGreaterThan(expandedHeight, collapsedHeightBefore + 20, "Row should expand to show diff card")

        let editCellExpanded = try XCTUnwrap(
            tableView.view(atColumn: 0, row: editRow, makeIfNecessary: false) as? AgentActivityStepCellView,
            "Expanded row must still have a live AgentActivityStepCellView"
        )
        XCTAssertTrue(editCellExpanded.isDiffViewerVisible)

        // Collapse it back!
        editCellExpanded.onToggle?()
        host.layoutSubtreeIfNeeded()
        hostWindow.layoutIfNeeded()

        let rowViewAfter = try XCTUnwrap(
            tableView.rowView(atRow: editRow, makeIfNecessary: false),
            "Collapsed row must still have a visible NSTableRowView"
        )
        let editCellAfter = try XCTUnwrap(
            rowViewAfter.view(atColumn: 0) as? AgentActivityStepCellView,
            "Collapsed row must NOT lose its AgentActivityStepCellView after expand -> collapse!"
        )
        XCTAssertFalse(rowViewAfter.isHidden, "Row view must remain visible")
        XCTAssertFalse(editCellAfter.isHidden, "Cell view must remain visible")
        XCTAssertEqual(editCellAfter.alphaValue, 1.0, accuracy: 0.01, "Cell view alpha must be 1.0")
        XCTAssertGreaterThanOrEqual(editCellAfter.frame.height, 18, "Cell view must have visible height: \(editCellAfter.frame)")
        XCTAssertEqual(editCellAfter.superview, rowViewAfter, "Cell view must remain attached to its NSTableRowView")
        XCTAssertFalse(editCellAfter.isDiffViewerVisible)
    }
}
