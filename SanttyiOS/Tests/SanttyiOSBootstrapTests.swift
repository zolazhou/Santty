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
                    onOpenNewAgent: {},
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
            observeMode: true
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
                onOpenNewAgent: {},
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
            @Binding var hide: Bool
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

        var hideFlag = false
        let binding = Binding(get: { hideFlag }, set: { hideFlag = $0 })
        let hosting = UIHostingController(rootView: ProbeView(hide: binding))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        let tabController = try XCTUnwrap(findTabBarController(from: hosting), "SwiftUI TabView should host a UITabBarController")
        let isHorizontal = BottomTabBarVisibility.isHorizontalTabBar(in: tabController)

        // Request hiding horizontal tab bar (entering concrete pane).
        hideFlag = true
        hosting.rootView = ProbeView(hide: binding)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        if #available(iOS 18.0, *) {
            XCTAssertEqual(tabController.isTabBarHidden, isHorizontal)
        } else {
            XCTAssertEqual(tabController.tabBar.isHidden, isHorizontal)
        }

        // Request restoring tab bar (popping back out of pane).
        hideFlag = false
        hosting.rootView = ProbeView(hide: binding)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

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
            containerHeight: 800,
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
            containerHeight: 800,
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
            containerHeight: 800,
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
            containerHeight: 800,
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
            containerHeight: 800,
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
            containerHeight: 800,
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
}
