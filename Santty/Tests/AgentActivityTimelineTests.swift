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
        guard case let .action(verb, summary, showShield, showChevron) = cmdPresentation.style else {
            return XCTFail("Expected action presentation for command")
        }
        XCTAssertEqual(verb, "Ran")
        XCTAssertEqual(summary, "search captcha references in docs and tests")
        XCTAssertTrue(showShield)
        XCTAssertTrue(showChevron)

        // While turn is active, header shows present continuous of latest step
        XCTAssertEqual(
            AgentToolCallPresentation.groupHeaderTitle(for: [cmdCall, readCall], isTurnActive: true, isExpanded: true),
            "Reading vitest.config.ts"
        )

        // When turn completes and group is collapsed, header shows compact summary
        XCTAssertEqual(
            AgentToolCallPresentation.groupHeaderTitle(for: [cmdCall, readCall], isTurnActive: false, isExpanded: false),
            "Analyzed 1 file, ran 1 command"
        )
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

        let rows = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [], collapsedGroupIDs: [])
        let groups = rows.compactMap { row -> (String, [AgentActivityStep], Set<String>, Bool, Bool, Bool)? in
            if case let .activityGroup(id, _, steps, approved, active, isDefaultExpanded, expanded, _, _) = row {
                return (id, steps, approved, active, isDefaultExpanded, expanded)
            }
            return nil
        }

        XCTAssertEqual(groups.count, 2, "Only intermediate assistant text splits activity groups; thinking stays inside")
        XCTAssertEqual(groups[0].0, "activity:turn-1:tc-1")
        XCTAssertEqual(
            groups[0].1.map(\.id),
            ["tool:tc-1", "th-1", "tool:tc-2", "th-2", "tool:tc-3"],
            "Thinking steps and selected approval stay absorbed inside the contiguous segment"
        )
        XCTAssertEqual(groups[0].2, ["tc-2"])
        XCTAssertFalse(groups[0].3, "Earlier group before prose is not the trailing active group")
        XCTAssertFalse(groups[0].4, "Earlier completed segment in an active turn collapses by default")
        XCTAssertFalse(groups[0].5)

        XCTAssertEqual(groups[1].0, "activity:turn-1:tc-4")
        XCTAssertEqual(groups[1].1.map(\.id), ["tool:tc-4"])
        XCTAssertTrue(groups[1].3, "Trailing group in an active turn carries active state")
        XCTAssertTrue(groups[1].4, "Trailing active group expands by default")
        XCTAssertTrue(groups[1].5)

        // Collapsing the trailing active group via collapsedGroupIDs marks isExpanded = false
        let collapsedRows = AgentTimelineRow.flatten(
            turns: [turn],
            expandedRowIDs: ["activity:turn-1:tc-1"],
            collapsedGroupIDs: ["activity:turn-1:tc-4"]
        )
        if case let .activityGroup(_, _, _, _, _, _, isExpanded, _, _) = collapsedRows[1] {
            XCTAssertTrue(isExpanded, "Earlier segment expands when listed in expandedRowIDs")
        } else {
            XCTFail("Expected first activity group at index 1")
        }
        if case let .activityGroup(_, _, _, _, _, _, isExpanded, _, _) = collapsedRows[3] {
            XCTAssertFalse(isExpanded, "Trailing active group collapses when listed in collapsedGroupIDs")
        } else {
            XCTFail("Expected trailing activity group at index 3")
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

        // Default collapsed state: outer Worked for 9m header + final reply outside
        let collapsed = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [])
        XCTAssertEqual(collapsed.count, 3)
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

        // Expanded outer work group reveals indented segments + intermediate prose
        let expanded = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [workID])
        XCTAssertEqual(expanded.count, 6)
        guard case .turnWorkHeader("work:turn-multi", "Worked for 9m", true) = expanded[1] else {
            return XCTFail("Expected expanded turnWorkHeader")
        }
        guard case let .activityGroup(seg1ID, seg1Override, seg1Steps, _, false, false, seg1Expanded, _, seg1Indent) = expanded[2] else {
            return XCTFail("Expected first indented activity segment")
        }
        XCTAssertEqual(seg1ID, "activity:turn-multi:th-1")
        XCTAssertNil(seg1Override)
        XCTAssertEqual(seg1Steps.map(\.id), ["th-1", "tool:tc-1", "tool:tc-2"])
        XCTAssertFalse(seg1Expanded, "Inner segments start collapsed when outer group expands")
        XCTAssertEqual(seg1Indent, 1)

        guard case let .markdownProse(_, midSource, true, midIndent) = expanded[3] else {
            return XCTFail("Expected indented intermediate narration")
        }
        XCTAssertEqual(midSource, "正在完成生产构建校验，构建完成后立即汇总结果。")
        XCTAssertEqual(midIndent, 1)

        guard case let .activityGroup(_, _, seg2Steps, _, false, false, seg2Expanded, _, seg2Indent) = expanded[4] else {
            return XCTFail("Expected second indented activity segment")
        }
        XCTAssertEqual(seg2Steps.map(\.id), ["tool:tc-3"])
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
        XCTAssertEqual(rows.count, 3, "Single-segment completed turn avoids redundant outer turnWorkHeader")
        guard case let .activityGroup(groupID, titleOverride, steps, _, false, false, isExpanded, _, indentLevel) = rows[1] else {
            return XCTFail("Expected single merged activityGroup")
        }
        XCTAssertEqual(groupID, "activity:turn-single:th-1")
        XCTAssertEqual(titleOverride, "Worked for 42s")
        XCTAssertEqual(steps.map(\.id), ["th-1", "tool:tc-1"])
        XCTAssertFalse(isExpanded)
        XCTAssertEqual(indentLevel, 0)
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
        XCTAssertEqual(rows.count, 3)
        guard case let .thinking("th-only", "Simple arithmetic.", false, duration, false, 0) = rows[1] else {
            return XCTFail("Expected standalone thinking row, got \(rows[1])")
        }
        XCTAssertEqual(duration, 3)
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

    // MARK: - Activity Group Cell Capped Viewport & Collapse Metrics

    @MainActor
    func testActivityGroupCellCapsHeightForLongListsAndCollapsesCleanly() {
        let steps: [AgentActivityStep] = [
            .thinking(id: "th-0", text: "Scanning files first.", isStreaming: false, durationSeconds: 14),
        ] + (1...20).map { i in
            .toolCall(AgentToolCallSnapshot(
                id: "tc-\(i)",
                title: "Read file\(i).ts",
                kind: .read,
                status: .completed,
                locations: ["/repo/src/file\(i).ts:1-\(i * 10)"]
            ))
        }

        let expandedH = AgentActivityGroupCellView.requiredHeight(
            steps: steps,
            isTurnActive: true,
            isGroupExpanded: true,
            expandedStepIDs: [],
            width: 680,
            typography: .default
        )
        let collapsedH = AgentActivityGroupCellView.requiredHeight(
            steps: steps,
            isTurnActive: true,
            isGroupExpanded: false,
            expandedStepIDs: [],
            width: 680,
            typography: .default
        )

        XCTAssertLessThan(collapsedH, 40)
        XCTAssertGreaterThan(expandedH, collapsedH + 200)
        XCTAssertLessThanOrEqual(
            expandedH,
            AgentActivityGroupCellView.maxViewportHeight(for: .default) + 44,
            "Expanded height must stay bounded by the rolling viewport cap"
        )

        let cell = AgentActivityGroupCellView(frame: NSRect(x: 0, y: 0, width: 680, height: expandedH))
        cell.configure(
            groupID: "activity:t1:th-0",
            steps: steps,
            approvedToolCallIDs: [],
            isTurnActive: true,
            isGroupExpanded: true,
            expandedStepIDs: [],
            typography: .default
        )
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell.bounds.height, expandedH)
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
    func testUserMessageCellHeightsAndLightboxDismissesOnEscape() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("santty-preview-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create a real 16x16 PNG image on disk
        let imgURL = dir.appendingPathComponent("sample.png")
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
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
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
        XCTAssertEqual(rows.count, 1)
        if case let .userMessage(_, text, paths) = rows[0] {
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

        // Composer outer card uses within-window frosted glass strictly inside its rounded border
        let glassView = host.composerView.outerCardAnchorView.subviews.first { $0 is NSVisualEffectView } as? NSVisualEffectView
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

        // Docking an approval card above composer expands the bottom scroll inset accordingly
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
        XCTAssertGreaterThan(host.approvalPanelView.frame.height, 0)
        XCTAssertEqual(host.approvalPanelView.frame.maxY, host.composerView.frame.minY)
        XCTAssertEqual(
            host.timelineView.bottomDockInset,
            ceil(host.composerView.frame.height + host.approvalPanelView.frame.height)
        )
        XCTAssertEqual(
            host.timelineView.bottomContentInset,
            ceil(host.composerView.frame.height + host.approvalPanelView.frame.height) + host.timelineView.bottomScrollPadding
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

        // Hit-testing in the feathered band above Composer passes straight through to the timeline
        let featherPointInTimeline = NSPoint(x: blurFrame.midX, y: blurFrame.minY + 2)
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
            ceil(host.approvalPanelView.frame.height),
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
        let readCall = AgentToolCallSnapshot(
            id: "sh-1",
            title: "Read vitest.config.ts",
            kind: .read,
            status: .completed,
            locations: ["/repo/vitest.config.ts:1-8"]
        )
        let groupCell = AgentActivityGroupCellView(frame: NSRect(x: 0, y: 0, width: 640, height: 80))
        root.addSubview(groupCell)
        groupCell.configure(
            groupID: "activity:t1:sh-1",
            steps: [.toolCall(readCall)],
            approvedToolCallIDs: [],
            isTurnActive: true,
            isGroupExpanded: true,
            expandedStepIDs: [],
            typography: .default
        )
        groupCell.layoutSubtreeIfNeeded()
        XCTAssertTrue(groupCell.isHeaderShimmerActive)

        groupCell.configure(
            groupID: "activity:t1:sh-1",
            steps: [.toolCall(readCall)],
            approvedToolCallIDs: [],
            isTurnActive: false,
            isGroupExpanded: false,
            expandedStepIDs: [],
            typography: .default
        )
        XCTAssertFalse(groupCell.isHeaderShimmerActive)
        XCTAssertFalse(groupCell.isHeaderShimmerAnimating)
    }
}
