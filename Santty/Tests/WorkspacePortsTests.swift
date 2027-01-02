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

    func testRemovingMachineOnlyStopsItsOwnForwards() {
        let ports = WorkspacePorts(executable: URL(fileURLWithPath: "/missing/santty"))
        defer { ports.stopAll() }
        let owner = UUID()
        ports.forward(5000, remote: HerdrRemote(id: "one", name: "first"), owner: owner, target: "machine-one")
        ports.forward(5001, remote: HerdrRemote(id: "two", name: "second"), owner: owner, target: "machine-two")
        ports.stop(target: "machine-one")
        XCTAssertEqual(ports.forwards.map(\.target), ["machine-two"])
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

    func testPairAndGrantResumeOriginalLinkWithoutReplacingOtherPorts() async throws {
        let remote = HerdrRemote(id: UUID().uuidString, name: "box")
        let device = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(remote.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            UserDefaults.standard.removeObject(forKey: "RelayTarget." + remote.id)
            try? FileManager.default.removeItem(at: directory)
        }
        let helper = directory.appendingPathComponent("santty")
        let pair = directory.appendingPathComponent("pair")
        let granted = directory.appendingPathComponent("granted")
        let script = """
        #!/bin/sh
        if [ "$*" = "target add --relay -- box" ]; then
            cat > "\(pair.path)"
        elif [ -f "\(granted.path)" ]; then
            echo '{"status":"forwarding","remotePort":3000,"localPort":50002}'
            read -r unused
        elif [ -f "\(pair.path)" ]; then
            echo '{"status":"needsGrant","deviceID":"\(device)","hostPubKey":"test-key"}'
        else
            echo '{"error":"Unknown target"}'
            exit 1
        fi
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var opened: [URL] = []
        let ports = WorkspacePorts(executable: helper) { opened.append($0) }
        defer { ports.stopAll() }
        let owner = UUID()
        let payload = Data(#"{"payload":{"hostPubKey":"test-key","pairingCode":"private"}}"#.utf8)
        var requests: [[String]] = []
        ports.mobile = { core, args in
            XCTAssertEqual(core, remote.id)
            requests.append(args)
            if args == ["status"] {
                return Data(#"{"hostPubKey":"test-key","listening":true,"port":47821,"relay":{"state":"connected"}}"#.utf8)
            }
            if args == ["pair"] { return payload }
            XCTAssertEqual(Array(args.prefix(2)), ["ports", device.uuidString])
            if args.count > 2 {
                XCTAssertEqual(Array(args.dropFirst(2)), ["3000", "5173"])
                try Data().write(to: granted)
            }
            return try JSONSerialization.data(withJSONObject: ["deviceID": device.uuidString,
                "ports": args.count > 2 ? [3000, 5173] : [5173]])
        }
        func waitForRow(_ port: UInt16 = 3000) async throws -> WorkspacePorts.Forward {
            for _ in 0..<200 where ports.forwards.first(where: { $0.remotePort == port })?.state == .connecting {
                try await Task.sleep(for: .milliseconds(20))
            }
            return try XCTUnwrap(ports.forwards.first { $0.remotePort == port })
        }
        ports.forward(3000, remote: remote, owner: owner,
                      opening: WorkspacePortLink(URL(string: "http://localhost:3000/test?a=b#view")!))
        let first = try await waitForRow()
        XCTAssertEqual(first.state, .needsPairing)
        ports.forward(4000, remote: remote, owner: owner)
        let other = try await waitForRow(4000)
        XCTAssertEqual(other.state, .needsPairing)
        XCTAssertTrue(requests.isEmpty)
        await ports.approve(first.id, remote: remote, owner: owner)
        let second = try await waitForRow()
        let otherGrant = try await waitForRow(4000)
        XCTAssertEqual(second.state, .needsGrant(device: device, key: "test-key"))
        XCTAssertEqual(otherGrant.state, second.state)
        XCTAssertEqual(try Data(contentsOf: pair), payload)
        XCTAssertEqual(requests, [["status"], ["pair"]])
        XCTAssertTrue(opened.isEmpty)
        await ports.approve(second.id, remote: remote, owner: UUID())
        XCTAssertEqual(requests.count, 2)
        await ports.approve(second.id, remote: remote, owner: owner)
        let third = try await waitForRow()
        XCTAssertEqual(third.state, .ready(50002))
        XCTAssertEqual(opened.map(\.absoluteString), ["http://127.0.0.1:50002/test?a=b#view"])
        ports.mobile = { _, args in
            XCTAssertEqual(args, ["status"])
            return Data(#"{"hostPubKey":"other","listening":true,"port":47821,"relay":{"state":"connected"}}"#.utf8)
        }
        await ports.approve(otherGrant.id, remote: remote, owner: owner)
        let mismatch = try await waitForRow(4000)
        guard case .failed = mismatch.state else { return XCTFail("Unexpected grant on a different host") }
    }

    func testPairedGrantUsesOnlyThePinnedMachineAndResumesLink() async throws {
        let remote = HerdrRemote(id: "core", name: "zpc", machineID: String(repeating: "a", count: 32))
        let owner = UUID(), device = UUID()
        let helper = FileManager.default.temporaryDirectory.appendingPathComponent(owner.uuidString)
        let script = """
        #!/bin/sh
        [ "$1" = "--target=\(remote.pairedTarget)" ] && [ "$6" = "--workspace-host=\(remote.machineID!)" ] || exit 1
        if [ "$7" = "--allow-device=\(device)" ]; then
            echo '{"status":"forwarding","remotePort":4173,"localPort":50003}'
            read -r unused
        else
            echo '{"status":"needsGrant","deviceID":"\(device)","hostPubKey":"key","selfService":true}'
        fi
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: helper) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var opened: [URL] = []
        let ports = WorkspacePorts(executable: helper) { opened.append($0) }
        defer { ports.stopAll() }
        ports.mobile = { _, _ in XCTFail("Paired approvals must not use machine.exec"); return Data() }
        ports.forward(4173, remote: remote, owner: owner, target: "other",
                      opening: WorkspacePortLink(URL(string: "http://localhost:4173/preview?q=1#clip")!))
        for _ in 0..<150 where ports.forwards.first?.state == .connecting {
            try await Task.sleep(for: .milliseconds(20))
        }
        let row = try XCTUnwrap(ports.forwards.first)
        XCTAssertEqual(row.state, .needsGrant(device: device, key: "key", selfService: true))
        await ports.approve(row.id, remote: remote, owner: UUID())
        await ports.approve(row.id, remote: .init(id: remote.id, name: remote.name), owner: owner)
        XCTAssertEqual(ports.forwards.first?.id, row.id)
        XCTAssertTrue(opened.isEmpty)
        await ports.approve(row.id, remote: remote, owner: owner)
        for _ in 0..<150 where ports.forwards.first?.state == .connecting {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(ports.forwards.first?.state, .ready(50003))
        XCTAssertEqual(opened.map(\.absoluteString), ["http://127.0.0.1:50003/preview?q=1#clip"])
    }

    func testPortsPopoverFitsAtBottomRightAsRowsGrow() async throws {
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        let window = NSWindow(contentRect: visible, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = NSButton(frame: CGRect(x: visible.width - 135, y: 4, width: 70, height: 26))
        window.contentView?.addSubview(anchor)
        window.orderFront(nil)
        defer { window.close() }
        let remote = HerdrRemote(id: "core", name: "zpc", machineID: "test")
        let owner = UUID()
        let ports = WorkspacePorts(executable: URL(fileURLWithPath: "/missing/santty"))
        defer { ports.stopAll() }
        let popover = WorkspacePortsView(ports: ports, remote: remote, owner: owner).popover(for: anchor)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        defer { popover.close() }
        let panel = try XCTUnwrap(popover.contentViewController?.view.window)
        XCTAssertTrue(visible.contains(panel.frame), "\(panel.frame) outside \(visible)")
        let initial = panel.frame.height
        for port: UInt16 in 4000...4009 {
            ports.forward(port, remote: remote, owner: owner)
        }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertGreaterThan(panel.frame.height, initial)
        XCTAssertLessThan(panel.frame.height, 500)
        XCTAssertTrue(visible.contains(panel.frame), "\(panel.frame) outside \(visible)")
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
        XCTAssertEqual(workspace.ports.forwards.first?.state, .needsPairing)
        let popover = WorkspacePortsView(ports: workspace.ports, remote: remote, owner: owner).popover()
        let size = try XCTUnwrap(popover.contentViewController?.view.fittingSize)
        XCTAssertGreaterThan(size.height, 120)
        XCTAssertLessThan(size.height, 300)
        workspace.newWorkspace(nil)
        XCTAssertEqual(workspace.ports.forwards.count, 1)
        workspace.ports.stopAll()
        XCTAssertTrue(terminal.openLink(URL(string: "http://localhost:5173")!))
        XCTAssertTrue(workspace.ports.forwards.isEmpty)
    }
}
