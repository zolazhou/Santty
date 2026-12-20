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
}
