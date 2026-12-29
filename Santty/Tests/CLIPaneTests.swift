import AppKit
import Network
import XCTest
@testable import Santty

@MainActor
final class CLIPaneTests: XCTestCase {
    private func withPermissions<T>(control: Bool = true, input: Bool = true,
                                    _ body: (CLICommandRouter) async throws -> T) async rethrows -> T {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var values = previous
        values["cliControlEnabled"] = control; values["cliInputEnabled"] = input
        defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        return try await body(CLICommandRouter())
    }

    private func request(_ command: String, router: CLICommandRouter, pane: UUID? = nil) -> CLIRequest {
        CLIRequest(command: "pane." + command, paneID: pane, requestID: CLIRequestToken(instance: router.instanceID).rawValue)
    }

    func testParserValidatesOptionsBeforeConnecting() throws {
        let id = UUID().uuidString
        let parsed = try CLIInvocation.parse(["pane", "split", id, "--direction", "left", "--type", "agents", "--json"])
        XCTAssertEqual(parsed.request.command, "pane.split")
        XCTAssertEqual(parsed.request.paneType, "agents")
        XCTAssertTrue(parsed.json)
        let stdin = try CLIInvocation.parse(["pane", "send-text", id, "--stdin"])
        XCTAssertTrue(stdin.readsStdin)
        for args in [
            ["pane", "new"], ["pane", "split", id], ["pane", "split", id, "--direction", "diagonal"],
            ["pane", "close", id, "--focus"], ["pane", "rename", id, "a\nb"],
            ["pane", "resize", id, "--direction", "left", "--amount", "0"],
            ["pane", "send-text", id, "--text", "x", "--stdin"], ["read", id, "--stdin"],
            ["pane", "send-key", id, "Cmd+Q"], ["pane", "send-key", id, "Ctrl+Ctrl+C"],
            ["pane", "send-text", id, "--text", ""], ["pane", "close", id, "--force", "--force"],
            ["pane", "focus", id, "--request-id", "bad"], ["list", "--force"],
        ] { XCTAssertThrowsError(try CLIInvocation.parse(args), "\(args)") }
        for key in ["Enter", "Ctrl+C", "Shift+Tab", "Ctrl+Shift+A", "PageDown", "Left"] {
            XCTAssertNoThrow(try CLIKey(key))
        }
        var invalid = CLIRequest(command: "pane.send-text", paneID: UUID(), text: String(repeating: "x", count: 65537),
                                 requestID: CLIRequestToken(instance: UUID()).rawValue)
        XCTAssertThrowsError(try invalid.validate())
        invalid.text = "a\0b"
        XCTAssertThrowsError(try invalid.validate())
        invalid.text = "中文🙂\nsecond line"
        XCTAssertNoThrow(try invalid.validate())
    }

    func testBrowserURLValidationAndLegacyCapabilities() throws {
        let id = UUID()
        let url = "http://127.0.0.1:5173/index.html?name=hello%20world#preview"
        let args = ["pane", "split", id.uuidString, "--direction", "right", "--type", "browser"]
        let blank = try CLIInvocation.parse(args).request
        let preview = try CLIInvocation.parse(args + ["--url", url]).request
        XCTAssertEqual(try preview.initialBrowserURL()?.absoluteString, url)
        XCTAssertNoThrow(try CLIInvocation.parse(args + ["--url", "http://[::1]:5173/"]))
        for invalid in ["", "localhost:5173", "http:/preview", "https://", "file:///tmp/index.html",
                        "javascript:alert(1)", "https://example.com/a b", "https://example.com/%ZZ",
                        "http://%20/", "http://%2F/", "http://example.com:65536/",
                        "https://example.com/" + String(repeating: "a", count: 8192)] {
            XCTAssertThrowsError(try CLIInvocation.parse(args + ["--url", invalid]))
        }
        XCTAssertThrowsError(try CLIInvocation.parse(["pane", "new", "--workspace", id.uuidString, "--url", url]))
        XCTAssertThrowsError(try CLIInvocation.parse(["pane", "focus", id.uuidString, "--url", url]))
        XCTAssertThrowsError(try CLIInvocation.parse(["list", "--url", url]))

        let legacy = CLIResponse(capabilities: CLICapabilities(commands: ["pane.split"],
            controlEnabled: true, inputEnabled: false, instanceID: id))
        let response = try JSONDecoder().decode(CLIResponse.self, from: JSONEncoder().encode(legacy))
        var capabilities = try XCTUnwrap(response.capabilities)
        XCTAssertNoThrow(try capabilities.requireSupport(for: blank))
        XCTAssertThrowsError(try capabilities.requireSupport(for: preview)) {
            XCTAssertEqual(($0 as? CLIError)?.code, "unsupported_command")
        }
        capabilities.supportsBrowserURL = true
        XCTAssertNoThrow(try capabilities.requireSupport(for: preview))
    }

    func testCapabilitiesAndSeparatePermissions() async throws {
        await withPermissions(control: false, input: false) { router in
            let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
            let id = workspace.debugFocusedPaneID!
            let capabilities = await router.handle(CLIRequest(command: "capabilities"), workspace: workspace)
            XCTAssertEqual(capabilities.version, 2)
            XCTAssertEqual(capabilities.capabilities?.controlEnabled, false)
            XCTAssertTrue(capabilities.capabilities?.commands.contains("pane.close") == true)
            XCTAssertEqual(capabilities.capabilities?.supportsBrowserURL, true)
            var preview = request("split", router: router, pane: id)
            preview.paneType = "browser"; preview.direction = "right"; preview.url = "http://127.0.0.1:5173"
            let deniedPreview = await router.handle(preview, workspace: workspace)
            XCTAssertEqual(deniedPreview.errorCode, "permission_denied")
            XCTAssertEqual(workspace.debugPaneIDsInTraversalOrder, [id])
            let close = await router.handle(request("close", router: router, pane: id), workspace: workspace)
            XCTAssertEqual(close.errorCode, "permission_denied")
            var input = request("send-text", router: router, pane: id); input.text = "hello"
            let denied = await router.handle(input, workspace: workspace)
            XCTAssertEqual(denied.errorCode, "permission_denied")
            let list = await router.handle(CLIRequest(command: "list"), workspace: workspace)
            XCTAssertNil(list.error)
            XCTAssertEqual(list.tabs?.first?.panes.first?.rect, [0, 0, 1, 1])
        }
        await withPermissions(control: true, input: false) { router in
            let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
            var rename = request("rename", router: router, pane: workspace.debugFocusedPaneID); rename.name = "API"
            let result = await router.handle(rename, workspace: workspace)
            XCTAssertNil(result.error)
            var input = request("send-key", router: router, pane: workspace.debugFocusedPaneID); input.key = "Enter"
            let denied = await router.handle(input, workspace: workspace)
            XCTAssertEqual(denied.errorCode, "permission_denied")
        }
    }

    func testBrowserPreviewSplitPreservesResponderAndNewCanFocus() async throws {
        try await withPermissions(input: false) { router in
            let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
            let originalTab = workspace.debugSelectedTabID
            let anchor = try XCTUnwrap(workspace.debugFocusedPaneID)
            let window = NSWindow(contentRect: workspace.view.frame, styleMask: [], backing: .buffered, defer: false)
            window.contentView = workspace.view
            workspace.viewDidAppear()
            defer { window.contentView = nil }
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
            workspace.view.addSubview(field)
            XCTAssertTrue(window.makeFirstResponder(field))
            let responder = window.firstResponder

            var split = request("split", router: router, pane: anchor)
            split.direction = "right"; split.paneType = "browser"; split.url = "file:///tmp/index.html"
            let invalid = await router.handle(split, workspace: workspace)
            XCTAssertEqual(invalid.errorCode, "invalid_request")
            XCTAssertEqual(workspace.debugPaneIDsInTraversalOrder, [anchor])

            let server = try startPreviewServer()
            defer { server.cancel() }
            let port = try XCTUnwrap(server.port)
            split.url = "http://127.0.0.1:\(port.rawValue)/preview"
            let created = await router.handle(split, workspace: workspace)
            let browser = try XCTUnwrap(created.paneID)
            XCTAssertEqual(created.status, "created")
            XCTAssertEqual(created.tabID, originalTab)
            XCTAssertEqual(created.workspaceID, workspace.debugSelectedWorkspace)
            XCTAssertEqual(workspace.debugPaneIDsInTraversalOrder, [anchor, browser])
            XCTAssertEqual(workspace.savedWorkspace().tabs.first?.panes.first { $0.id == browser }?.browserURL, split.url)
            XCTAssertEqual(workspace.debugFocusedPaneID, anchor)
            XCTAssertTrue(window.firstResponder === responder)

            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let host = try XCTUnwrap(descendants(workspace.view).compactMap { $0 as? BrowserPaneHostView }.first)
            let deadline = Date().addingTimeInterval(10)
            while host.webView.title != "Generated preview", Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(host.webView.title, "Generated preview")
            XCTAssertTrue(window.firstResponder === responder)

            let retried = await router.handle(split, workspace: workspace)
            XCTAssertEqual(retried.paneID, browser)
            split.url = "http://127.0.0.1:\(port.rawValue)/other"
            let conflict = await router.handle(split, workspace: workspace)
            XCTAssertEqual(conflict.errorCode, "request_conflict")
            XCTAssertEqual(workspace.debugPaneIDsInTraversalOrder, [anchor, browser])

            var new = request("new", router: router)
            new.workspaceID = workspace.debugSelectedWorkspace
            new.paneType = "browser"; new.url = split.url; new.focus = true
            let tab = await router.handle(new, workspace: workspace)
            let tabID = try XCTUnwrap(tab.tabID)
            let paneID = try XCTUnwrap(tab.paneID)
            XCTAssertNotEqual(tabID, originalTab)
            XCTAssertEqual(workspace.debugSelectedTabID, tabID)
            XCTAssertEqual(workspace.debugFocusedPaneID, paneID)
            XCTAssertTrue(workspace.debugFocusedPaneIsBrowser)
            XCTAssertEqual(workspace.savedWorkspace().tabs.first { $0.id == tabID }?.panes.first?.browserURL, new.url)
        }
    }

    private func startPreviewServer() throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "CLIPaneTests.preview")
        let listening = expectation(description: "Preview server is listening")
        server.stateUpdateHandler = { state in
            if case .ready = state { listening.fulfill() }
        }
        let body = "<title>Generated preview</title><p>Rendered by Santty</p>"
        let response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        server.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        server.start(queue: queue)
        wait(for: [listening], timeout: 5)
        return server
    }

    func testBackgroundCreationRenameAndRetryKeepSelectionAndResponder() async throws {
        try await withPermissions { router in
            let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
            let owner = workspace.debugSelectedWorkspace
            let selected = workspace.debugSelectedTabID
            let focused = try XCTUnwrap(workspace.debugFocusedPaneID)
            let window = NSWindow(contentRect: workspace.view.frame, styleMask: [], backing: .buffered, defer: false)
            window.contentView = workspace.view
            workspace.viewDidAppear()
            defer { window.contentView = nil }
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
            workspace.view.addSubview(field); window.makeFirstResponder(field)
            let responder = window.firstResponder
            var create = request("new", router: router); create.workspaceID = owner; create.paneType = "agents"
            let operation = create
            let firstAttempt = Task { @MainActor in await router.handle(operation, workspace: workspace) }
            let concurrentAttempt = Task { @MainActor in await router.handle(operation, workspace: workspace) }
            let created = await firstAttempt.value
            let concurrent = await concurrentAttempt.value
            XCTAssertEqual(created.paneID, concurrent.paneID)
            XCTAssertNil(created.error)
            let id = try XCTUnwrap(created.paneID)
            let retried = await router.handle(create, workspace: workspace)
            XCTAssertEqual(retried.paneID, id)
            var caseVariant = create; caseVariant.requestID = create.requestID?.lowercased()
            let canonicalRetry = await router.handle(caseVariant, workspace: workspace)
            XCTAssertEqual(canonicalRetry.paneID, id)
            XCTAssertEqual(workspace.debugTabIDs.count, 2)
            var split = request("split", router: router, pane: id); split.direction = "left"; split.paneType = "browser"
            let second = await router.handle(split, workspace: workspace)
            XCTAssertNil(second.error)
            XCTAssertEqual(workspace.debugLayoutNode(forTabID: created.tabID!)?.paneIDsInTraversalOrder, [second.paneID!, id])
            var rename = request("rename", router: router, pane: second.paneID); rename.name = " API 中文 "
            let renamed = await router.handle(rename, workspace: workspace)
            XCTAssertNil(renamed.error)
            let list = try workspace.handleCLIRequest(.init(command: "list"))
            XCTAssertEqual(list.tabs?.flatMap(\.panes).first { $0.id == second.paneID }?.name, "API 中文")
            XCTAssertEqual(list.tabs?.flatMap(\.panes).first { $0.id == second.paneID }?.rect, [0, 0, 0.5, 1])
            rename.requestID = CLIRequestToken(instance: router.instanceID).rawValue; rename.name = ""
            _ = await router.handle(rename, workspace: workspace)
            XCTAssertNil(try workspace.handleCLIRequest(.init(command: "list")).tabs?.flatMap(\.panes).first { $0.id == second.paneID }?.name)
            XCTAssertEqual(workspace.debugSelectedTabID, selected)
            XCTAssertEqual(workspace.debugFocusedPaneID, focused)
            XCTAssertTrue(window.firstResponder === responder)
            var visibleSplit = request("split", router: router, pane: focused)
            visibleSplit.direction = "right"; visibleSplit.paneType = "browser"
            let visible = await router.handle(visibleSplit, workspace: workspace)
            XCTAssertNil(visible.error)
            XCTAssertTrue(window.firstResponder === responder)
            XCTAssertEqual(workspace.debugFocusedPaneID, focused)
            var conflict = create; conflict.paneType = "browser"
            let rejected = await router.handle(conflict, workspace: workspace)
            XCTAssertEqual(rejected.errorCode, "request_conflict")
            var expired = create
            expired.requestID = CLIRequestToken(instance: router.instanceID, now: Date().addingTimeInterval(-601)).rawValue
            let old = await router.handle(expired, workspace: workspace)
            XCTAssertEqual(old.errorCode, "request_expired")
            expired.requestID = CLIRequestToken(instance: UUID()).rawValue
            let stale = await router.handle(expired, workspace: workspace)
            XCTAssertEqual(stale.errorCode, "stale_request")
            try workspace.savedWorkspace().validate()
        }
    }

    func testCrossWorkspaceAndSidebarTargetsPreserveBackendAndFocus() async throws {
        try await withPermissions { router in
            let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
            let local = workspace.debugSelectedWorkspace
            let localPane = try XCTUnwrap(workspace.debugFocusedPaneID)
            let remote = HerdrRemote(id: "cli-test-remote-core", name: "box")
            XCTAssertTrue(workspace.createRemoteHerdrWorkspace(remote))
            let remoteID = workspace.debugSelectedWorkspace
            let remotePane = try XCTUnwrap(workspace.debugFocusedPaneID)
            var create = request("new", router: router); create.workspaceID = local
            let created = await router.handle(create, workspace: workspace)
            XCTAssertNil(created.error)
            let saved = workspace.savedWorkspace()
            XCTAssertEqual(saved.otherLocalWorkspaces?.first { $0.id == local }?.tabs.first { $0.id == created.tabID }?.panes.first?.kind, .localTerminal)
            var backgroundClose = request("close", router: router, pane: created.paneID); backgroundClose.force = true
            let closedBackground = await router.handle(backgroundClose, workspace: workspace)
            XCTAssertNil(closedBackground.error)
            XCTAssertEqual(workspace.debugSelectedWorkspace, remoteID)
            XCTAssertEqual(workspace.savedWorkspace().otherLocalWorkspaces?.first { $0.id == local }?.tabs.count, 1)
            var split = request("split", router: router, pane: remotePane); split.direction = "down"
            let remoteSplit = await router.handle(split, workspace: workspace)
            XCTAssertNil(remoteSplit.error)
            XCTAssertEqual(workspace.savedWorkspace().herdrRemote, remote)
            XCTAssertTrue(workspace.savedWorkspace().tabs[0].panes.allSatisfy { $0.kind == .herdrTerminal })
            workspace.toggleSidebar(nil)
            let sidebar = try XCTUnwrap(workspace.debugSidebarPaneIDs.first)
            split = request("split", router: router, pane: sidebar); split.direction = "down"; split.paneType = "agents"
            let sidebarSplit = await router.handle(split, workspace: workspace)
            XCTAssertNil(sidebarSplit.error)
            XCTAssertEqual(workspace.debugSelectedWorkspace, remoteID)
            XCTAssertEqual(workspace.debugFocusedPaneID, remotePane)
            XCTAssertFalse(workspace.debugSidebarFocused)
            let list = try workspace.handleCLIRequest(.init(command: "list"))
            XCTAssertEqual(list.tabs?.first { $0.workspaceID == local }?.panes.first { $0.id == localPane }?.rect, [0, 0, 1, 1])
            XCTAssertEqual(list.tabs?.first { $0.region == "sidebar" }?.panes.first { $0.id == sidebarSplit.paneID }?.rect, [0, 0.5, 1, 0.5])
            workspace.toggleSidebar(nil)
            let focusedSidebar = await router.handle(request("focus", router: router, pane: sidebarSplit.paneID), workspace: workspace)
            XCTAssertNil(focusedSidebar.error)
            XCTAssertTrue(workspace.debugSidebarVisible)
            XCTAssertTrue(workspace.debugSidebarFocused)
            let focus = await router.handle(request("focus", router: router, pane: localPane), workspace: workspace)
            XCTAssertNil(focus.error)
            XCTAssertEqual(workspace.debugSelectedWorkspace, local)
            XCTAssertEqual(workspace.debugFocusedPaneID, localPane)
            var closeWorkspacePane = request("close", router: router, pane: localPane); closeWorkspacePane.force = true
            let removedWorkspace = await router.handle(closeWorkspacePane, workspace: workspace)
            XCTAssertNil(removedWorkspace.error)
            XCTAssertEqual(workspace.debugSelectedWorkspace, remoteID)
            XCTAssertFalse(workspace.savedWorkspace().otherLocalWorkspaces?.contains { $0.id == local } == true)
            try workspace.savedWorkspace().validate()
        }
    }

    func testCloseRequiresForceAndDoesNotFocusUnrelatedPanes() async throws {
        try await withPermissions { router in
            let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
            let first = try XCTUnwrap(workspace.debugFocusedPaneID)
            var split = request("split", router: router, pane: first); split.direction = "right"
            let created = await router.handle(split, workspace: workspace)
            let second = try XCTUnwrap(created.paneID)
            let denied = await router.handle(request("close", router: router, pane: second), workspace: workspace)
            XCTAssertEqual(denied.errorCode, "confirmation_required")
            var close = request("close", router: router, pane: second); close.force = true
            let closed = await router.handle(close, workspace: workspace)
            XCTAssertNil(closed.error)
            XCTAssertEqual(closed.status, "closed")
            XCTAssertEqual(workspace.debugFocusedPaneID, first)
            XCTAssertEqual(workspace.debugPaneIDsInTraversalOrder, [first])
            let retry = await router.handle(close, workspace: workspace)
            XCTAssertNil(retry.error)
            XCTAssertEqual(retry.status, "closed")
            var missing = close; missing.requestID = CLIRequestToken(instance: router.instanceID).rawValue
            let absent = await router.handle(missing, workspace: workspace)
            XCTAssertEqual(absent.errorCode, "pane_not_found")
            close = request("close", router: router, pane: first); close.force = true
            let last = await router.handle(close, workspace: workspace)
            XCTAssertNil(last.error)
            XCTAssertFalse(workspace.debugDidRequestWindowClose)
            workspace.finishCLIReply(requestID: closed.requestID)
            XCTAssertFalse(workspace.debugDidRequestWindowClose, "Another completed close must not finalize this operation")
            workspace.finishCLIReply(requestID: last.requestID)
            XCTAssertTrue(workspace.debugDidRequestWindowClose)
        }
    }

    func testListReportsNestedRectsFromTopLeftAndExcludesFoldedPanes() throws {
        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        let left = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.debugSplitFocusedPane(along: .horizontal)
        let top = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.debugSplitFocusedPane(along: .vertical)
        let bottom = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.debugUpdateSplitFractions(at: [.child(1)], to: [0.375, 0.625])

        func listedPanes() throws -> [CLIPane] {
            let response = try workspace.handleCLIRequest(.init(command: "list"))
            return try XCTUnwrap(response.tabs?.first(where: \.isSelected)?.panes)
        }

        let panes = try listedPanes()
        XCTAssertEqual(panes.first { $0.id == left }?.rect, [0, 0, 0.5, 1])
        XCTAssertEqual(panes.first { $0.id == top }?.rect, [0.5, 0, 0.5, 0.375])
        XCTAssertEqual(panes.first { $0.id == bottom }?.rect, [0.5, 0.375, 0.5, 0.625])

        workspace.debugSetPaneAutoResizeConfiguration(.init(
            isEnabled: true, ratios: .init(horizontal: 0, vertical: 0), trigger: .unfocused), for: left)
        workspace.debugFocusPane(withID: left)
        workspace.debugFocusPane(withID: bottom)
        let folded = try listedPanes()
        XCTAssertNil(try XCTUnwrap(folded.first { $0.id == left }).rect)
        XCTAssertEqual(folded.first { $0.id == top }?.rect, [0, 0, 1, 0.375])
        XCTAssertEqual(workspace.debugFocusedPaneID, bottom)
    }

    func testLayoutDirectionsResizeClampingAndUnsupportedOverlays() async throws {
        let a = UUID(), b = UUID()
        let node = LayoutNode.split(axis: .horizontal, children: [.panel(a), .panel(b)], fractions: [0.5, 0.5])
        var resize = CLIRequest(command: "pane.resize", paneID: a, direction: "right", amount: 40)
        let changed = try CLIPaneLayout.apply(resize, to: node, size: NSSize(width: 1000, height: 600))
        XCTAssertGreaterThan(try XCTUnwrap(changed.parentSplitContext(for: a)).currentFocusedFraction, 0.5)
        resize.amount = 10000
        let clamped = try CLIPaneLayout.apply(resize, to: node, size: NSSize(width: 1000, height: 600))
        let geometry = TilingLayout.compute(node: clamped, rect: NSRect(x: 0, y: 0, width: 1000, height: 600), dividerThickness: AppAppearanceSettings.workspaceDividerThickness)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(geometry.panePlacements.first { $0.paneID == b }).frame.width, 239.99)
        resize.direction = "left"
        XCTAssertThrowsError(try CLIPaneLayout.apply(resize, to: node, size: NSSize(width: 1000, height: 600)))
        let vertical = LayoutNode.split(axis: .vertical, children: [.panel(a), .panel(b)], fractions: [0.5, 0.5])
        let moved = try CLIPaneLayout.apply(.init(command: "pane.move", paneID: b, direction: "up"), to: vertical, size: NSSize(width: 1000, height: 600))
        XCTAssertEqual(moved.paneIDsInTraversalOrder, [b, a])
        try await withPermissions { router in
            let workspace = WorkspaceViewController(); workspace.debugLoadForTesting()
            let id = try XCTUnwrap(workspace.debugFocusedPaneID)
            workspace.debugToggleFloatingPane()
            let before = workspace.debugLayoutNode

            // Non-split layout mutations still reject active floating overlays.
            var move = request("move", router: router, pane: id); move.direction = "right"
            let denied = await router.handle(move, workspace: workspace)
            XCTAssertEqual(denied.errorCode, "unsupported_layout")
            XCTAssertEqual(workspace.debugLayoutNode, before)
            XCTAssertNotNil(workspace.debugActiveFloatingPaneState)

            // Splitting a floating pane splits at its docked slot while keeping the floating overlay intact.
            var split = request("split", router: router, pane: id)
            split.direction = "down"
            let splitResult = await router.handle(split, workspace: workspace)
            XCTAssertNil(splitResult.error)
            XCTAssertEqual(splitResult.status, "created")
            let createdID = try XCTUnwrap(splitResult.paneID)
            XCTAssertEqual(workspace.debugActiveFloatingPaneState?.paneID, id)
            XCTAssertEqual(workspace.debugFocusedPaneID, id)
            XCTAssertEqual(workspace.debugLayoutNode?.paneIDsInTraversalOrder, [id, createdID])

            // Explicit --focus dismisses the floating overlay and focuses the newly split pane.
            var focusedSplit = request("split", router: router, pane: id)
            focusedSplit.direction = "right"
            focusedSplit.focus = true
            let focusedResult = await router.handle(focusedSplit, workspace: workspace)
            XCTAssertNil(focusedResult.error)
            let focusedCreatedID = try XCTUnwrap(focusedResult.paneID)
            XCTAssertNil(workspace.debugActiveFloatingPaneState)
            XCTAssertEqual(workspace.debugFocusedPaneID, focusedCreatedID)
        }
    }

    func testLocalTerminalInputDoesNotChangeResponderOrClipboard() async throws {
        let fixture = try PrivatePaneFixture(), pane = fixture.pane
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [], backing: .buffered, defer: false)
        window.contentView = pane.hostView
        defer { window.contentView = nil }
        pane.startIfNeeded(); pane.fitToSize()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        pane.hostView.addSubview(field); window.makeFirstResponder(field)
        let responder = window.firstResponder
        let changeCount = NSPasteboard.general.changeCount
        let text = "printf 'CLI-%s-OK\\n' INPUT"
        try pane.sendForCLI(.init(command: "pane.send-text", text: text))
        try await Task.sleep(for: .milliseconds(100))
        let beforeEnter = try await pane.readForCLI(.init(command:"read",paneID:pane.id))
        XCTAssertFalse(beforeEnter.text?.contains("CLI-INPUT-OK") == true,"Sending text must not submit it")
        try pane.sendForCLI(.init(command: "pane.send-key", key: "Enter"))
        var found = false
        for _ in 0..<200 {
            if try await pane.readForCLI(.init(command: "read", paneID: pane.id)).text?.contains("CLI-INPUT-OK") == true { found = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(found)
        XCTAssertTrue(window.firstResponder === responder)
        XCTAssertEqual(NSPasteboard.general.changeCount, changeCount)
        pane.enterScrollMode()
        XCTAssertThrowsError(try pane.sendForCLI(.init(command: "pane.send-key", key: "Enter")))
        let offlineOwner = try makeUnstartedHerdrOwner()
        let offline = TerminalPaneController(id:offlineOwner.paneID,session:offlineOwner)
        XCTAssertThrowsError(try offline.sendForCLI(.init(command: "pane.send-text", text: "never replay")))
        try await fixture.stop()
    }

    func testNativeAgentPaneSendTextSubmitsMessageWithoutFocusOrClipboardChanges() async throws {
        actor MockCLIAgentAdapter: AgentProviderAdapter {
            nonisolated let providerID: NativeAgentProviderID
            nonisolated let events: AsyncStream<AgentSessionEvent>
            private let continuation: AsyncStream<AgentSessionEvent>.Continuation
            private(set) var sentPrompts: [AgentPromptRequest] = []
            var completeImmediately = true

            init(providerID: NativeAgentProviderID) {
                self.providerID = providerID
                let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
                self.events = stream
                self.continuation = continuation
            }

            func setCompleteImmediately(_ value: Bool) {
                completeImmediately = value
            }

            func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
                let result = AgentSessionStartResult(
                    sessionID: "cli-agent-sess",
                    serverName: "Mock CLI Agent",
                    serverVersion: "1.0.0",
                    capabilities: NativeAgentCapabilities(supportsResume: true, supportsModelSelection: true, supportsPermissionModes: true),
                    models: [NativeAgentModelInfo(id: "mock-model", displayName: "Mock Model")],
                    selectedModelID: "mock-model"
                )
                continuation.yield(.sessionReady(
                    sessionID: result.sessionID,
                    serverName: result.serverName,
                    serverVersion: result.serverVersion,
                    capabilities: result.capabilities,
                    models: result.models,
                    selectedModelID: result.selectedModelID
                ))
                return result
            }

            func sendPrompt(_ request: AgentPromptRequest) async throws {
                sentPrompts.append(request)
                continuation.yield(.turnStarted(turnID: request.turnID))
                if completeImmediately {
                    continuation.yield(.textDelta(turnID: request.turnID, itemID: nil, delta: "Reply to: \(request.text)"))
                    continuation.yield(.turnCompleted(turnID: request.turnID, stopReason: .endTurn, usage: nil))
                }
            }

            func finishTurn(turnID: String) {
                continuation.yield(.turnCompleted(turnID: turnID, stopReason: .endTurn, usage: nil))
            }

            func cancelTurn() async throws {}
            func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {}
            func setModel(_ modelID: String, reasoningEffort: String?) async throws {}
            func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {}
            func stop() async { continuation.finish() }
        }

        let adapter = MockCLIAgentAdapter(providerID: .antigravity)
        let workspace = WorkspaceViewController()
        workspace.nativeAgentSessionServiceForTesting = MockAgentService(adapterFactory: { _ in adapter })
        workspace.debugLoadForTesting()
        let window = NSWindow(contentRect: workspace.view.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = workspace.view
        workspace.viewDidAppear()
        defer { window.contentView = nil }

        let terminalID = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.newAgentSessionPane(nil)
        let agentPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        let agentPaneID = agentPane.id

        // Move focus back to an external text field so we can verify CLI send-text never steals focus.
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        workspace.view.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let responder = window.firstResponder
        let changeCount = NSPasteboard.general.changeCount

        let composerTextView = try XCTUnwrap(agentPane.focusTargetView as? NSTextView)
        XCTAssertEqual(composerTextView.string, "")

        // Permission check: cliInputEnabled == false must reject send-text and send-key on Native Agent panes too.
        await withPermissions(control: true, input: false) { router in
            var denied = request("send-text", router: router, pane: agentPaneID)
            denied.text = "should be denied"
            let response = await router.handle(denied, workspace: workspace)
            XCTAssertEqual(response.errorCode, "permission_denied")
            XCTAssertEqual(composerTextView.string, "")
        }

        try await withPermissions(control: true, input: true) { router in
            // 0. santty list exposes threadID for agentSession panes (and omits it for terminal panes),
            //    and the Native Agent launchSpec carries SANTTY_PANE_ID + SANTTY_THREAD_ID.
            let listResponse = await router.handle(CLIRequest(command: "list"), workspace: workspace)
            let listedPanes = listResponse.tabs?.flatMap(\.panes) ?? []
            let listedAgent = try XCTUnwrap(listedPanes.first(where: { $0.id == agentPaneID }))
            XCTAssertEqual(listedAgent.kind, "agentSession")
            XCTAssertEqual(listedAgent.threadID, agentPane.state.threadID)
            let listedTerminal = try XCTUnwrap(listedPanes.first(where: { $0.id == terminalID }))
            XCTAssertEqual(listedTerminal.kind, "terminal")
            XCTAssertNil(listedTerminal.threadID)

            let localLaunchSpec = try XCTUnwrap(agentPane.resolvedLaunchSpec(for: agentPane.providerID))
            let version = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            XCTAssertEqual(localLaunchSpec.extraEnvironment["TERM_PROGRAM"], "Santty")
            XCTAssertEqual(localLaunchSpec.extraEnvironment["TERM_PROGRAM_VERSION"], version)
            XCTAssertEqual(localLaunchSpec.extraEnvironment["SANTTY_PANE_ID"], agentPaneID.uuidString)
            XCTAssertEqual(localLaunchSpec.extraEnvironment["SANTTY_THREAD_ID"], agentPane.state.threadID.uuidString)

            // Remote Native Agent panes also receive SANTTY_PANE_ID + SANTTY_THREAD_ID,
            // while still strictly excluding the local SANTTY_CONTROL_SOCKET.
            let remotePane = AgentSessionPaneController(
                providerID: .codex,
                workingDirectory: "/srv/project",
                remote: HerdrRemote(id: "linux-review-box", name: "Linux Review"),
                adapterFactory: { _ in adapter }
            )
            let remoteLaunchSpec = try XCTUnwrap(remotePane.resolvedLaunchSpec(for: .codex))
            XCTAssertEqual(remoteLaunchSpec.extraEnvironment["SANTTY_PANE_ID"], remotePane.id.uuidString)
            XCTAssertEqual(remoteLaunchSpec.extraEnvironment["SANTTY_THREAD_ID"], remotePane.state.threadID.uuidString)
            XCTAssertEqual(remoteLaunchSpec.extraEnvironment["SANTTY_TARGET"], "app:" + CLIControlServer.appID.uuidString)
            XCTAssertNil(remoteLaunchSpec.extraEnvironment["SANTTY_CONTROL_SOCKET"])
            XCTAssertNil(remoteLaunchSpec.extraEnvironment["TERM_PROGRAM"])
            XCTAssertNil(remoteLaunchSpec.extraEnvironment["TERM_PROGRAM_VERSION"])
            try await remotePane.closeHandle.finish(.terminate)

            // 1. Pressing Enter on an empty composer is rejected.
            var emptyEnter = request("send-key", router: router, pane: agentPaneID)
            emptyEnter.key = "Enter"
            let emptyEnterResponse = await router.handle(emptyEnter, workspace: workspace)
            XCTAssertEqual(emptyEnterResponse.errorCode, "invalid_request")

            // 2. Non-Enter keys remain terminal-only.
            var ctrlC = request("send-key", router: router, pane: agentPaneID)
            ctrlC.key = "Ctrl+C"
            let ctrlCResponse = await router.handle(ctrlC, workspace: workspace)
            XCTAssertEqual(ctrlCResponse.errorCode, "not_terminal")

            // 3. send-text inserts text into Composer WITHOUT submitting or opening completion palettes.
            var firstChunk = request("send-text", router: router, pane: agentPaneID)
            firstChunk.text = "  Summarize @README.md"
            let chunk1Accepted = await router.handle(firstChunk, workspace: workspace)
            XCTAssertNil(chunk1Accepted.error)
            XCTAssertEqual(chunk1Accepted.status, "accepted")
            XCTAssertEqual(chunk1Accepted.paneID, agentPaneID)
            XCTAssertEqual(chunk1Accepted.threadID, agentPane.state.threadID)
            XCTAssertEqual(composerTextView.string, "  Summarize @README.md")
            XCTAssertFalse(agentPane.hasPresentedFloatingPicker)
            XCTAssertTrue(agentPane.state.turns.isEmpty, "Sending text must not submit it")

            // Shift+Enter inserts a newline without submitting.
            var shiftEnter = request("send-key", router: router, pane: agentPaneID)
            shiftEnter.key = "Shift+Enter"
            let shiftEnterAccepted = await router.handle(shiftEnter, workspace: workspace)
            XCTAssertNil(shiftEnterAccepted.error)
            XCTAssertEqual(composerTextView.string, "  Summarize @README.md\n")
            XCTAssertTrue(agentPane.state.turns.isEmpty)

            // Appending another chunk stays in Composer until Enter.
            var secondChunk = request("send-text", router: router, pane: agentPaneID)
            secondChunk.text = "in two bullets  "
            let chunk2Accepted = await router.handle(secondChunk, workspace: workspace)
            XCTAssertNil(chunk2Accepted.error)
            XCTAssertEqual(composerTextView.string, "  Summarize @README.md\nin two bullets  ")
            XCTAssertTrue(agentPane.state.turns.isEmpty)

            // 4. send-key Enter submits the composed text, clears the Composer, and coalesces retries.
            var submitEnter = request("send-key", router: router, pane: agentPaneID)
            submitEnter.key = "Enter"
            let submitted = await router.handle(submitEnter, workspace: workspace)
            XCTAssertNil(submitted.error)
            XCTAssertEqual(submitted.status, "accepted")
            XCTAssertEqual(submitted.paneID, agentPaneID)
            XCTAssertEqual(submitted.threadID, agentPane.state.threadID)
            XCTAssertEqual(composerTextView.string, "")

            // Retry with the same requestID must coalesce and not submit twice.
            let retried = await router.handle(submitEnter, workspace: workspace)
            XCTAssertNil(retried.error)
            XCTAssertEqual(retried.status, "accepted")
            XCTAssertEqual(retried.threadID, agentPane.state.threadID)

            // Wait for mock adapter to receive prompt and finish the turn.
            let deadline = Date().addingTimeInterval(5)
            while agentPane.state.turns.last?.status != .completed(.endTurn), Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let prompts = await adapter.sentPrompts
            XCTAssertEqual(prompts.count, 1)
            XCTAssertEqual(prompts.first?.text, "Summarize @README.md\nin two bullets")
            XCTAssertEqual(agentPane.state.turns.count, 1)
            XCTAssertEqual(agentPane.state.turns.first?.userText, "Summarize @README.md\nin two bullets")
            XCTAssertTrue(window.firstResponder === responder)
            XCTAssertEqual(NSPasteboard.general.changeCount, changeCount)

            // 5. Busy agent rejects send-text and send-key Enter with code "busy" without polluting Composer.
            await adapter.setCompleteImmediately(false)
            var secondText = request("send-text", router: router, pane: agentPaneID)
            secondText.text = "Long running task"
            let secondTextResponse = await router.handle(secondText, workspace: workspace)
            XCTAssertEqual(secondTextResponse.status, "accepted")
            var secondEnter = request("send-key", router: router, pane: agentPaneID)
            secondEnter.key = "Enter"
            let secondEnterResponse = await router.handle(secondEnter, workspace: workspace)
            XCTAssertEqual(secondEnterResponse.status, "accepted")
            XCTAssertEqual(composerTextView.string, "")

            var whileBusyText = request("send-text", router: router, pane: agentPaneID)
            whileBusyText.text = "Should fail while busy"
            let busyTextResponse = await router.handle(whileBusyText, workspace: workspace)
            XCTAssertEqual(busyTextResponse.errorCode, "busy")
            XCTAssertEqual(composerTextView.string, "")

            var whileBusyEnter = request("send-key", router: router, pane: agentPaneID)
            whileBusyEnter.key = "Enter"
            let busyEnterResponse = await router.handle(whileBusyEnter, workspace: workspace)
            XCTAssertEqual(busyEnterResponse.errorCode, "busy")

            // Finish the in-flight turn cleanly before teardown.
            let busyWaitDeadline = Date().addingTimeInterval(5)
            while await adapter.sentPrompts.count < 2, Date() < busyWaitDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            if let activeTurnID = await adapter.sentPrompts.last?.turnID {
                await adapter.finishTurn(turnID: activeTurnID)
            }
            _ = terminalID
        }

        // 6. Disconnected / unavailable adapter preserves drafted text in Composer on Enter failure
        //    and leaves no phantom turn.
        let failingWorkspace = WorkspaceViewController()
        failingWorkspace.nativeAgentSessionServiceForTesting = MockAgentService()
        failingWorkspace.debugLoadForTesting()
        failingWorkspace.newAgentSessionPane(nil)
        let failingAgentPane = try XCTUnwrap(failingWorkspace.debugFocusedAgentSessionPaneController)
        let failingComposer = try XCTUnwrap(failingAgentPane.focusTargetView as? NSTextView)
        await withPermissions(control: true, input: true) { router in
            var draftReq = request("send-text", router: router, pane: failingAgentPane.id)
            draftReq.text = "Hello offline agent"
            let draftResponse = await router.handle(draftReq, workspace: failingWorkspace)
            XCTAssertEqual(draftResponse.status, "accepted")
            XCTAssertEqual(failingComposer.string, "Hello offline agent")

            var failEnter = request("send-key", router: router, pane: failingAgentPane.id)
            failEnter.key = "Enter"
            let failedResponse = await router.handle(failEnter, workspace: failingWorkspace)
            XCTAssertEqual(failedResponse.errorCode, "input_unavailable")
            XCTAssertEqual(failingComposer.string, "Hello offline agent")
            XCTAssertTrue(failingAgentPane.state.turns.isEmpty)
        }

        try await agentPane.closeHandle.finish(.terminate)
        try await failingAgentPane.closeHandle.finish(.terminate)
    }

    func testCLISplitFromNativeAgentPaneInheritsWorkingDirectory() async throws {
        let workspace = WorkspaceViewController()
        workspace.nativeAgentSessionServiceForTesting = MockAgentService()
        workspace.debugLoadForTesting()

        let initialTerminalID = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.debugSetPaneWorkingDirectory("/tmp/cli-agent-cwd", for: initialTerminalID)
        workspace.newAgentSessionPane(nil)
        let agentPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        XCTAssertEqual(agentPane.workingDirectory, "/tmp/cli-agent-cwd")

        workspace.debugSetPaneWorkingDirectory("/tmp/cli-other-cwd", for: initialTerminalID)

        try await withPermissions(control: true, input: false) { router in
            var split = request("split", router: router, pane: agentPane.id)
            split.direction = "right"
            let response = await router.handle(split, workspace: workspace)
            XCTAssertEqual(response.status, "created")
            let createdID = try XCTUnwrap(response.paneID)
            XCTAssertEqual(workspace.debugLaunchForTesting(for: createdID)?.workingDirectory, "/tmp/cli-agent-cwd")
        }

        try await agentPane.closeHandle.finish(.terminate)
    }

    func testCLISplitAndNewSupportNativeAgentPaneType() async throws {
        let parsedSplit = try CLIInvocation.parse([
            "pane", "split", UUID().uuidString, "--direction", "down", "--type", "agent", "--json",
        ])
        XCTAssertEqual(parsedSplit.request.command, "pane.split")
        XCTAssertEqual(parsedSplit.request.paneType, "agent")
        XCTAssertEqual(parsedSplit.request.direction, "down")

        let parsedNew = try CLIInvocation.parse([
            "pane", "new", "--workspace", UUID().uuidString, "--type", "agent", "--json",
        ])
        XCTAssertEqual(parsedNew.request.command, "pane.new")
        XCTAssertEqual(parsedNew.request.paneType, "agent")

        let workspace = WorkspaceViewController()
        workspace.nativeAgentSessionServiceForTesting = MockAgentService()
        workspace.debugLoadForTesting()

        let anchorID = try XCTUnwrap(workspace.debugFocusedPaneID)
        workspace.debugSetPaneWorkingDirectory("/tmp/cli-split-agent-cwd", for: anchorID)

        try await withPermissions(control: true, input: false) { router in
            var split = request("split", router: router, pane: anchorID)
            split.direction = "down"
            split.paneType = "agent"
            let splitResponse = await router.handle(split, workspace: workspace)
            XCTAssertNil(splitResponse.error)
            XCTAssertEqual(splitResponse.status, "created")
            let splitPaneID = try XCTUnwrap(splitResponse.paneID)
            let splitThreadID = try XCTUnwrap(splitResponse.threadID)
            XCTAssertEqual(workspace.debugFocusedPaneID, anchorID)

            let list = await router.handle(CLIRequest(command: "list"), workspace: workspace)
            let panes = list.tabs?.first?.panes ?? []
            let created = try XCTUnwrap(panes.first(where: { $0.id == splitPaneID }))
            XCTAssertEqual(created.kind, "agentSession")
            XCTAssertEqual(created.threadID, splitThreadID)
            XCTAssertEqual(created.cwd, "/tmp/cli-split-agent-cwd")

            let workspaceID = try XCTUnwrap(list.tabs?.first?.workspaceID)
            var newReq = CLIRequest(
                command: "pane.new",
                workspaceID: workspaceID,
                paneType: "agent",
                requestID: CLIRequestToken(instance: router.instanceID).rawValue
            )
            newReq.focus = false
            let newResponse = await router.handle(newReq, workspace: workspace)
            XCTAssertNil(newResponse.error)
            XCTAssertEqual(newResponse.status, "created")
            XCTAssertNotNil(newResponse.paneID)
            XCTAssertNotNil(newResponse.threadID)
        }
    }
}
