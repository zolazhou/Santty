import AppKit
import XCTest
@testable import Santty

@MainActor
final class NativeAgentFontSettingsTests: XCTestCase {
    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "NativeAgentFontSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testSettingsSearchDistinguishesTerminalAndAgentFonts() {
        let sections = SettingsDestination.results(for: " ")
        XCTAssertEqual(sections.map(\.title), [
            "General", "Appearance", "Terminal", "Input Sources", "Shortcuts", "Agents", "Machines", "Herdr", "Mobile",
        ])
        let fonts = SettingsDestination.results(for: " FoNt ")
        XCTAssertEqual(fonts.map(\.row), ["Font", "Font size", "Body font", "Code font", "Font size"])
        XCTAssertEqual(fonts.map(\.section), [.terminal, .terminal, .agents, .agents, .agents])
        XCTAssertEqual(Set(fonts).count, 5)
        XCTAssertEqual(SettingsDestination.results(for: "skill").first?.detail, .skill)
        XCTAssertEqual(SettingsDestination.results(for: "CLI permissions").map(\.row), [
            "Read terminal panes", "Manage panes and layout", "Send terminal input",
        ])
        XCTAssertEqual(SettingsDestination.results(for: "rename workspace").first?.section, .keybindings)
        XCTAssertEqual(KeybindingAction.renameWorkspace.groupTitle, "Workspaces")
    }

    func testFontSettingsDefaultsPersistenceNormalizationClampingAndReset() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertNil(NativeAgentFontSettings.readBodyFontFamily(from: defaults))
        XCTAssertNil(NativeAgentFontSettings.readCodeFontFamily(from: defaults))
        XCTAssertEqual(NativeAgentFontSettings.readBaseFontSize(from: defaults), 13)

        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: NativeAgentFontSettings.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        NativeAgentFontSettings.setBodyFontFamily("  Helvetica Neue  ", defaults: defaults)
        NativeAgentFontSettings.setCodeFontFamily("Menlo", defaults: defaults)
        NativeAgentFontSettings.setBaseFontSize(16, defaults: defaults)

        XCTAssertEqual(NativeAgentFontSettings.readBodyFontFamily(from: defaults), "Helvetica Neue")
        XCTAssertEqual(NativeAgentFontSettings.readCodeFontFamily(from: defaults), "Menlo")
        XCTAssertEqual(NativeAgentFontSettings.readBaseFontSize(from: defaults), 16)
        XCTAssertEqual(notifications, 3)

        // Internal Apple system font names normalize back to nil (System Default).
        NativeAgentFontSettings.setBodyFontFamily(".AppleSystemUIFont", defaults: defaults)
        NativeAgentFontSettings.setCodeFontFamily(".AppleSystemUIFontMonospaced", defaults: defaults)
        XCTAssertNil(NativeAgentFontSettings.readBodyFontFamily(from: defaults))
        XCTAssertNil(NativeAgentFontSettings.readCodeFontFamily(from: defaults))

        // Out-of-range sizes clamp to 8...32.
        NativeAgentFontSettings.setBaseFontSize(99, defaults: defaults)
        XCTAssertEqual(NativeAgentFontSettings.readBaseFontSize(from: defaults), 32)
        NativeAgentFontSettings.setBaseFontSize(2, defaults: defaults)
        XCTAssertEqual(NativeAgentFontSettings.readBaseFontSize(from: defaults), 8)

        NativeAgentFontSettings.resetBaseFontSize(defaults: defaults)
        XCTAssertEqual(NativeAgentFontSettings.readBaseFontSize(from: defaults), 13)
    }

    func testFontResolverResolvesCustomFamiliesAndFallsBackSafely() {
        let body = NativeAgentFontResolver.bodyFont(family: "Helvetica Neue", size: 15, weight: .regular)
        XCTAssertEqual(body.familyName, "Helvetica Neue")
        XCTAssertEqual(body.pointSize, 15)

        let code = NativeAgentFontResolver.codeFont(family: "Menlo", size: 12, weight: .regular)
        XCTAssertEqual(code.familyName, "Menlo")
        XCTAssertEqual(code.pointSize, 12)

        let fallbackBody = NativeAgentFontResolver.bodyFont(family: "NonExistentFontXYZ123", size: 14, weight: .regular)
        XCTAssertEqual(fallbackBody, NSFont.systemFont(ofSize: 14, weight: .regular))

        let fallbackCode = NativeAgentFontResolver.codeFont(family: "NonExistentFontXYZ123", size: 12, weight: .regular)
        XCTAssertEqual(fallbackCode, NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
    }

    func testMarkdownAndCodeHighlightHonorCustomFontFamiliesAndSeparateCacheEntries() {
        let renderer = MarkdownAttributedRenderer.shared
        renderer.invalidateCache()

        let md = "Hello `code` world"
        let defaultRendered = renderer.renderProse(md, baseFontSize: 13, cacheable: true)
        let customRendered = renderer.renderProse(
            md,
            baseFontSize: 13,
            bodyFontFamily: "Helvetica Neue",
            codeFontFamily: "Menlo",
            cacheable: true
        )
        XCTAssertFalse(defaultRendered === customRendered)

        let bodyFont = customRendered.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(bodyFont?.familyName, "Helvetica Neue")

        let codeRange = (customRendered.string as NSString).range(of: "code")
        XCTAssertNotEqual(codeRange.location, NSNotFound)
        let inlineCodeFont = customRendered.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(inlineCodeFont?.familyName, "Menlo")

        let highlighted = LightweightCodeHighlighter.highlight("let x = 1", language: "swift", fontSize: 13, fontFamily: "Menlo")
        let codeBlockFont = highlighted.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(codeBlockFont?.familyName, "Menlo")
    }

    func testAgentSessionPaneAppliesGlobalFontSettingsLiveAndPreservesZoom() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: "/tmp",
            fontSettingsDefaults: defaults,
            adapterFactory: { _ in nil }
        )
        let hostView = controller.hostView as! AgentSessionHostView
        hostView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        let window = NSWindow(contentRect: hostView.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = hostView
        defer { window.contentView = nil }
        XCTAssertTrue(window.makeFirstResponder(controller.focusTargetView))

        var persistChangeCount = 0
        controller.onStatePersistChange = { _ in persistChangeCount += 1 }

        // Global font settings update applies immediately without marking workspace zoom dirty.
        NativeAgentFontSettings.setBodyFontFamily("Helvetica Neue", defaults: defaults)
        NativeAgentFontSettings.setCodeFontFamily("Menlo", defaults: defaults)
        NativeAgentFontSettings.setBaseFontSize(16, defaults: defaults)

        XCTAssertEqual(persistChangeCount, 0)
        XCTAssertEqual(controller.fontSize, 16)
        XCTAssertEqual(hostView.typography.bodyFontFamily, "Helvetica Neue")
        XCTAssertEqual(hostView.typography.codeFontFamily, "Menlo")
        XCTAssertEqual(hostView.composerView.textView.font?.familyName, "Helvetica Neue")
        XCTAssertEqual(
            hostView.composerView.textView.font?.pointSize,
            hostView.typography.composerInputFontSize
        )

        // Per-pane zoom scales from configured base and Cmd+0 resets back to 16pt (preserving families).
        XCTAssertTrue(controller.zoom(by: 1))
        XCTAssertEqual(controller.fontSize, 17)
        XCTAssertEqual(persistChangeCount, 1)
        XCTAssertNotNil(controller.persistedZoomScale)

        XCTAssertTrue(controller.zoom(by: nil))
        XCTAssertEqual(controller.fontSize, 16)
        XCTAssertNil(controller.persistedZoomScale)
        XCTAssertEqual(hostView.typography.bodyFontFamily, "Helvetica Neue")
        XCTAssertEqual(hostView.typography.codeFontFamily, "Menlo")
    }
}
