import AppKit
import Foundation
import XCTest
@testable import Santty

final class AgentTurnMinimapTests: XCTestCase {

    // MARK: - Summary Extractor

    func testSummaryExtractorStripsMarkdownAndPicksFinalAssistantText() {
        let turn = AgentTurn(
            id: "turn-1",
            userText: "如何修复？\n\n请看下 iOS 同步",
            status: .completed(.endTurn),
            items: [
                .assistantText(id: "a1", text: "我先检查一下同步逻辑…", isStreaming: false),
                .toolCall(AgentToolCallSnapshot(
                    id: "tc1",
                    title: "Read SyncEngine.swift",
                    kind: .read,
                    status: .completed
                )),
                .assistantText(
                    id: "a2",
                    text: """
                    ## 修复说明

                    已在 **iOS 端** 修复 `sync_engine_v2`。
                    - 关闭云端同步时新建的目录会标记为 [待上传](https://example.com/spec)。
                    - 恢复同步时，会先补传缺失的父目录，再上传里面的文件。

                    ```swift
                    sync_engine_v2.retry()
                    ```
                    """,
                    isStreaming: false
                ),
            ]
        )

        let extracted = AgentTurnSummaryExtractor.extractTitleAndSummary(for: turn, index: 0)
        XCTAssertEqual(extracted.title, "如何修复？ 请看下 iOS 同步")
        let summary = try? XCTUnwrap(extracted.summary)
        XCTAssertEqual(
            summary,
            "修复说明 已在 iOS 端 修复 sync_engine_v2。 关闭云端同步时新建的目录会标记为 待上传。 恢复同步时，会先补传缺失的父目录，再上传里面的文件。 sync_engine_v2.retry()"
        )
    }

    func testSummaryExtractorHandlesImageOnlyAndStatusFallbacks() {
        let runningTurn = AgentTurn(
            id: "t-run",
            userText: "",
            userImages: ["/tmp/screenshot.png"],
            status: .running,
            items: [
                .toolCall(AgentToolCallSnapshot(
                    id: "tc-run",
                    title: "Read AppDelegate.swift",
                    kind: .read,
                    status: .inProgress,
                    locations: ["/repo/AppDelegate.swift"]
                )),
            ]
        )
        let runExtracted = AgentTurnSummaryExtractor.extractTitleAndSummary(for: runningTurn, index: 0)
        XCTAssertEqual(runExtracted.title, "screenshot.png")
        XCTAssertNotNil(runExtracted.summary)
        XCTAssertFalse(runExtracted.summary?.isEmpty ?? true)

        let approvalTurn = AgentTurn(
            id: "t-wait",
            userText: "Run migration",
            status: .waitingApproval,
            items: []
        )
        XCTAssertEqual(AgentTurnSummaryExtractor.extractSummary(for: approvalTurn), "Waiting for approval…")

        let failedTurn = AgentTurn(
            id: "t-fail",
            userText: "Deploy",
            status: .failed("Connection refused"),
            items: []
        )
        XCTAssertEqual(AgentTurnSummaryExtractor.extractSummary(for: failedTurn), "✕ Connection refused")

        let changesOnlyTurn = AgentTurn(
            id: "t-changes",
            userText: "",
            userImages: ["/tmp/a.png", "/tmp/b.png"],
            status: .completed(.endTurn),
            items: [],
            changesSummary: AgentTurnChangesSummary(files: [
                AgentTurnFileChange(path: "Foo.swift", kind: .modified, addedLines: 12, removedLines: 3),
                AgentTurnFileChange(path: "Bar.swift", kind: .added, addedLines: 8, removedLines: 0),
            ])
        )
        let changesExtracted = AgentTurnSummaryExtractor.extractTitleAndSummary(for: changesOnlyTurn, index: 3)
        XCTAssertEqual(changesExtracted.title, "[2 images]")
        XCTAssertEqual(changesExtracted.summary, "Modified 2 files (+20 -3)")

        let cancelledTurn = AgentTurn(
            id: "t-cancel",
            userText: "",
            status: .completed(.cancelled),
            items: []
        )
        let cancelExtracted = AgentTurnSummaryExtractor.extractTitleAndSummary(for: cancelledTurn, index: 4)
        XCTAssertEqual(cancelExtracted.title, "Turn 5")
        XCTAssertEqual(cancelExtracted.summary, "Interrupted")
    }

    // MARK: - Flatten Turn Anchors

    func testFlattenWithTurnAnchorsTracksExactRowRanges() {
        let turn1 = AgentTurn(
            id: "t1",
            userText: "First question",
            status: .completed(.endTurn),
            items: [
                .assistantText(id: "a1", text: "First answer.", isStreaming: false),
            ]
        )
        let turn2 = AgentTurn(
            id: "t2",
            userText: "Second question",
            status: .completed(.endTurn),
            items: [
                .toolCall(AgentToolCallSnapshot(id: "tc2", title: "Read file", kind: .read, status: .completed)),
                .assistantText(id: "a2", text: "Second answer.", isStreaming: false),
            ]
        )

        let result = AgentTimelineRow.flattenWithTurnAnchors(turns: [turn1, turn2], expandedRowIDs: [])
        XCTAssertEqual(result.turnAnchors.count, 2)
        XCTAssertEqual(result.turnAnchors[0].turnID, "t1")
        XCTAssertEqual(result.turnAnchors[1].turnID, "t2")
        XCTAssertEqual(result.turnAnchors[0].rowRange.lowerBound, 0)
        XCTAssertEqual(result.turnAnchors[0].rowRange.upperBound, result.turnAnchors[1].rowRange.lowerBound)
        XCTAssertEqual(result.turnAnchors[1].rowRange.upperBound, result.rows.count)
        XCTAssertEqual(result.rows[result.turnAnchors[0].rowRange.lowerBound].id, "user:t1")
        XCTAssertEqual(result.rows[result.turnAnchors[1].rowRange.lowerBound].id, "user:t2")
    }

    // MARK: - Timeline Minimap Visibility, Hover Preview & Jump

    @MainActor
    func testTimelineMinimapVisibilityHoverAndJumpToTurn() throws {
        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp/repo")
        let timeline = AgentTimelineTableView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        timeline.setTopContentInset(44)
        timeline.setBottomContentInset(110)

        // 0 turns -> hidden
        timeline.update(state: state, immediate: true)
        timeline.layoutSubtreeIfNeeded()
        XCTAssertFalse(timeline.isTurnMinimapVisible)
        XCTAssertEqual(timeline.turnMinimapItemCount, 0)

        // 1 turn -> still hidden (requires >= 2 turns)
        state.beginUserTurn(turnID: "turn-1", text: "第一个问题")
        state.apply(.textDelta(
            turnID: "turn-1",
            itemID: "a1",
            delta: String(repeating: "第一轮回复内容，用来撑开足够多的滚动高度。\n\n", count: 25)
        ))
        state.apply(.turnCompleted(turnID: "turn-1", stopReason: .endTurn, usage: nil))
        timeline.update(state: state, immediate: true)
        timeline.layoutSubtreeIfNeeded()
        XCTAssertFalse(timeline.isTurnMinimapVisible)
        XCTAssertEqual(timeline.turnMinimapItemCount, 1)

        // 2 turns -> visible on the far left edge, pinned to latest turn (index 1)
        state.beginUserTurn(turnID: "turn-2", text: "如何修复？")
        state.apply(.textDelta(
            turnID: "turn-2",
            itemID: "a2",
            delta: String(repeating: "已在 iOS 端修复。关闭云端同步时新建的目录会标记为待上传。\n\n", count: 25)
        ))
        state.apply(.turnCompleted(turnID: "turn-2", stopReason: .endTurn, usage: nil))
        timeline.update(state: state, immediate: true)
        timeline.layoutSubtreeIfNeeded()

        XCTAssertTrue(timeline.isTurnMinimapVisible)
        XCTAssertEqual(timeline.turnMinimapItemCount, 2)
        XCTAssertEqual(timeline.turnMinimapFrame.minX, 0)
        XCTAssertEqual(timeline.turnMinimapActiveIndex, 1)
        XCTAssertFalse(timeline.isTurnPreviewVisible)

        // Hovering bar 1 displays preview card to the right of the rail
        timeline.hoverTurnMinimapForTesting(at: 1)
        XCTAssertTrue(timeline.isTurnPreviewVisible)
        XCTAssertEqual(timeline.turnPreviewTitle, "如何修复？")
        XCTAssertTrue(timeline.turnPreviewSummary?.hasPrefix("已在 iOS 端修复。") == true)
        XCTAssertGreaterThan(timeline.turnPreviewFrame.minX, timeline.turnMinimapFrame.maxX)
        XCTAssertGreaterThanOrEqual(timeline.turnPreviewFrame.minY, 44)
        XCTAssertLessThanOrEqual(timeline.turnPreviewFrame.maxY, 600 - 110)

        // Hovering bar 0 switches preview seamlessly
        timeline.hoverTurnMinimapForTesting(at: 0)
        XCTAssertTrue(timeline.isTurnPreviewVisible)
        XCTAssertEqual(timeline.turnPreviewTitle, "第一个问题")
        XCTAssertTrue(timeline.turnPreviewSummary?.hasPrefix("第一轮回复内容") == true)

        // Clearing hover hides the preview card
        timeline.hoverTurnMinimapForTesting(at: nil)
        XCTAssertFalse(timeline.isTurnPreviewVisible)

        // Jumping to turn-1 scrolls upward and updates active index to 0
        let scrollView = try XCTUnwrap(timeline.subviews.first { $0 is NSScrollView } as? NSScrollView)
        let bottomScrollY = scrollView.contentView.bounds.origin.y
        timeline.scrollToTurn(id: "turn-1", animated: false)
        let afterJumpY = scrollView.contentView.bounds.origin.y
        XCTAssertLessThan(afterJumpY, bottomScrollY)
        XCTAssertEqual(timeline.turnMinimapActiveIndex, 0)

        // Narrow pane (< 320pt) automatically hides the minimap
        timeline.frame = NSRect(x: 0, y: 0, width: 280, height: 600)
        timeline.layoutSubtreeIfNeeded()
        XCTAssertFalse(timeline.isTurnMinimapVisible)
        XCTAssertFalse(timeline.isTurnPreviewVisible)
    }
}
