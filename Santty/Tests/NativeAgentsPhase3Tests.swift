import AppKit
import Foundation
import XCTest
@testable import Santty

final class NativeAgentsPhase3Tests: XCTestCase {

    @MainActor
    func testLaunchSpecSupportsAllThreePrimaryAgentsAndNotifierRoundTrip() throws {
        XCTAssertNotNil(NativeAgentSettingsStore.shared.launchSpec(for: .antigravity))
        XCTAssertNotNil(NativeAgentSettingsStore.shared.launchSpec(for: .codex))
        XCTAssertNotNil(NativeAgentSettingsStore.shared.launchSpec(for: .pi))

        let paneID = UUID()
        let message = AgentMessage(
            id: UUID().uuidString,
            agent: .codex,
            title: "Codex needs attention",
            body: "Approval required: Run swift test",
            context: AgentTerminalContext(paneName: "Codex · Santty", location: "Default › Tab 1"),
            timestamp: Date(),
            isUnread: true,
            target: .nativePane(paneID),
            recordID: AgentSessionStore.nativeKey(paneID),
            revision: 1,
            state: .waitingForUser
        )
        let request = try XCTUnwrap(AgentNotifier.shared.request(for: message))
        XCTAssertEqual(request.identifier, "native.agent." + message.id)
        XCTAssertEqual(AgentNotifier.nativeAgentPaneID(from: request.content.userInfo), paneID)
        XCTAssertEqual(AgentNotifier.sessionTarget(from: request.content.userInfo), .nativePane(paneID))
        XCTAssertNil(AgentNotifier.target(from: request.content.userInfo), "Native pane notifications must not collide with Herdr bindings")
    }

    @MainActor
    func testSingleSubscriptionWindowFitsWithoutScrolling() throws {
        let usage = try XCTUnwrap(AgentSubscriptionUsage.codex(.object([
            "rateLimits": .object(["planType": .string("pro"), "primary": .object([
                "usedPercent": .int(5), "windowDurationMins": .int(10080), "resetsAt": .int(1893456000)
            ])])
        ])))
        let view = AgentSubscriptionUsageView(frame: .zero)
        view.update(usage, typography: .init(baseFontSize: 20))
        let panel = AgentFloatingPanel(contentView: AgentFloatingPanelContainerView(contentView: view),
                                       initialSize: view.preferredSize)
        panel.setContentSize(view.preferredSize)
        panel.layoutIfNeeded()
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let rows = try XCTUnwrap(scroll.documentView)
        XCTAssertFalse(scroll.automaticallyAdjustsContentInsets)
        XCTAssertEqual(scroll.documentVisibleRect, rows.bounds)
        let labels = rows.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("Remaining quota · Pro"))
        XCTAssertTrue(labels.contains("95%"))
        let bars = rows.subviews.compactMap { $0 as? NSBox }
        let track = try XCTUnwrap(bars.first)
        let fill = try XCTUnwrap(bars.last)
        XCTAssertEqual(fill.frame.width, track.frame.width * 0.95, accuracy: 0.5)
        XCTAssertEqual(fill.fillColor, AgentContextUsageFormatter.ringColor(for: 0.05))
    }

    func testCodexQuotaMergesSparseUpdatesAndKeepsModelBucketsSeparate() throws {
        let initial = try XCTUnwrap(AgentSubscriptionUsage.codex(.object([
            "rateLimits": .object(["primary": .object(["usedPercent": .int(88)])]),
            "rateLimitsByLimitId": .object([
                "codex": .object([
                    "planType": .string("pro"),
                    "primary": .object(["usedPercent": .int(20), "windowDurationMins": .int(300)]),
                    "secondary": .object(["usedPercent": .int(80), "windowDurationMins": .int(10080)]),
                ]),
                "special": .object([
                    "normalModelSlug": .string("fast-model"),
                    "primary": .object(["usedPercent": .int(12), "windowDurationMins": .int(10080)]),
                ]),
            ]),
        ])))
        let update = try XCTUnwrap(AgentSubscriptionUsage.codex(.object([
            "rateLimits": .object([
                "limitId": .string("codex"), "planType": .null,
                "primary": .object(["usedPercent": .int(35)]), "secondary": .null,
            ]),
        ]), updating: initial))
        XCTAssertEqual(update.windows.count, 3)
        XCTAssertEqual(update.plan, "pro")
        XCTAssertEqual(update.primary(for: "gpt-5")?.usedPercent, 35)
        XCTAssertEqual(update.primary(for: "gpt-5")?.label, "5 hours")
        XCTAssertEqual(update.primary(for: "fast-model")?.label, "Weekly")
        XCTAssertTrue(update.windows.contains { $0.usedPercent == 80 })
        let event = AgentSessionEvent.subscriptionUsageUpdated(update)
        XCTAssertEqual(try JSONDecoder().decode(AgentSessionEvent.self, from: JSONEncoder().encode(event)), event)
    }

    @MainActor
    func testSubscriptionPillTracksAntigravityModelAndAvailableSpace() throws {
        let json = """
        {"command":{"data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.99,"reset_time":"1970-01-01T00:00:00Z"},
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.32,"reset_time":"2099-05-10T12:00:00Z"}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-5h","window":"5h","remaining_fraction":0.125},
            {"id":"3p-weekly","window":"weekly","remaining_fraction":-0.1}]}
        ]}}}
        """
        let usage = try XCTUnwrap(AgentSubscriptionUsage.antigravity(JSONDecoder().decode(AgentJSONValue.self, from: Data(json.utf8))))
        XCTAssertEqual(usage.windows.count, 3)
        XCTAssertNil(usage.windows.first?.resetsAt)
        XCTAssertEqual(usage.primary(for: "gemini-pro", providerID: .antigravity)?.usedPercent, 68)
        XCTAssertEqual(usage.primary(for: "gpt-5", providerID: .antigravity)?.usedPercent, 87.5)
        XCTAssertNil(usage.primary(for: "unknown", providerID: .antigravity))
        let state = AgentThreadState(providerID: .antigravity, workingDirectory: "/tmp")
        state.apply(.modelChanged(modelID: "gemini-pro", reasoningEffort: nil))
        state.apply(.contextUsageUpdated(.init(usedTokens: 100, contextWindow: 200)))
        state.apply(.subscriptionUsageUpdated(usage))
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 720, height: 120))
        let anchor = composer.subscriptionUsageAnchorView
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()
        XCTAssertFalse(anchor.isHidden)
        XCTAssertTrue(anchor.toolTip?.contains("Weekly · 32% remaining") == true)
        XCTAssertEqual(anchor.accessibilityLabel(), anchor.toolTip)
        XCTAssertGreaterThanOrEqual(anchor.frame.minX, composer.contextUsageFrame.maxX)
        let full = anchor.frame.width
        XCTAssertGreaterThan(full, anchor.frame.height)
        let panel = AgentSubscriptionUsageView(frame: .zero)
        panel.update(usage, typography: .default)
        XCTAssertGreaterThan(panel.preferredSize.height, 150)
        state.apply(.modelChanged(modelID: "claude-opus", reasoningEffort: nil))
        composer.update(state: state)
        XCTAssertTrue(anchor.toolTip?.contains("5 hours · 13% remaining") == true)
        var sawCompact = false
        for width in stride(from: 420, through: 140, by: -10) {
            composer.setFrameSize(NSSize(width: width, height: 120))
            composer.layoutSubtreeIfNeeded()
            if !anchor.isHidden && anchor.frame.width < full {
                sawCompact = true
                XCTAssertGreaterThanOrEqual(anchor.frame.minX, composer.contextUsageFrame.maxX)
            }
        }
        XCTAssertTrue(sawCompact)
        XCTAssertTrue(anchor.isHidden)
        state.prepareProviderSwitch(to: .pi)
        XCTAssertNil(state.subscriptionUsage)
    }

    // MARK: - Context Usage Reporting (ACP, Codex, Pi, State & Composer UI)

    @MainActor
    func testComposerDisplaysContextUsageRightOfModelSelector() {
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(0), "0")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(950), "950")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(1_250), "1.2k")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(53_000), "53k")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(200_000), "200k")
        XCTAssertEqual(AgentContextUsageFormatter.compactTokenCount(1_000_000), "1M")

        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp/repo")
        state.apply(.sessionReady(
            sessionID: "thr-1",
            serverName: "Codex App Server",
            serverVersion: "0.174.0",
            capabilities: NativeAgentCapabilities(
                supportsModelSelection: true,
                supportsPermissionModes: true,
                supportedPermissionModes: NativeAgentPermissionMode.allCases
            ),
            models: [NativeAgentModelInfo(id: "gpt-5", displayName: "GPT-5")],
            selectedModelID: "gpt-5",
            selectedReasoningEffort: "high"
        ))

        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 720, height: 120))
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isContextUsageVisible, "Indicator stays hidden until backend reports context usage")

        state.apply(.contextUsageUpdated(AgentContextUsage(usedTokens: 53_000, contextWindow: 200_000, costUSD: 0.12)))
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()

        XCTAssertTrue(composer.isContextUsageVisible)
        XCTAssertEqual(composer.contextUsageSubviewCount, 1, "Context indicator should only render the circle chart without numeric text")
        XCTAssertEqual(
            composer.contextUsageFrame.width,
            composer.contextUsageFrame.height,
            accuracy: 0.5,
            "Context indicator button should be a square circle-chart button"
        )
        XCTAssertEqual(
            composer.contextUsageRingFrame.midX,
            composer.contextUsageFrame.width / 2,
            accuracy: 0.5,
            "Circle chart must be horizontally centered inside the button"
        )
        XCTAssertEqual(
            composer.contextUsageRingFrame.midY,
            composer.contextUsageFrame.height / 2,
            accuracy: 0.5,
            "Circle chart must be vertically centered inside the button"
        )
        XCTAssertEqual(
            composer.contextUsageToolTip,
            "Context: 53k / 200k (27%)\n53,000 / 200,000 tokens\nSession cost: $0.12"
        )
        XCTAssertGreaterThanOrEqual(
            composer.contextUsageFrame.minX,
            composer.modelPillFrame.maxX,
            "Context indicator must appear to the right of the model selector"
        )
        XCTAssertLessThanOrEqual(
            composer.contextUsageFrame.maxX,
            composer.permissionPillFrame.minX,
            "Context indicator must not overlap the permission selector"
        )

        var openedContextPopover = false
        composer.onOpenContextUsage = {
            openedContextPopover = true
        }
        composer.triggerContextUsagePress()
        XCTAssertTrue(openedContextPopover, "Clicking context usage circle button should open the details popover")

        let popoverContent = AgentContextUsageFormatter.popoverContent(
            for: AgentContextUsage(usedTokens: 53_000, contextWindow: 200_000, costUSD: 0.12)
        )
        XCTAssertEqual(popoverContent.title, "Context Window")
        XCTAssertEqual(popoverContent.percentText, "27%")
        XCTAssertEqual(popoverContent.summaryText, "53k / 200k tokens")
        XCTAssertEqual(
            popoverContent.rows,
            [
                .init(label: "Used", value: "53,000 tokens"),
                .init(label: "Limit", value: "200,000 tokens"),
                .init(label: "Remaining", value: "147,000 tokens"),
                .init(label: "Session cost", value: "$0.12"),
            ]
        )

        let noWindowContent = AgentContextUsageFormatter.popoverContent(
            for: AgentContextUsage(usedTokens: 12_345, contextWindow: 0)
        )
        XCTAssertEqual(noWindowContent.title, "Context Usage")
        XCTAssertNil(noWindowContent.percentText)
        XCTAssertNil(noWindowContent.summaryText)
        XCTAssertEqual(noWindowContent.rows, [.init(label: "Used", value: "12,345 tokens")])

        let popoverController = AgentContextUsagePopoverController(
            usage: AgentContextUsage(usedTokens: 53_000, contextWindow: 200_000, costUSD: 0.12),
            previousFirstResponder: nil
        )
        XCTAssertEqual(popoverController.displayedContent, popoverContent)
        let updatedUsage = AgentContextUsage(usedTokens: 89_049, contextWindow: 1_048_576)
        popoverController.update(usage: updatedUsage)
        XCTAssertEqual(
            popoverController.displayedContent,
            AgentContextUsageFormatter.popoverContent(for: updatedUsage)
        )

        // Switching provider clears stale context usage
        state.prepareProviderSwitch(to: .pi)
        XCTAssertNil(state.contextUsage)
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()
        XCTAssertFalse(composer.isContextUsageVisible)
    }
}
