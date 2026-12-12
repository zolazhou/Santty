import AppKit
import XCTest
@testable import Santty

@MainActor
final class GitCommitWorkflowTests: XCTestCase {
    func testHeaderViewShowsAndHidesGitActionButtonBasedOnStatus() {
        let header = AgentSessionHeaderView(frame: NSRect(x: 0, y: 0, width: 480, height: 34))
        XCTAssertFalse(header.isGitActionButtonVisible)

        header.updateGitStatus(.nonRepository)
        XCTAssertFalse(header.isGitActionButtonVisible)

        let dirtyStatus = GitWorkingTreeStatus(
            isGitRepository: true,
            repoRoot: "/tmp/repo",
            branch: "feat/commit-ui",
            aheadCount: 2,
            files: [
                GitChangedFile(path: "a.swift", kind: .modified, isUnstaged: true, addedLines: 5, removedLines: 1),
                GitChangedFile(path: "b.swift", kind: .added, isUntracked: true, addedLines: 12),
            ]
        )
        header.updateGitStatus(dirtyStatus)
        header.layoutSubtreeIfNeeded()

        XCTAssertTrue(header.isGitActionButtonVisible)
        XCTAssertTrue(header.displayedGitButtonTitle.contains("feat/commit-ui"))
        XCTAssertTrue(header.displayedGitButtonTitle.contains("· 2"))
        XCTAssertTrue(header.displayedGitButtonTitle.contains("↑2"))
    }

    func testSettingsStorePersistsAndSanitizesForRemote() {
        let suiteName = "GitCommitWorkflowTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = GitWritingSettingsStore(defaults: defaults)
        store.styleMode = .custom
        store.customInstructions = "Always include ticket ID"
        store.followChangeRequestTemplates = false
        store.writerCLI = .codex
        store.modelOverride = "gpt-5.1-codex-mini"
        store.defaultAction = .commitPushPR

        let reloaded = GitWritingSettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.styleMode, .custom)
        XCTAssertEqual(reloaded.customInstructions, "Always include ticket ID")
        XCTAssertFalse(reloaded.followChangeRequestTemplates)
        XCTAssertEqual(reloaded.writerCLI, .codex)
        XCTAssertEqual(reloaded.modelOverride, "gpt-5.1-codex-mini")
        XCTAssertEqual(reloaded.defaultAction, .commitPushPR)

        let remoteSettings = reloaded.makeWritingSettings(isRemote: true)
        XCTAssertNil(remoteSettings.executableOverridePath)
        XCTAssertEqual(remoteSettings.writerCLI, .codex)
        XCTAssertEqual(remoteSettings.modelOverride, "gpt-5.1-codex-mini")
    }

    func testCommitPopoverTurnScopeAndPreviewGenerationAndPartialCommit() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-ui-git-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repo = tempDir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await runGit(["init", "-b", "main"], in: repo)
        try await runGit(["config", "user.name", "UI Test"], in: repo)
        try await runGit(["config", "user.email", "ui@santty.dev"], in: repo)
        try "v1\n".write(to: repo.appendingPathComponent("turn.swift"), atomically: true, encoding: .utf8)
        try "v1\n".write(to: repo.appendingPathComponent("other.swift"), atomically: true, encoding: .utf8)
        try await runGit(["add", "-A"], in: repo)
        try await runGit(["commit", "-m", "initial"], in: repo)

        try "v2\n".write(to: repo.appendingPathComponent("turn.swift"), atomically: true, encoding: .utf8)
        try "v2\n".write(to: repo.appendingPathComponent("other.swift"), atomically: true, encoding: .utf8)

        let fakeClaude = tempDir.appendingPathComponent("claude")
        let script = #"""
        #!/bin/sh
        cat >/dev/null
        echo '{"type":"result","structured_output":{"subject":"feat(ui): update turn file","body":"- only turn.swift"}}'
        """#
        try script.write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let runner = CLITextGenerationRunner(resolveExecutable: { _, _ in
            (fakeClaude, ProcessInfo.processInfo.environment)
        })
        let threadStore = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("threads", isDirectory: true))
        let gitManager = GitWorkflowManager(threadStore: threadStore, textGenerator: runner)
        let manager = AgentRuntimeManager(
            threadStore: threadStore,
            isInProcess: true,
            gitWorkflowManager: gitManager
        )
        let service = InProcessAgentSessionService(manager: manager)

        let initialStatus = try await service.gitStatus(workingDirectory: repo.path)
        let suiteName = "GitPopoverTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = GitWritingSettingsStore(defaults: defaults)
        settingsStore.writerCLI = .claude

        let completionExpectation = expectation(description: "Commit action completes")
        var completedResult: GitStackedActionResult?

        let vc = GitCommitPopoverViewController(
            sessionService: service,
            workingDirectory: repo.path,
            initialStatus: initialStatus,
            threadID: nil,
            preferredProviderID: nil,
            isRemote: false,
            turnFilePaths: ["turn.swift"],
            settingsStore: settingsStore,
            onActionCompleted: { result in
                completedResult = result
                completionExpectation.fulfill()
            }
        )
        _ = vc.view

        // Opened with turnFilePaths -> defaults to "This Turn" scope showing only turn.swift.
        XCTAssertTrue(vc.isShowingTurnScopeToggle)
        XCTAssertEqual(vc.activeScope, .thisTurn)
        XCTAssertEqual(vc.selectedFilePaths, ["turn.swift"])

        // Generate preview and verify editable text populates.
        vc.triggerGenerate()
        let deadline = Date().addingTimeInterval(5)
        while vc.commitMessageText.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(vc.commitMessageText.hasPrefix("feat(ui): update turn file"))

        // User edits the generated preview before committing!
        vc.commitMessageText = "feat(ui): edited preview subject"
        vc.triggerRunAction()
        await fulfillment(of: [completionExpectation], timeout: 10)

        XCTAssertEqual(completedResult?.commit.status, .created)
        XCTAssertEqual(completedResult?.commit.subject, "feat(ui): edited preview subject")

        // Verify only turn.swift was committed while other.swift remains modified in the working tree.
        let committedFiles = try await runGit(["show", "--name-only", "--pretty=format:", "HEAD"], in: repo)
        XCTAssertEqual(committedFiles.trimmingCharacters(in: .whitespacesAndNewlines), "turn.swift")
        let remaining = try await service.gitStatus(workingDirectory: repo.path)
        XCTAssertEqual(remaining.files.map(\.path), ["other.swift"])
    }

    @discardableResult
    private func runGit(_ args: [String], in directory: URL) async throws -> String {
        let res = try await GitProcessRunner.runGit(args, workingDirectory: directory.path)
        if res.exitCode != 0 {
            throw NSError(domain: "GitUITest", code: Int(res.exitCode), userInfo: [
                NSLocalizedDescriptionKey: res.stderrText,
            ])
        }
        return res.stdoutText
    }
}
