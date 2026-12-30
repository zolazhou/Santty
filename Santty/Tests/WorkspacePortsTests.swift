import AppKit
import XCTest
@testable import Santty

@MainActor
final class WorkspacePortsTests: XCTestCase {
    func testOnlyLoopbackWebLinksAreRewritten() throws {
        for host in ["LOCALHOST", "localhost.", "[::1]", "127.0.0.1", "0.0.0.0", "[::]"] {
            let url = try XCTUnwrap(NativeTerminalLink.url("https://\(host):5173/a%2Fb?q=%23#view"))
            let link = try XCTUnwrap(WorkspacePortLink(url))
            XCTAssertEqual(link.port, 5173)
            XCTAssertEqual(link.localURL(57001)?.absoluteString, "https://127.0.0.1:57001/a%2Fb?q=%23#view")
        }
        XCTAssertEqual(WorkspacePortLink(URL(string: "https://localhost/")!)?.port, 443)
        XCTAssertEqual(WorkspacePortLink(URL(string: "http://localhost/")!)?.port, 80)
        for text in ["http://localhost.example.com/", "http://localhost@external.test/", "file://localhost/foo"] {
            XCTAssertNil(WorkspacePortLink(URL(string: text)!))
        }
        for text in ["http://user@localhost:123/", "http://localhost:65536/", "http://localhost:0/"] {
            let link = try XCTUnwrap(WorkspacePortLink(URL(string: text)!))
            XCTAssertNil(link.port)
            XCTAssertNil(link.localURL(123))
        }
    }

    func testToolbarOnlyOffersPortsForRemoteWorkspaces() {
        let toolbar = WorkspaceToolbarView(frame: NSRect(x: 0, y: 0, width: 640, height: 32))
        let local = WorkspaceEntry(reference: UUID(), name: "Local")
        let remote = WorkspaceEntry(reference: UUID(), name: "Remote", kind: .herdr, remote: .init(id: "core", name: "box"))
        toolbar.updateWorkspaceEntries([local, remote], selectedID: remote.id)
        toolbar.updateAgents(count: 1, unread: 0)
        toolbar.layoutSubtreeIfNeeded()
        XCTAssertFalse(toolbar.portsButton.isHidden)
        let frame = toolbar.portsButton.convert(toolbar.portsButton.bounds, to: toolbar)
        XCTAssertGreaterThanOrEqual(frame.width, toolbar.portsButton.intrinsicContentSize.width)
        XCTAssertGreaterThanOrEqual(frame.minX, toolbar.tabStripView.frame.maxX)
        XCTAssertLessThanOrEqual(frame.maxX, toolbar.agentStatusButton.convert(toolbar.agentStatusButton.bounds, to: toolbar).minX)
        toolbar.updateWorkspaceEntries([local, remote], selectedID: local.id)
        XCTAssertTrue(toolbar.portsButton.isHidden)
    }

    func testAgentMarkdownRoutesWebLinksToItsOwnHost() {
        let host = AgentSessionHostView()
        let text = SelectableDisplayTextView()
        host.addSubview(text)
        var clicked: URL?
        host.onOpenWebLink = { clicked = $0; return true }
        let url = URL(string: "http://localhost:5173/agent")!
        text.clicked(onLink: url, at: 0)
        XCTAssertEqual(clicked, url)
    }

    func testManagedHelperSharesListenerAndOpensOnlyWhenReady() async throws {
        let remote = HerdrRemote(id: UUID().uuidString, name: "box")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(remote.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removeObject(forKey: "RelayTarget." + remote.id)
            try? FileManager.default.removeItem(at: directory)
        }
        let helper = directory.appendingPathComponent("santty")
        let done = directory.appendingPathComponent("done")
        let script = """
        #!/bin/sh
        [ "$*" = "--target=studio forward 5173 --workspace-core=\(remote.id) --json" ] || exit 1
        echo '{"status":"forwarding","remotePort":5173,"localPort":50001}'
        read -r unused
        touch "\(done.path)"
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var urls: [URL] = []
        let ports = WorkspacePorts(executable: helper) { urls.append($0) }
        defer { ports.stopAll() }
        let first = UUID(), second = UUID()
        let link = try XCTUnwrap(WorkspacePortLink(URL(string: "http://localhost:5173/path?q=1#abc")!))
        ports.forward(5173, remote: remote, owner: first, target: "studio", opening: link)
        ports.cancelOpen(owner: first)
        ports.forward(5173, remote: remote, owner: second)
        XCTAssertEqual(ports.forwards.count, 1)
        for _ in 0..<150 where ports.forwards.first?.state == .connecting {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(ports.forwards.first?.state, .ready(50001))
        XCTAssertEqual(ports.target(for: remote), "studio")
        XCTAssertTrue(urls.isEmpty)
        ports.stop(owner: first)
        XCTAssertEqual(ports.forwards.first?.owners, [second])
        ports.forward(5173, remote: remote, owner: second, opening: link)
        XCTAssertEqual(urls.map(\.absoluteString), ["http://127.0.0.1:50001/path?q=1#abc"])
        ports.stop(owner: second)
        XCTAssertTrue(ports.forwards.isEmpty)
        for _ in 0..<150 where !FileManager.default.fileExists(atPath: done.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path))
    }

    func testRemoteTerminalUsesBundledHelperAndReportsUnpairedTarget() async throws {
        let remote = HerdrRemote(id: UUID().uuidString, name: UUID().uuidString)
        let workspace = WorkspaceViewController()
        workspace.debugLoadForTesting()
        workspace.createRemoteHerdrWorkspace(remote)
        let owner = workspace.debugSelectedWorkspace
        let id = try XCTUnwrap(workspace.debugFocusedPaneID)
        let pane = try XCTUnwrap(workspace.debugPaneController(for: id) as? TerminalPaneController)
        let terminal = try XCTUnwrap(pane.terminalView)
        XCTAssertTrue(terminal.openLink(URL(string: "http://localhost:5173")!))
        XCTAssertEqual(workspace.ports.forwards.first?.owners, [owner])
        XCTAssertEqual(workspace.ports.forwards.first?.core, remote.id)
        for _ in 0..<250 where workspace.ports.forwards.first?.state == .connecting {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .failed(let reason) = workspace.ports.forwards.first?.state else { return XCTFail("Expected failed status") }
        XCTAssertTrue(reason.contains("target add"), reason)
        let popover = WorkspacePortsView(ports: workspace.ports, remote: remote, owner: owner).popover()
        let size = try XCTUnwrap(popover.contentViewController?.view.fittingSize)
        XCTAssertGreaterThan(size.height, 120)
        XCTAssertLessThan(size.height, 500)
        workspace.newWorkspace(nil)
        XCTAssertEqual(workspace.ports.forwards.count, 1)
        workspace.ports.stopAll()
        XCTAssertTrue(terminal.openLink(URL(string: "http://localhost:5173")!))
        XCTAssertTrue(workspace.ports.forwards.isEmpty)
    }
}
