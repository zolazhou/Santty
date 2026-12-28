import AppKit
import XCTest
@testable import Santty

final class WorkspaceStoreTests: XCTestCase {
    func testAutoResizeTriggerDefaultsForExistingSnapshotsAndRoundTripsEndpoints() throws {
        let old = Data(#"{"isEnabled":true,"ratios":{"horizontal":0.7,"vertical":0.7}}"#.utf8)
        let decoded = try JSONDecoder().decode(PaneAutoResizeConfiguration.self, from: old)
        XCTAssertEqual(decoded.trigger, .focus)
        XCTAssertTrue(decoded.isHorizontalEnabled)
        XCTAssertTrue(decoded.isVerticalEnabled)
        var saved = document()
        let id = saved.tabs[0].panes[0].id
        let config = PaneAutoResizeConfiguration(
            isEnabled: true, ratios: .init(horizontal: 0, vertical: 1), trigger: .unfocused,
            isHorizontalEnabled: true, isVerticalEnabled: false)
        saved.tabs[0].autoResize[id] = config
        try saved.validate()
        XCTAssertEqual(try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(saved)), saved)
        saved.tabs[0].autoResize[id]?.trigger = .focus
        XCTAssertThrowsError(try saved.validate())
        saved.tabs[0].autoResize[id]?.trigger = .unfocused
        for invalid in [CGFloat(-0.1), 1.1, .infinity, .nan] {
            saved.tabs[0].autoResize[id]?.ratios.horizontal = invalid
            XCTAssertThrowsError(try saved.validate())
        }
        let unknown = Data(#"{"isEnabled":true,"ratios":{"horizontal":0.7,"vertical":0.7},"trigger":"unknown"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(PaneAutoResizeConfiguration.self, from: unknown))
    }

    private func location() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory.appendingPathComponent("workspace.json")
    }

    private func document(title: String = "Shell") -> SavedWorkspace {
        let pane = SavedWorkspace.Pane(id: UUID(), kind: .localTerminal, title: title)
        let tab = SavedWorkspace.Tab(id: UUID(), layout: .panel(pane.id), panes: [pane], focusedPaneID: pane.id,
            autoResize: [:], detachedPaneIDs: [], floatingSizes: [:])
        return .init(selectedTabID: tab.id, tabs: [tab])
    }

    func testAtomicRoundTripPrivateFilesAndBackupRecovery() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try WorkspaceStore(url: url)
        let empty = try await store.load(); XCTAssertNil(empty.workspace)
        let first = document(title: "first")
        let second = document(title: "second")
        try await store.save(first); try await store.save(second)
        let saved = try await store.load(); XCTAssertEqual(saved.workspace, second)
        let mode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
        try Data("{broken".utf8).write(to: url)
        let recovered = try await store.load()
        XCTAssertEqual(recovered.workspace, first)
        XCTAssertNotNil(recovered.warning)
        try await store.save(first)
        let repaired = try await store.load(); XCTAssertEqual(repaired.workspace, first)
    }

    func testSecondInstanceCannotWriteAndKernelLockCanBeReacquired() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var owner: WorkspaceStore? = try WorkspaceStore(url: url)
        try await owner!.save(document())
        let other = try WorkspaceStore(url: url)
        XCTAssertFalse(other.canWrite)
        let loaded = try await other.load(); XCTAssertNotNil(loaded.warning)
        do { try await other.save(document()); XCTFail("Second instance wrote the file") } catch {}
        owner = nil
        let replacement = try WorkspaceStore(url: url)
        XCTAssertTrue(replacement.canWrite)
    }

    func testOldVersionsAreRejectedWithoutFallingBackOrOverwriting() async throws {
        for version in 0..<SavedWorkspace.currentVersion {
            let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let store = try WorkspaceStore(url: url)
            try await store.save(document(title: "backup"))
            try await store.save(document(title: "current"))
            let backup = try Data(contentsOf: store.backupURL)
            var unsupported = document(); unsupported.version = version
            let original = try JSONEncoder().encode(unsupported)
            try original.write(to: url)
            do { _ = try await store.load(); XCTFail("Unsupported version accepted or replaced by backup") } catch {}
            do { try await store.save(document()); XCTFail("Unsupported file overwritten") } catch {}
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(try Data(contentsOf: store.backupURL), backup)
        }
    }

    func testFutureVersionAndCorruptFilesAreNeverOverwritten() async throws {
        for content in ["{\"version\":99,\"tabs\":[]}", "{broken"] {
            let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let store = try WorkspaceStore(url: url)
            let bytes = Data(content.utf8)
            try bytes.write(to: url)
            do { _ = try await store.load(); XCTFail("Invalid file accepted") } catch {}
            do { try await store.save(document()); XCTFail("Unreadable file overwritten") } catch {}
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testFuturePrimaryDoesNotFallBackToOlderValidBackup() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try WorkspaceStore(url: url)
        try await store.save(document()); try await store.save(document())
        try Data("{\"version\":99,\"tabs\":[]}".utf8).write(to: url)
        do { _ = try await store.load(); XCTFail("A future file was downgraded") } catch {}
    }

    func testMultipleLocalWorkspacesRoundTripAndValidateAcrossGroups() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try WorkspaceStore(url: url)
        var saved = document()
        saved.localWorkspaceID = UUID(); saved.localWorkspaceName = "Default"
        let other = document(title: "Second shell")
        saved.otherLocalWorkspaces = [.init(id: UUID(), name: "Workspace 1", selectedTabID: other.selectedTabID, tabs: other.tabs)]
        try await store.save(saved)
        let loaded = try await store.load()
        XCTAssertEqual(loaded.workspace, saved)
        var invalid = saved
        invalid.otherLocalWorkspaces?[0].tabs = saved.tabs
        XCTAssertThrowsError(try invalid.validate(), "Tab and pane IDs cannot be reused across workspaces")
        invalid = saved; invalid.otherLocalWorkspaces?[0].selectedTabID = saved.selectedTabID
        XCTAssertThrowsError(try invalid.validate(), "A workspace cannot select another workspace's tab")
        invalid = saved; invalid.otherLocalWorkspaces?[0].name = ""
        XCTAssertThrowsError(try invalid.validate())
        invalid = saved; invalid.otherLocalWorkspaces?.append(saved.otherLocalWorkspaces![0])
        XCTAssertThrowsError(try invalid.validate())
        invalid = saved; invalid.version = 4
        XCTAssertThrowsError(try invalid.validate(), "Older apps must not overwrite the new format")
    }

    func testValidationRejectsBrokenLayoutsAndReferences() throws {
        var saved = document()
        saved.tabs[0].layout = .split(axis: .horizontal, children: [.panel(saved.tabs[0].panes[0].id)], fractions: [1])
        XCTAssertThrowsError(try saved.validate())
        saved = document(); saved.tabs[0].detachedPaneIDs = [saved.tabs[0].panes[0].id]
        XCTAssertThrowsError(try saved.validate())
        saved = document(); saved.tabs[0].floatingSizes[saved.tabs[0].panes[0].id] = CGSize(width: CGFloat.infinity, height: 40)
        XCTAssertThrowsError(try saved.validate())
    }

    func testOversizedFileAndSymlinkLockAreRejected() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try WorkspaceStore(url: url)
        try Data(repeating: 65, count: WorkspaceStore.maximumBytes + 1).write(to: url)
        do { _ = try await store.load(); XCTFail("Oversized file accepted") } catch {}
        let other = url.deletingLastPathComponent().appendingPathComponent("other.json")
        try FileManager.default.createSymbolicLink(atPath: other.appendingPathExtension("lock").path, withDestinationPath: url.path)
        XCTAssertThrowsError(try WorkspaceStore(url: other))
    }

    func testPaneZoomScaleValidationAndV10BackwardCompatibility() throws {
        let base = document()
        let encodedWithoutZoom = try JSONEncoder().encode(base)
        let jsonString = try XCTUnwrap(String(data: encodedWithoutZoom, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("zoomScale"), "Default unzoomed panes should omit zoomScale for v10 compatibility")
        let decodedLegacy = try JSONDecoder().decode(SavedWorkspace.self, from: encodedWithoutZoom)
        try decodedLegacy.validate()
        XCTAssertNil(decodedLegacy.tabs[0].panes[0].zoomScale)

        for valid in [SavedWorkspace.Pane.zoomScaleRange.lowerBound, 1.0, 1.35, SavedWorkspace.Pane.zoomScaleRange.upperBound] {
            var saved = document()
            saved.tabs[0].panes[0].zoomScale = valid
            try saved.validate()
            let roundTripped = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(saved))
            XCTAssertEqual(roundTripped.tabs[0].panes[0].zoomScale, valid)
        }

        for invalid in [CGFloat(-1), 0, 0.24, 4.01, .infinity, -.infinity, .nan] {
            var saved = document()
            saved.tabs[0].panes[0].zoomScale = invalid
            XCTAssertThrowsError(try saved.validate(), "Expected invalid zoomScale \(invalid) to fail validation")
        }
    }
}

@MainActor
final class WorkspaceRestorationTests: XCTestCase {

    private func location() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("restore-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory.appendingPathComponent("workspace.json")
    }

    private func document() -> SavedWorkspace {
        let first = SavedWorkspace.Pane(id: UUID(), kind: .localTerminal, name: "API", title: "Shell")
        let second = SavedWorkspace.Pane(id: UUID(), kind: .localTerminal, name: "Local", title: "Shell")
        let browser = SavedWorkspace.Pane(id: UUID(), kind: .browser, title: "Browser")
        let tab = SavedWorkspace.Tab(id: UUID(), layout: .split(axis: .horizontal,
            children: [.panel(first.id), .panel(second.id), .panel(browser.id)], fractions: [0.4, 0.3, 0.3]),
            panes: [first, second, browser], focusedPaneID: first.id, customTitle: "Dev",
            autoResize: [:], detachedPaneIDs: [], floatingSizes: [:])
        return .init(selectedTabID: tab.id, tabs: [tab])
    }

    func testFreshWorkspaceAutosavesWithoutAnExistingDocument() async throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let workspace = WorkspaceViewController()
        await workspace.prepareWorkspacePersistence(url: url)
        workspace.debugLoadForTesting()
        XCTAssertNil(workspace.workspacePersistenceError)
        XCTAssertTrue(workspace.hasWorkspacePersistence)
        try await Task.sleep(for: .milliseconds(450))
        let initial = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: url))
        XCTAssertEqual(initial, workspace.savedWorkspace())

        workspace.updateSelectedWorkspaceName("Project")
        try await Task.sleep(for: .milliseconds(450))
        let updated = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: url))
        XCTAssertEqual(updated.localWorkspaceName, "Project")
        XCTAssertEqual(updated.localWorkspaceID, initial.localWorkspaceID)

        workspace.updateSelectedWorkspaceName("Tools")
        try await workspace.flushWorkspaceState()
        let flushed = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: url))
        XCTAssertEqual(flushed.localWorkspaceName, "Tools")
    }

    func testSavedSplitFractionsSurviveStartupLayout() async throws {
        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let saved = document()
        do {
            let store = try WorkspaceStore(url: url)
            try await store.save(saved)
        }

        let workspace = WorkspaceViewController()
        await workspace.prepareWorkspacePersistence(url: url)
        workspace.debugLoadForTesting()
        XCTAssertEqual(workspace.debugLayoutNode, saved.tabs[0].layout)
        XCTAssertEqual(workspace.savedWorkspace().tabs[0].layout, saved.tabs[0].layout)
        try await workspace.flushWorkspaceState()
        let persisted = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: url))
        XCTAssertEqual(persisted.tabs[0].layout, saved.tabs[0].layout)
    }

    func testLocalWorkspaceSwitchingPaletteAndRestorationKeepIndependentTabs() async throws {
        let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
        let defaultID = try XCTUnwrap(workspace.savedWorkspace().localWorkspaceID)
        workspace.newBrowserPane(nil)
        workspace.debugSetFocusedPaneName("Default browser")
        let browserID = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.debugToggleFloatingPane()
        workspace.newTab(nil)
        let defaultTabs = workspace.debugTabIDs
        let defaultSelectedTab = workspace.debugSelectedTabID
        workspace.newWorkspace(nil)
        let secondID = try XCTUnwrap(workspace.savedWorkspace().localWorkspaceID)
        let secondTabs = workspace.debugTabIDs
        XCTAssertNotEqual(secondID, defaultID)
        XCTAssertEqual(workspace.savedWorkspace().localWorkspaceName, "Workspace 1")
        XCTAssertEqual(workspace.savedWorkspace().otherLocalWorkspaces?.first?.selectedTabID, defaultSelectedTab)
        workspace.newBrowserPane(nil)
        workspace.debugSetFocusedPaneName("Second browser")
        let secondBrowserID = try XCTUnwrap(workspace.debugFocusedPaneID)
        let defaultBrowser = try XCTUnwrap(workspace.paletteNavigationItems.first { $0.kind == .pane && $0.title == "Default browser" })
        XCTAssertFalse(defaultBrowser.isInCurrentWorkspace)
        defaultBrowser.perform()
        await Task.yield()
        XCTAssertEqual(workspace.savedWorkspace().localWorkspaceID, defaultID)
        XCTAssertEqual(workspace.debugTabIDs, defaultTabs)
        XCTAssertEqual(workspace.debugFocusedPaneID, browserID)
        XCTAssertEqual(workspace.debugActiveFloatingPaneState?.paneID, browserID)
        workspace.selectWorkspace("local." + secondID.uuidString)
        XCTAssertEqual(workspace.debugTabIDs, secondTabs)
        XCTAssertEqual(workspace.debugFocusedPaneID, secondBrowserID)
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace.savedWorkspace()))
        try saved.validate()
        let restored = WorkspaceViewController(); restored.debugLoadForTesting()
        try restored.restoreWorkspace(saved)
        XCTAssertEqual(restored.savedWorkspace().localWorkspaceID, secondID)
        XCTAssertEqual(restored.debugFocusedPaneID, secondBrowserID)
        restored.selectLocalWorkspace(defaultID)
        XCTAssertEqual(restored.debugTabIDs, defaultTabs)
        XCTAssertEqual(restored.debugFocusedPaneID, browserID)
        XCTAssertEqual(restored.debugActiveFloatingPaneState?.paneID, browserID)
        XCTAssertTrue(restored.debugRestoredPlaceholderCount > 0)
        let picker = try XCTUnwrap(((restored.view as? WindowContentView)?.mainView)?.toolbarView.workspaceSwitcher)
        XCTAssertEqual(picker.itemTitles, ["Default", "Workspace 1"])
        XCTAssertEqual(picker.titleOfSelectedItem, "Default")
    }

    func testRenamedLocalWorkspacesAndTabsPersistWithoutChangingTheirIDs() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let workspace = WorkspaceViewController()
        await workspace.prepareWorkspacePersistence(url: url)
        workspace.debugLoadForTesting()
        try workspace.restoreWorkspace(workspace.savedWorkspace())
        let projectID = try XCTUnwrap(workspace.savedWorkspace().localWorkspaceID)
        let logsID = try XCTUnwrap(workspace.debugSelectedTabID)
        workspace.updateSelectedWorkspaceName("  Project  ")
        workspace.debugSetSelectedTabTitle("  Logs  ")
        XCTAssertEqual(workspace.savedWorkspace().localWorkspaceID, projectID)
        XCTAssertEqual(workspace.debugSelectedTabID, logsID)
        XCTAssertEqual(((workspace.view as? WindowContentView)?.mainView)?.toolbarView.workspaceSwitcher.titleOfSelectedItem, "Project")
        XCTAssertTrue(workspace.paletteNavigationItems.contains { $0.kind == .workspace && $0.title == "Project" && $0.isCurrent })
        workspace.updateSelectedWorkspaceName("   ")
        workspace.updateSelectedWorkspaceName(String(repeating: "x", count: 1025))
        workspace.debugSetSelectedTabTitle(String(repeating: "x", count: 1025))
        XCTAssertEqual(workspace.savedWorkspace().localWorkspaceName, "Project")
        XCTAssertEqual(workspace.savedWorkspace().tabs.first?.customTitle, "Logs")
        try await Task.sleep(for: .milliseconds(350))
        let autosaved = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: url))
        XCTAssertEqual(autosaved.localWorkspaceName, "Project")
        XCTAssertEqual(autosaved.tabs.first?.customTitle, "Logs")
        workspace.newWorkspace(nil)
        workspace.updateSelectedWorkspaceName("Tools")
        workspace.debugSetSelectedTabTitle("Build")
        try await workspace.flushWorkspaceState()
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.otherLocalWorkspaces?.first?.name, "Project")
        XCTAssertEqual(saved.otherLocalWorkspaces?.first?.tabs.first?.customTitle, "Logs")
        let restored = WorkspaceViewController(); restored.debugLoadForTesting()
        try restored.restoreWorkspace(saved)
        XCTAssertEqual(restored.savedWorkspace().localWorkspaceName, "Tools")
        XCTAssertEqual(restored.savedWorkspace().tabs.first?.customTitle, "Build")
        restored.selectLocalWorkspace(projectID)
        XCTAssertEqual(restored.debugSelectedTabID, logsID)
        XCTAssertEqual(restored.savedWorkspace().localWorkspaceName, "Project")
        restored.debugSetSelectedTabTitle("   ")
        XCTAssertNil(restored.savedWorkspace().tabs.first?.customTitle, "Empty tab names restore automatic titles")
    }

    func testCloseLocalWorkspacePreservesOthersAndReplacesLastWithDefault() async throws {
        let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
        let defaultID = try XCTUnwrap(workspace.savedWorkspace().localWorkspaceID)
        let defaultTabs = workspace.debugTabIDs
        workspace.newWorkspace(nil)
        let secondID = try XCTUnwrap(workspace.savedWorkspace().localWorkspaceID)
        let alert = workspace.closeWorkspaceAlert()
        XCTAssertEqual(alert.messageText, "Close Workspace?")
        XCTAssertEqual(alert.alertStyle, .warning)
        XCTAssertEqual(alert.buttons.map(\.title), ["Close Workspace", "Cancel"])
        XCTAssertTrue(alert.informativeText.contains("Workspace 1"))
        workspace.closeLocalWorkspace(defaultID)
        XCTAssertEqual(workspace.savedWorkspace().localWorkspaceID, secondID, "A stale close target must not close the current workspace")
        workspace.closeLocalWorkspace(secondID)
        XCTAssertEqual(workspace.savedWorkspace().localWorkspaceID, defaultID)
        XCTAssertEqual(workspace.debugTabIDs, defaultTabs)
        XCTAssertNil(workspace.savedWorkspace().otherLocalWorkspaces)
        XCTAssertFalse(workspace.debugDidRequestWindowClose)
        workspace.closeLocalWorkspace(defaultID)
        XCTAssertEqual(workspace.savedWorkspace().localWorkspaceName, "Default")
        XCTAssertNotEqual(workspace.savedWorkspace().localWorkspaceID, defaultID)
        XCTAssertFalse(workspace.debugTabIDs.isEmpty)
        XCTAssertTrue(Set(defaultTabs).isDisjoint(with: workspace.debugTabIDs))
        try workspace.savedWorkspace().validate()
    }

    func testClosingLastTabOfOneLocalWorkspaceDoesNotCloseOtherWorkspaces() throws {
        let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
        let defaultID = workspace.savedWorkspace().localWorkspaceID
        let defaultTabs = workspace.debugTabIDs
        workspace.newWorkspace(nil)
        workspace.debugCloseTab(withID: try XCTUnwrap(workspace.debugSelectedTabID))
        XCTAssertEqual(workspace.savedWorkspace().localWorkspaceID, defaultID)
        XCTAssertEqual(workspace.debugTabIDs, defaultTabs)
        XCTAssertFalse(workspace.debugDidRequestWindowClose)
        try workspace.savedWorkspace().validate()
    }

    func testAutosaveSurvivesOwnerLossAndRestoresSavedPaneIDs() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = document()
        var workspace: WorkspaceViewController? = WorkspaceViewController()
        await workspace!.prepareWorkspacePersistence(url: url)
        workspace!.debugLoadForTesting()
        try workspace!.restoreWorkspace(original)
        workspace!.debugFocusPane(withID: original.tabs[0].panes[2].id)
        workspace!.debugSetFocusedPaneName("Docs")
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        // No orderly save/quit: the debounced snapshot must already be durable.
        workspace = nil
        let restored = WorkspaceViewController()
        await restored.prepareWorkspacePersistence(url: url)
        restored.debugLoadForTesting()
        XCTAssertEqual(restored.debugPaneIDsInTraversalOrder, original.tabs[0].layout?.paneIDsInTraversalOrder)
        XCTAssertEqual(restored.savedWorkspace().tabs[0].panes.first { $0.id == original.tabs[0].panes[2].id }?.name, "Docs")
    }

    func testDetachedFloatingAndAutoResizeStateRestore() async throws {
        var saved = document()
        let persistent = saved.tabs[0].panes[0].id
        let local = saved.tabs[0].panes[1].id
        let browser = saved.tabs[0].panes[2].id
        saved.tabs[0].layout = .split(axis: .vertical, children: [.panel(persistent), .panel(browser)], fractions: [0.6, 0.4])
        saved.tabs[0].detachedPaneIDs = [local]
        saved.tabs[0].floating = .init(paneID: browser, size: CGSize(width: 400, height: 300))
        saved.tabs[0].floatingSizes[browser] = CGSize(width: 400, height: 300)
        saved.tabs[0].autoResize[persistent] = WorkspaceFocusZoomConfiguration.defaultAutoResizeConfiguration
        let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
        try workspace.restoreWorkspace(saved)
        let restored = workspace.savedWorkspace().tabs[0]
        XCTAssertEqual(restored.layout, saved.tabs[0].layout)
        XCTAssertEqual(restored.detachedPaneIDs, [local])
        XCTAssertEqual(restored.floating, saved.tabs[0].floating)
        XCTAssertEqual(restored.autoResize, saved.tabs[0].autoResize)
    }

    func testSecondInstanceKeepsPlaceholdersAndClosesWithoutOverwritingOwner() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var saved = document()
        let owner = try WorkspaceStore(url: url); try await owner.save(saved)
        let before = try Data(contentsOf: url)
        let workspace = WorkspaceViewController()
        await workspace.prepareWorkspacePersistence(url: url); workspace.debugLoadForTesting()
        XCTAssertEqual(workspace.debugRestoredPlaceholderCount, 2)
        workspace.debugFocusPane(withID: saved.tabs[0].panes[2].id)
        workspace.debugSetFocusedPaneName("Unsaved second instance")
        try await workspace.flushWorkspaceState()
        let allowed = await workspace.confirmWorkspaceSaveForClose()
        XCTAssertTrue(allowed)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertTrue(owner.canWrite)
    }

    func testFailedSavePreservesWorkspaceAndUnreadableFile() async throws {
        let url = try location(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let invalid = Data("{broken".utf8); try invalid.write(to: url)
        let saved = document()
        let workspace = WorkspaceViewController()
        await workspace.prepareWorkspacePersistence(url: url); workspace.debugLoadForTesting()
        try workspace.restoreWorkspace(saved)
        do { try await workspace.flushWorkspaceState(); XCTFail("Unreadable file overwritten") } catch {}
        XCTAssertEqual(workspace.debugRestoredPlaceholderCount, 2)
        XCTAssertEqual(workspace.debugLayoutNode, saved.tabs[0].layout)
        XCTAssertEqual(try Data(contentsOf: url), invalid)
    }

    func testPerPaneZoomScalePersistsAndRestoresAcrossTerminalAgentAndBrowserPanes() async throws {
        let originalFontSize = TerminalSettings.fontSize
        TerminalSettings.fontSize = 13
        defer { TerminalSettings.fontSize = originalFontSize }

        let url = try location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        var workspace: WorkspaceViewController? = WorkspaceViewController()
        workspace!.nativeAgentSessionServiceForTesting = MockAgentService()
        await workspace!.prepareWorkspacePersistence(url: url)
        workspace!.debugLoadForTesting()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
            styleMask: [],
            backing: .buffered,
            defer: false
        )
        window.contentView = workspace!.view
        defer { window.contentView = nil }
        workspace!.view.layoutSubtreeIfNeeded()

        func publishFrameForOffscreenTest(_ view: NativeTerminalScrollView, text: String) {
            let output = view.renderer.output
            view.renderer.output = nil
            view.feed(text)
            view.renderer.output = output
        }

        // Create 4 panes: zoomed terminal, default terminal, zoomed agent session, zoomed browser.
        let zoomedTerminalID = try XCTUnwrap(workspace!.debugFocusedPaneID)
        workspace!.debugSplitFocusedPane(along: .horizontal)
        let defaultTerminalID = try XCTUnwrap(workspace!.debugFocusedPaneID)
        workspace!.newAgentSessionPane(nil)
        let agentPaneID = try XCTUnwrap(workspace!.debugFocusedPaneID)
        workspace!.newBrowserPane(nil)
        let browserPaneID = try XCTUnwrap(workspace!.debugFocusedPaneID)
        workspace!.view.layoutSubtreeIfNeeded()

        // Zoom the first terminal pane by +3pt (13 -> 16).
        let zoomedTerminal = try XCTUnwrap(workspace!.debugPaneController(for: zoomedTerminalID) as? TerminalPaneController)
        let terminalView = try XCTUnwrap(zoomedTerminal.terminalView)
        publishFrameForOffscreenTest(terminalView, text: "zoom persistence test")
        XCTAssertTrue(window.makeFirstResponder(terminalView.renderer))
        XCTAssertTrue(terminalView.hostActions.canPerform(.zoom))
        for _ in 0..<3 {
            terminalView.renderer.increaseFontSize(nil)
        }
        XCTAssertEqual(terminalView.renderer.font.pointSize, 16)
        XCTAssertEqual(try XCTUnwrap(zoomedTerminal.persistedZoomScale), 16.0 / 13.0, accuracy: 0.0001)

        // Zoom the agent pane by +4pt (13 -> 17).
        let agentPane = try XCTUnwrap(workspace!.debugPaneController(for: agentPaneID) as? AgentSessionPaneController)
        XCTAssertTrue(window.makeFirstResponder(agentPane.focusTargetView))
        for _ in 0..<4 {
            XCTAssertTrue(agentPane.zoom(by: 1))
        }
        XCTAssertEqual(agentPane.fontSize, 17)
        XCTAssertEqual(try XCTUnwrap(agentPane.persistedZoomScale), 17.0 / 13.0, accuracy: 0.0001)

        // Zoom the browser pane by +0.2 (1.0 -> 1.2).
        let browserPane = try XCTUnwrap(workspace!.debugPaneController(for: browserPaneID) as? BrowserPaneController)
        XCTAssertTrue(window.makeFirstResponder(browserPane.focusTargetView))
        XCTAssertTrue(browserPane.zoom(by: 0.1))
        XCTAssertTrue(browserPane.zoom(by: 0.1))
        XCTAssertEqual(browserPane.zoomScale, 1.2, accuracy: 0.0001)
        XCTAssertEqual(browserPane.browserHostView.webView.pageZoom, 1.2, accuracy: 0.0001)

        // Verify debounced autosave persists zoom scales to disk.
        try await Task.sleep(for: .milliseconds(450))
        let persisted = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: url))
        let persistedPanes = Dictionary(uniqueKeysWithValues: persisted.tabs[0].panes.map { ($0.id, $0) })
        XCTAssertEqual(try XCTUnwrap(persistedPanes[zoomedTerminalID]?.zoomScale), 16.0 / 13.0, accuracy: 0.0001)
        XCTAssertNil(persistedPanes[defaultTerminalID]?.zoomScale)
        XCTAssertEqual(try XCTUnwrap(persistedPanes[agentPaneID]?.zoomScale), 17.0 / 13.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(persistedPanes[browserPaneID]?.zoomScale), 1.2, accuracy: 0.0001)

        // Simulate restart into a fresh WorkspaceViewController.
        window.contentView = nil
        workspace = nil

        let restored = WorkspaceViewController()
        restored.nativeAgentSessionServiceForTesting = MockAgentService()
        await restored.prepareWorkspacePersistence(url: url)
        restored.debugLoadForTesting()
        window.contentView = restored.view
        restored.view.layoutSubtreeIfNeeded()

        // 1. Local terminal starts as placeholder and preserves zoomScale before activation.
        let placeholder = try XCTUnwrap(restored.debugPaneController(for: zoomedTerminalID) as? RestoredPanePlaceholderController)
        XCTAssertEqual(try XCTUnwrap(placeholder.savedPane.zoomScale), 16.0 / 13.0, accuracy: 0.0001)
        XCTAssertEqual(
            try XCTUnwrap(restored.savedWorkspace().tabs[0].panes.first { $0.id == zoomedTerminalID }?.zoomScale),
            16.0 / 13.0,
            accuracy: 0.0001
        )

        // Activating the placeholder restores the zoomed font size and keeps reset size at global 13pt.
        placeholder.onActivate?()
        let restoredTerminal = try XCTUnwrap(restored.debugPaneController(for: zoomedTerminalID) as? TerminalPaneController)
        let restoredTerminalView = try XCTUnwrap(restoredTerminal.terminalView)
        XCTAssertEqual(restoredTerminalView.renderer.font.pointSize, 16)
        XCTAssertEqual(restoredTerminalView.hostActions.zoomResetSize, 13)
        XCTAssertEqual(try XCTUnwrap(restoredTerminal.persistedZoomScale), 16.0 / 13.0, accuracy: 0.0001)

        // Pressing Cmd+0 resets restored terminal back to global 13pt and clears persisted zoomScale.
        restored.view.layoutSubtreeIfNeeded()
        publishFrameForOffscreenTest(restoredTerminalView, text: "after restore")
        XCTAssertTrue(window.makeFirstResponder(restoredTerminalView.renderer))
        XCTAssertTrue(restoredTerminalView.hostActions.canPerform(.zoom))
        restoredTerminalView.renderer.resetFontSize(nil)
        XCTAssertEqual(restoredTerminalView.renderer.font.pointSize, 13)
        XCTAssertNil(restoredTerminal.persistedZoomScale)
        XCTAssertNil(restored.savedWorkspace().tabs[0].panes.first { $0.id == zoomedTerminalID }?.zoomScale)

        // 2. Unzoomed local terminal stays at default.
        let unzoomedPlaceholder = try XCTUnwrap(restored.debugPaneController(for: defaultTerminalID) as? RestoredPanePlaceholderController)
        XCTAssertNil(unzoomedPlaceholder.savedPane.zoomScale)

        // 3. Agent session pane restores its typography zoom immediately.
        let restoredAgent = try XCTUnwrap(restored.debugPaneController(for: agentPaneID) as? AgentSessionPaneController)
        XCTAssertEqual(restoredAgent.fontSize, 17)
        XCTAssertEqual(try XCTUnwrap(restoredAgent.persistedZoomScale), 17.0 / 13.0, accuracy: 0.0001)

        // 4. Browser pane restores its pageZoom immediately.
        let restoredBrowser = try XCTUnwrap(restored.debugPaneController(for: browserPaneID) as? BrowserPaneController)
        XCTAssertEqual(restoredBrowser.zoomScale, 1.2, accuracy: 0.0001)
        XCTAssertEqual(restoredBrowser.browserHostView.webView.pageZoom, 1.2, accuracy: 0.0001)
    }

    func testHerdrTerminalZoomRestoresImmediatelyAndSurvivesSettingsChanges() throws {
        let originalFontSize = TerminalSettings.fontSize
        let originalPadding = TerminalSettings.padding
        TerminalSettings.fontSize = 13
        TerminalSettings.padding = 8
        defer {
            TerminalSettings.fontSize = originalFontSize
            TerminalSettings.padding = originalPadding
        }

        let paneID = UUID()
        let tabID = UUID()
        let pane = SavedWorkspace.Pane(
            id: paneID,
            kind: .herdrTerminal,
            title: "Herdr Shell",
            herdr: .init(coreID: "core_1", address: "t1"),
            zoomScale: 16.0 / 13.0
        )
        let tab = SavedWorkspace.Tab(
            id: tabID,
            layout: .panel(paneID),
            panes: [pane],
            focusedPaneID: paneID,
            autoResize: [:],
            detachedPaneIDs: [],
            floatingSizes: [:]
        )
        var saved = SavedWorkspace(selectedTabID: tabID, tabs: [tab])
        saved.workspaceKind = .herdr

        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        try workspace.restoreWorkspace(saved)

        let restoredTerminal = try XCTUnwrap(workspace.debugPaneController(for: paneID) as? TerminalPaneController)
        let terminalView = try XCTUnwrap(restoredTerminal.terminalView)
        XCTAssertEqual(terminalView.renderer.font.pointSize, 16)
        XCTAssertEqual(terminalView.hostActions.zoomResetSize, 13)
        XCTAssertEqual(try XCTUnwrap(restoredTerminal.persistedZoomScale), 16.0 / 13.0, accuracy: 0.0001)

        // Non-font settings updates must preserve the pane's restored zoom scale.
        TerminalSettings.padding = 12
        XCTAssertEqual(terminalView.settings?.padding, 12)
        XCTAssertEqual(terminalView.renderer.font.pointSize, 16)
        XCTAssertEqual(terminalView.hostActions.zoomResetSize, 13)
    }

}
