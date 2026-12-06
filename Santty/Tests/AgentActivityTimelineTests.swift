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

    func testFlattenGroupsContiguousToolCallsAndPreservesStableGroupID() {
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
                .toolCall(AgentToolCallSnapshot(id: "tc-2", title: "list root and docs directories", kind: .execute, status: .completed, rawInput: .object(["command": .string("ls")]))),
                .approval(request: approvalRequest, resolution: .selected(optionID: "allow")),
                .toolCall(AgentToolCallSnapshot(id: "tc-3", title: "Read vitest.config.ts", kind: .read, status: .completed, locations: ["/repo/vitest.config.ts:1-8"])),
                .assistantText(id: "txt-1", text: "Done auditing.", isStreaming: false),
                .toolCall(AgentToolCallSnapshot(id: "tc-4", title: "Read Dockerfile", kind: .read, status: .inProgress, locations: ["/repo/Dockerfile:1-28"])),
            ]
        )

        let rows = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [], collapsedGroupIDs: [])
        let groups = rows.compactMap { row -> (String, [AgentToolCallSnapshot], Set<String>, Bool, Bool)? in
            if case let .activityGroup(id, calls, approved, active, expanded, _) = row {
                return (id, calls, approved, active, expanded)
            }
            return nil
        }

        XCTAssertEqual(groups.count, 2, "Prose splits contiguous tool calls into two activity groups")
        XCTAssertEqual(groups[0].0, "activity:turn-1:tc-1")
        XCTAssertEqual(groups[0].1.map(\.id), ["tc-1", "tc-2", "tc-3"], "Selected approval for tc-2 stays absorbed without splitting group")
        XCTAssertEqual(groups[0].2, ["tc-2"])
        XCTAssertFalse(groups[0].3, "Earlier group before prose is not the trailing active group")
        XCTAssertTrue(groups[0].4)

        XCTAssertEqual(groups[1].0, "activity:turn-1:tc-4")
        XCTAssertEqual(groups[1].1.map(\.id), ["tc-4"])
        XCTAssertTrue(groups[1].3, "Trailing group in an active turn carries active state")

        // Collapsing first group keeps its ID and marks isExpanded = false
        let collapsedRows = AgentTimelineRow.flatten(
            turns: [turn],
            expandedRowIDs: [],
            collapsedGroupIDs: ["activity:turn-1:tc-1"]
        )
        if case let .activityGroup(_, _, _, _, isExpanded, _) = collapsedRows[1] {
            XCTAssertFalse(isExpanded)
        } else {
            XCTFail("Expected first activity group at index 1")
        }
    }

    // MARK: - Activity Group Cell Capped Viewport & Collapse Metrics

    @MainActor
    func testActivityGroupCellCapsHeightForLongListsAndCollapsesCleanly() {
        let calls = (1...20).map { i in
            AgentToolCallSnapshot(
                id: "tc-\(i)",
                title: "Read file\(i).ts",
                kind: .read,
                status: .completed,
                locations: ["/repo/src/file\(i).ts:1-\(i * 10)"]
            )
        }

        let expandedH = AgentActivityGroupCellView.requiredHeight(
            calls: calls,
            isGroupExpanded: true,
            expandedCallIDs: [],
            width: 680,
            typography: .default
        )
        let collapsedH = AgentActivityGroupCellView.requiredHeight(
            calls: calls,
            isGroupExpanded: false,
            expandedCallIDs: [],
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
            groupID: "activity:t1:tc-1",
            calls: calls,
            approvedToolCallIDs: [],
            isTurnActive: true,
            isGroupExpanded: true,
            expandedCallIDs: [],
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
            host.timelineView.bottomContentInset,
            ceil(host.composerView.frame.height),
            "Timeline scroll inset should reserve composer height"
        )

        // Composer outer card uses within-window frosted glass to blur timeline content behind it
        let glassView = host.composerView.outerCardAnchorView.subviews.first { $0 is NSVisualEffectView } as? NSVisualEffectView
        XCTAssertNotNil(glassView)
        XCTAssertEqual(glassView?.blendingMode, .withinWindow)
        XCTAssertEqual(glassView?.state, .active)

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
            host.timelineView.bottomContentInset,
            ceil(host.composerView.frame.height + host.approvalPanelView.frame.height)
        )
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
            calls: [readCall],
            approvedToolCallIDs: [],
            isTurnActive: true,
            isGroupExpanded: true,
            expandedCallIDs: [],
            typography: .default
        )
        groupCell.layoutSubtreeIfNeeded()
        XCTAssertTrue(groupCell.isHeaderShimmerActive)

        groupCell.configure(
            groupID: "activity:t1:sh-1",
            calls: [readCall],
            approvedToolCallIDs: [],
            isTurnActive: false,
            isGroupExpanded: false,
            expandedCallIDs: [],
            typography: .default
        )
        XCTAssertFalse(groupCell.isHeaderShimmerActive)
        XCTAssertFalse(groupCell.isHeaderShimmerAnimating)
    }
}
