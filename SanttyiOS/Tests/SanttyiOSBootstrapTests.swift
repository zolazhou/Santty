import GhosttyVt
import SanttyAgentClient
import SwiftUI
import UIKit
import XCTest
@testable import SanttyiOS

final class SanttyiOSBootstrapTests: XCTestCase {
    @MainActor
    func testGhosttyVTDriverAndSwiftTermFrameSourceOniOS() throws {
        let driver = try GhosttyVTDriver(columns: 80, rows: 24)
        XCTAssertEqual(driver.columns, 80)
        XCTAssertEqual(driver.rows, 24)

        _ = driver.feed(Data("\u{1b}[32mHello iOS 终端\u{1b}[0m\r\n".utf8))
        let screenText = try driver.readScreenText()
        XCTAssertTrue(screenText.contains("Hello iOS 终端"))

        let frame = try driver.snapshot(topRow: 0)
        let source = SwiftTermFrameSource()
        source.apply(frame, topLine: 0, renderRows: 24)
        XCTAssertGreaterThan(source.convertedRows, 0)
    }

    func testBundledThemeCatalogLoadsOniOS() throws {
        let catalog = try NativeThemeCatalog.bundled()
        XCTAssertFalse(catalog.themes.isEmpty)
        XCTAssertEqual(catalog.defaultTheme.name, NativeThemeCatalog.defaultName)
    }

    @MainActor
    func testIOSKeyInputEncodesCtrlAndSpecialKeys() throws {
        let driver = try GhosttyVTDriver(columns: 80, rows: 24)
        let output = NativeTerminalOutput(driver: driver) { _ in }
        final class CaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            var data = Data()
            func append(_ bytes: Data) { lock.withLock { data.append(bytes) } }
            func take() -> Data { lock.withLock { let out = data; data = Data(); return out } }
        }
        let captured = CaptureBox()
        output.bindChecked { data in
            captured.append(data)
            return true
        }
        output.setInputEnabled(true)

        let view = iOSTerminalInputRenderView(frame: CGRect(x: 0, y: 0, width: 320, height: 400), font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        view.terminalOutput = output

        view.sendCtrlLetter("c")
        XCTAssertEqual(captured.take(), Data([0x03]))

        view.toggleStickyCtrl()
        view.insertText("d")
        XCTAssertEqual(captured.take(), Data([0x04]))
        XCTAssertFalse(view.stickyCtrl)
    }

    func testHerdrBridgeFrameRoundTrip() throws {
        let original = HerdrBridgeFrame(channel: 7, kind: HerdrBridgeFrame.Kind.data, payload: Data("hello".utf8))
        let decoded = try HerdrBridgeFrame.decode(original.encoded())
        XCTAssertEqual(decoded, original)
    }

    @MainActor
    func testTabLayoutThumbnailPreservesRealLayoutAndFallsBackWhenNil() {
        let p1 = MobileWorkspacePane(id: UUID(), kind: .herdrTerminal, title: "Shell")
        let p2 = MobileWorkspacePane(id: UUID(), kind: .agentSession, title: "Codex")
        let p3 = MobileWorkspacePane(id: UUID(), kind: .herdrTerminal, title: "Logs")

        let realLayout = MobileWorkspaceLayoutNode.split(
            axis: .horizontal,
            children: [
                .panel(p1.id),
                .split(axis: .vertical, children: [.panel(p2.id), .panel(p3.id)], fractions: [0.4, 0.6]),
            ],
            fractions: [0.6, 0.4]
        )
        let tabWithLayout = MobileWorkspaceTab(
            id: UUID(),
            title: "Development",
            focusedPaneID: p1.id,
            panes: [p1, p2, p3],
            layout: realLayout
        )
        XCTAssertEqual(TabLayoutThumbnailView.effectiveLayout(for: tabWithLayout), realLayout)

        // Legacy snapshot without `layout` still yields a usable multi-pane layout containing all panes.
        let legacyTab = MobileWorkspaceTab(
            id: UUID(),
            title: "Legacy",
            focusedPaneID: p2.id,
            panes: [p1, p2, p3],
            layout: nil
        )
        let synthesized = TabLayoutThumbnailView.effectiveLayout(for: legacyTab)
        XCTAssertNotNil(synthesized)
        XCTAssertEqual(synthesized?.paneIDsInOrder, [p1.id, p2.id, p3.id])

        // Exact fractions preserved when all children exceed minimum tile size.
        let wide = TabLayoutThumbnailView.resolvedLengths(
            usable: 744,
            fractions: [0.141, 0.565, 0.294],
            minimumLength: 72
        )
        XCTAssertEqual(wide.count, 3)
        XCTAssertEqual(wide.reduce(0, +), 744, accuracy: 0.5)
        XCTAssertEqual(wide[0] / 744, 0.141, accuracy: 0.002)
        XCTAssertEqual(wide[1] / 744, 0.565, accuracy: 0.002)
        XCTAssertEqual(wide[2] / 744, 0.294, accuracy: 0.002)

        // Narrow screen clamps only the sliver while preserving total width and relative ordering.
        let narrow = TabLayoutThumbnailView.resolvedLengths(
            usable: 354,
            fractions: [0.141, 0.565, 0.294],
            minimumLength: 72
        )
        XCTAssertEqual(narrow.reduce(0, +), 354, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(narrow[0], 71.5)
        XCTAssertLessThan(narrow[0], narrow[2])
        XCTAssertLessThan(narrow[2], narrow[1])
    }

    func testHermesMultiSelectPreservesRawIDs() {
        let question = AgentQuestionItem(id: "tools", prompt: "Select tools", inputKind: .multiSelect,
            options: [.init(id: "read_file", label: "Read"), .init(id: "write_file", label: "Write")])
        let answer = question.answer(selected: ["write_file", "read_file"], text: "")
        XCTAssertEqual(answer.selectedOptionIDs, ["write_file", "read_file"])
        XCTAssertEqual(answer.displayValues, ["Write", "Read"])
        XCTAssertNil(answer.customText)
    }

    @MainActor
    func testHermesHostPickerAndModelApproval() throws {
        let host = SavedMobileHost(id: UUID(), name: "Linux", daemonID: "d", deviceID: "dev", host: "127.0.0.1")
        let pane = MobileAgentPaneController(hostController: HostConnectionController(host: host), threadID: UUID(),
                                             providerID: .hermes, workingDirectory: "/work")
        var core = pane.state
        let missing = AgentProviderAvailability(providerID: .hermes, displayName: "Hermes Agent", protocolKind: .acp,
                                                executableName: "hermes-acp", installed: false)
        pane.applyPreviewStateForTesting(core, availability: [missing, missing])
        XCTAssertEqual(pane.pickerProviders.filter { $0.id == .hermes }, [.hermes])
        XCTAssertTrue(MobileAgentModelPickerSheet.filteredEntries(
            providers: pane.pickerProviders, selectedProviderID: .hermes, activeProviderID: .codex,
            modelsByProvider: [.hermes: [.init(id: "stale")]], unavailableReasonByProvider: pane.unavailableReasonByProvider,
            isBusy: false, query: ""
        ).isEmpty)
        XCTAssertTrue(try XCTUnwrap(pane.unavailableReasonByProvider[.hermes]).contains("hermes-acp --check"))
        XCTAssertEqual(pane.launchSpec(for: .hermes), try XCTUnwrap(AgentProviderLaunchSpec.builtIn(for: .hermes)))
        let iconName = try XCTUnwrap(MobileAgentProviderIconView.brandAssetName(for: .hermes))
        XCTAssertEqual(iconName, "BrandHermes")
        XCTAssertEqual(try XCTUnwrap(UIImage(named: iconName)).renderingMode, .alwaysOriginal)
        let managed = AgentProviderAvailability(providerID: .hermes, displayName: "Hermes Agent", protocolKind: .acp,
                                               executableName: "hermes-acp", installed: true,
                                               resolvedExecutablePath: "/host/hermes-acp", isManagedAdapter: true)
        core.connectionState = .ready(sessionID: "s")
        core.permissionMode = .fullAccess
        core.capabilities = .init(supportsPermissionModes: true, supportedPermissionModes: [.ask, .autoEdit])
        core.selectedModelID = "original"
        core.pendingApprovals = [.init(id: "switch", toolCallID: nil, title: "Switch?", detail: nil, kind: .other,
                                       options: [.init(id: "deny", label: "Reject", kind: .rejectOnce),
                                                 .init(id: "allow_session", label: "Session", kind: .allowAlways)])]
        pane.applyPreviewStateForTesting(core, availability: [managed])
        XCTAssertEqual(pane.launchSpec(for: .hermes).executableOverridePath, "/host/hermes-acp")
        XCTAssertTrue(pane.launchSpec(for: .hermes).extraEnvironment.isEmpty)
        XCTAssertEqual(pane.state.permissionMode, .fullAccess)
        XCTAssertEqual(pane.state.availablePermissionModes, NativeAgentPermissionMode.allCases)
        XCTAssertFalse(pane.canSend)
        XCTAssertTrue(pane.canCloseSession)
        XCTAssertFalse(pane.canStartNewThread)
        pane.applySessionEvent(.approvalResolved(requestID: "switch", decision: .selected(optionID: "deny")))
        pane.applySessionEvent(.notice("Model rejected"))
        XCTAssertEqual(pane.sessionNotice, "Model rejected")
        XCTAssertTrue(pane.canSend)
        XCTAssertEqual(pane.rememberedSelectionByProvider[.hermes]?.modelID, "original")
        XCTAssertTrue(pane.state.turns.isEmpty)
        pane.applySessionEvent(.approvalRequested(core.pendingApprovals[0]))
        pane.applySessionEvent(.approvalResolved(requestID: "switch", decision: .selected(optionID: "allow_session")))
        XCTAssertEqual(pane.rememberedSelectionByProvider[.hermes]?.modelID, "original")
        XCTAssertFalse(pane.canSend)
        pane.applySessionEvent(.modelChanged(modelID: "approved", reasoningEffort: nil))
        XCTAssertEqual(pane.rememberedSelectionByProvider[.hermes]?.modelID, "approved")
        XCTAssertFalse(pane.blocksActions)
        pane.applySessionEvent(.approvalRequested(core.pendingApprovals[0]))
        pane.applySessionEvent(.disconnected(reason: "Timed out"))
        XCTAssertTrue(pane.canRetry)
        XCTAssertFalse(pane.canSend)
        XCTAssertTrue(pane.state.pendingApprovals.isEmpty)
    }

    @MainActor
    func testNewAgentSplitsWithoutReplacingSourceOrStartsStandaloneWithoutWorkspaces() async throws {
        let host = SavedMobileHost(id: UUID(), name: "Host", daemonID: "d", deviceID: "dev", host: "127.0.0.1")
        let controller = HostConnectionController(host: host)
        let old = UUID()
        let direct = MobileAgentPaneController(hostController: controller, threadID: old, providerID: .codex, workingDirectory: "~")
        XCTAssertFalse(direct.canStartNewThread)
        controller.applyPreviewStateForTesting(state: .connected, workspaceSnapshot: .init(available: false))
        direct.startNewThread(providerID: .codex, workingDirectory: "~")
        XCTAssertNotEqual(direct.threadID, old)
        XCTAssertNil(direct.pendingPaneTarget)

        let workspace = MobileWorkspaceItem(id: UUID(), name: "Mac", kind: .local, tabs: [])
        controller.applyPreviewStateForTesting(
            state: .disconnected,
            workspaceSnapshot: MobileWorkspaceSnapshot(available: true, workspaces: [workspace])
        )
        XCTAssertFalse(direct.canStartNewThread)
        let paneID = UUID()
        var created: MobileAgentPaneController?
        let pane = MobileAgentPaneController(
            hostController: controller, threadID: old, providerID: .codex, workingDirectory: "~",
            onNewPane: { provider, cwd in
                created = MobileAgentPaneController(
                    hostController: controller, threadID: UUID(), providerID: provider,
                    workingDirectory: cwd, split: .init(anchorPaneID: paneID)
                )
            }
        )
        pane.startNewThread(providerID: .codex, workingDirectory: "/project")
        XCTAssertEqual(pane.threadID, old)
        XCTAssertNil(pane.pendingPaneTarget)
        let newPane = try XCTUnwrap(created)
        XCTAssertNotEqual(newPane.threadID, old)
        XCTAssertEqual(newPane.workingDirectory, "/project")
        let split = try XCTUnwrap(newPane.pendingPaneTarget)
        XCTAssertEqual(split.anchorPaneID, paneID)
        XCTAssertNotEqual(split.newPaneID, paneID)
        XCTAssertEqual(WorkspacesRootView.resolvedSelectedPaneID(
            for: .directAgent(hostID: host.id, threadID: newPane.threadID, providerID: "codex",
                              workingDirectory: "/project", title: nil, subtitle: "", split: split),
            controllers: [host.id: controller]
        ), split.newPaneID)
        let closed = await pane.closeSession()
        XCTAssertFalse(closed)
        XCTAssertFalse(pane.isClosing)
        XCTAssertNotNil(pane.errorMessage)
    }

    @MainActor
    func testWorkspaceSelectedPaneHighlightFollowsLocalRouteAndIgnoresDesktopFocusedPaneID() {
        let hostID = UUID()
        let wsID = UUID()
        let coreTabID = UUID()
        let designTabID = UUID()
        let agentThreadID = UUID()

        let pNvim = MobileWorkspacePane(
            id: UUID(),
            kind: .herdrTerminal,
            name: "nvim",
            title: "nvim",
            herdr: MobileWorkspaceHerdrBinding(coreID: "mac1", address: "t1", remote: false)
        )
        let pAgent = MobileWorkspacePane(
            id: UUID(),
            kind: .agentSession,
            name: "Antigravity",
            title: "Antigravity · Pixcall",
            agentSession: MobileWorkspaceAgentSession(providerID: "codex", threadID: agentThreadID)
        )
        let pDesignShell = MobileWorkspacePane(
            id: UUID(),
            kind: .herdrTerminal,
            name: "Shell",
            title: "Shell",
            herdr: MobileWorkspaceHerdrBinding(coreID: "mac1", address: "t2", remote: false)
        )

        // Mac desktop reports `pNvim` focused in `core` and `pDesignShell` focused in `design`.
        let coreTab = MobileWorkspaceTab(
            id: coreTabID,
            title: "core",
            focusedPaneID: pNvim.id,
            panes: [pNvim, pAgent]
        )
        let designTab = MobileWorkspaceTab(
            id: designTabID,
            title: "design",
            focusedPaneID: pDesignShell.id,
            panes: [pDesignShell]
        )
        let ws = MobileWorkspaceItem(id: wsID, name: "pixlabs", kind: .herdr, tabs: [coreTab, designTab])
        let host = SavedMobileHost(id: hostID, name: "MacBook Pro", daemonID: "d1", deviceID: "dev1", host: "127.0.0.1")
        let ctrl = HostConnectionController(host: host)
        ctrl.applyPreviewStateForTesting(
            state: .connected,
            workspaceSnapshot: MobileWorkspaceSnapshot(available: true, revision: 1, workspaces: [ws])
        )
        let controllers = [hostID: ctrl]

        // Opening `.workspacePane` for `pAgent` selects ONLY `pAgent` (ignoring `pNvim` / `pDesignShell`).
        XCTAssertEqual(
            WorkspacesRootView.resolvedSelectedPaneID(
                for: .workspacePane(hostID: hostID, workspaceID: wsID, tabID: coreTabID, paneID: pAgent.id),
                controllers: controllers
            ),
            pAgent.id
        )

        // Direct agent and direct terminal routes resolve back to their workspace pane UUID.
        XCTAssertEqual(
            WorkspacesRootView.resolvedSelectedPaneID(
                for: .directAgent(hostID: hostID, threadID: agentThreadID, providerID: "codex", workingDirectory: "~", title: nil, subtitle: ""),
                controllers: controllers
            ),
            pAgent.id
        )
        XCTAssertEqual(
            WorkspacesRootView.resolvedSelectedPaneID(
                for: .directTerminal(hostID: hostID, binding: pDesignShell.herdr!, title: "Shell", subtitle: ""),
                controllers: controllers
            ),
            pDesignShell.id
        )

        // Non-detail routes and nil never fall back to Mac's `tab.focusedPaneID`.
        XCTAssertNil(WorkspacesRootView.resolvedSelectedPaneID(for: nil, controllers: controllers))
        XCTAssertNil(WorkspacesRootView.resolvedSelectedPaneID(for: .workspaceTabs(hostID: hostID, workspaceID: wsID), controllers: controllers))
        XCTAssertNil(WorkspacesRootView.resolvedSelectedPaneID(for: .hostAllPanes(hostID: hostID), controllers: controllers))
    }

    @MainActor
    func testRenderAllFiveScreensInSimulatorWindow() async throws {
        let saveShotsPath = ProcessInfo.processInfo.environment["SANTTY_SAVE_SHOTS_DIR"]
        let outDir: URL
        let shouldCleanUp: Bool
        if let saveShotsPath, !saveShotsPath.isEmpty {
            outDir = URL(fileURLWithPath: saveShotsPath, isDirectory: true)
            shouldCleanUp = false
        } else {
            outDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("santty-ios-sim-shots-\(UUID().uuidString)", isDirectory: true)
            shouldCleanUp = true
        }
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer {
            if shouldCleanUp {
                try? FileManager.default.removeItem(at: outDir)
            }
        }

        let pShell = MobileWorkspacePane(
            id: UUID(),
            kind: .herdrTerminal,
            name: "Shell",
            title: "zsh",
            cwd: "~/dev/Santty",
            herdr: MobileWorkspaceHerdrBinding(coreID: "mac1", address: "t1", remote: false)
        )
        let pCodex = MobileWorkspacePane(
            id: UUID(),
            kind: .agentSession,
            name: "Codex",
            title: "Codex",
            cwd: "~/dev/Santty",
            agentSession: MobileWorkspaceAgentSession(providerID: "codex", threadID: UUID())
        )
        let pLogs = MobileWorkspacePane(
            id: UUID(),
            kind: .herdrTerminal,
            name: "Logs",
            title: "logs",
            herdr: MobileWorkspaceHerdrBinding(coreID: "mac1", address: "t2", remote: false)
        )
        let pGit = MobileWorkspacePane(
            id: UUID(),
            kind: .herdrTerminal,
            name: "Git",
            title: "git",
            herdr: MobileWorkspaceHerdrBinding(coreID: "mac1", address: "t3", remote: false)
        )
        let pClaude = MobileWorkspacePane(
            id: UUID(),
            kind: .agentSession,
            name: "Claude",
            title: "Claude",
            agentSession: MobileWorkspaceAgentSession(providerID: "claude-acp", threadID: UUID())
        )
        let pTests = MobileWorkspacePane(
            id: UUID(),
            kind: .herdrTerminal,
            name: "Swift Test",
            title: "swift test",
            herdr: MobileWorkspaceHerdrBinding(coreID: "mac1", address: "t4", remote: false)
        )

        let tabDev = MobileWorkspaceTab(
            id: UUID(),
            title: "Development",
            focusedPaneID: pShell.id,
            panes: [pShell, pCodex, pLogs],
            layout: .split(
                axis: .horizontal,
                children: [
                    .panel(pShell.id),
                    .split(axis: .vertical, children: [.panel(pCodex.id), .panel(pLogs.id)], fractions: [0.48, 0.52]),
                ],
                fractions: [0.54, 0.46]
            )
        )
        let tabReview = MobileWorkspaceTab(
            id: UUID(),
            title: "Review",
            focusedPaneID: nil,
            panes: [pGit, pClaude],
            layout: .split(axis: .horizontal, children: [.panel(pGit.id), .panel(pClaude.id)], fractions: [0.5, 0.5])
        )
        let tabTests = MobileWorkspaceTab(
            id: UUID(),
            title: "Tests",
            focusedPaneID: nil,
            panes: [pTests],
            layout: .panel(pTests.id)
        )

        let wsSantty = MobileWorkspaceItem(id: UUID(), name: "Santty", kind: .herdr, tabs: [tabDev, tabReview, tabTests])
        let wsPixcall = MobileWorkspaceItem(id: UUID(), name: "Pixcall", kind: .herdr, tabs: [tabDev, tabReview, tabTests, tabReview, tabTests])
        let wsDotfiles = MobileWorkspaceItem(id: UUID(), name: "Dotfiles", kind: .herdr, tabs: [tabTests])
        let wsWebsite = MobileWorkspaceItem(id: UUID(), name: "Website", kind: .herdr, tabs: [tabDev, tabTests])
        let wsBackend = MobileWorkspaceItem(id: UUID(), name: "Backend", kind: .herdr, tabs: [tabDev, tabReview, tabTests, tabTests])

        let macBook = SavedMobileHost(name: "MacBook Pro", daemonID: "d1", deviceID: "dev1", host: "192.168.1.10")
        let macBookCtrl = HostConnectionController(host: macBook)
        macBookCtrl.applyPreviewStateForTesting(
            state: .connected,
            workspaceSnapshot: MobileWorkspaceSnapshot(available: true, revision: 1, workspaces: [wsSantty, wsPixcall, wsDotfiles])
        )

        let macMini = SavedMobileHost(name: "Mac mini", daemonID: "d2", deviceID: "dev2", host: "192.168.1.11")
        let macMiniCtrl = HostConnectionController(host: macMini)
        macMiniCtrl.applyPreviewStateForTesting(
            state: .connected,
            workspaceSnapshot: MobileWorkspaceSnapshot(available: true, revision: 1, workspaces: [wsWebsite, wsBackend])
        )

        let linuxHost = SavedMobileHost(name: "Linux Server", daemonID: "d3", deviceID: "dev3", host: "100.64.0.9")
        let linuxCtrl = HostConnectionController(host: linuxHost)
        linuxCtrl.applyPreviewStateForTesting(state: .disconnected)

        let store = SanttyMobileAppStore.makeForTesting(hosts: [
            (macBook, macBookCtrl),
            (macMini, macMiniCtrl),
            (linuxHost, linuxCtrl),
        ])

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let originalRoot = scene?.windows.first?.rootViewController
        defer { scene?.windows.first?.rootViewController = originalRoot }

        @MainActor
        func snapshot<V: View>(_ view: V, fileName: String) async throws {
            let targetWindow: UIWindow
            if let existing = scene?.windows.first {
                targetWindow = existing
            } else if let scene {
                targetWindow = UIWindow(windowScene: scene)
            } else {
                targetWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            }
            let hosting = UIHostingController(rootView: view.environment(store).preferredColorScheme(.dark))
            targetWindow.overrideUserInterfaceStyle = .dark
            targetWindow.rootViewController = hosting
            targetWindow.makeKeyAndVisible()
            targetWindow.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(350))
            targetWindow.layoutIfNeeded()

            let format = UIGraphicsImageRendererFormat()
            format.scale = targetWindow.screen.scale
            let renderer = UIGraphicsImageRenderer(bounds: targetWindow.bounds, format: format)
            let image = renderer.image { _ in
                targetWindow.drawHierarchy(in: targetWindow.bounds, afterScreenUpdates: true)
            }
            let png = try XCTUnwrap(image.pngData())
            try png.write(to: outDir.appendingPathComponent(fileName))
        }

        // 01 Workspaces
        let tabShell01 = TabView {
            WorkspacesRootView()
                .tabItem { Label("Workspaces", systemImage: "square.grid.2x2") }
            MobileInboxView()
                .tabItem { Label("Inbox", systemImage: "tray") }
                .badge(2)
            HostsAndSettingsView()
                .tabItem { Label("Hosts", systemImage: "server.rack") }
        }
        try await snapshot(tabShell01, fileName: "01-workspaces.png")

        // 02 Workspace Tabs
        let tabs02 = TabView {
            NavigationStack {
                WorkspaceTabsView(
                    hostController: macBookCtrl,
                    workspaceID: wsSantty.id,
                    onSelectPane: { _, _, _ in },
                    onOpenNewTerminal: {},
                    onBrowseAllPanes: {}
                )
            }
            .tabItem { Label("Workspaces", systemImage: "square.grid.2x2") }
            Color.clear.tabItem { Label("Inbox", systemImage: "tray") }.badge(2)
            Color.clear.tabItem { Label("Hosts", systemImage: "server.rack") }
        }
        try await snapshot(tabs02, fileName: "02-tabs.png")

        // 03 Terminal Pane
        let termSession = MobileTerminalSessionController(
            hostController: macBookCtrl,
            binding: pShell.herdr!,
            observeMode: false
        )
        _ = termSession.driver.feed(Data("\u{1b}[36m~/dev/Santty \u{1b}[35mgit:(\u{1b}[32mmain\u{1b}[35m)\u{1b}[0m\r\n> git status -sb\r\n\u{1b}[36m## main...origin/main\u{1b}[0m\r\n \u{1b}[31mM\u{1b}[0m Sources/WorkspacesRootView.swift\r\n \u{1b}[31mM\u{1b}[0m Sources/HostConnectionController.swift\r\n\r\n\u{1b}[32mTest run with 5 tests passed in 0.08s.\u{1b}[0m\r\n".utf8))
        let term03 = TabView {
            NavigationStack {
                MobileTerminalPaneView(
                    session: termSession,
                    title: "Shell",
                    breadcrumb: "Santty · Development"
                )
            }
            .tabItem { Label("Workspaces", systemImage: "square.grid.2x2") }
            Color.clear.tabItem { Label("Inbox", systemImage: "tray") }.badge(2)
            Color.clear.tabItem { Label("Hosts", systemImage: "server.rack") }
        }
        try await snapshot(term03, fileName: "03-terminal.png")

        // 04 Agent Pane (Native Agent Timeline + Composer Model Switcher Pill + Context Ring + Permission Pill)
        let agentCtrl = MobileAgentPaneController(
            hostController: macBookCtrl,
            threadID: pCodex.agentSession!.threadID!,
            providerID: .codex,
            workingDirectory: "~/dev/Santty"
        )
        let codexModels: [NativeAgentModelInfo] = [
            NativeAgentModelInfo(
                id: "gpt-5.4",
                displayName: "GPT-5.4",
                detail: "Frontier coding model",
                reasoningOptions: [
                    .init(id: "low"), .init(id: "medium"), .init(id: "high"), .init(id: "xhigh"),
                ],
                defaultReasoningID: "medium"
            ),
            NativeAgentModelInfo(
                id: "gpt-5.4-mini",
                displayName: "GPT-5.4 Mini",
                detail: "Fast lightweight edits",
                reasoningOptions: [.init(id: "low"), .init(id: "medium"), .init(id: "high")],
                defaultReasoningID: "medium"
            ),
        ]
        let claudeModels: [NativeAgentModelInfo] = [
            NativeAgentModelInfo(
                id: "claude-sonnet-4-6",
                displayName: "Claude Sonnet 4.6",
                detail: "Balanced speed & reasoning",
                reasoningOptions: [.init(id: "low"), .init(id: "medium"), .init(id: "high")],
                defaultReasoningID: "high"
            ),
        ]
        macBookCtrl.applyPreviewStateForTesting(
            state: .connected,
            workspaceSnapshot: MobileWorkspaceSnapshot(available: true, revision: 1, workspaces: [wsSantty, wsPixcall, wsDotfiles]),
            modelCatalog: AgentModelCatalogSnapshot(
                revision: 1,
                modelsByProvider: [
                    NativeAgentProviderID.codex.rawValue: codexModels,
                    NativeAgentProviderID.claudeCode.rawValue: claudeModels,
                ],
                favorites: [AgentModelFavorite(providerID: .codex, modelID: "gpt-5.4")]
            )
        )

        var core = AgentThreadCoreState(
            threadID: pCodex.agentSession!.threadID!,
            providerID: .codex,
            workingDirectory: "~/dev/Santty",
            permissionMode: .autoEdit
        )
        core.capabilities = NativeAgentCapabilities(
            supportsResume: true,
            supportsModelSelection: true,
            supportsPermissionModes: true,
            supportedPermissionModes: [.ask, .autoEdit, .auto, .fullAccess]
        )
        core.connectionState = .ready(sessionID: "sess-1")
        core.availableModels = codexModels
        core.selectedModelID = "gpt-5.4"
        core.selectedReasoningEffort = "high"
        core.contextUsage = AgentContextUsage(usedTokens: 48_200, contextWindow: 200_000, costUSD: 0.14)
        let started = Date().addingTimeInterval(-42)
        let turn = AgentTurn(
            id: "turn-1",
            providerID: .codex,
            modelID: "gpt-5.4",
            userText: "Group workspaces by host. When a host goes offline, show a Reconnect button in its section.",
            status: .completed(.endTurn),
            items: [
                .thinking(id: "th-1", text: "Checking WorkspacesRootView grouping and HostConnectionController offline state.", isStreaming: false, durationSeconds: 4),
                .toolCall(AgentToolCallSnapshot(
                    id: "tc-1",
                    title: "Read Sources/WorkspacesRootView.swift",
                    kind: .read,
                    status: .completed,
                    locations: ["Sources/WorkspacesRootView.swift#L12-80"]
                )),
                .toolCall(AgentToolCallSnapshot(
                    id: "tc-2",
                    title: "Edit Sources/WorkspacesRootView.swift",
                    kind: .edit,
                    status: .completed,
                    locations: ["Sources/WorkspacesRootView.swift"],
                    diffs: [AgentFileDiff(path: "Sources/WorkspacesRootView.swift", oldText: "old", newText: "new\nline2", unifiedPatch: "@@ -1 +1,2 @@\n-old\n+new\n+line2")]
                )),
                .toolCall(AgentToolCallSnapshot(
                    id: "tc-3",
                    title: "swift test --filter HostStatusTests",
                    kind: .execute,
                    status: .completed,
                    outputText: "Test run with 5 tests passed in 0.08s."
                )),
                .assistantText(
                    id: "m1",
                    text: "Each host now has its own section. If a host disconnects, **Reconnect** replaces its workspace list while the other hosts stay available.\n\n```swift\nif hostController.connectionState != .connected {\n    Button(\"Reconnect\") { hostController.reconnect() }\n}\n```",
                    isStreaming: false
                ),
            ],
            changesSummary: AgentTurnChangesSummary(files: [
                AgentTurnFileChange(path: "Sources/WorkspacesRootView.swift", kind: .modified, addedLines: 28, removedLines: 12),
                AgentTurnFileChange(path: "Sources/HostConnectionController.swift", kind: .modified, addedLines: 14, removedLines: 6),
                AgentTurnFileChange(path: "Tests/HostStatusTests.swift", kind: .added, addedLines: 42, removedLines: 0),
            ]),
            startedAt: started,
            finishedAt: Date()
        )
        core.turns = [turn]
        agentCtrl.applyPreviewStateForTesting(core)
        let agent04 = TabView {
            NavigationStack {
                MobileAgentPaneView(
                    controller: agentCtrl,
                    displayTitle: "Codex",
                    breadcrumb: "Santty · Development",
                    initialExpandedRowIDs: ["activity:turn-1:th-1"]
                )
            }
            .tabItem { Label("Workspaces", systemImage: "square.grid.2x2") }
            Color.clear.tabItem { Label("Inbox", systemImage: "tray") }.badge(2)
            Color.clear.tabItem { Label("Hosts", systemImage: "server.rack") }
        }
        try await snapshot(agent04, fileName: "04-agent.png")

        // 07 Two-Column Agent + Model + Options + Bottom Search Switcher
        let pickerModels: [NativeAgentModelInfo] = [
            NativeAgentModelInfo(
                id: "gpt-5.4",
                displayName: "GPT-5.4",
                reasoningOptions: [.init(id: "low"), .init(id: "medium"), .init(id: "high"), .init(id: "xhigh")],
                defaultReasoningID: "medium"
            ),
            NativeAgentModelInfo(
                id: "gpt-5.4-codex",
                displayName: "GPT-5.4 Codex",
                reasoningOptions: [.init(id: "low"), .init(id: "medium"), .init(id: "high"), .init(id: "xhigh")],
                defaultReasoningID: "high"
            ),
            NativeAgentModelInfo(
                id: "gpt-5.4-mini",
                displayName: "GPT-5.4 Mini",
                reasoningOptions: [.init(id: "low"), .init(id: "medium"), .init(id: "high")],
                defaultReasoningID: "medium"
            ),
            NativeAgentModelInfo(id: "o3", displayName: "o3", reasoningOptions: [.init(id: "medium"), .init(id: "high")], defaultReasoningID: "medium"),
            NativeAgentModelInfo(id: "o4-mini", displayName: "o4-mini", reasoningOptions: [.init(id: "low"), .init(id: "medium")], defaultReasoningID: "medium"),
            NativeAgentModelInfo(id: "gpt-4.1", displayName: "GPT-4.1"),
        ]
        let picker07 = MobileAgentModelPickerSheet(
            hostName: "MacBook Pro",
            providers: NativeAgentProviderDescriptor.builtInDefaults,
            activeProviderID: .codex,
            activeModelID: "gpt-5.4-codex",
            activeReasoningEffort: "high",
            permissionMode: .fullAccess,
            availablePermissionModes: NativeAgentPermissionMode.allCases,
            modelsByProvider: [
                .codex: pickerModels,
                .claudeCode: claudeModels,
            ],
            unavailableReasonByProvider: [
                .opencode: "OpenCode ('opencode') is not installed on MacBook Pro.",
            ],
            onCommit: { _, _, _ in }
        )
        try await snapshot(picker07, fileName: "07-model-switcher.png")

        // 05 Add Host
        try await snapshot(AddHostSheet(), fileName: "05-add-host.png")

        // 06 Complex 3-column + detached real layout (matches Pixcall `core` topology)
        let c1 = MobileWorkspacePane(id: UUID(), kind: .herdrTerminal, title: "./mise-tasks/native- ~/d/b/p/Pixcall")
        let c2 = MobileWorkspacePane(id: UUID(), kind: .herdrTerminal, title: "pnpm run dev:desktop ~/d/b/p/P/pixcall_client")
        let c3 = MobileWorkspacePane(id: UUID(), kind: .herdrTerminal, title: "flowdeck -i ~/d/b/p/P/p/macos")
        let cMid = MobileWorkspacePane(id: UUID(), kind: .herdrTerminal, title: "nvim ~/d/b/p/Pixcall")
        let cRight = MobileWorkspacePane(id: UUID(), kind: .agentSession, title: "Antigravity · Pixcall")
        let cDetached = MobileWorkspacePane(id: UUID(), kind: .herdrTerminal, title: "~/d/b/p/Pixcall")
        let coreTab = MobileWorkspaceTab(
            id: UUID(),
            title: "core",
            focusedPaneID: cRight.id,
            panes: [c1, cMid, c3, c2, cRight, cDetached],
            layout: .split(
                axis: .horizontal,
                children: [
                    .split(axis: .vertical, children: [.panel(c1.id), .panel(c2.id), .panel(c3.id)], fractions: [0.4, 0.3, 0.3]),
                    .panel(cMid.id),
                    .panel(cRight.id),
                ],
                fractions: [0.141, 0.565, 0.294]
            )
        )
        let wsCore = MobileWorkspaceItem(id: UUID(), name: "pixlabs", kind: .herdr, tabs: [coreTab])
        macBookCtrl.applyPreviewStateForTesting(
            state: .connected,
            workspaceSnapshot: MobileWorkspaceSnapshot(available: true, revision: 2, workspaces: [wsCore])
        )
        let core06 = NavigationStack {
            WorkspaceTabsView(
                hostController: macBookCtrl,
                workspaceID: wsCore.id,
                onSelectPane: { _, _, _ in },
                onOpenNewTerminal: {},
                onBrowseAllPanes: {}
            )
        }
        try await snapshot(core06, fileName: "06-core-layout.png")

        // 08 Rich Chinese Markdown (H4 heading, nested lists, inline code, HTML tag, file-link chips, GFM table with bold cells)
        let richMD = """
        #### 4. 前端体验配合
        - 补齐浏览器刚需交互：下载原文件（`?download=1`）与 `<input type="file" multiple>` 上传按钮；
        - 管理员设置页（可复用同一套 React UI）：
          - 服务共享开关（绑定地址/端口、提示局域网 IP / Tailscale 访问地址）；
          - 用户与用户组管理（建号、改密、禁用）；

        ### 三、分阶段实施计划

        | 阶段 | 目标 |
        | --- | --- |
        | **Phase 1：远程连接与静态托管打通** | 解决“远程浏览器可访问” |
        | **Phase 2：认证底座 + 库级权限 + 宿主机隔离** | 解决“安全边界与多用户” |

        下一步先落一份设计文档到 `docs/plans/remote-browser-and-acl.md`，并更新 [WorkspacesRootView.swift](Sources/WorkspacesRootView.swift#L12) 与 `package.json`。
        """
        let mdCtrl = MobileAgentPaneController(
            hostController: macBookCtrl,
            threadID: UUID(),
            providerID: .antigravity,
            workingDirectory: "~/dev/Pixcall"
        )
        var mdCore = AgentThreadCoreState(
            threadID: mdCtrl.threadID,
            providerID: .antigravity,
            workingDirectory: "~/dev/Pixcall"
        )
        mdCore.availableModels = [NativeAgentModelInfo(id: "gemini-neon", displayName: "Gemini Neon", reasoningOptions: [.init(id: "high")], defaultReasoningID: "high")]
        mdCore.selectedModelID = "gemini-neon"
        mdCore.selectedReasoningEffort = "high"
        mdCore.turns = [
            AgentTurn(
                id: "md-turn",
                providerID: .antigravity,
                modelID: "gemini-neon",
                userText: "",
                status: .running,
                items: [.assistantText(id: "md1", text: richMD, isStreaming: true)]
            ),
        ]
        mdCtrl.applyPreviewStateForTesting(mdCore)
        let md08 = NavigationStack {
            MobileAgentPaneView(
                controller: mdCtrl,
                displayTitle: "Antigravity",
                breadcrumb: "pixlabs · core"
            )
        }
        try await snapshot(md08, fileName: "08-markdown-rich.png")

        for name in ["01-workspaces.png", "02-tabs.png", "03-terminal.png", "04-agent.png", "05-add-host.png", "06-core-layout.png", "07-model-switcher.png", "08-markdown-rich.png"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent(name).path))
        }
    }

    @MainActor
    func testSharedMarkdownRendererFileLinksCodeAndTableCells() {
        let prose = MarkdownAttributedRenderer.shared.renderProse(
            "落一份设计文档到 `docs/plans/remote-browser-and-acl.md`，并更新 [WorkspacesRootView.swift](Sources/WorkspacesRootView.swift#L12) 与 `?download=1` 和 <input type=\"file\" multiple>",
            baseFontSize: 15,
            cacheable: false
        )
        let plain = prose.string
        XCTAssertTrue(plain.contains("docs/plans/remote-browser-and-acl.md"))
        XCTAssertTrue(plain.contains("WorkspacesRootView.swift"))
        XCTAssertTrue(plain.contains("?download=1"))
        XCTAssertTrue(plain.contains("<input type=\"file\" multiple>"))
        XCTAssertFalse(plain.contains("`"))

        var foundLinks: [MarkdownFileLink] = []
        var attachmentCount = 0
        let full = NSRange(location: 0, length: prose.length)
        prose.enumerateAttribute(.santtyFileLink, in: full, options: []) { value, _, _ in
            if let link = value as? MarkdownFileLink {
                foundLinks.append(link)
            }
        }
        prose.enumerateAttribute(.attachment, in: full, options: []) { value, _, _ in
            if value is NSTextAttachment {
                attachmentCount += 1
            }
        }
        XCTAssertEqual(foundLinks.count, 2)
        XCTAssertEqual(attachmentCount, 2)
        XCTAssertEqual(foundLinks.first?.iconKind, .markdown)
        XCTAssertEqual(foundLinks.last?.iconKind, .swift)
        XCTAssertEqual(foundLinks.last?.fragment, "L12")

        let matrix = MarkdownAttributedRenderer.shared.renderTableCells(
            """
            | 阶段 | 目标 |
            | --- | --- |
            | **Phase 1：远程连接** | 更新 `docs/plan.md` |
            """,
            baseFontSize: 14
        )
        XCTAssertNotNil(matrix)
        XCTAssertEqual(matrix?.headers.map(\.string), ["阶段", "目标"])
        XCTAssertEqual(matrix?.rows.first?.first?.string, "Phase 1：远程连接")
        let secondCell = matrix?.rows.first?.last
        var tableLinkCount = 0
        if let secondCell {
            secondCell.enumerateAttribute(.santtyFileLink, in: NSRange(location: 0, length: secondCell.length), options: []) { value, _, _ in
                if value is MarkdownFileLink { tableLinkCount += 1 }
            }
        }
        XCTAssertEqual(tableLinkCount, 1)
    }

    @MainActor
    func testNativeAgentTimelineFlatteningAndModelPickerFiltering() {
        let start = Date(timeIntervalSince1970: 1_000)
        let end = Date(timeIntervalSince1970: 1_042)
        let turn = AgentTurn(
            id: "t1",
            providerID: .codex,
            modelID: "gpt-5.4",
            userText: "Fix layout",
            status: .completed(.endTurn),
            items: [
                .thinking(id: "th1", text: "Plan", isStreaming: false, durationSeconds: 3),
                .toolCall(AgentToolCallSnapshot(id: "c1", title: "Read Foo.swift", kind: .read, status: .completed, locations: ["Sources/Foo.swift"])),
                .toolCall(AgentToolCallSnapshot(id: "c2", title: "swift test", kind: .execute, status: .completed)),
                .assistantText(id: "a1", text: "Done.\n\n```swift\nlet x = 1\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |", isStreaming: false),
            ],
            startedAt: start,
            finishedAt: end
        )

        // Collapsed completed turn merges work duration onto single group header and splits markdown blocks.
        let collapsed = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: [])
        XCTAssertTrue(collapsed.contains {
            if case let .activityGroupHeader(_, title, false, false, 0) = $0 { return title == "Worked for 42s" }
            return false
        })
        XCTAssertTrue(collapsed.contains {
            if case let .codeBlock(_, lang, code, true, 0) = $0 { return lang == "swift" && code == "let x = 1" }
            return false
        })
        XCTAssertTrue(collapsed.contains {
            if case let .markdownTable(_, source, true, 0) = $0 { return source.contains("| A | B |") && source.contains("| 1 | 2 |") }
            return false
        })
        XCTAssertTrue(collapsed.contains {
            if case let .turnFooter(_, tid, copyText, _, canFork) = $0 {
                return tid == "t1" && copyText.contains("Done.") && canFork
            }
            return false
        })

        // Expanded group reveals individual thinking + tool steps.
        let expanded = AgentTimelineRow.flatten(turns: [turn], expandedRowIDs: ["activity:t1:th1"])
        let stepCount = expanded.filter {
            if case .activityStep = $0 { return true }
            return false
        }.count
        XCTAssertEqual(stepCount, 3)

        // Model switcher: single-provider vs global cross-provider search.
        let codex = NativeAgentModelInfo(id: "gpt-5.4", displayName: "GPT-5.4")
        let claude = NativeAgentModelInfo(id: "claude-sonnet-4-6", displayName: "Claude Sonnet 4.6")
        let single = MobileAgentModelPickerSheet.filteredEntries(
            providers: [.codex, .claudeCode],
            selectedProviderID: .codex,
            activeProviderID: .codex,
            modelsByProvider: [.codex: [codex], .claudeCode: [claude]],
            unavailableReasonByProvider: [:],
            isBusy: false,
            query: ""
        )
        XCTAssertEqual(single.map(\.model.id), ["gpt-5.4"])

        let global = MobileAgentModelPickerSheet.filteredEntries(
            providers: [.codex, .claudeCode],
            selectedProviderID: .codex,
            activeProviderID: .codex,
            modelsByProvider: [.codex: [codex], .claudeCode: [claude]],
            unavailableReasonByProvider: [:],
            isBusy: false,
            query: "sonnet"
        )
        XCTAssertEqual(global.map(\.model.id), ["claude-sonnet-4-6"])
        XCTAssertEqual(global.first?.provider.id, .claudeCode)
    }

    @MainActor
    func testIOSATSAllowsTailscaleAndPairingFailuresPreserveAllAddresses() throws {
        let ats = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any],
            "SanttyiOS Info.plist must define NSAppTransportSecurity"
        )
        XCTAssertEqual(ats["NSAllowsArbitraryLoads"] as? Bool, true)
        // On iOS 10+, setting NSAllowsLocalNetworking causes ATS to ignore NSAllowsArbitraryLoads
        // and reject Tailscale (100.64.0.0/10) and MagicDNS HTTP/WS connections.
        XCTAssertNil(ats["NSAllowsLocalNetworking"])

        XCTAssertEqual(
            AddHostSheet.formatPairingFailures([
                ("192.168.31.173", "The request timed out."),
            ]),
            "The request timed out."
        )
        XCTAssertEqual(
            AddHostSheet.formatPairingFailures([
                ("192.168.31.173", "The request timed out."),
                ("100.98.75.80", "Could not connect to the server."),
            ]),
            "192.168.31.173: The request timed out.\n100.98.75.80: Could not connect to the server."
        )
    }

    @MainActor
    func testBottomTabBarVisibilityAdaptsToPlacementAndRoutes() {
        let hostID = UUID()
        let wsID = UUID()
        let tabID = UUID()
        let paneID = UUID()
        let binding = MobileWorkspaceHerdrBinding(coreID: "core1", address: "t1", remote: false)

        // Routes: only concrete pane routes request hiding the bottom tab bar.
        XCTAssertFalse(WorkspaceRoute.workspaceTabs(hostID: hostID, workspaceID: wsID).hidesBottomTabBar)
        XCTAssertFalse(WorkspaceRoute.hostAllPanes(hostID: hostID).hidesBottomTabBar)
        XCTAssertTrue(WorkspaceRoute.workspacePane(hostID: hostID, workspaceID: wsID, tabID: tabID, paneID: paneID).hidesBottomTabBar)
        XCTAssertTrue(WorkspaceRoute.directTerminal(hostID: hostID, binding: binding, title: "zsh", subtitle: "Mac").hidesBottomTabBar)
        XCTAssertTrue(WorkspaceRoute.directAgent(hostID: hostID, threadID: UUID(), providerID: "codex", workingDirectory: "~", title: "Codex", subtitle: "Mac").hidesBottomTabBar)

        // Geometry detection:
        // 1. Standard iPhone bottom tab bar -> hides.
        XCTAssertTrue(
            BottomTabBarVisibility.isHorizontalTabBar(
                barBounds: CGRect(x: 0, y: 0, width: 393, height: 83)
            )
        )
        // 2. iPad top tab bar -> also hides.
        XCTAssertTrue(
            BottomTabBarVisibility.isHorizontalTabBar(
                barBounds: CGRect(x: 0, y: 0, width: 320, height: 50)
            )
        )
        // 3. iPhone Duo vertical rail in leading safe area -> keeps visible.
        XCTAssertFalse(
            BottomTabBarVisibility.isHorizontalTabBar(
                barBounds: CGRect(x: 0, y: 0, width: 72, height: 320)
            )
        )
        // 4. Empty initial bounds prior to first layout -> treated as horizontal until measured.
        XCTAssertTrue(
            BottomTabBarVisibility.isHorizontalTabBar(barBounds: .zero)
        )

        // Live UITabBarController transition: bottom bar hides -> top bar hides -> unfolds to Duo vertical rail (restores) -> folds back (hides) -> pops pane (restores).
        let tabController = UITabBarController()
        let firstVC = UIViewController()
        firstVC.tabBarItem = UITabBarItem(title: "Workspaces", image: nil, tag: 0)
        tabController.viewControllers = [firstVC]
        tabController.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        tabController.view.layoutIfNeeded()

        let visibility = BottomTabBarVisibility()

        // Bottom bar geometry -> hides when requested.
        tabController.tabBar.frame = CGRect(x: 0, y: 769, width: 393, height: 83)
        visibility.setHidden(true, in: tabController, animated: false)
        if #available(iOS 18.0, *) {
            XCTAssertTrue(tabController.isTabBarHidden)
        } else {
            XCTAssertTrue(tabController.tabBar.isHidden)
        }

        // Top bar geometry (iPad) -> remains hidden.
        tabController.view.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        tabController.tabBar.frame = CGRect(x: 352, y: 24, width: 320, height: 50)
        visibility.update(in: tabController, animated: false)
        if #available(iOS 18.0, *) {
            XCTAssertTrue(tabController.isTabBarHidden)
        } else {
            XCTAssertTrue(tabController.tabBar.isHidden)
        }

        // Unfolds to leading vertical rail (iPhone Duo) -> automatically un-hides while still in pane.
        tabController.view.frame = CGRect(x: 0, y: 0, width: 852, height: 393)
        tabController.tabBar.frame = CGRect(x: 0, y: 36, width: 72, height: 320)
        visibility.update(in: tabController, animated: false)
        if #available(iOS 18.0, *) {
            XCTAssertFalse(tabController.isTabBarHidden)
        } else {
            XCTAssertFalse(tabController.tabBar.isHidden)
        }

        // Folds back to bottom bar -> hides again.
        tabController.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        tabController.tabBar.frame = CGRect(x: 0, y: 769, width: 393, height: 83)
        visibility.update(in: tabController, animated: false)
        if #available(iOS 18.0, *) {
            XCTAssertTrue(tabController.isTabBarHidden)
        } else {
            XCTAssertTrue(tabController.tabBar.isHidden)
        }

        // Popping out of pane -> restores tab bar.
        visibility.setHidden(false, in: tabController, animated: false)
        if #available(iOS 18.0, *) {
            XCTAssertFalse(tabController.isTabBarHidden)
        } else {
            XCTAssertFalse(tabController.tabBar.isHidden)
        }
    }

    @MainActor
    func testSwiftUITabViewBridgeFindsTabBarControllerAndRespectsPlacement() async throws {
        struct ProbeView: View {
            let hide: Bool
            var body: some View {
                TabView {
                    NavigationStack {
                        Color.black
                    }
                    .hidesBottomTabBar(hide)
                    .tabItem { Label("Workspaces", systemImage: "square.grid.2x2") }

                    Color.gray
                        .tabItem { Label("Inbox", systemImage: "tray") }
                }
            }
        }

        func findTabBarController(from root: UIViewController?) -> UITabBarController? {
            guard let root else { return nil }
            if let tab = root as? UITabBarController { return tab }
            for child in root.children {
                if let found = findTabBarController(from: child) { return found }
            }
            return nil
        }

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene?.windows.first ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let originalRoot = window.rootViewController
        defer { window.rootViewController = originalRoot }

        let hosting = UIHostingController(rootView: ProbeView(hide: false))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        let tabController = try XCTUnwrap(findTabBarController(from: hosting), "SwiftUI TabView should host a UITabBarController")
        let isHorizontal = BottomTabBarVisibility.isHorizontalTabBar(in: tabController)

        // Request hiding horizontal tab bar (entering concrete pane or collapsing iPad sidebar).
        hosting.rootView = ProbeView(hide: true)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        if #available(iOS 18.0, *) {
            XCTAssertEqual(tabController.isTabBarHidden, isHorizontal)
        } else {
            XCTAssertEqual(tabController.tabBar.isHidden, isHorizontal)
        }

        // Request restoring tab bar (popping back out of pane or expanding sidebar).
        hosting.rootView = ProbeView(hide: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        if #available(iOS 18.0, *) {
            XCTAssertFalse(tabController.isTabBarHidden)
        } else {
            XCTAssertFalse(tabController.tabBar.isHidden)
        }
    }

    @MainActor
    func testSplitViewSidebarCollapseHidesHorizontalTabBarAndExpandRestoresIt() async throws {
        final class SplitState: ObservableObject {
            @Published var visibility: NavigationSplitViewVisibility = .all
        }

        struct SplitProbeView: View {
            @ObservedObject var state: SplitState
            var body: some View {
                TabView {
                    NavigationSplitView(columnVisibility: $state.visibility) {
                        Color.black
                            .navigationTitle("Workspaces")
                            .navigationBarTitleDisplayMode(.inline)
                    } detail: {
                        NavigationStack {
                            Color.black
                                .navigationTitle("Antigravity")
                                .navigationBarTitleDisplayMode(.inline)
                        }
                    }
                    .navigationSplitViewStyle(.balanced)
                    .hidesBottomTabBar(state.visibility == .detailOnly)
                    .tabItem { Label("Workspaces", systemImage: "square.grid.2x2") }

                    Color.black
                        .tabItem { Label("Inbox", systemImage: "tray") }
                }
            }
        }

        func findTabBarController(from root: UIViewController?) -> UITabBarController? {
            guard let root else { return nil }
            if let tab = root as? UITabBarController { return tab }
            for child in root.children {
                if let found = findTabBarController(from: child) { return found }
            }
            return nil
        }

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = try XCTUnwrap(scene?.windows.first)
        let originalRoot = window.rootViewController
        defer { window.rootViewController = originalRoot }

        let state = SplitState()
        let hosting = UIHostingController(rootView: SplitProbeView(state: state))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(350))

        let tabController = try XCTUnwrap(findTabBarController(from: hosting))
        let isHorizontal = BottomTabBarVisibility.isHorizontalTabBar(in: tabController)

        // Expanded sidebar (.all): top/horizontal tab bar must remain visible.
        if #available(iOS 18.0, *) {
            XCTAssertFalse(tabController.isTabBarHidden)
        } else {
            XCTAssertFalse(tabController.tabBar.isHidden)
        }

        // Collapsing sidebar (.detailOnly): horizontal tab bar hides (vertical Duo rail stays visible).
        state.visibility = .detailOnly
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(350))

        if #available(iOS 18.0, *) {
            XCTAssertEqual(tabController.isTabBarHidden, isHorizontal)
        } else {
            XCTAssertEqual(tabController.tabBar.isHidden, isHorizontal)
        }

        // Expanding sidebar back (.all): tab bar reappears.
        state.visibility = .all
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(350))

        if #available(iOS 18.0, *) {
            XCTAssertFalse(tabController.isTabBarHidden)
        } else {
            XCTAssertFalse(tabController.tabBar.isHidden)
        }
    }

    func testTimelineAutoScrollPreservesReadingPositionWhenScrolledToMiddle() {
        var state = TimelineAutoScrollState()

        // Initially pinned to bottom so initial load / streaming follows output.
        XCTAssertTrue(state.shouldAutoScrollOnContentUpdate)
        XCTAssertFalse(state.shouldShowJumpToBottomButton)

        // At bottom of a 2000pt timeline in an 800pt viewport with 120pt bottom composer inset:
        // maxOffsetY = 2000 + 120 - 800 = 1320.
        state.handleScrollMetrics(
            offsetY: 1320,
            contentHeight: 2000,
            visibleHeight: 800,
            topInset: 0,
            bottomInset: 120
        )
        XCTAssertTrue(state.isPinnedToBottom)
        XCTAssertTrue(state.shouldAutoScrollOnContentUpdate)
        XCTAssertFalse(state.shouldShowJumpToBottomButton)

        // New timeline items arrive while user is at the bottom (no user scroll): content grows to 2300pt.
        // Must remain pinned so auto-scroll continues to follow streaming output.
        state.handleScrollMetrics(
            offsetY: 1320,
            contentHeight: 2300,
            visibleHeight: 800,
            topInset: 0,
            bottomInset: 120
        )
        XCTAssertTrue(state.isPinnedToBottom)
        XCTAssertTrue(state.shouldAutoScrollOnContentUpdate)
        XCTAssertFalse(state.shouldShowJumpToBottomButton)

        // User begins dragging upward -> immediately pause auto-scroll so we never fight the finger.
        state.updateScrollPhase(isDragging: true, isDecelerating: false)
        XCTAssertFalse(state.shouldAutoScrollOnContentUpdate)

        // User scrolls to the middle of the timeline (offsetY = 700, well above bottom 1620).
        state.handleScrollMetrics(
            offsetY: 700,
            contentHeight: 2300,
            visibleHeight: 800,
            topInset: 0,
            bottomInset: 120
        )
        state.updateScrollPhase(isDragging: false, isDecelerating: false)
        XCTAssertFalse(state.isPinnedToBottom)
        XCTAssertFalse(state.shouldAutoScrollOnContentUpdate)
        XCTAssertTrue(state.shouldShowJumpToBottomButton)

        // Another new timeline item arrives (content grows to 2600pt) while user is reading the middle.
        // Must NOT auto-scroll to the bottom.
        state.handleScrollMetrics(
            offsetY: 700,
            contentHeight: 2600,
            visibleHeight: 800,
            topInset: 0,
            bottomInset: 120
        )
        XCTAssertFalse(state.isPinnedToBottom)
        XCTAssertFalse(state.shouldAutoScrollOnContentUpdate)
        XCTAssertTrue(state.shouldShowJumpToBottomButton)

        // User scrolls back near the bottom (maxOffsetY = 1920, offsetY = 1905 -> 15pt <= 24pt reattach threshold).
        state.updateScrollPhase(isDragging: true, isDecelerating: false)
        state.handleScrollMetrics(
            offsetY: 1905,
            contentHeight: 2600,
            visibleHeight: 800,
            topInset: 0,
            bottomInset: 120
        )
        state.updateScrollPhase(isDragging: false, isDecelerating: false)
        XCTAssertTrue(state.isPinnedToBottom)
        XCTAssertTrue(state.shouldAutoScrollOnContentUpdate)
        XCTAssertFalse(state.shouldShowJumpToBottomButton)

        // Detach again, then explicitly jump to bottom (e.g. tapping jump button or sending a prompt).
        state.updateScrollPhase(isDragging: true, isDecelerating: false)
        state.handleScrollMetrics(
            offsetY: 600,
            contentHeight: 2600,
            visibleHeight: 800,
            topInset: 0,
            bottomInset: 120
        )
        state.updateScrollPhase(isDragging: false, isDecelerating: false)
        XCTAssertFalse(state.shouldAutoScrollOnContentUpdate)
        XCTAssertTrue(state.shouldShowJumpToBottomButton)

        state.pinToBottom()
        XCTAssertTrue(state.isPinnedToBottom)
        XCTAssertTrue(state.shouldAutoScrollOnContentUpdate)
        XCTAssertFalse(state.shouldShowJumpToBottomButton)

        // Short timeline (fits in viewport) never shows jump button even during top rubber-band overscroll.
        var shortState = TimelineAutoScrollState()
        shortState.updateScrollPhase(isDragging: true, isDecelerating: false)
        shortState.handleScrollMetrics(
            offsetY: -150,
            contentHeight: 400,
            visibleHeight: 678,
            topInset: 82,
            bottomInset: 144
        )
        XCTAssertTrue(shortState.isPinnedToBottom)
        XCTAssertFalse(shortState.shouldShowJumpToBottomButton)
    }

    @MainActor
    func testUserMessageBubbleWidthAdaptsToContainerWidth() throws {
        final class WidthRecorder {
            var width: CGFloat = 0
        }

        func measureBubbleWidth(text: String, containerWidth: CGFloat) -> CGFloat {
            let recorder = WidthRecorder()
            let view = ProportionalMaxWidthLayout(ratio: 0.78, alignment: .trailing) {
                Text(text)
                    .font(.body)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        GeometryReader { geo in
                            Color.clear.onAppear { recorder.width = geo.size.width }
                        }
                    )
            }
            .frame(width: containerWidth)

            let hosting = UIHostingController(rootView: view)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: containerWidth, height: 400))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            hosting.view.frame = CGRect(x: 0, y: 0, width: containerWidth, height: 400)
            hosting.view.setNeedsLayout()
            hosting.view.layoutIfNeeded()
            return recorder.width
        }

        let longText = String(repeating: "Adaptive user message width on wide screens ", count: 8)
        let narrowLongWidth = measureBubbleWidth(text: longText, containerWidth: 360)
        let wideLongWidth = measureBubbleWidth(text: longText, containerWidth: 900)
        let wideShortWidth = measureBubbleWidth(text: "OK", containerWidth: 900)

        XCTAssertGreaterThan(narrowLongWidth, 200)
        XCTAssertLessThanOrEqual(narrowLongWidth, floor(360 * 0.78) + 1)
        // On a 900pt wide screen, long user messages must expand well beyond the old 320pt cap.
        XCTAssertGreaterThan(wideLongWidth, 550)
        XCTAssertLessThanOrEqual(wideLongWidth, floor(900 * 0.78) + 1)
        // Short messages stay compact instead of stretching to 78% width.
        XCTAssertLessThan(wideShortWidth, 120)
    }

    // MARK: - Virtual Host, Multi-Endpoint & Staggered Racing Tests

    @MainActor
    func testLegacyV1HostMigrationPreservesIDAndBuildsTypedEndpoints() throws {
        let legacyID = UUID()
        let suiteName = "Santty.ios.test.migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacy = [
            LegacySavedMobileHostV1(
                id: legacyID,
                name: "Studio Mac",
                daemonID: "ephemeral-1",
                deviceID: "dev-1",
                host: "100.88.10.2",
                alternateHosts: ["192.168.1.44", "100.88.10.2"],
                port: 47821,
                useTLS: false,
                lastConnectedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
        ]
        defaults.set(try JSONEncoder().encode(legacy), forKey: SanttyMobileAppStore.savedHostsV1Key)

        let (decoded, migrated) = SanttyMobileAppStore.decodeSavedHosts(from: defaults)
        XCTAssertTrue(migrated)
        XCTAssertEqual(decoded.count, 1)

        let host = try XCTUnwrap(decoded.first)
        XCTAssertEqual(host.id, legacyID) // Preserves Keychain token key.
        XCTAssertNil(host.hostID) // Binds on next authenticated connect.
        XCTAssertTrue(host.bonjourEnabled)
        XCTAssertTrue(host.autoSyncEndpoints)
        XCTAssertEqual(host.routingPolicy, .auto)
        XCTAssertEqual(host.endpoints.count, 2) // Deduplicated.
        XCTAssertEqual(host.endpoints[0].kind, .tailscale)
        XCTAssertEqual(host.endpoints[0].source, .manual)
        XCTAssertEqual(host.endpoints[1].kind, .lan)
        XCTAssertEqual(host.endpoints[1].source, .discovered)
    }

    func testMergeDiscoveredHintsPreservesManualRoutesAndDisabledFlags() {
        let manualCustom = HostEndpoint.webSocket(
            host: "mac.example.com",
            port: 443,
            useTLS: true,
            path: "/santty/ws",
            kind: .custom,
            label: "Reverse Proxy",
            source: .manual
        )
        let manualLAN = HostEndpoint.webSocket(
            host: "192.168.1.10",
            port: 47821,
            kind: .lan,
            label: "Home Ethernet",
            source: .manual
        )
        var disabledTailscale = HostEndpoint.webSocket(
            host: "100.64.0.9",
            port: 47821,
            kind: .tailscale,
            label: "Tailscale",
            source: .discovered
        )
        disabledTailscale.isEnabled = false
        let staleLAN = HostEndpoint.webSocket(
            host: "192.168.1.99",
            port: 47821,
            kind: .lan,
            label: "LAN",
            source: .discovered
        )

        var host = SavedMobileHost(
            name: "MacBook Pro",
            hostID: "host-abc",
            daemonID: "d1",
            deviceID: "dev1",
            endpoints: [manualCustom, manualLAN, disabledTailscale, staleLAN]
        )

        host.mergeDiscoveredHints([
            MobileEndpointHint(kind: .lan, host: "192.168.1.10", port: 47821),       // Matches manualLAN -> do not duplicate
            MobileEndpointHint(kind: .lan, host: "192.168.1.22", port: 47821),       // New DHCP LAN IP -> added
            MobileEndpointHint(kind: .tailscale, host: "100.64.0.9", port: 47821),   // Existing discovered -> keep disabled
        ])

        // Manual routes intact, stale discovered route pruned, new LAN IP added, disabled Tailscale kept disabled.
        XCTAssertEqual(host.endpoints.count, 4)
        XCTAssertTrue(host.endpoints.contains { $0.id == manualCustom.id && $0.source == .manual })
        XCTAssertTrue(host.endpoints.contains { $0.id == manualLAN.id && $0.source == .manual })
        XCTAssertFalse(host.endpoints.contains { $0.id == staleLAN.id })
        XCTAssertTrue(host.endpoints.contains { $0.id == disabledTailscale.id && !$0.isEnabled })
        XCTAssertTrue(host.endpoints.contains { $0.displayAddress == "192.168.1.22:47821" && $0.source == .discovered && $0.isEnabled })
    }

    func testRoutePlanPrefersBonjourAndLANOnWiFiAndSkipsLANOnCellular() {
        let lan = HostEndpoint.webSocket(host: "192.168.1.10", port: 47821, kind: .lan, source: .discovered)
        let tailscale = HostEndpoint.webSocket(host: "100.64.0.9", port: 47821, kind: .tailscale, source: .discovered)
        let tunnel = HostEndpoint(
            label: "CF Tunnel",
            kind: .tunnel,
            transport: .tunnel(url: "wss://mac.example.com/ws", provider: "Cloudflare"),
            source: .manual
        )
        let host = SavedMobileHost(
            name: "MacBook",
            hostID: "host-1",
            daemonID: "d1",
            deviceID: "dev1",
            bonjourEnabled: true,
            endpoints: [tailscale, lan, tunnel]
        )

        // On Wi-Fi with Bonjour resolved to a new DHCP IP: Tier 0 = Bonjour + LAN, Tier 1 = Tailscale (delayed), Tier 2 = Tunnel.
        let wifiPlan = HostEndpointRouter.buildPlan(
            for: host,
            resolvedBonjour: (host: "192.168.1.55", port: 47821),
            isCellularOnly: false
        )
        XCTAssertEqual(wifiPlan.tier0.count, 2)
        XCTAssertTrue(wifiPlan.tier0[0].isBonjour)
        XCTAssertEqual(wifiPlan.tier0[0].transport.displayAddress, "192.168.1.55:47821")
        XCTAssertEqual(wifiPlan.tier0[1].endpointID, lan.id)
        XCTAssertEqual(wifiPlan.tier1.map(\.endpointID), [tailscale.id])
        XCTAssertEqual(wifiPlan.tier2.map(\.endpointID), [tunnel.id])
        XCTAssertGreaterThan(wifiPlan.tier1Delay, .zero)

        // On Wi-Fi when Bonjour resolves to the SAME IP as saved LAN: deduplicated into 1 attempt.
        let dedupPlan = HostEndpointRouter.buildPlan(
            for: host,
            resolvedBonjour: (host: "192.168.1.10", port: 47821),
            isCellularOnly: false
        )
        XCTAssertEqual(dedupPlan.tier0.count, 1)
        XCTAssertTrue(dedupPlan.tier0[0].isBonjour)

        // On pure cellular: Tier 0 is skipped so Tailscale starts immediately at 0ms.
        let cellularPlan = HostEndpointRouter.buildPlan(
            for: host,
            resolvedBonjour: (host: "192.168.1.55", port: 47821),
            isCellularOnly: true
        )
        XCTAssertTrue(cellularPlan.tier0.isEmpty)
        XCTAssertEqual(cellularPlan.tier1.map(\.endpointID), [tailscale.id])
        XCTAssertEqual(cellularPlan.tier1Delay, .zero)

        // Pinned policy dials only the pinned route.
        var pinnedHost = host
        pinnedHost.routingPolicy = .pinned(endpointID: tailscale.id)
        let pinnedPlan = HostEndpointRouter.buildPlan(
            for: pinnedHost,
            resolvedBonjour: (host: "192.168.1.55", port: 47821),
            isCellularOnly: false
        )
        XCTAssertEqual(pinnedPlan.tier0.map(\.endpointID), [tailscale.id])
        XCTAssertTrue(pinnedPlan.tier1.isEmpty)
        XCTAssertTrue(pinnedPlan.tier2.isEmpty)
    }

    func testStaggeredRacePicksLANWithoutWaitingForDeadTailscaleAndFallsBackWhenLANFails() async throws {
        struct MockDialer: MobileEndpointDialer {
            typealias Client = String
            let behavior: @Sendable (ConnectionCandidate, String?) async throws -> DialSuccess<String>

            func dial(
                candidate: ConnectionCandidate,
                token: String,
                hostName: String,
                expectedHostID: String?
            ) async throws -> DialSuccess<String> {
                try await behavior(candidate, expectedHostID)
            }

            func close(client: String) async {}
        }

        let lan = HostEndpoint.webSocket(host: "192.168.1.10", port: 47821, kind: .lan, source: .discovered)
        let tailscale = HostEndpoint.webSocket(host: "100.64.0.9", port: 47821, kind: .tailscale, source: .discovered)
        let host = SavedMobileHost(
            name: "Mac",
            hostID: "host-expected",
            daemonID: "d1",
            deviceID: "dev1",
            bonjourEnabled: false,
            endpoints: [tailscale, lan]
        )
        let plan = HostEndpointRouter.buildPlan(
            for: host,
            resolvedBonjour: nil,
            isCellularOnly: false,
            tier1Delay: .milliseconds(80)
        )

        // Case 1: LAN responds fast while Tailscale is dead/unreachable -> LAN wins immediately.
        let lanWinsDialer = MockDialer { candidate, _ in
            if candidate.kind == .lan {
                return DialSuccess(
                    client: "lan-client",
                    daemonInfo: AgentDaemonInfo(
                        daemonID: "d2",
                        hostID: "host-expected",
                        protocolVersion: 1,
                        binaryVersion: "1.0",
                        pid: 1,
                        socketPath: nil,
                        isInProcess: false,
                        activeSessionCount: 0,
                        runningTurnCount: 0,
                        isDraining: false
                    ),
                    candidate: candidate,
                    latencyMs: 12
                )
            }
            throw AgentTransportError("Tailscale unreachable", kind: .timeout)
        }
        let win1 = try await HostEndpointRouter.race(
            plan: plan,
            token: "tok",
            hostName: "Mac",
            expectedHostID: "host-expected",
            dialer: lanWinsDialer
        )
        XCTAssertEqual(win1.client, "lan-client")
        XCTAssertEqual(win1.candidate.endpointID, lan.id)

        // Case 2: LAN hangs/fails while away from home -> Tailscale fires after stagger delay and wins.
        let tailscaleFallbackDialer = MockDialer { candidate, _ in
            if candidate.kind == .lan {
                try await Task.sleep(for: .seconds(5))
                throw AgentTransportError("LAN timeout", kind: .timeout)
            }
            return DialSuccess(
                client: "ts-client",
                daemonInfo: AgentDaemonInfo(
                    daemonID: "d2",
                    hostID: "host-expected",
                    protocolVersion: 1,
                    binaryVersion: "1.0",
                    pid: 1,
                    socketPath: nil,
                    isInProcess: false,
                    activeSessionCount: 0,
                    runningTurnCount: 0,
                    isDraining: false
                ),
                candidate: candidate,
                latencyMs: 35
            )
        }
        let win2 = try await HostEndpointRouter.race(
            plan: plan,
            token: "tok",
            hostName: "Mac",
            expectedHostID: "host-expected",
            dialer: tailscaleFallbackDialer
        )
        XCTAssertEqual(win2.client, "ts-client")
        XCTAssertEqual(win2.candidate.endpointID, tailscale.id)

        // Case 3: Unauthorized error surfaces as .unauthorized when all routes fail.
        let unauthDialer = MockDialer { candidate, _ in
            if candidate.kind == .lan {
                throw AgentTransportError("HTTP 401", kind: .unauthorized, code: 401)
            }
            throw AgentTransportError("Timeout", kind: .timeout)
        }
        do {
            _ = try await HostEndpointRouter.race(
                plan: plan,
                token: "tok",
                hostName: "Mac",
                expectedHostID: "host-expected",
                dialer: unauthDialer
            )
            XCTFail("Expected unauthorized error")
        } catch let err as AgentTransportError {
            XCTAssertEqual(err.kind, .unauthorized)
        }
    }

    @MainActor
    func testTerminalDefaultsToInteractiveAndModeSwitchReattachesForInput() async throws {
        // 1. Default settings & attach params should be interactive (not observe).
        let suiteName = "SanttyiOSBootstrapTests.terminalDefaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = MobileTerminalSettingsStore(defaults: defaults)
        XCTAssertFalse(settingsStore.observeByDefault)

        let defaultAttach = HerdrBridgeTerminalAttachParams(
            coreID: "core-1",
            address: "t1",
            remote: false,
            cols: 80,
            rows: 24
        )
        XCTAssertFalse(defaultAttach.observe)

        // 2. Fake binary-capable daemon stream recording attach/detach RPCs and binary frames.
        final class FakeTerminalStream: SanttyDaemonBinaryStream, @unchecked Sendable {
            let incomingLines: AsyncStream<Data>
            let incomingBinaryFrames: AsyncStream<Data>
            private let lineCont: AsyncStream<Data>.Continuation
            private let binCont: AsyncStream<Data>.Continuation
            private let lock = NSLock()
            private var nextChannel: UInt32 = 1
            private(set) var attachRequests: [HerdrBridgeTerminalAttachParams] = []
            private(set) var detachedChannels: [UInt32] = []
            private(set) var sentBinaryFrames: [HerdrBridgeFrame] = []

            init() {
                let (ls, lc) = AsyncStream<Data>.makeStream()
                let (bs, bc) = AsyncStream<Data>.makeStream()
                self.incomingLines = ls
                self.incomingBinaryFrames = bs
                self.lineCont = lc
                self.binCont = bc
            }

            func sendLine(_ data: Data) async throws {
                let req = try JSONDecoder().decode(SanttyDaemonRPCRequest.self, from: data)
                let resultData: Data
                switch req.method {
                case SanttyDaemonMethod.daemonHello:
                    let info = AgentDaemonInfo(
                        daemonID: "d-test",
                        hostID: "host-test",
                        protocolVersion: SanttyDaemonVersion.protocolVersion,
                        binaryVersion: SanttyDaemonVersion.binaryVersion,
                        pid: 1,
                        socketPath: nil,
                        isInProcess: true,
                        activeSessionCount: 0,
                        runningTurnCount: 0,
                        isDraining: false
                    )
                    resultData = try JSONEncoder().encode(info)
                case SanttyDaemonMethod.herdrTerminalAttach:
                    let params = try SanttyDaemonWireCodec.decodeValue(HerdrBridgeTerminalAttachParams.self, from: req.params)
                    let ch: UInt32 = lock.withLock {
                        attachRequests.append(params)
                        let assigned = nextChannel
                        nextChannel += 1
                        return assigned
                    }
                    let reply = HerdrBridgeTerminalAttachResult(
                        channel: ch,
                        terminal: HerdrBridgeTerminal(
                            coreID: params.coreID,
                            address: params.address,
                            remote: params.remote,
                            title: "zsh",
                            cwd: "~",
                            state: "live",
                            cols: 120,
                            rows: 40
                        )
                    )
                    resultData = try JSONEncoder().encode(reply)
                case SanttyDaemonMethod.herdrTerminalDetach:
                    let params = try SanttyDaemonWireCodec.decodeValue(HerdrBridgeTerminalDetachParams.self, from: req.params)
                    lock.withLock { detachedChannels.append(params.channel) }
                    resultData = try JSONEncoder().encode(DaemonEmptyResult())
                default:
                    resultData = Data("{}".utf8)
                }
                let resultValue = try JSONDecoder().decode(AgentJSONValue.self, from: resultData)
                let response = SanttyDaemonRPCResponse(id: req.id, result: resultValue, error: nil)
                var encoded = try JSONEncoder().encode(response)
                encoded.append(0x0A)
                lineCont.yield(encoded)
            }

            func sendBinaryFrame(_ data: Data) async throws {
                let frame = try HerdrBridgeFrame.decode(data)
                lock.withLock { sentBinaryFrames.append(frame) }
            }

            func close() {
                lineCont.finish()
                binCont.finish()
            }

            func diagnosticStderr() async -> String { "" }

            func snapshot() -> (attaches: [HerdrBridgeTerminalAttachParams], detaches: [UInt32], frames: [HerdrBridgeFrame]) {
                lock.withLock { (attachRequests, detachedChannels, sentBinaryFrames) }
            }
        }

        let stream = FakeTerminalStream()
        let connector = SanttyDaemonConnector(
            socketPath: "test://terminal",
            isRemoteTransport: true,
            autoDrainOnVersionMismatch: false
        ) {
            stream
        }
        let client = SanttyDaemonClient(connector: connector)
        defer { Task { await client.disconnect() } }

        let host = SavedMobileHost(
            name: "Test Mac",
            hostID: "host-test",
            daemonID: "d-test",
            deviceID: "dev-test",
            endpoints: []
        )
        let hostCtrl = HostConnectionController(host: host)
        hostCtrl.applyPreviewStateForTesting(state: .connected, client: client)

        let binding = MobileWorkspaceHerdrBinding(coreID: "core-1", address: "t1", remote: false)
        let session = MobileTerminalSessionController(
            hostController: hostCtrl,
            binding: binding,
            observeMode: true
        )

        // Attach initially in observe mode: observe=true, typing is blocked.
        session.attachIfNeeded()
        for _ in 0..<50 where session.state != .live {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.state, .live)
        XCTAssertEqual(stream.snapshot().attaches.map(\.observe), [true])
        XCTAssertEqual(try session.output.send(.committedText("ignored")), false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(stream.snapshot().frames.filter { $0.kind == HerdrBridgeFrame.Kind.data }.isEmpty)

        // Switch from observe -> interactive: must detach old channel and re-attach with observe=false.
        session.setObserveMode(false)
        for _ in 0..<50 {
            if stream.snapshot().attaches.count >= 2 && session.state == .live { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterSwitch = stream.snapshot()
        XCTAssertEqual(afterSwitch.attaches.map(\.observe), [true, false])
        XCTAssertTrue(afterSwitch.detaches.contains(1))
        XCTAssertEqual(session.state, .live)

        // Now typing succeeds and sends a DATA frame on the new interactive channel (2).
        XCTAssertEqual(try session.output.send(.committedText("ls\r")), true)
        for _ in 0..<50 {
            let dataFrames = stream.snapshot().frames.filter { $0.kind == HerdrBridgeFrame.Kind.data }
            if !dataFrames.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let dataFrames = stream.snapshot().frames.filter { $0.kind == HerdrBridgeFrame.Kind.data }
        XCTAssertEqual(dataFrames.count, 1)
        XCTAssertEqual(dataFrames.first?.channel, 2)
        XCTAssertEqual(dataFrames.first?.payload, Data("ls\r".utf8))

        // Switch back to observe: re-attaches with observe=true and disables input again.
        session.setObserveMode(true)
        for _ in 0..<50 {
            if stream.snapshot().attaches.count >= 3 && session.state == .live { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(stream.snapshot().attaches.map(\.observe), [true, false, true])
        XCTAssertEqual(try session.output.send(.committedText("blocked-again")), false)

        session.detach()
    }

    @MainActor
    func testVirtualDPadResolutionStickyShiftAndAccessorySymbols() throws {
        // 1. Deadzone and 4-way sector resolution
        XCTAssertNil(VirtualDPadDirection.resolve(dx: 0, dy: 0))
        XCTAssertNil(VirtualDPadDirection.resolve(dx: 10, dy: 10)) // hypot ~14.14 < 16
        XCTAssertEqual(VirtualDPadDirection.resolve(dx: 0, dy: -24), .up)
        XCTAssertEqual(VirtualDPadDirection.resolve(dx: 0, dy: 24), .down)
        XCTAssertEqual(VirtualDPadDirection.resolve(dx: -24, dy: 5), .left)
        XCTAssertEqual(VirtualDPadDirection.resolve(dx: 24, dy: -5), .right)

        // Outer ring repeats faster than inner ring
        XCTAssertLessThan(
            VirtualDPadDirection.repeatInterval(distance: 48),
            VirtualDPadDirection.repeatInterval(distance: 24)
        )

        // 2. VirtualDPadOverlayView drag triggers arrow immediately & preserves modifiers until release
        let overlay = VirtualDPadOverlayView()
        var triggered: [(VirtualDPadDirection, GhosttyMods)] = []
        var consumedCount = 0
        overlay.onDirectionTrigger = { dir, mods in
            triggered.append((dir, mods))
        }
        overlay.onConsumeModifiers = {
            consumedCount += 1
        }

        overlay.prepareForTouchDown(modifiers: GhosttyMods(GHOSTTY_MODS_ALT))
        overlay.updateDrag(dx: 0, dy: 0)
        XCTAssertTrue(triggered.isEmpty)
        overlay.updateDrag(dx: -30, dy: 0)
        overlay.updateDrag(dx: -35, dy: 2) // same direction doesn't re-fire immediately
        XCTAssertEqual(triggered.count, 1)
        XCTAssertEqual(triggered.first?.0, .left)
        XCTAssertEqual(triggered.first?.1, GhosttyMods(GHOSTTY_MODS_ALT))
        overlay.updateDrag(dx: 0, dy: 30) // switching direction fires immediately
        XCTAssertEqual(triggered.count, 2)
        XCTAssertEqual(triggered.last?.0, .down)
        overlay.endCurrentDrag(shouldConsumeModifiers: true)
        XCTAssertEqual(consumedCount, 1)

        // 3. Sticky Shift & programming symbols on iOSTerminalInputRenderView
        let driver = try GhosttyVTDriver(columns: 80, rows: 24)
        let output = NativeTerminalOutput(driver: driver) { _ in }
        final class CaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            var data = Data()
            func append(_ bytes: Data) { lock.withLock { data.append(bytes) } }
            func take() -> Data { lock.withLock { let out = data; data = Data(); return out } }
        }
        let captured = CaptureBox()
        output.bindChecked { data in
            captured.append(data)
            return true
        }
        output.setInputEnabled(true)

        let view = iOSTerminalInputRenderView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 400),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular)
        )
        view.terminalOutput = output

        view.toggleStickyShift()
        XCTAssertTrue(view.stickyShift)
        view.insertText("a")
        XCTAssertEqual(captured.take(), Data("A".utf8))
        XCTAssertFalse(view.stickyShift)

        // Verify common programming symbols are present in the accessory toolbar definition
        XCTAssertTrue(TerminalAccessoryToolbar.programmingSymbols.contains("/"))
        XCTAssertTrue(TerminalAccessoryToolbar.programmingSymbols.contains("|"))
        XCTAssertTrue(TerminalAccessoryToolbar.programmingSymbols.contains("~"))
        XCTAssertTrue(TerminalAccessoryToolbar.programmingSymbols.contains("-"))

        // Verify the horizontal key scroll view allows dragging from UIButton controls to scroll
        let scroll = FadedHorizontalScrollView(frame: CGRect(x: 0, y: 0, width: 220, height: 44))
        XCTAssertTrue(scroll.touchesShouldCancel(in: UIButton()))
    }

    @MainActor
    func testMobileCommandPaletteFilterAndSubpages() {
        let pShell = MobileWorkspacePane(
            id: UUID(),
            kind: .herdrTerminal,
            name: "Shell",
            title: "zsh",
            cwd: "~/dev/Santty",
            herdr: MobileWorkspaceHerdrBinding(coreID: "mac1", address: "t1", remote: false)
        )
        let pAgent = MobileWorkspacePane(
            id: UUID(),
            kind: .agentSession,
            name: "Codex",
            title: "Codex",
            cwd: "~/dev/Santty",
            agentSession: MobileWorkspaceAgentSession(providerID: "codex", threadID: UUID())
        )
        let tab = MobileWorkspaceTab(id: UUID(), title: "Dev", focusedPaneID: pShell.id, panes: [pShell, pAgent])
        let ws = MobileWorkspaceItem(id: UUID(), name: "Santty", kind: .herdr, tabs: [tab])

        let mac = SavedMobileHost(name: "MacBook Pro", daemonID: "d1", deviceID: "dev1", host: "192.168.1.10")
        let macCtrl = HostConnectionController(host: mac)
        macCtrl.applyPreviewStateForTesting(
            state: .connected,
            workspaceSnapshot: MobileWorkspaceSnapshot(available: true, revision: 1, workspaces: [ws])
        )
        let store = SanttyMobileAppStore.makeForTesting(hosts: [(mac, macCtrl)])

        var dismissedRestoreFlags: [Bool] = []
        let rootPage = MobileCommandPaletteBuilder.makeRootPage(
            store: store,
            terminal: nil,
            dismiss: { dismissedRestoreFlags.append($0) }
        )

        // Root page has Go to Pane, Switch Host, Switch Theme, New Terminal, Add Host, Inbox, Hosts
        XCTAssertFalse(rootPage.items.contains { $0.id == "global.newAgent" })
        XCTAssertEqual(rootPage.items.first?.id, "nav.goToPane")
        XCTAssertTrue(rootPage.items.first?.opensSubpage == true)

        // Substring and fuzzy filtering rank exact prefix matches highest
        let filteredHost = MobileCommandPaletteFilter.filter(rootPage.items, query: "switch h")
        XCTAssertEqual(filteredHost.first?.id, "nav.switchHost")

        let filteredFuzzy = MobileCommandPaletteFilter.filter(rootPage.items, query: "gtp")
        XCTAssertTrue(filteredFuzzy.contains { $0.id == "nav.goToPane" })

        // Go to Pane subpage contains both workspace panes and triggers navigation target on activation
        guard case let .subpage(buildGoToPane) = rootPage.items.first?.kind else {
            return XCTFail("Expected Go to Pane subpage")
        }
        let goToPane = buildGoToPane()
        XCTAssertEqual(goToPane.items.count, 2)
        let shellFiltered = MobileCommandPaletteFilter.filter(goToPane.items, query: "shell")
        XCTAssertEqual(shellFiltered.count, 1)
        if case let .action(run) = shellFiltered.first?.kind {
            run()
        }
        XCTAssertEqual(dismissedRestoreFlags, [false])
        XCTAssertEqual(
            store.pendingNavigationTarget,
            .terminal(hostID: mac.id, binding: pShell.herdr!, title: "Shell")
        )
    }

    func testResponsiveLayoutModeAndSplitNavigationStateTransitions() {
        XCTAssertEqual(MobileLayoutMode.resolve(horizontalSizeClass: .regular), .regular)
        XCTAssertEqual(MobileLayoutMode.resolve(horizontalSizeClass: .compact), .compact)
        XCTAssertEqual(MobileLayoutMode.resolve(horizontalSizeClass: nil), .compact)

        let hostID = UUID()
        let wsID = UUID()
        let tabID = UUID()
        let paneID = UUID()
        let tabsRoute = WorkspaceRoute.workspaceTabs(hostID: hostID, workspaceID: wsID)
        let paneRoute = WorkspaceRoute.workspacePane(hostID: hostID, workspaceID: wsID, tabID: tabID, paneID: paneID)

        // Compact -> Regular splits primary tabs route into sidebar and concrete pane into detail.
        let split = MobileWorkspaceSplitNavigationState.splitCompactPath([tabsRoute, paneRoute])
        XCTAssertEqual(split.sidebar, [tabsRoute])
        XCTAssertEqual(split.detail, paneRoute)

        // Regular -> Compact merges sidebar + detail back into a single stack without duplicates.
        let merged = MobileWorkspaceSplitNavigationState.mergeRegularState(
            sidebar: [tabsRoute],
            detail: paneRoute
        )
        XCTAssertEqual(merged, [tabsRoute, paneRoute])

        // Inbox compact <-> regular round-trip preserves selected agent/terminal route.
        let inboxRoute = MobileInboxRoute.agentThread(
            hostID: hostID,
            threadID: UUID(),
            providerID: "codex",
            workingDirectory: "~/dev/Santty",
            title: "Codex",
            breadcrumb: "Santty · Dev"
        )
        XCTAssertEqual(MobileInboxSplitNavigationState.splitCompactPath([inboxRoute]), inboxRoute)
        XCTAssertEqual(MobileInboxSplitNavigationState.mergeRegularSelection(inboxRoute), [inboxRoute])
        XCTAssertEqual(MobileInboxSplitNavigationState.mergeRegularSelection(nil), [])
    }

    @MainActor
    func testUnifiedInboxMatchesAgentsPaneLivenessAndIncludesChildRecords() {
        let mac = SavedMobileHost(name: "MacBook Pro", daemonID: "d1", deviceID: "dev1", host: "192.168.1.10")
        let ctrl = HostConnectionController(host: mac)

        let liveWithChild = HerdrBridgeTerminal(
            coreID: "core1",
            address: "t1",
            remote: false,
            title: "Main Agent",
            cwd: "/tmp/app",
            state: "live",
            reason: nil,
            cols: 80,
            rows: 24,
            status: HerdrBridgeProgramStatus(state: "working", app: "codex", title: "Root Task", msg: "Running tests"),
            records: [
                "helper": HerdrBridgeProgramStatus(state: "blocked", app: "claude", title: "Helper", msg: "Needs approval"),
            ]
        )
        let finishedTerminal = HerdrBridgeTerminal(
            coreID: "core1",
            address: "t1b6",
            remote: false,
            title: "Old Review",
            cwd: "/tmp/app",
            state: "finished",
            reason: "exited",
            cols: 80,
            rows: 24,
            status: HerdrBridgeProgramStatus(state: "done", app: "codex", title: "Old Review", msg: "Finished")
        )
        let lostTerminal = HerdrBridgeTerminal(
            coreID: "core1",
            address: "t2",
            remote: false,
            title: "Lost Terminal",
            cwd: "/tmp/app",
            state: "live",
            reason: "disconnected",
            cols: 80,
            rows: 24,
            status: HerdrBridgeProgramStatus(state: "working", app: "codex", title: "Lost", msg: "Stale")
        )

        ctrl.applyPreviewStateForTesting(
            state: .connected,
            terminals: [liveWithChild, finishedTerminal, lostTerminal]
        )
        let store = SanttyMobileAppStore.makeForTesting(hosts: [(mac, ctrl)])
        let items = store.unifiedInboxItems

        // Finished and lost (reason != nil) terminals must be excluded; root + child records on live terminal both appear.
        XCTAssertEqual(items.count, 2)
        XCTAssertFalse(items.contains { $0.id.contains("t1b6") || $0.id.contains("t2") })
        XCTAssertEqual(items.first?.priority, .needsAttention)
        XCTAssertEqual(items.first?.title, "Helper · helper")
        XCTAssertEqual(items.last?.priority, .running)
        XCTAssertEqual(items.last?.title, "Root Task")
    }

    @MainActor
    func testSingleCharOutputPresentsImmediatelyWithoutWaitingForNextKeystroke() async throws {
        let mac = SavedMobileHost(name: "Mac", daemonID: "d1", deviceID: "dev1", host: "127.0.0.1")
        let hostCtrl = HostConnectionController(host: mac)
        let binding = MobileWorkspaceHerdrBinding(coreID: "core1", address: "t1", remote: false)
        let session = MobileTerminalSessionController(hostController: hostCtrl, binding: binding, observeMode: false)

        let settings = MobileTerminalSettingsStore().makeSettings()
        let container = iOSTerminalContainerView(session: session, settings: settings, engine: .coreGraphics)
        container.frame = CGRect(x: 0, y: 0, width: 360, height: 480)
        container.layoutIfNeeded()

        let beforeConverted = container.source.convertedRows

        // Receive a single echoed character on the same line (does NOT change firstRow).
        session.output.receive(Data("a".utf8))
        for _ in 0..<50 {
            if container.source.convertedRows > beforeConverted { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertGreaterThan(container.source.convertedRows, beforeConverted)
        let text = container.copyVisibleText()
        XCTAssertTrue(text.contains("a"), "Expected echoed 'a' to be immediately presented, got: \(text)")
    }

    @MainActor
    func testChineseIMEUITextInputCompositionCommitAndCancel() throws {
        let driver = try GhosttyVTDriver(columns: 80, rows: 24)
        let output = NativeTerminalOutput(driver: driver) { _ in }
        final class CaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            var data = Data()
            func append(_ bytes: Data) { lock.withLock { data.append(bytes) } }
            func take() -> Data { lock.withLock { let out = data; data = Data(); return out } }
        }
        let captured = CaptureBox()
        output.bindChecked { data in
            captured.append(data)
            return true
        }
        output.setInputEnabled(true)

        let view = iOSTerminalInputRenderView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 400),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular)
        )
        view.terminalOutput = output

        // 1. Marked Pinyin composition should NOT transmit raw letters to PTY.
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertNotNil(view.markedTextRange)
        XCTAssertEqual(view.text(in: view.markedTextRange!), "ni")
        XCTAssertTrue(captured.take().isEmpty)

        // 2. Backspace during composition trims marked text without sending 0x7f to PTY.
        view.deleteBackward()
        XCTAssertNotNil(view.markedTextRange)
        XCTAssertEqual(view.text(in: view.markedTextRange!), "n")
        XCTAssertTrue(captured.take().isEmpty)

        // 3. Selecting Chinese candidate commits via insertText, clears markedTextRange, and sends UTF-8 once.
        view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
        view.insertText("你好")
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(captured.take(), Data("你好".utf8))

        // 4. unmarkText commits remaining marked text once (used by third-party IMEs / tapping outside).
        view.setMarkedText("世界", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertTrue(captured.take().isEmpty)
        view.unmarkText()
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(captured.take(), Data("世界".utf8))

        // 5. Cancelling composition with setMarkedText(nil) sends nothing.
        view.setMarkedText("abc", selectedRange: NSRange(location: 3, length: 0))
        view.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0))
        XCTAssertNil(view.markedTextRange)
        XCTAssertTrue(captured.take().isEmpty)

        // 6. Normal deleteBackward when not composing sends Backspace (0x7f) to PTY.
        view.deleteBackward()
        XCTAssertEqual(captured.take(), Data([0x7F]))

        // 7. Emoji / UTF-16 surrogate pair replacement works safely without crashing.
        view.insertText("🚀")
        XCTAssertEqual(captured.take(), Data("🚀".utf8))
        let end = view.endOfDocument
        let start = try XCTUnwrap(view.position(from: end, offset: -2))
        let emojiRange = try XCTUnwrap(view.textRange(from: start, to: end))
        XCTAssertEqual(view.text(in: emojiRange), "🚀")
        view.replace(emojiRange, withText: "🎉")
        XCTAssertEqual(captured.take(), Data([0x7F]) + Data("🎉".utf8))
    }

    @MainActor
    func testSwitchingFromInboxInputModeToWorkspacesResetsComposerAndSidebarLayout() async throws {
        let agentThreadID = UUID()
        let pShell = MobileWorkspacePane(
            id: UUID(),
            kind: .herdrTerminal,
            name: "Shell",
            title: "zsh",
            cwd: "~/dev/Santty",
            herdr: MobileWorkspaceHerdrBinding(coreID: "mac1", address: "t1", remote: false)
        )
        let pAgent = MobileWorkspacePane(
            id: UUID(),
            kind: .agentSession,
            name: "Antigravity",
            title: "Antigravity · Pixcall",
            cwd: "~/dev/Santty",
            agentSession: MobileWorkspaceAgentSession(providerID: "codex", threadID: agentThreadID)
        )
        let tab1 = MobileWorkspaceTab(
            id: UUID(),
            title: "core",
            focusedPaneID: pAgent.id,
            panes: [pShell, pAgent],
            layout: .split(axis: .horizontal, children: [.panel(pShell.id), .panel(pAgent.id)], fractions: [0.5, 0.5])
        )
        let tab2 = MobileWorkspaceTab(
            id: UUID(),
            title: "design",
            focusedPaneID: pShell.id,
            panes: [pShell],
            layout: .panel(pShell.id)
        )
        let ws = MobileWorkspaceItem(id: UUID(), name: "pixlabs", kind: .herdr, tabs: [tab1, tab2])

        let mac = SavedMobileHost(name: "Zola's MacBook", daemonID: "d1", deviceID: "dev1", host: "192.168.1.10")
        let ctrl = HostConnectionController(host: mac)
        let runtimeSession = AgentRuntimeSessionSummary(
            threadID: agentThreadID,
            providerID: .codex,
            providerDisplayName: "Codex",
            title: "Antigravity · Pixcall",
            workingDirectory: "~/dev/Santty",
            connectionState: .ready(sessionID: "s1"),
            isBusy: false,
            hasPendingApproval: false,
            hasPendingQuestion: false,
            statusMessage: nil,
            lastAssistantSummary: nil,
            lastNotableEvent: nil,
            subscriberCount: 1,
            epoch: 1,
            latestSeq: 1,
            updatedAt: Date()
        )
        ctrl.applyPreviewStateForTesting(
            state: .connected,
            workspaceSnapshot: MobileWorkspaceSnapshot(available: true, revision: 1, workspaces: [ws]),
            runtimeSessions: [runtimeSession]
        )

        let store = SanttyMobileAppStore.makeForTesting(hosts: [(mac, ctrl)])
        store.openTarget(.agentThread(hostID: mac.id, threadID: agentThreadID, providerID: "codex", workingDirectory: "~/dev/Santty"))

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let targetWindow = try XCTUnwrap(scene?.windows.first)
        let originalRoot = targetWindow.rootViewController
        defer { targetWindow.rootViewController = originalRoot }

        struct TestRootShell: View {
            @Bindable var store: SanttyMobileAppStore
            @Environment(\.horizontalSizeClass) private var horizontalSizeClass
            let hostController: HostConnectionController
            let binding: MobileWorkspaceHerdrBinding

            private var inboxDetail: some View {
                NavigationStack {
                    MobileTerminalPaneView(
                        hostController: hostController,
                        binding: binding,
                        title: "Inbox Terminal",
                        breadcrumb: "pixlabs · core",
                        observeByDefault: false
                    )
                }
            }

            var body: some View {
                TabView(selection: $store.selectedTab) {
                    WorkspacesRootView()
                        .tabItem { Label("Workspaces", systemImage: "square.grid.2x2") }
                        .tag(SanttyMobileAppStore.AppTab.workspaces)
                    Group {
                        if horizontalSizeClass == .regular {
                            NavigationSplitView {
                                Text("Inbox List")
                            } detail: {
                                inboxDetail
                            }
                            .navigationSplitViewStyle(.balanced)
                        } else {
                            inboxDetail
                        }
                    }
                    .tabItem { Label("Inbox", systemImage: "tray") }
                    .tag(SanttyMobileAppStore.AppTab.inbox)
                    HostsAndSettingsView()
                        .tabItem { Label("Hosts", systemImage: "server.rack") }
                        .tag(SanttyMobileAppStore.AppTab.hosts)
                }
                .environment(store)
                .preferredColorScheme(.dark)
                .onChange(of: store.selectedTab) { _, _ in
                    MobileKeyboard.dismiss()
                }
            }
        }

        let hosting = UIHostingController(rootView: TestRootShell(store: store, hostController: ctrl, binding: pShell.herdr!))
        targetWindow.overrideUserInterfaceStyle = .dark
        targetWindow.rootViewController = hosting
        targetWindow.makeKeyAndVisible()
        targetWindow.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))

        func allSubviews(of view: UIView) -> [UIView] {
            var out: [UIView] = [view]
            for sub in view.subviews {
                out.append(contentsOf: allSubviews(of: sub))
            }
            return out
        }

        func findEditableTextViews(in window: UIWindow) -> [UITextView] {
            allSubviews(of: window).compactMap { $0 as? UITextView }.filter { $0.isEditable && $0.window != nil }
        }

        func findFirstResponder(in view: UIView) -> UIView? {
            if view.isFirstResponder { return view }
            for sub in view.subviews {
                if let found = findFirstResponder(in: sub) { return found }
            }
            return nil
        }

        let wsTextView = try XCTUnwrap(findEditableTextViews(in: targetWindow).first)
        let wsComposerBeforeY = wsTextView.convert(wsTextView.bounds, to: targetWindow).maxY

        func findTabBarController(from root: UIViewController?) -> UITabBarController? {
            guard let root else { return nil }
            if let tab = root as? UITabBarController { return tab }
            for child in root.children {
                if let found = findTabBarController(from: child) { return found }
            }
            return nil
        }

        let tabController = try XCTUnwrap(findTabBarController(from: hosting))

        // 1. Switch to Inbox and enter terminal input mode (focusing iOSTerminalInputRenderView).
        store.selectedTab = .inbox
        try await Task.sleep(for: .milliseconds(600))

        let termView = try XCTUnwrap(allSubviews(of: targetWindow).compactMap { $0 as? iOSTerminalInputRenderView }.first)
        XCTAssertTrue(termView.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(termView.isFirstResponder)

        // 2. Switch back to Workspaces while Inbox terminal is still first responder (simulate tapping Workspaces tab).
        tabController.selectedIndex = 0
        tabController.delegate?.tabBarController?(tabController, didSelect: tabController.viewControllers![0])
        try await Task.sleep(for: .milliseconds(800))

        let wsComposerAfterY = wsTextView.convert(wsTextView.bounds, to: targetWindow).maxY
        let frAfter = findFirstResponder(in: targetWindow)
        XCTAssertFalse(termView.isFirstResponder, "Switching tabs from Inbox must resign terminal first responder")
        XCTAssertNil(frAfter, "No hidden tab view should remain first responder after switching to Workspaces")
        XCTAssertEqual(
            wsComposerAfterY,
            wsComposerBeforeY,
            accuracy: 2.0,
            "Workspaces composer must return to bottom instead of floating at stale keyboard height"
        )
    }

    func testSharedComposerTriggerDetectionValidationAndReplacement() {
        // Slash at start vs anywhere vs manual
        let slashAtStart = AgentComposerTrigger.detect(
            in: "/",
            cursorUTF16Location: 1,
            editedRange: NSRange(location: 0, length: 1),
            slashTrigger: .atStart
        )
        XCTAssertEqual(slashAtStart, .slashCommand(tokenRange: NSRange(location: 0, length: 1), query: ""))
        XCTAssertNil(
            AgentComposerTrigger.detect(
                in: "hello /",
                cursorUTF16Location: 7,
                editedRange: NSRange(location: 6, length: 1),
                slashTrigger: .atStart
            )
        )
        XCTAssertEqual(
            AgentComposerTrigger.detect(
                in: "hello /",
                cursorUTF16Location: 7,
                editedRange: NSRange(location: 6, length: 1),
                slashTrigger: .anywhere
            ),
            .slashCommand(tokenRange: NSRange(location: 6, length: 1), query: "")
        )
        XCTAssertNil(
            AgentComposerTrigger.detect(
                in: "/",
                cursorUTF16Location: 1,
                editedRange: NSRange(location: 0, length: 1),
                slashTrigger: .manual
            )
        )

        // @ file mention & $ skill trigger with UTF-16 CJK/emoji prefix
        let prefix = "检查😀 "
        let text = prefix + "@src"
        let prefixUTF16 = (prefix as NSString).length
        let fileTrigger = AgentComposerTrigger.detect(
            in: text,
            cursorUTF16Location: (text as NSString).length,
            editedRange: NSRange(location: prefixUTF16, length: 4),
            slashTrigger: .manual
        )
        XCTAssertEqual(
            fileTrigger,
            .fileMention(tokenRange: NSRange(location: prefixUTF16, length: 4), query: "src")
        )
        let applied = fileTrigger?.applying(replacement: "@Sources/App.swift ", to: text)
        XCTAssertEqual(applied?.text, "检查😀 @Sources/App.swift ")
        XCTAssertEqual(applied?.cursorUTF16Location, prefixUTF16 + ("@Sources/App.swift " as NSString).length)

        // Validation fails if text has changed under the trigger
        XCTAssertTrue(fileTrigger?.isValid(in: text) == true)
        XCTAssertFalse(fileTrigger?.isValid(in: "检查😀 plain") == true)

        // Email address does not trigger @ mention
        XCTAssertNil(AgentComposerTrigger.detect(in: "dev@example.com", cursorUTF16Location: 15))
    }

    @MainActor
    func testMobileComposerSettingsPersistenceAndDefaults() {
        let suiteName = "SanttyiOSTests.ComposerSettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store1 = MobileComposerSettingsStore(defaults: defaults)
        XCTAssertEqual(store1.slashPaletteTrigger, .atStart)
        XCTAssertTrue(store1.showsPaletteButton)

        store1.slashPaletteTrigger = .anywhere
        store1.showsPaletteButton = false

        let store2 = MobileComposerSettingsStore(defaults: defaults)
        XCTAssertEqual(store2.slashPaletteTrigger, .anywhere)
        XCTAssertFalse(store2.showsPaletteButton)
    }

    @MainActor
    func testMobileComposerPalettePagesFilteringAndActions() async {
        var openedModel = false
        var openedUsage = false
        var startedNew = false
        var stoppedTurn = false
        var selectedPermission: NativeAgentPermissionMode?
        var selectedThreadID: UUID?
        var toggledPinID: UUID?
        var deletedThreadID: UUID?

        let commands: [AgentSlashCommand] = [
            AgentSlashCommand(name: "usage", description: "Provider usage", inputHint: nil, kind: .command),
            AgentSlashCommand(name: "compact", description: "Compact conversation", inputHint: nil, kind: .command),
            AgentSlashCommand(name: "skill:diagnose", description: "Run diagnosis loop", inputHint: nil, kind: .skill, insertionText: "$diagnose "),
        ]

        let activeThreadID = UUID()
        let otherThreadID = UUID()
        let threads: [AgentThreadSummary] = [
            AgentThreadSummary(
                id: activeThreadID,
                title: "Active Feature",
                workingDirectory: "/Users/dev/Santty",
                activeProviderID: .codex,
                turnCount: 3,
                lastPreview: "Planning palette",
                createdAt: Date().addingTimeInterval(-600),
                updatedAt: Date().addingTimeInterval(-60),
                isPinned: true
            ),
            AgentThreadSummary(
                id: otherThreadID,
                title: "Background Fix",
                workingDirectory: "/Users/dev/Other",
                activeProviderID: .claudeCode,
                turnCount: 1,
                lastPreview: "Waiting for approval",
                createdAt: Date().addingTimeInterval(-1200),
                updatedAt: Date().addingTimeInterval(-300),
                isPinned: false
            ),
        ]
        let liveSessions: [AgentRuntimeSessionSummary] = [
            AgentRuntimeSessionSummary(
                threadID: otherThreadID,
                providerID: .claudeCode,
                providerDisplayName: "Claude Code",
                title: "Background Fix",
                workingDirectory: "/Users/dev/Other",
                connectionState: .ready(sessionID: "s1"),
                isBusy: true,
                hasPendingApproval: true,
                hasPendingQuestion: false,
                statusMessage: nil,
                lastAssistantSummary: nil,
                lastNotableEvent: nil,
                subscriberCount: 1,
                epoch: 1,
                latestSeq: 1,
                updatedAt: Date()
            )
        ]

        let commandsPage = MobileComposerPaletteBuilder.makeCommandsPage(
            providerName: "Codex",
            isBusy: true,
            permissionMode: .ask,
            availablePermissionModes: [.ask, .autoEdit, .auto],
            hasSubscriptionUsage: true,
            availableCommands: commands,
            makeSessionsPage: {
                MobileComposerPaletteBuilder.makeSessionsPage(
                    workingDirectory: "/Users/dev/Santty",
                    activeThreadID: activeThreadID,
                    runtimeSessions: { liveSessions },
                    fetchThreads: { includeAll, query in
                        threads.filter { t in
                            (includeAll || t.workingDirectory == "/Users/dev/Santty")
                                && (query.isEmpty || t.title.localizedCaseInsensitiveContains(query))
                        }
                    },
                    onSelectThread: { selectedThreadID = $0.id },
                    onTogglePin: { toggledPinID = $0 },
                    onDeleteThread: { deletedThreadID = $0 }
                )
            },
            onOpenModelPicker: { openedModel = true },
            onSelectPermissionMode: { selectedPermission = $0 },
            onOpenUsage: { openedUsage = true },
            onNewSession: { startedNew = true },
            onStopTurn: { stoppedTurn = true }
        )

        let allCommandItems = await commandsPage.loadItems("", 0)
        // Built-in usage deduplicates provider's non-skill "usage" command
        XCTAssertEqual(allCommandItems.filter { $0.title == "usage" }.count, 1)
        XCTAssertTrue(allCommandItems.contains { $0.id == "composer.stop" && $0.isDestructive })
        XCTAssertTrue(allCommandItems.contains { $0.id == "composer.slash.compact" })
        XCTAssertTrue(allCommandItems.contains { $0.id == "composer.skill.diagnose" && $0.badge == .skill })

        // Verify built-in actions fire
        for item in allCommandItems {
            switch item.id {
            case "composer.model", "composer.usage", "composer.new", "composer.stop":
                if case let .action(run) = item.kind { run() }
            default:
                break
            }
        }
        XCTAssertTrue(openedModel)
        XCTAssertTrue(openedUsage)
        XCTAssertTrue(startedNew)
        XCTAssertTrue(stoppedTurn)

        // Verify Permission Mode subpage
        let modeItem = try? XCTUnwrap(allCommandItems.first { $0.id == "composer.mode" })
        if case let .subpage(makeModePage) = modeItem?.kind {
            let modePage = makeModePage()
            let modeItems = await modePage.loadItems("", 0)
            XCTAssertEqual(modeItems.count, 3)
            XCTAssertTrue(modeItems.first { $0.id == "composer.permission.ask" }?.isSelected == true)
            if case let .action(selectAuto) = modeItems.first(where: { $0.id == "composer.permission.auto" })?.kind {
                selectAuto()
            }
        }
        XCTAssertEqual(selectedPermission, .auto)

        // Verify Sessions subpage (scope 0 = current folder, scope 1 = all folders + live status + context actions)
        let sessionsItem = allCommandItems.first { $0.id == "composer.sessions" }
        if case let .subpage(makeSessionsPage) = sessionsItem?.kind {
            let sessionsPage = makeSessionsPage()
            XCTAssertEqual(sessionsPage.scopeLabels, ["Santty", "All Folders"])
            let localItems = await sessionsPage.loadItems("", 0)
            XCTAssertEqual(localItems.count, 1)
            XCTAssertTrue(localItems[0].title.hasPrefix("★ "))
            XCTAssertTrue(localItems[0].isSelected)

            let allItems = await sessionsPage.loadItems("", 1)
            XCTAssertEqual(allItems.count, 2)
            let bgItem = allItems.first { $0.id.contains(otherThreadID.uuidString) }
            XCTAssertTrue(bgItem?.subtitle?.contains("Waiting for user") == true)
            if case let .action(pick) = bgItem?.kind { pick() }
            XCTAssertEqual(selectedThreadID, otherThreadID)

            // Context actions: pin + delete
            if let pinAction = bgItem?.contextActions.first(where: { $0.title == "Pin" }) {
                let shouldReload = await pinAction.perform()
                XCTAssertTrue(shouldReload)
            }
            if let delAction = bgItem?.contextActions.first(where: { $0.title == "Delete" }) {
                let shouldReload = await delAction.perform()
                XCTAssertTrue(shouldReload)
            }
            XCTAssertEqual(toggledPinID, otherThreadID)
            XCTAssertEqual(deletedThreadID, otherThreadID)
        } else {
            XCTFail("Expected sessions subpage")
        }

        // Verify Skills page excludes non-skill commands
        let skillsPage = MobileComposerPaletteBuilder.makeSkillsPage(
            providerName: "Codex",
            availableCommands: commands
        )
        let skillItems = await skillsPage.loadItems("", 0)
        XCTAssertEqual(skillItems.map(\.title), ["diagnose"])
        if case let .insertText(insertion) = skillItems.first?.kind {
            XCTAssertEqual(insertion, "$diagnose ")
        } else {
            XCTFail("Expected skill insertion text")
        }

        // Verify Files page formatting (quotes paths with whitespace)
        let filesPage = MobileComposerPaletteBuilder.makeFilesPage(
            workingDirectory: "/Users/dev/Santty",
            fetchFiles: { _, _ in
                ["SanttyiOS/Sources/App.swift", "docs/my spec.md", "Sources/"]
            }
        )
        let fileItems = await filesPage.loadItems("", 0)
        XCTAssertEqual(fileItems.count, 3)
        if case let .insertText(first) = fileItems[0].kind {
            XCTAssertEqual(first, "@SanttyiOS/Sources/App.swift ")
        } else {
            XCTFail("Expected file mention insertion")
        }
        if case let .insertText(second) = fileItems[1].kind {
            XCTAssertEqual(second, "@\"docs/my spec.md\" ")
        } else {
            XCTFail("Expected quoted file mention insertion")
        }
        XCTAssertEqual(fileItems[2].badge, .folder)
    }

    @MainActor
    func testMobileComposerTextControllerRangeReplacementAndEmptySlashDelete() {
        let controller = MobileComposerTextController()
        let inputView = MobileComposerInputTextView()
        var syncedText = "check @sr now"
        inputView.text = syncedText
        inputView.onProgrammaticTextApplied = { syncedText = $0 }
        controller.textView = inputView

        // Mid-string trigger replacement updates text & moves cursor after insertion
        let ok = controller.insertPaletteResult("@Sources/App.swift ", replacing: NSRange(location: 6, length: 3))
        XCTAssertTrue(ok)
        XCTAssertEqual(syncedText, "check @Sources/App.swift  now")
        XCTAssertEqual(inputView.selectedRange, NSRange(location: 6 + 19, length: 0))

        // Empty-backspace slash deletion removes intact leading `/`
        inputView.applyProgrammaticText("/", cursorUTF16Location: 1)
        let slashTrigger = AgentComposerTrigger.slashCommand(tokenRange: NSRange(location: 0, length: 1), query: "")
        XCTAssertTrue(controller.deleteSlashTriggerIfIntact(slashTrigger))
        XCTAssertEqual(syncedText, "")
        XCTAssertEqual(inputView.selectedRange, NSRange(location: 0, length: 0))
    }

    @MainActor
    func testMobileAgentPaneTimelineHidesJumpToBottomButtonWhenScrolledToBottom() async throws {
        guard #available(iOS 18.0, *) else { return }

        let host = SavedMobileHost(name: "MacBook Pro", daemonID: "d1", deviceID: "dev1", host: "127.0.0.1")
        let hostCtrl = HostConnectionController(host: host)
        hostCtrl.applyPreviewStateForTesting(state: .connected)
        let store = SanttyMobileAppStore.makeForTesting(hosts: [(host, hostCtrl)])

        let threadID = UUID()
        let agentCtrl = MobileAgentPaneController(
            hostController: hostCtrl,
            threadID: threadID,
            providerID: .codex,
            workingDirectory: "~/dev/Santty"
        )
        var core = AgentThreadCoreState(
            threadID: threadID,
            providerID: .codex,
            workingDirectory: "~/dev/Santty"
        )
        core.connectionState = .ready(sessionID: "sess-scroll")
        var turns: [AgentTurn] = []
        for idx in 0..<18 {
            let started = Date(timeIntervalSince1970: TimeInterval(1000 + idx * 10))
            let finished = started.addingTimeInterval(5)
            turns.append(
                AgentTurn(
                    id: "turn-\(idx)",
                    providerID: .codex,
                    modelID: "gpt-5.4",
                    userText: "Question \(idx): verify timeline scroll geometry and bottom reattachment behavior.",
                    status: .completed(.endTurn),
                    items: [
                        .assistantText(
                            id: "msg-\(idx)",
                            text: "Detailed response \(idx) explaining how SwiftUI ScrollGeometry reports visibleRect versus inset-adjusted containerSize on iOS so the jump-to-bottom button disappears as soon as the user scrolls to the end.",
                            isStreaming: false
                        ),
                    ],
                    startedAt: started,
                    finishedAt: finished
                )
            )
        }
        core.turns = turns
        agentCtrl.applyPreviewStateForTesting(core)

        let autoScroll = TimelineAutoScrollController()
        let rootView = TabView {
            NavigationStack {
                MobileAgentPaneView(
                    controller: agentCtrl,
                    displayTitle: "Codex",
                    breadcrumb: "Santty · Dev",
                    autoScroll: autoScroll
                )
            }
            .tabItem { Label("Workspaces", systemImage: "square.grid.2x2") }
        }
        .environment(store)
        .preferredColorScheme(.dark)

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let originalRoot = scene?.windows.first?.rootViewController
        defer { scene?.windows.first?.rootViewController = originalRoot }

        let window = scene?.windows.first ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let hosting = UIHostingController(rootView: rootView)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))

        func findTimelineScrollView(in view: UIView) -> UIScrollView? {
            var candidates: [UIScrollView] = []
            func collect(_ v: UIView) {
                if let sv = v as? UIScrollView, !(sv is UITextView) {
                    candidates.append(sv)
                }
                for sub in v.subviews { collect(sub) }
            }
            collect(view)
            return candidates.max(by: { $0.contentSize.height < $1.contentSize.height })
        }

        let scrollView = try XCTUnwrap(findTimelineScrollView(in: window))
        XCTAssertGreaterThan(scrollView.contentSize.height, scrollView.bounds.height)

        func maxOffsetY(for sv: UIScrollView) -> CGFloat {
            max(-sv.adjustedContentInset.top, sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height)
        }

        // Scroll to the bottom first, then scroll up away from bottom -> jump button must appear.
        scrollView.setContentOffset(CGPoint(x: 0, y: maxOffsetY(for: scrollView)), animated: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        let midY = max(-scrollView.adjustedContentInset.top, maxOffsetY(for: scrollView) * 0.4)
        scrollView.setContentOffset(CGPoint(x: 0, y: midY), animated: false)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(
            autoScroll.showJumpToBottomButton,
            "Jump-to-bottom button should appear after scrolling upward away from the bottom"
        )

        // Manually scroll all the way back to the bottom (without tapping the button).
        // Repeat once in case LazyVStack refines contentSize after materializing tail rows.
        for _ in 0..<2 {
            let bottomY = maxOffsetY(for: scrollView)
            scrollView.setContentOffset(CGPoint(x: 0, y: bottomY), animated: false)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
        }

        XCTAssertFalse(
            autoScroll.showJumpToBottomButton,
            "Jump-to-bottom button must disappear once the timeline is scrolled to the bottom"
        )
        XCTAssertTrue(
            autoScroll.shouldAutoScrollOnContentUpdate,
            "Auto-scroll should re-pin once the user scrolls back to the bottom"
        )
    }

    @MainActor
    func testMobileTurnDiffModelParsingViewingAndHorizontalScrollSync() {
        let swiftPatch = """
        diff --git a/Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift b/Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift
        index 0aba8c0..5fc4d91 100644
        --- a/Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift
        +++ b/Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift
        @@ -1,6 +1,11 @@
         import AppKit
         
        -// MARK: - Review Panel Window
        +// MARK: - Sidebar Folder Tree Model (Lazy)
        +
        +enum AgentReviewSidebarRow: Equatable {
        +    case folder(path: String, displayName: String)
        +    case file(fileIndex: Int, file: AgentTurnFileChange)
        +}
         
         private func updateRawButtonAppearance() {
        """
        let cargoPatch = """
        diff --git a/Cargo.toml b/Cargo.toml
        index cd8dcc8..bb5cfad 100644
        --- a/Cargo.toml
        +++ b/Cargo.toml
        @@ -44,6 +44,8 @@ members = [
           "crates/waveform",
        +  "crates/pixcall_service",
        +  "crates/pixcall_tray",
         ]
        """
        let summary = AgentTurnChangesSummary(files: [
            AgentTurnFileChange(
                path: "Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift",
                kind: .modified,
                addedLines: 6,
                removedLines: 1,
                unifiedPatch: swiftPatch
            ),
            AgentTurnFileChange(
                path: "Cargo.toml",
                kind: .modified,
                addedLines: 2,
                removedLines: 0,
                unifiedPatch: cargoPatch
            ),
            AgentTurnFileChange(
                path: "Assets/icon.png",
                kind: .added,
                addedLines: 0,
                removedLines: 0,
                isBinary: true
            ),
        ])

        let model = MobileTurnDiffViewModel(summary: summary)
        XCTAssertEqual(model.preparedFiles.count, 3)
        XCTAssertEqual(model.formattedStatsSubtitle, "+8 · −1")

        // First file strips git header boilerplate and keeps the leading @@ hunk header.
        let first = model.preparedFiles[0]
        XCTAssertEqual(first.language, "swift")
        XCTAssertTrue(first.hasRenderableDiff)
        XCTAssertEqual(first.lines.first?.kind, .hunkSeparator)
        XCTAssertEqual(first.lines.first?.text, "@@ -1,6 +1,11 @@")
        XCTAssertFalse(first.lines.contains { $0.text.hasPrefix("diff --git") || $0.text.hasPrefix("index ") })
        XCTAssertGreaterThan(first.gutterWidth, 30)
        XCTAssertGreaterThan(first.maxCodeWidth, 100)

        // Binary file has no textual diff lines.
        XCTAssertFalse(model.preparedFiles[2].hasRenderableDiff)

        // Marking a file viewed automatically collapses it; unmarking expands it.
        model.toggleViewed(first.id)
        XCTAssertTrue(model.isViewed(first.id))
        XCTAssertTrue(model.isCollapsed(first.id))
        model.toggleViewed(first.id)
        XCTAssertFalse(model.isViewed(first.id))
        XCTAssertFalse(model.isCollapsed(first.id))

        // Collapse all / expand all.
        model.toggleCollapseAll()
        XCTAssertTrue(model.allCollapsed)
        model.toggleCollapseAll()
        XCTAssertFalse(model.allCollapsed)

        // Horizontal scroll sync keeps multiple chunks in lockstep.
        let group = model.scrollGroup(for: first.id)
        let sv1 = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        sv1.contentSize = CGSize(width: 900, height: 200)
        let sv2 = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        sv2.contentSize = CGSize(width: 900, height: 200)
        group.register(sv1)
        group.register(sv2)
        sv1.contentOffset.x = 140
        group.didScroll(sv1)
        XCTAssertEqual(sv2.contentOffset.x, 140, accuracy: 0.5)
    }

    @MainActor
    func testRenderMobileTurnDiffViewPushedInNavigationStack() async throws {
        let patch1 = """
        diff --git a/Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift b/Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift
        index 0aba8c0..5fc4d91 100644
        --- a/Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift
        +++ b/Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift
        @@ -919,9 +919,13 @@ private final class AgentDiffContentView {
                 if !isShowingRaw {
        +            gutterView.updateScrollOffsetY(scrollView.contentOffset.y)
        +            gutterView.setNeedsDisplay()
                 }
             }
        +
             private func updateRawButtonAppearance() {
                 effectiveAppearance.performAsCurrentDrawingAppearance {
                     if isShowingRaw {
        """
        let patch2 = """
        diff --git a/Santty/Sources/NativeAgents/UI/AgentTurnDiffReviewController.swift b/Santty/Sources/NativeAgents/UI/AgentTurnDiffReviewController.swift
        index 1122334..5566778 100644
        --- a/Santty/Sources/NativeAgents/UI/AgentTurnDiffReviewController.swift
        +++ b/Santty/Sources/NativeAgents/UI/AgentTurnDiffReviewController.swift
        @@ -1,6 +1,22 @@
         import AppKit
         
        -// MARK: - Review Panel Window
        +// MARK: - Sidebar Folder Tree Model (Lazy)
        +
        +enum AgentReviewSidebarRow: Equatable {
        +    case folder(path: String, displayName: String)
        +    case file(fileIndex: Int, file: AgentTurnFileChange)
        +}
        +
        +enum AgentReviewFileTree {
        +    private final class DirNode {
        +        var name: String
        +        var displayName: String
        +        var fullPath: String
        +        var dirs: [String: DirNode] = [:]
        +        var files: [(fileIndex: Int, file: AgentTurnFileChange)] = []
        +    }
        +}
        """
        let summary = AgentTurnChangesSummary(
            files: [
                AgentTurnFileChange(
                    path: "Santty/Sources/NativeAgents/UI/AgentDiffViewerView.swift",
                    kind: .modified,
                    addedLines: 29,
                    removedLines: 0,
                    unifiedPatch: patch1
                ),
                AgentTurnFileChange(
                    path: "Santty/Sources/NativeAgents/UI/AgentTurnDiffReviewController.swift",
                    kind: .modified,
                    addedLines: 1230,
                    removedLines: 185,
                    unifiedPatch: patch2
                ),
            ],
            totalAddedLines: 1620,
            totalRemovedLines: 204
        )

        struct PushHostView: View {
            let summary: AgentTurnChangesSummary
            @State private var path: [Int] = [1]

            var body: some View {
                NavigationStack(path: $path) {
                    Text("Agent Timeline")
                        .navigationTitle("Codex")
                        .navigationDestination(for: Int.self) { _ in
                            MobileTurnDiffView(summary: summary)
                        }
                }
            }
        }

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let originalRoot = scene?.windows.first?.rootViewController
        defer { scene?.windows.first?.rootViewController = originalRoot }

        let window = scene?.windows.first ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let hosting = UIHostingController(rootView: PushHostView(summary: summary).preferredColorScheme(.dark))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        window.layoutIfNeeded()

        let format = UIGraphicsImageRendererFormat()
        format.scale = window.screen.scale
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let png = try XCTUnwrap(image.pngData())
        XCTAssertGreaterThan(png.count, 1024)

        if let outPath = ProcessInfo.processInfo.environment["SANTTY_SAVE_DIFF_SHOT"], !outPath.isEmpty {
            try png.write(to: URL(fileURLWithPath: outPath))
        }
    }
}
