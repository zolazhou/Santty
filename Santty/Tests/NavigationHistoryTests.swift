import AppKit
import XCTest
@testable import Santty

final class NavigationHistoryTests: XCTestCase {
    func testHistoryRecordBackForwardAndBranching() {
        var history = NavigationHistory<String>()
        XCTAssertNil(history.current)
        XCTAssertFalse(history.canGoBack())
        XCTAssertFalse(history.canGoForward())

        history.record("A")
        history.record("A")
        XCTAssertEqual(history.entries, ["A"])
        XCTAssertFalse(history.canGoBack())

        history.record("B")
        history.record("C")
        XCTAssertEqual(history.entries, ["A", "B", "C"])
        XCTAssertEqual(history.current, "C")
        XCTAssertTrue(history.canGoBack())
        XCTAssertFalse(history.canGoForward())

        XCTAssertEqual(history.goBack(), "B")
        XCTAssertEqual(history.current, "B")
        XCTAssertTrue(history.canGoBack())
        XCTAssertTrue(history.canGoForward())

        // Re-recording the active entry preserves forward history.
        history.record("B")
        XCTAssertEqual(history.entries, ["A", "B", "C"])
        XCTAssertTrue(history.canGoForward())

        XCTAssertEqual(history.goBack(), "A")
        XCTAssertFalse(history.canGoBack())
        XCTAssertTrue(history.canGoForward())

        XCTAssertEqual(history.goForward(), "B")
        // Recording a new destination truncates forward history.
        history.record("D")
        XCTAssertEqual(history.entries, ["A", "B", "D"])
        XCTAssertEqual(history.current, "D")
        XCTAssertFalse(history.canGoForward())
        XCTAssertEqual(history.goBack(), "B")
    }

    func testHistoryPruneCollapsesAdjacentDuplicatesAndPreservesCursor() {
        var history = NavigationHistory<String>()
        history.record("A")
        history.record("B")
        history.record("A")
        XCTAssertTrue(history.canGoBack())

        // Removing B collapses [A, A] -> [A], preventing a self-jump.
        XCTAssertFalse(history.canGoBack(isValid: { $0 != "B" }))
        history.prune(isValid: { $0 != "B" })
        XCTAssertEqual(history.entries, ["A"])
        XCTAssertEqual(history.currentIndex, 0)

        history.reset(to: "A")
        history.record("B")
        history.record("C")
        history.record("D")
        XCTAssertEqual(history.goBack(), "C")

        // Removing current entry C moves cursor to B while keeping D forward.
        history.prune(isValid: { $0 != "C" })
        XCTAssertEqual(history.entries, ["A", "B", "D"])
        XCTAssertEqual(history.current, "B")
        XCTAssertEqual(history.goForward(), "D")
        XCTAssertEqual(history.goBack(), "B")
        XCTAssertEqual(history.goBack(), "A")
    }

    func testHistoryRespectsMaxEntriesCapacity() {
        var history = NavigationHistory<Int>(maxEntries: 3)
        for value in 1...5 {
            history.record(value)
        }
        XCTAssertEqual(history.entries, [3, 4, 5])
        XCTAssertEqual(history.current, 5)
        XCTAssertEqual(history.goBack(), 4)
        XCTAssertEqual(history.goBack(), 3)
        XCTAssertNil(history.goBack())
    }

    @MainActor
    func testPaneNavigationHistoryWithinTabAndPruningClosedPanes() throws {
        let controller = WorkspaceViewController()
        controller.debugLoadForTesting()

        let p1 = try XCTUnwrap(controller.debugFocusedPaneID)
        XCTAssertFalse(command(controller, id: "pane.history.previous").isEnabled)
        XCTAssertFalse(command(controller, id: "pane.history.next").isEnabled)

        controller.debugSplitFocusedPane(along: .horizontal)
        let p2 = try XCTUnwrap(controller.debugFocusedPaneID)
        controller.debugSplitFocusedPane(along: .vertical)
        let p3 = try XCTUnwrap(controller.debugFocusedPaneID)

        XCTAssertTrue(command(controller, id: "pane.history.previous").isEnabled)
        XCTAssertFalse(command(controller, id: "pane.history.next").isEnabled)

        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertEqual(controller.debugFocusedPaneID, p2)
        XCTAssertTrue(command(controller, id: "pane.history.previous").isEnabled)
        XCTAssertTrue(command(controller, id: "pane.history.next").isEnabled)

        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertEqual(controller.debugFocusedPaneID, p1)
        XCTAssertFalse(command(controller, id: "pane.history.previous").isEnabled)
        XCTAssertTrue(command(controller, id: "pane.history.next").isEnabled)

        XCTAssertTrue(controller.performKeybindingAction(.navigateNextPane))
        XCTAssertEqual(controller.debugFocusedPaneID, p2)

        // Closing p3 prunes forward history.
        controller.debugPerformClosePane(withID: p3)
        XCTAssertFalse(command(controller, id: "pane.history.next").isEnabled)
        XCTAssertTrue(command(controller, id: "pane.history.previous").isEnabled)

        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertEqual(controller.debugFocusedPaneID, p1)
    }

    @MainActor
    func testPaneNavigationHistorySpansTabsWorkspacesAndSidebar() throws {
        let controller = WorkspaceViewController()
        controller.debugLoadForTesting()

        let w1 = controller.debugSelectedWorkspace
        let t1 = try XCTUnwrap(controller.debugSelectedTabID)
        let p1 = try XCTUnwrap(controller.debugFocusedPaneID)

        // Create second tab in W1.
        controller.debugNewTab()
        let t2 = try XCTUnwrap(controller.debugSelectedTabID)
        let p2 = try XCTUnwrap(controller.debugFocusedPaneID)

        // Open sidebar and focus a sidebar pane.
        controller.toggleSidebar(nil)
        let s1 = try XCTUnwrap(controller.debugSidebarPaneIDs.first)
        controller.debugFocusSidebarPane(s1)
        XCTAssertTrue(controller.debugSidebarFocused)

        // Hide sidebar; focus returns to p2 in W1/T2.
        controller.toggleSidebar(nil)
        XCTAssertFalse(controller.debugSidebarVisible)
        XCTAssertFalse(controller.debugSidebarFocused)
        XCTAssertEqual(controller.debugFocusedPaneID, p2)

        // Create second workspace W2 with T3/P3.
        controller.newWorkspace(nil)
        let w2 = controller.debugSelectedWorkspace
        XCTAssertNotEqual(w2, w1)
        let t3 = try XCTUnwrap(controller.debugSelectedTabID)
        let p3 = try XCTUnwrap(controller.debugFocusedPaneID)

        // Back from W2/T3/P3 -> W1/T2/P2.
        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertEqual(controller.debugSelectedWorkspace, w1)
        XCTAssertEqual(controller.debugSelectedTabID, t2)
        XCTAssertEqual(controller.debugFocusedPaneID, p2)
        XCTAssertFalse(controller.debugSidebarFocused)

        // Back from W1/T2/P2 -> Sidebar S1 (automatically reopens sidebar).
        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertTrue(controller.debugSidebarVisible)
        XCTAssertTrue(controller.debugSidebarFocused)
        XCTAssertEqual(controller.debugSidebarFocusedPaneID, s1)

        // Back from Sidebar S1 -> W1/T2/P2 -> W1/T1/P1.
        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertFalse(controller.debugSidebarFocused)
        XCTAssertEqual(controller.debugSelectedTabID, t2)
        XCTAssertEqual(controller.debugFocusedPaneID, p2)

        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertEqual(controller.debugSelectedWorkspace, w1)
        XCTAssertEqual(controller.debugSelectedTabID, t1)
        XCTAssertEqual(controller.debugFocusedPaneID, p1)
        XCTAssertFalse(command(controller, id: "pane.history.previous").isEnabled)

        // Forward back all the way to W2/T3/P3.
        XCTAssertTrue(controller.performKeybindingAction(.navigateNextPane))
        XCTAssertEqual(controller.debugFocusedPaneID, p2)
        XCTAssertTrue(controller.performKeybindingAction(.navigateNextPane))
        XCTAssertTrue(controller.debugSidebarFocused)
        XCTAssertEqual(controller.debugSidebarFocusedPaneID, s1)
        XCTAssertTrue(controller.performKeybindingAction(.navigateNextPane))
        XCTAssertEqual(controller.debugFocusedPaneID, p2)
        XCTAssertTrue(controller.performKeybindingAction(.navigateNextPane))
        XCTAssertEqual(controller.debugSelectedWorkspace, w2)
        XCTAssertEqual(controller.debugSelectedTabID, t3)
        XCTAssertEqual(controller.debugFocusedPaneID, p3)
        XCTAssertFalse(command(controller, id: "pane.history.next").isEnabled)
    }

    @MainActor
    func testTabNavigationHistorySpansWorkspacesAndPrunesClosedTabs() throws {
        let controller = WorkspaceViewController()
        controller.debugLoadForTesting()

        let w1 = controller.debugSelectedWorkspace
        let t1 = try XCTUnwrap(controller.debugSelectedTabID)
        XCTAssertFalse(command(controller, id: "tab.history.previous").isEnabled)
        XCTAssertFalse(command(controller, id: "tab.history.next").isEnabled)

        controller.debugNewTab()
        let t2 = try XCTUnwrap(controller.debugSelectedTabID)

        // Switch back to T1 inside W1 so W1's selectedTabID is T1, then jump to W2.
        controller.debugSelectTab(withID: t1)
        controller.newWorkspace(nil)
        let w2 = controller.debugSelectedWorkspace
        let t3 = try XCTUnwrap(controller.debugSelectedTabID)

        controller.debugNewTab()
        let t4 = try XCTUnwrap(controller.debugSelectedTabID)

        // History: [T1, T2, T1, T3, T4]
        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousTab))
        XCTAssertEqual(controller.debugSelectedWorkspace, w2)
        XCTAssertEqual(controller.debugSelectedTabID, t3)

        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousTab))
        XCTAssertEqual(controller.debugSelectedWorkspace, w1)
        XCTAssertEqual(controller.debugSelectedTabID, t1)

        // Stepping back to T2 in W1 without recording an intermediate tab.
        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousTab))
        XCTAssertEqual(controller.debugSelectedWorkspace, w1)
        XCTAssertEqual(controller.debugSelectedTabID, t2)

        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousTab))
        XCTAssertEqual(controller.debugSelectedWorkspace, w1)
        XCTAssertEqual(controller.debugSelectedTabID, t1)
        XCTAssertFalse(command(controller, id: "tab.history.previous").isEnabled)

        // Forward: T1 -> T2 -> T1 -> T3 -> T4.
        XCTAssertTrue(controller.performKeybindingAction(.navigateNextTab))
        XCTAssertEqual(controller.debugSelectedTabID, t2)

        // Close T2 (the currently selected tab); focus moves to T1 and history prunes T2.
        controller.debugCloseTab(withID: t2)
        XCTAssertEqual(controller.debugSelectedTabID, t1)

        // Forward still reaches T3 and T4 in W2!
        XCTAssertTrue(controller.performKeybindingAction(.navigateNextTab))
        XCTAssertEqual(controller.debugSelectedWorkspace, w2)
        XCTAssertEqual(controller.debugSelectedTabID, t3)

        XCTAssertTrue(controller.performKeybindingAction(.navigateNextTab))
        XCTAssertEqual(controller.debugSelectedWorkspace, w2)
        XCTAssertEqual(controller.debugSelectedTabID, t4)
        XCTAssertFalse(command(controller, id: "tab.history.next").isEnabled)
    }

    @MainActor
    func testCrossWorkspaceJumpToNonSelectedTabDoesNotPolluteTabHistory() throws {
        let controller = WorkspaceViewController()
        controller.debugLoadForTesting()

        let w1 = controller.debugSelectedWorkspace
        let t1 = try XCTUnwrap(controller.debugSelectedTabID)
        let p1 = try XCTUnwrap(controller.debugFocusedPaneID)

        controller.debugNewTab()
        let t2 = try XCTUnwrap(controller.debugSelectedTabID)
        _ = try XCTUnwrap(controller.debugFocusedPaneID)

        // Leave W1 with T2 selected, jump to P1 (in T1) later? First create W2 while W1 has T2 selected.
        controller.debugSelectTab(withID: t1)
        controller.debugSelectTab(withID: t2)
        controller.newWorkspace(nil)
        let w2 = controller.debugSelectedWorkspace
        let t3 = try XCTUnwrap(controller.debugSelectedTabID)

        // Navigate back to P1 via pane history: W2/T3 -> W1/T2 -> W1/T1/P1.
        // Now switch directly to W2/T3 again via palette, then back to P1 via palette:
        // W1's selectedTabID was T2 before we select T1; verify intermediate T2 is not inserted.
        controller.selectLocalWorkspace(w1)
        controller.debugSelectTab(withID: t2)
        controller.selectLocalWorkspace(w2)
        // Tab history tip is now [..., T2, T3].
        // Jump via palette directly to W1 / T1 / P1.
        let paletteItem = try XCTUnwrap(controller.paletteNavigationItems.first {
            $0.kind == .pane && $0.id.hasSuffix(".\(p1.uuidString)")
        })
        paletteItem.perform()
        XCTAssertEqual(controller.debugSelectedWorkspace, w1)
        XCTAssertEqual(controller.debugSelectedTabID, t1)
        XCTAssertEqual(controller.debugFocusedPaneID, p1)

        // Previous tab must be T3 (not intermediate T2!).
        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousTab))
        XCTAssertEqual(controller.debugSelectedWorkspace, w2)
        XCTAssertEqual(controller.debugSelectedTabID, t3)
    }

    @MainActor
    func testPaneNavigationHistoryRevealsDetachedAndPreservesFloatingPanes() throws {
        let controller = WorkspaceViewController()
        controller.debugLoadForTesting()

        let p1 = try XCTUnwrap(controller.debugFocusedPaneID)
        controller.debugSplitFocusedPane(along: .horizontal)
        let p2 = try XCTUnwrap(controller.debugFocusedPaneID)
        controller.debugToggleFloatingPane()
        XCTAssertEqual(controller.debugActiveFloatingPaneState?.paneID, p2)

        controller.debugNewTab()
        let p3 = try XCTUnwrap(controller.debugFocusedPaneID)

        // Navigate back to floating p2 in Tab 1.
        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertEqual(controller.debugFocusedPaneID, p2)
        XCTAssertEqual(controller.debugActiveFloatingPaneState?.paneID, p2)

        // Focus p1 and detach it; focus moves back to p2.
        controller.debugHandlePaneFocusRequest(withID: p1)
        controller.debugDetachFocusedPane()
        XCTAssertEqual(controller.debugFocusedPaneID, p2)
        XCTAssertNil(controller.debugActiveDetachedPaneID)

        // Navigate back to detached p1 -> reveals p1!
        XCTAssertTrue(controller.performKeybindingAction(.navigatePreviousPane))
        XCTAssertEqual(controller.debugActiveDetachedPaneID, p1)
        XCTAssertEqual(controller.debugFocusedPaneID, p1)

        // Forward returns to p2; p3 is no longer forward since we branched.
        XCTAssertTrue(controller.performKeybindingAction(.navigateNextPane))
        XCTAssertEqual(controller.debugFocusedPaneID, p2)
        XCTAssertNotEqual(controller.debugFocusedPaneID, p3)
    }

    @MainActor
    private func command(_ controller: WorkspaceViewController, id: String) -> AppCommandSnapshot {
        controller.debugCommandSnapshots.first { $0.id == id }!
    }
}
