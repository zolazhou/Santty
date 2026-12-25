import AppKit
import XCTest
@testable import Santty

@MainActor
final class ComposerSuggestionsTests: XCTestCase {
    func testServerConsentAndAddressValidation() throws {
        var prefs = ComposerPreferences()
        prefs.provider = .local
        prefs.server.model = "test"
        XCTAssertFalse(prefs.enabled)
        XCTAssertFalse(prefs.context)
        XCTAssertEqual(try prefs.server.url(local: true).host, "localhost")
        prefs.server.enabled = true
        XCTAssertTrue(prefs.enabled)
        prefs.provider = .cloud
        XCTAssertFalse(prefs.enabled)
        XCTAssertFalse(prefs.context)
        XCTAssertThrowsError(try prefs.server.url(local: true))
        for url in ["http://example.com/v1", "https://user@host/v1", "https://host/v1?api_key=x"] {
            prefs.server.address = url
            XCTAssertThrowsError(try prefs.server.url(local: false))
        }
        let saved = try JSONEncoder().encode(prefs)
        XCTAssertEqual(try JSONDecoder().decode(ComposerPreferences.self, from: saved), prefs)
        XCTAssertEqual(SettingsDestination.results(for: "grammar").first?.detail, .composer)
        XCTAssertTrue(SettingsDestination.results(for: "accessory").contains { $0.detail == .composer })
        XCTAssertTrue(SettingsDestination.results(for: "palette").contains { $0.detail == .composer })
        XCTAssertTrue(SettingsDestination.results(for: "Open Composer Palette").contains { $0.section == .keybindings })

        let emptyDecoded = try JSONDecoder().decode(ComposerAccessoryPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(emptyDecoded, ComposerAccessoryPreferences(slashPaletteTrigger: .atStart, showsPaletteButton: false))
        let customAccessory = ComposerAccessoryPreferences(slashPaletteTrigger: .manual, showsPaletteButton: true)
        let encodedAccessory = try JSONEncoder().encode(customAccessory)
        XCTAssertEqual(try JSONDecoder().decode(ComposerAccessoryPreferences.self, from: encodedAccessory), customAccessory)
    }

    func testLimitedContextAndProtectedRanges() {
        let turns = (1...4).map { number in
            AgentTurn(id: String(number), userText: "user \(number)", status: .completed(.endTurn), items: [
                .thinking(id: "t", text: "private", isStreaming: false),
                .notice(id: "n", text: "notice"),
                .assistantText(id: "a", text: "reply \(number)", isStreaming: false)
            ])
        }
        let history = ComposerSuggestion.conversation(turns + [AgentTurn(id: "5", userText: "pending")])
        XCTAssertEqual(history, "User: user 2\nAgent: reply 2\nUser: user 3\nAgent: reply 3\nUser: user 4\nAgent: reply 4")
        let draft = "你好😀 ScrollView @file /command $skill https://host/path\nswift test\nliteral 有有"
        let masked = ComposerSuggestion.masked(draft, code: [(draft as NSString).range(of: "literal")])
        XCTAssertEqual(masked.utf16.count, draft.utf16.count)
        XCTAssertFalse(masked.contains(where: { $0.isASCII && $0.isLetter }))
        XCTAssertTrue(masked.hasSuffix("有有"))
        let answer = #"{"original":"有有","replacement":"有"}"#
        XCTAssertNil(ComposerSuggestion.correction(answer, in: "有有 和 有有"))
        XCTAssertNil(ComposerSuggestion.correction(answer, in: "其他"))
        XCTAssertEqual(ComposerSuggestion.correction(answer, in: masked)?.replacement, "有")
        XCTAssertNil(ComposerSuggestion.suffix("NONE", after: "Hi", short: true))
        XCTAssertEqual(ComposerSuggestion.suffix("the tests", after: "run", short: true), " the tests")
        XCTAssertEqual(ComposerSuggestion.suffix("performance", after: "Improve perf", short: true), "ormance")
        XCTAssertEqual(ComposerSuggestion.suffix("review this and test", after: "Review this", short: true), " and test")
    }

    private func setupEditor() -> (NSWindow, AgentComposerView) {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 520, height: 160))
        let window = NSWindow(contentRect: composer.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = composer
        XCTAssertTrue(window.makeFirstResponder(composer.textView))
        composer.layoutSubtreeIfNeeded()
        composer.textView.suggestions.preferences = {
            var prefs = ComposerPreferences()
            prefs.provider = .local
            prefs.server = .init(address: "http://localhost", model: "mock", enabled: true)
            prefs.delay = 0
            return prefs
        }
        return (window, composer)
    }

    private func key(_ code: UInt16, _ characters: String) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: 0, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private func waitForSuggestion(_ editor: AgentComposerTextView) async throws {
        for _ in 0..<150 where editor.suggestions.visibleText == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(editor.suggestions.visibleText)
    }

    func testTabPrefixUndoEscapeAndSend() async throws {
        let (window, composer) = setupEditor()
        defer { window.contentView = nil }
        let editor = composer.textView
        editor.suggestions.generate = { action, input, _ in
            action == .complete ? (input.draft == "帮我" ? "检查代码" : "并测试") : "{}"
        }
        // Synthetic keystrokes don't go through NSApplication's event grouping.
        let undo = try XCTUnwrap(editor.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        editor.insertText("帮我", replacementRange: editor.selectedRange())
        try await waitForSuggestion(editor)
        XCTAssertEqual(editor.string, "帮我")
        XCTAssertNotNil(editor.suggestions.ghost())
        editor.insertText("检", replacementRange: editor.selectedRange())
        XCTAssertEqual(editor.suggestions.visibleText, "查代码")
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        window.sendEvent(try key(48, "\t"))
        undo.endUndoGrouping()
        undo.groupsByEvent = true
        XCTAssertEqual(editor.string, "帮我检查代码")
        try await waitForSuggestion(editor)
        XCTAssertEqual(editor.suggestions.visibleText, "并测试")
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "帮我检")
        XCTAssertNil(editor.suggestions.visibleText)
        editor.insertText("查", replacementRange: editor.selectedRange())
        try await waitForSuggestion(editor)
        var stopped = false
        editor.onCancelOrStop = { stopped = true }
        editor.keyDown(with: try key(53, "\u{1b}"))
        XCTAssertFalse(stopped)
        XCTAssertNil(editor.suggestions.visibleText)
        editor.insertText("代码", replacementRange: editor.selectedRange())
        try await waitForSuggestion(editor)
        var sent: String?
        composer.onSend = { text, _ in sent = text }
        editor.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(sent, "帮我检查代码")
        XCTAssertNil(editor.suggestions.visibleText)
    }

    func testAcceptedSuggestionDoesNotRepeatOrReverseItself() async throws {
        let (window, composer) = setupEditor()
        defer { window.contentView = nil }
        let editor = composer.textView
        let phrase = "on the main surfaces."
        editor.suggestions.generate = { action, input, _ in
            if input.draft.hasSuffix("works.") {
                XCTFail("Accepting a correction should wait for the next edit")
            }
            if action == .complete { return input.draft.hasSuffix("work.") ? "NONE" : phrase }
            if input.draft.hasSuffix(phrase) {
                XCTFail("An accepted completion should not immediately be corrected")
                return #"{"original":"on the main surfaces.","replacement":"on the main surface."}"#
            }
            return #"{"original":"work.","replacement":"works."}"#
        }
        editor.insertText("It works in the list.", replacementRange: editor.selectedRange())
        try await waitForSuggestion(editor)
        editor.keyDown(with: try key(48, "\t"))
        XCTAssertEqual(editor.string, "It works in the list. " + phrase)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(editor.suggestions.visibleText)
        XCTAssertNil(editor.suggestions.correction)

        editor.insertText(" This work.", replacementRange: editor.selectedRange())
        try await waitForSuggestion(editor)
        XCTAssertEqual(editor.suggestions.visibleText, " → works.")
        editor.keyDown(with: try key(48, "\t"))
        XCTAssertTrue(editor.string.hasSuffix("This works."))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(editor.suggestions.visibleText)
    }

    func testCorrectionAndStaleResults() async throws {
        let (window, composer) = setupEditor()
        defer { window.contentView = nil }
        let editor = composer.textView
        editor.suggestions.generate = { action, _, _ in
            action == .correct ? #"{"original":"有有","replacement":"有"}"# : "NONE"
        }
        editor.insertText("😀 这里有有", replacementRange: editor.selectedRange())
        try await waitForSuggestion(editor)
        XCTAssertEqual(editor.suggestions.visibleText, " → 有")
        editor.keyDown(with: try key(48, "\t"))
        XCTAssertEqual(editor.string, "😀 这里有")
        editor.suggestions.generate = { _, _, _ in
            try? await Task.sleep(for: .milliseconds(40))
            return "过期"
        }
        editor.insertText("问题", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(10))
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertNil(editor.suggestions.visibleText)
    }

    func testChangingThreadClearsSuggestionAndPaletteKeepsTab() async throws {
        let (window, composer) = setupEditor()
        defer { window.contentView = nil }
        let editor = composer.textView
        let first = AgentThreadState(providerID: .codex, workingDirectory: "/")
        composer.update(state: first)
        editor.suggestions.generate = { _, _, _ in "more" }
        editor.insertText("say", replacementRange: editor.selectedRange())
        try await waitForSuggestion(editor)
        var accepted = false
        editor.hasActiveCompletion = { true }
        editor.onCompletionAccept = { accepted = true; return true }
        editor.keyDown(with: try key(48, "\t"))
        XCTAssertTrue(accepted)
        XCTAssertEqual(editor.string, "say")
        composer.update(state: AgentThreadState(providerID: .codex, workingDirectory: "/"))
        XCTAssertNil(editor.suggestions.visibleText)
    }

    func testCLIAndMarkedTextDoNotRequestSuggestions() async throws {
        let (window, composer) = setupEditor()
        defer { window.contentView = nil }
        let editor = composer.textView
        editor.suggestions.generate = { _, _, _ in XCTFail("Unexpected request"); return "" }
        composer.appendTextFromCLI("hello")
        try await Task.sleep(for: .milliseconds(30))
        editor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(editor.suggestions.visibleText)
    }
}
