import AppKit
import Foundation
import XCTest
@testable import Santty

final class NativeAgentsPhase4Tests: XCTestCase {

    // MARK: - ACP Registry & Managed Adapter Installer

    func testACPRegistryDecodingChannelPreferenceAndSecurityValidation() throws {
        let json = """
        {
          "version": "1",
          "agents": [
            {
              "id": "codex-acp",
              "name": "Codex ACP",
              "version": "0.9.0",
              "description": "ACP adapter for Codex",
              "distribution": {
                "binary": {
                  "darwin-aarch64": {
                    "archive": "https://example.com/codex-acp-arm64.tar.gz",
                    "cmd": "./codex-acp",
                    "args": ["--stdio"]
                  }
                },
                "npx": {
                  "package": "@agentclientprotocol/codex-acp@0.9.0"
                }
              }
            },
            {
              "id": "claude-acp",
              "name": "Claude Code ACP",
              "version": "0.5.0",
              "distribution": {
                "npx": {
                  "package": "@agentclientprotocol/claude-agent-acp@0.5.0"
                }
              }
            }
          ]
        }
        """

        let catalog = try JSONDecoder().decode(ACPRegistryCatalog.self, from: Data(json.utf8))
        XCTAssertEqual(catalog.agents.count, 2)

        let codex = catalog.agents[0]
        XCTAssertEqual(codex.brandIcon, .codex)
        if case let .binary(platform, target) = codex.distribution.preferredChannel(platformKey: "darwin-aarch64") {
            XCTAssertEqual(platform, "darwin-aarch64")
            XCTAssertEqual(target.cmd, "./codex-acp")
            XCTAssertEqual(target.args, ["--stdio"])
        } else {
            XCTFail("Expected binary channel to take precedence over npx on darwin-aarch64")
        }
        if case let .npx(pkg) = codex.distribution.preferredChannel(platformKey: "darwin-x86_64") {
            XCTAssertEqual(pkg.package, "@agentclientprotocol/codex-acp@0.9.0")
        } else {
            XCTFail("Expected fallback to npx when binary lacks platform")
        }

        let claude = catalog.agents[1]
        XCTAssertEqual(claude.brandIcon, .claudeCode)

        XCTAssertTrue(ManagedAdapterInstaller.isValidAdapterID("claude-acp"))
        XCTAssertTrue(ManagedAdapterInstaller.isValidAdapterID("opencode_1.0"))
        XCTAssertFalse(ManagedAdapterInstaller.isValidAdapterID("../evil"))
        XCTAssertFalse(ManagedAdapterInstaller.isValidAdapterID("a/b"))
        XCTAssertFalse(ManagedAdapterInstaller.isValidAdapterID(""))

        XCTAssertEqual(ManagedAdapterInstaller.inferredBinName(fromPackage: "@agentclientprotocol/claude-agent-acp@0.5.0"), "claude-agent-acp")
        XCTAssertEqual(ManagedAdapterInstaller.inferredBinName(fromPackage: "pi-acp@^1.2.0"), "pi-acp")
    }

    func testManagedAdapterInstallerLocalTarGzInstallListAndUninstall() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-adapter-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let sourceDir = root.appendingPathComponent("src", isDirectory: true)
        let installDir = root.appendingPathComponent("managed", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let stubScript = sourceDir.appendingPathComponent("demo-acp")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: stubScript)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubScript.path)

        let archiveURL = root.appendingPathComponent("demo-acp.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archiveURL.path, "-C", sourceDir.path, "demo-acp"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)

        let installer = ManagedAdapterInstaller(baseDirectory: installDir)
        let target = ACPBinaryTarget(archive: "https://example.com/demo-acp.tar.gz", cmd: "./demo-acp", args: ["--stdio"], env: ["FOO": "1"])
        let entry = ACPRegistryEntry(
            id: "demo-acp",
            name: "Demo ACP",
            version: "1.0.0",
            description: "Test adapter",
            repository: nil,
            distribution: ACPDistribution(binary: ["darwin-aarch64": target], npx: nil, uvx: nil)
        )

        let installed = try await installer.installBinaryFromLocalArchive(
            entry: entry,
            target: target,
            archiveFile: archiveURL,
            originalFilename: "demo-acp.tar.gz"
        )
        XCTAssertEqual(installed.id, "demo-acp")
        XCTAssertEqual(installed.installKind, .binary)
        XCTAssertEqual(installed.arguments, ["--stdio"])
        XCTAssertTrue(fm.isExecutableFile(atPath: installed.executablePath))

        let listed = await installer.listInstalled()
        XCTAssertEqual(listed.map(\.id), ["demo-acp"])

        try await installer.uninstall(id: "demo-acp")
        let afterUninstall = await installer.listInstalled()
        XCTAssertTrue(afterUninstall.isEmpty)
    }

    @MainActor
    func testBuiltInACPAgentsUseHostCommandsAndKeepManagedInstalls() async throws {
        let suite = "Santty.BuiltInACP.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: root))
        let commands: [(NativeAgentProviderID, String, String, [String])] = [
            (.claudeCode, "Claude Code", "claude-agent-acp", []),
            (.opencode, "OpenCode", "opencode", ["acp"]),
        ]
        for (id, name, executable, arguments) in commands {
            XCTAssertEqual(store.descriptor(for: id)?.displayName, name)
            XCTAssertEqual(SettingsDestination.results(for: name).first?.detail, .builtIn)
            let spec = try XCTUnwrap(store.launchSpec(for: id))
            XCTAssertEqual(spec.protocolKind, .acp)
            XCTAssertEqual(spec.executableName, executable)
            XCTAssertEqual(spec.defaultArguments, arguments)
            XCTAssertNotNil(store.makeAdapter(for: id))
        }

        let freehand = NativeAgentProviderID(rawValue: "freehand")
        store.recordLastUsedProvider(freehand)
        XCTAssertNotEqual(store.resolvedDefaultProviderID(), freehand)
        XCTAssertNil(store.descriptor(for: freehand))
        XCTAssertNil(store.launchSpec(for: freehand))
        XCTAssertNil(store.launchSpec(for: freehand, isRemote: true))
        XCTAssertNotEqual(SettingsDestination.results(for: "Freehand").first?.detail, .builtIn)

        let directory = root.appendingPathComponent("claude-acp")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest = InstalledManagedAdapter(
            id: "claude-acp", name: "Claude Agent", version: "1", executablePath: "/usr/bin/true",
            arguments: ["--managed"], environment: ["TEST": "local"], installKind: .binary, installedAt: Date()
        )
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"))
        await store.refreshInstalledAdapters()
        XCTAssertEqual(store.allAvailableDescriptors().filter { $0.id == .claudeCode }.count, 1)
        let managed = try XCTUnwrap(store.launchSpec(for: .claudeCode))
        XCTAssertEqual(managed.executableOverridePath, manifest.executablePath)
        XCTAssertEqual(managed.defaultArguments, manifest.arguments)
        XCTAssertEqual(managed.extraEnvironment["TEST"], "local")
        store.setExecutableOverride("/custom/claude-agent-acp", for: .claudeCode)
        XCTAssertEqual(store.launchSpec(for: .claudeCode)?.executableOverridePath, "/custom/claude-agent-acp")
        XCTAssertEqual(store.launchSpec(for: .claudeCode, isRemote: true), .builtIn(for: .claudeCode))
    }

    @MainActor
    func testNativeAgentSettingsStoreCustomAgentAndOverrides() {
        let suiteName = "Santty.NativeAgentSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-store-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: tempDir))

        store.setExecutableOverride("/custom/bin/codex", for: .codex)
        XCTAssertEqual(store.executableOverride(for: .codex), "/custom/bin/codex")

        let custom = CustomACPAgentConfig(id: "opencode-custom", name: "OpenCode", executablePath: "opencode", arguments: ["acp"])
        store.addCustomAgent(custom)

        let descriptors = store.allAvailableDescriptors()
        XCTAssertTrue(descriptors.contains { $0.id == NativeAgentProviderID(rawValue: "opencode-custom") && $0.displayName == "OpenCode" })
        XCTAssertNotNil(store.makeAdapter(for: NativeAgentProviderID(rawValue: "opencode-custom")))

        store.removeCustomAgent(id: "opencode-custom")
        XCTAssertFalse(store.allAvailableDescriptors().contains { $0.id == NativeAgentProviderID(rawValue: "opencode-custom") })
    }

    // MARK: - Composer `@` / `/` Trigger Parser & WorkspaceFileIndex

    func testComposerTriggerDetectionHandlesMentionsCommandsAndNonTriggers() {
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "@App", cursorUTF16Location: 4),
            .fileMention(tokenRange: NSRange(location: 0, length: 4), query: "App")
        )
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "check @Sources/Main", cursorUTF16Location: 19),
            .fileMention(tokenRange: NSRange(location: 6, length: 13), query: "Sources/Main")
        )
        // A pasted email and continuing to type after Escape do not trigger a file search.
        XCTAssertNil(AgentComposerTrigger.detect(in: "user@example.com", cursorUTF16Location: 16))
        XCTAssertNil(AgentComposerTrigger.detect(
            in: "user@e", cursorUTF16Location: 6, editedRange: NSRange(location: 5, length: 1)
        ))
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "user@domain", cursorUTF16Location: 5),
            .fileMention(tokenRange: NSRange(location: 4, length: 1), query: "")
        )
        // Completed mention followed by space dismisses trigger
        XCTAssertNil(AgentComposerTrigger.detect(in: "@App.swift ", cursorUTF16Location: 11))

        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "/mod", cursorUTF16Location: 4, slashTrigger: .atStart),
            .slashCommand(tokenRange: NSRange(location: 0, length: 4), query: "mod")
        )
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "/hello", cursorUTF16Location: 1, editedRange: NSRange(location: 0, length: 1), slashTrigger: .atStart),
            .slashCommand(tokenRange: NSRange(location: 0, length: 1), query: "")
        )
        XCTAssertNil(AgentComposerTrigger.detect(in: " /mod", cursorUTF16Location: 5, slashTrigger: .atStart))
        XCTAssertNil(AgentComposerTrigger.detect(in: "open /tmp/file", cursorUTF16Location: 14, slashTrigger: .atStart))
        XCTAssertNil(AgentComposerTrigger.detect(in: "open /", cursorUTF16Location: 6, editedRange: NSRange(location: 5, length: 1), slashTrigger: .atStart))
        XCTAssertNil(AgentComposerTrigger.detect(in: "/tmp/", cursorUTF16Location: 5, editedRange: NSRange(location: 4, length: 1), slashTrigger: .atStart))
        XCTAssertNil(AgentComposerTrigger.detect(in: "/model arg", cursorUTF16Location: 10, slashTrigger: .atStart))
        XCTAssertNil(AgentComposerTrigger.detect(in: "😀中/文", cursorUTF16Location: 4, slashTrigger: .atStart))
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "@Sources/", cursorUTF16Location: 9, slashTrigger: .atStart),
            .fileMention(tokenRange: NSRange(location: 0, length: 9), query: "Sources/")
        )

        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "/mod", cursorUTF16Location: 4, slashTrigger: .anywhere),
            .slashCommand(tokenRange: NSRange(location: 0, length: 4), query: "mod")
        )
        XCTAssertNil(AgentComposerTrigger.detect(in: "open /tmp/file", cursorUTF16Location: 14, slashTrigger: .anywhere))
        XCTAssertNil(AgentComposerTrigger.detect(in: "/model arg", cursorUTF16Location: 10, slashTrigger: .anywhere))
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "😀中/文", cursorUTF16Location: 4, slashTrigger: .anywhere),
            .slashCommand(tokenRange: NSRange(location: 3, length: 1), query: "")
        )

        XCTAssertNil(AgentComposerTrigger.detect(in: "/", cursorUTF16Location: 1, slashTrigger: .manual))
        XCTAssertNil(AgentComposerTrigger.detect(in: "/mod", cursorUTF16Location: 4, slashTrigger: .manual))
        XCTAssertNil(AgentComposerTrigger.detect(in: "😀中/文", cursorUTF16Location: 4, slashTrigger: .manual))
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "@Sources/", cursorUTF16Location: 9, slashTrigger: .manual),
            .fileMention(tokenRange: NSRange(location: 0, length: 9), query: "Sources/")
        )
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "$cav", cursorUTF16Location: 4, slashTrigger: .manual),
            .skillCommand(tokenRange: NSRange(location: 0, length: 4), query: "cav")
        )

        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "$", cursorUTF16Location: 1),
            .skillCommand(tokenRange: NSRange(location: 0, length: 1), query: "")
        )
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "$cav", cursorUTF16Location: 4),
            .skillCommand(tokenRange: NSRange(location: 0, length: 4), query: "cav")
        )
        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "echo $HOME", cursorUTF16Location: 10),
            .skillCommand(tokenRange: NSRange(location: 5, length: 5), query: "HOME")
        )
        XCTAssertNil(AgentComposerTrigger.detect(
            in: "echo $HOME", cursorUTF16Location: 10, editedRange: NSRange(location: 6, length: 4)
        ))
        XCTAssertNil(AgentComposerTrigger.detect(in: "$caveman arg", cursorUTF16Location: 12))
    }

    func testWorkspaceFileIndexSkipsIgnoredDirectoriesAndRanksMatches() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-files-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try Data().write(to: root.appendingPathComponent("README.md"))
        try Data().write(to: root.appendingPathComponent("Sources/AgentComposerView.swift"))
        try Data().write(to: root.appendingPathComponent("node_modules/pkg/index.js"))
        try Data().write(to: root.appendingPathComponent(".git/objects/abc"))

        let index = WorkspaceFileIndex()
        let all = await index.search(in: root.path, query: "")
        XCTAssertEqual(all, ["README.md", "Sources/AgentComposerView.swift"])

        let filtered = await index.search(in: root.path, query: "composer")
        XCTAssertEqual(filtered, ["Sources/AgentComposerView.swift"])
        await index.invalidate()
    }

    func testWorkspaceFileIndexIndexesDeepPathsAndRanksBoundaryMatches() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-deep-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let paths = [
            "pixcall_client/apps/desktop/src/setup/steps/library-step.tsx",
            "pixcall_client/apps/desktop/src/main/ui/sidebar/library-switcher.css",
            "pixcall_client/apps/desktop/src/main/ui/sidebar/nested/deeper/library-state.ts",
            "pixcall_client/apps/desktop/src/shared/library-id.ts",
            "pixcall_client/apps/desktop/src/shared/library-path.ts",
            "pixcall_client/apps/desktop/src/setup/art/synced-library-art.tsx",
            ".github/workflows/ci.yml",
        ]
        for rel in paths {
            let url = root.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }

        let index = WorkspaceFileIndex()
        defer { Task { await index.invalidate() } }

        // Deep paths (depth 8 and 10) must be indexed and filename-prefix matches must outrank fuzzy `.ts` hits.
        let results = await index.search(in: root.path, query: "library-s", limit: 10)
        XCTAssertTrue(results.contains("pixcall_client/apps/desktop/src/main/ui/sidebar/library-switcher.css"))
        XCTAssertTrue(results.contains("pixcall_client/apps/desktop/src/main/ui/sidebar/nested/deeper/library-state.ts"))

        let topThree = Set(results.prefix(3))
        XCTAssertEqual(topThree, Set([
            "pixcall_client/apps/desktop/src/setup/steps/library-step.tsx",
            "pixcall_client/apps/desktop/src/main/ui/sidebar/library-switcher.css",
            "pixcall_client/apps/desktop/src/main/ui/sidebar/nested/deeper/library-state.ts",
        ]))

        // Path-qualified fuzzy query finds deep sidebar match first.
        let pathResults = await index.search(in: root.path, query: "sidebar/lib-sw", limit: 5)
        XCTAssertEqual(pathResults.first, "pixcall_client/apps/desktop/src/main/ui/sidebar/library-switcher.css")

        // Dotfiles are indexed and `.github` leading dot is preserved during query normalization.
        let dotfileResults = await index.search(in: root.path, query: ".github/ci", limit: 5)
        XCTAssertEqual(dotfileResults.first, ".github/workflows/ci.yml")

        // `./` prefix is stripped cleanly and trailing `/` prefers directory entries.
        let dirResults = await index.searchEntries(in: root.path, query: "./sidebar/", limit: 5, includeDirectories: true)
        XCTAssertEqual(
            dirResults.first,
            WorkspaceFileEntry(path: "pixcall_client/apps/desktop/src/main/ui/sidebar", isDirectory: true)
        )
    }

    func testWorkspaceFileIndexRespectsGitignoreDeletedFilesAndNestedRepos() async throws {
        let fm = FileManager.default
        let workspaceRoot = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-git-ws-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let repoRoot = workspaceRoot.appendingPathComponent("pixcall_client", isDirectory: true)
        try fm.createDirectory(at: repoRoot.appendingPathComponent("apps/desktop/src/main/ui/sidebar"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repoRoot.appendingPathComponent("generated/deep"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workspaceRoot) }

        func runGit(_ args: [String], in dir: URL) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", dir.path] + args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
        }

        try runGit(["init", "-q"], in: repoRoot)
        try runGit(["config", "user.email", "test@example.com"], in: repoRoot)
        try runGit(["config", "user.name", "Test"], in: repoRoot)

        try "generated/\n*.log\n".write(to: repoRoot.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try Data().write(to: repoRoot.appendingPathComponent("apps/desktop/src/main/ui/sidebar/library-switcher.css"))
        try Data().write(to: repoRoot.appendingPathComponent("deleted-tracked.ts"))
        try Data().write(to: repoRoot.appendingPathComponent("generated/deep/ignored.ts"))
        try Data().write(to: repoRoot.appendingPathComponent("debug.log"))

        try runGit(["add", ".gitignore", "apps/desktop/src/main/ui/sidebar/library-switcher.css", "deleted-tracked.ts"], in: repoRoot)
        try runGit(["commit", "-q", "-m", "init"], in: repoRoot)

        // Add an untracked non-ignored file and delete a tracked file without staging.
        try Data().write(to: repoRoot.appendingPathComponent("apps/desktop/src/main/ui/sidebar/new-untracked.ts"))
        try fm.removeItem(at: repoRoot.appendingPathComponent("deleted-tracked.ts"))

        let index = WorkspaceFileIndex()
        defer { Task { await index.invalidate() } }

        // Direct Git repo scan: honors .gitignore, includes untracked files, omits deleted tracked files.
        let repoFiles = await index.search(in: repoRoot.path, query: "", limit: 50)
        XCTAssertTrue(repoFiles.contains("apps/desktop/src/main/ui/sidebar/library-switcher.css"))
        XCTAssertTrue(repoFiles.contains("apps/desktop/src/main/ui/sidebar/new-untracked.ts"))
        XCTAssertFalse(repoFiles.contains("generated/deep/ignored.ts"))
        XCTAssertFalse(repoFiles.contains("debug.log"))
        XCTAssertFalse(repoFiles.contains("deleted-tracked.ts"))

        // Multi-repo parent workspace scan: accelerates nested Git repo and honors its .gitignore too.
        let workspaceFiles = await index.search(in: workspaceRoot.path, query: "", limit: 50)
        XCTAssertTrue(workspaceFiles.contains("pixcall_client/apps/desktop/src/main/ui/sidebar/library-switcher.css"))
        XCTAssertTrue(workspaceFiles.contains("pixcall_client/apps/desktop/src/main/ui/sidebar/new-untracked.ts"))
        XCTAssertFalse(workspaceFiles.contains("pixcall_client/generated/deep/ignored.ts"))
        XCTAssertFalse(workspaceFiles.contains("pixcall_client/debug.log"))
        XCTAssertFalse(workspaceFiles.contains("pixcall_client/deleted-tracked.ts"))
    }

    func testWorkspaceFileMatcherQueryNormalization() {
        XCTAssertEqual(
            WorkspaceFileMatcher.normalizeQuery("./Sources/App.swift"),
            ParsedFileQuery(lowerQuery: "sources/app.swift", prefersDirectories: false, containsSlash: true)
        )
        XCTAssertEqual(
            WorkspaceFileMatcher.normalizeQuery("@../src/ui/"),
            ParsedFileQuery(lowerQuery: "src/ui", prefersDirectories: true, containsSlash: true)
        )
        XCTAssertEqual(
            WorkspaceFileMatcher.normalizeQuery(".github/workflows"),
            ParsedFileQuery(lowerQuery: ".github/workflows", prefersDirectories: false, containsSlash: true)
        )
    }

    func testWorkspaceFileIndexRefreshesAfterFileCreationViaFSEvents() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-fsevents-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try Data().write(to: root.appendingPathComponent("src/initial.swift"))

        let index = WorkspaceFileIndex()
        defer { Task { await index.invalidate() } }

        let initial = await index.search(in: root.path, query: "initial")
        XCTAssertEqual(initial, ["src/initial.swift"])

        // Create a brand new file after initial indexing and wait briefly for FSEvents delivery.
        try Data().write(to: root.appendingPathComponent("src/created-later.swift"))

        var found = false
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 100_000_000) // 100ms
            let matches = await index.search(in: root.path, query: "created-later")
            if matches.contains("src/created-later.swift") {
                found = true
                break
            }
        }
        XCTAssertTrue(found, "Expected FSEvents watcher to invalidate and index newly created file")
    }

    // MARK: - Default Agent Selection, Command Palette Icon & Composer File Drop

    @MainActor
    func testLastUsedProviderDefaultsToFirstAndPersistsSelection() {
        let suiteName = "Santty.LastUsedProviderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-last-used-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: tempDir))

        // No last-used record -> uses the first available descriptor.
        XCTAssertNil(store.lastUsedProviderID)
        XCTAssertEqual(store.resolvedDefaultProviderID(), store.allAvailableDescriptors().first?.id)

        // Recording a provider persists and is returned as default.
        store.recordLastUsedProvider(.codex)
        XCTAssertEqual(store.lastUsedProviderID, .codex)
        XCTAssertEqual(store.resolvedDefaultProviderID(), .codex)

        let reloaded = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: tempDir))
        XCTAssertEqual(reloaded.lastUsedProviderID, .codex)
        XCTAssertEqual(reloaded.resolvedDefaultProviderID(), .codex)

        // If a recorded custom provider is removed, falls back to first available descriptor.
        let custom = CustomACPAgentConfig(id: "temp-custom-agent", name: "Temp", executablePath: "/bin/echo", arguments: [])
        store.addCustomAgent(custom)
        store.recordLastUsedProvider(NativeAgentProviderID(rawValue: "temp-custom-agent"))
        XCTAssertEqual(store.resolvedDefaultProviderID(), NativeAgentProviderID(rawValue: "temp-custom-agent"))

        store.removeCustomAgent(id: "temp-custom-agent")
        XCTAssertEqual(store.resolvedDefaultProviderID(), store.allAvailableDescriptors().first?.id)
    }

    @MainActor
    func testNewAgentPaneInheritsRemoteTerminalDirectoryBeforeAttach() throws {
        let remote = HerdrRemote(id: "linux-box", name: "Linux")
        let workspace = WorkspaceViewController()
        workspace.nativeAgentAdapterFactoryForTesting = { _ in nil }
        let service = workspace.resolvedNativeAgentSessionService
        workspace.remoteNativeAgentSessionServiceForTesting = { _ in service }
        workspace.debugLoadForTesting()
        XCTAssertTrue(workspace.createRemoteHerdrWorkspace(remote))
        var saved = workspace.savedWorkspace()
        saved.tabs[0].panes[0].cwd = "/srv/remote-project"
        try workspace.restoreWorkspace(saved)

        workspace.newAgentSessionPane(nil)
        let agent = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        XCTAssertEqual(agent.remote, remote)
        XCTAssertEqual(agent.workingDirectory, "/srv/remote-project")

        // Splitting a new terminal from the focused remote Native Agent inherits its remote PWD.
        workspace.newTerminalPane(nil)
        let splitTerminalID = try XCTUnwrap(workspace.debugFocusedPaneID)
        let splitSaved = workspace.savedWorkspace().tabs[0].panes.first { $0.id == splitTerminalID }
        XCTAssertEqual(splitSaved?.cwd, "/srv/remote-project")

        // Refocus the remote Native Agent: adding a local sidebar agent must never inherit remote PWD.
        workspace.debugFocusPane(withID: agent.id)
        workspace.addSidebarAgentSession(nil)
        let sidebarAgent = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        XCTAssertNil(sidebarAgent.remote)
        XCTAssertEqual(sidebarAgent.workingDirectory, FileManager.default.homeDirectoryForCurrentUser.path)
    }

    @MainActor
    func testNewTerminalAndAgentPanesInheritFocusedNativeAgentWorkingDirectory() throws {
        let controller = WorkspaceViewController()
        controller.nativeAgentAdapterFactoryForTesting = { _ in nil }
        controller.debugLoadForTesting()

        let initialTerminalID = try XCTUnwrap(controller.debugFocusedPaneID)
        controller.debugSetPaneWorkingDirectory("/tmp/agent-workspace", for: initialTerminalID)
        controller.newAgentSessionPane(nil)
        let agentPane = try XCTUnwrap(controller.debugFocusedAgentSessionPaneController)
        XCTAssertEqual(agentPane.workingDirectory, "/tmp/agent-workspace")

        // Change the original terminal's directory so we verify inheritance comes from the focused agent pane.
        controller.debugSetPaneWorkingDirectory("/tmp/other-terminal", for: initialTerminalID)

        // 1. Split horizontally from focused Native Agent -> new terminal inherits agent PWD.
        controller.splitPaneHorizontally(nil)
        let hTerminalID = try XCTUnwrap(controller.debugFocusedPaneID)
        XCTAssertEqual(controller.debugLaunchForTesting(for: hTerminalID)?.workingDirectory, "/tmp/agent-workspace")

        // 2. Refocus Native Agent and split vertically -> new terminal inherits agent PWD.
        controller.debugFocusPane(withID: agentPane.id)
        controller.splitPaneVertically(nil)
        let vTerminalID = try XCTUnwrap(controller.debugFocusedPaneID)
        XCTAssertEqual(controller.debugLaunchForTesting(for: vTerminalID)?.workingDirectory, "/tmp/agent-workspace")

        // 3. Refocus Native Agent and run New Terminal Pane -> new terminal inherits agent PWD.
        controller.debugFocusPane(withID: agentPane.id)
        controller.newTerminalPane(nil)
        let autoTerminalID = try XCTUnwrap(controller.debugFocusedPaneID)
        XCTAssertEqual(controller.debugLaunchForTesting(for: autoTerminalID)?.workingDirectory, "/tmp/agent-workspace")

        // 4. Refocus Native Agent and run New Agent Pane -> new agent inherits agent PWD.
        controller.debugFocusPane(withID: agentPane.id)
        controller.newAgentSessionPane(nil)
        let siblingAgent = try XCTUnwrap(controller.debugFocusedAgentSessionPaneController)
        XCTAssertNotEqual(siblingAgent.id, agentPane.id)
        XCTAssertEqual(siblingAgent.workingDirectory, "/tmp/agent-workspace")

        // 5. Focus a non-directory pane (Browser) after focusing the agent -> fallback prefers recently focused agent.
        controller.debugFocusPane(withID: agentPane.id)
        controller.newBrowserPane(nil)
        XCTAssertTrue(controller.debugFocusedPaneIsBrowser)
        controller.newAgentSessionPane(nil)
        let fallbackAgent = try XCTUnwrap(controller.debugFocusedAgentSessionPaneController)
        XCTAssertEqual(fallbackAgent.workingDirectory, "/tmp/agent-workspace")
    }

    @MainActor
    func testSidebarNativeAgentWorkingDirectoryInheritedByNewTerminalAndAgentPanes() throws {
        let controller = WorkspaceViewController()
        controller.nativeAgentAdapterFactoryForTesting = { _ in nil }
        controller.debugLoadForTesting()

        let mainTerminalID = try XCTUnwrap(controller.debugFocusedPaneID)
        controller.debugSetPaneWorkingDirectory("/tmp/sidebar-project", for: mainTerminalID)
        controller.addSidebarAgentSession(nil)

        let sidebarAgent = try XCTUnwrap(controller.debugFocusedAgentSessionPaneController)
        XCTAssertTrue(controller.debugSidebarFocused)
        XCTAssertEqual(sidebarAgent.workingDirectory, "/tmp/sidebar-project")

        controller.debugSetPaneWorkingDirectory("/tmp/main-changed", for: mainTerminalID)

        // New terminal split in sidebar inherits focused sidebar Native Agent's PWD.
        controller.newTerminalPane(nil)
        let sidebarTerminalID = try XCTUnwrap(controller.debugSidebarFocusedPaneID)
        let sidebarTerminal = try XCTUnwrap(controller.debugSidebarPane(sidebarTerminalID) as? TerminalPaneController)
        XCTAssertEqual(sidebarTerminal.workingDirectoryForNewPane, "/tmp/sidebar-project")

        // Refocus sidebar Native Agent -> new sidebar Native Agent inherits its PWD.
        controller.debugFocusSidebarPane(sidebarAgent.id)
        controller.newAgentSessionPane(nil)
        let secondSidebarAgent = try XCTUnwrap(controller.debugFocusedAgentSessionPaneController)
        XCTAssertNotEqual(secondSidebarAgent.id, sidebarAgent.id)
        XCTAssertEqual(secondSidebarAgent.workingDirectory, "/tmp/sidebar-project")
    }

    @MainActor
    func testNewAgentPaneCommandUsesGenericIconAndCreatesPaneDirectlyWithLastUsedProvider() throws {
        let suiteName = "Santty.WorkspaceNewAgentPaneTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-vc-agent-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = NativeAgentSettingsStore(defaults: defaults, installer: ManagedAdapterInstaller(baseDirectory: tempDir))

        let controller = WorkspaceViewController()
        controller.nativeAgentSettingsStore = store
        controller.nativeAgentAdapterFactoryForTesting = { _ in nil }
        controller.debugLoadForTesting()
        let terminalID = try XCTUnwrap(controller.debugFocusedPaneID)
        controller.debugSetPaneWorkingDirectory("/tmp/first-project", for: terminalID)

        // Command Palette entry uses a generic SF symbol instead of Antigravity brand icon.
        let command = controller.commandPaletteCommands.first { $0.id == "pane.agentSession.new" }
        XCTAssertNotNil(command)
        XCTAssertNil(command?.brandIcon)
        XCTAssertEqual(command?.symbol, "bubble.left.and.text.bubble.right")

        // Without last-used record, creates pane directly using the first available agent.
        XCTAssertTrue(controller.performKeybindingAction(.newAgentSessionPane))
        let firstCreated = controller.debugFocusedAgentSessionPaneController
        XCTAssertNotNil(firstCreated)
        XCTAssertEqual(firstCreated?.workingDirectory, "/tmp/first-project")
        XCTAssertEqual(firstCreated?.providerID, store.allAvailableDescriptors().first?.id)

        // With a recorded last-used provider, creates pane directly using that provider.
        controller.debugSetPaneWorkingDirectory("/tmp/other-project", for: terminalID)
        store.recordLastUsedProvider(.codex)
        controller.newAgentSessionPane(nil)
        let secondCreated = controller.debugFocusedAgentSessionPaneController
        XCTAssertNotNil(secondCreated)
        XCTAssertEqual(secondCreated?.workingDirectory, "/tmp/first-project")
        XCTAssertEqual(secondCreated?.providerID, .codex)
    }

    @MainActor
    func testBorderBeamTracksComposerBoundsWithoutInterceptingInput() throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 480, height: 120))
        composer.layoutSubtreeIfNeeded()
        let card = composer.composerCardAnchorView
        XCTAssertFalse(card.subviews.contains { $0 is BorderBeamView })
        card.setBorderBeam(true)
        let beam = try XCTUnwrap(card.subviews.last as? BorderBeamView)
        XCTAssertEqual(beam.rootView.cornerRadius, card.layer?.cornerRadius)
        XCTAssertNil(beam.hitTest(NSPoint(x: 10, y: 10)))

        composer.setFrameSize(NSSize(width: 720, height: 180))
        composer.layoutSubtreeIfNeeded()
        card.setBorderBeam(true)
        XCTAssertTrue(card.subviews.last === beam)
        XCTAssertEqual(beam.frame, card.bounds)
        card.setBorderBeam(false)
        XCTAssertNil(beam.superview)
    }

    @MainActor
    func testComposerStopBeamFollowsActiveTurnAndPassesClicksThrough() throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 480, height: 120))
        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp")
        let window = NSWindow(contentRect: composer.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = composer
        defer { window.contentView = nil }
        state.beginUserTurn(turnID: "t1", text: "Hello")
        composer.update(state: state)
        composer.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(composer.completionAnchorView.subviews.compactMap { $0 as? NSButton }
            .first { $0.toolTip == "Stop (Esc)" })
        let beam = try XCTUnwrap(button.subviews.last as? BorderBeamView)
        XCTAssertEqual(button.accessibilityTitle(), "Stop")
        XCTAssertEqual(beam.frame, button.bounds)
        XCTAssertTrue(button.hitTest(NSPoint(x: button.frame.midX, y: button.frame.midY)) === button)

        composer.update(state: state)
        composer.applyTypography(AgentPaneTypography(baseFontSize: 21))
        composer.layoutSubtreeIfNeeded()
        XCTAssertTrue(beam.superview === button)
        XCTAssertEqual(beam.frame, button.bounds)
        XCTAssertEqual(beam.rootView.cornerRadius, button.bounds.width / 2)

        var stopped = false
        composer.onStop = { stopped = true }
        button.performClick(nil)
        XCTAssertTrue(stopped)

        state.apply(.turnCompleted(turnID: "t1", stopReason: .endTurn, usage: nil))
        composer.update(state: state)
        XCTAssertNil(beam.superview)
        XCTAssertEqual(button.accessibilityTitle(), "Send")
        XCTAssertEqual(button.toolTip, "Send (Return)")
    }

    @MainActor
    func testComposerMarkdownRevealsSourceAndPreservesUndoAndSubmission() async throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 560, height: 220))
        let window = NSWindow(contentRect: composer.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = composer
        defer { window.contentView = nil }
        let editor = composer.textView
        XCTAssertTrue(window.makeFirstResponder(editor))
        let source = """
        # 修改建议
        中文 😀 **重点** 和 `status`，参考 [说明](https://example.com)
        - ~~删除~~ *保留*
        > 引用

        ```swift
        let value = "**literal**"
        ```
        结束
        """
        composer.appendTextFromCLI(source)
        let storage = try XCTUnwrap(editor.textStorage)
        func attributes(_ token: String) throws -> [NSAttributedString.Key: Any] {
            let range = try XCTUnwrap(editor.string.range(of: token))
            return storage.attributes(at: NSRange(range, in: editor.string).location, effectiveRange: nil)
        }
        XCTAssertEqual(editor.string, source)
        let bold = try XCTUnwrap(attributes("重点")[.font] as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: bold).contains(.boldFontMask))
        XCTAssertEqual(try attributes("**")[.foregroundColor] as? NSColor, .clear)
        XCTAssertNotNil(try attributes("status")[.backgroundColor])
        XCTAssertNotNil(try attributes("删除")[.strikethroughStyle])
        XCTAssertNotNil(try attributes("说明")[.underlineStyle])
        XCTAssertEqual(try attributes("https")[.foregroundColor] as? NSColor, .clear)
        XCTAssertEqual(try attributes("```swift")[.foregroundColor] as? NSColor, .clear)
        XCTAssertNotEqual(try attributes("**literal")[.foregroundColor] as? NSColor, .clear)
        let selected = (source as NSString).range(of: "重点")
        editor.setSelectedRange(selected)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertNotEqual(try attributes("**")[.foregroundColor] as? NSColor, .clear)
        XCTAssertEqual(editor.selectedRange(), selected)
        editor.insertText("新内容", replacementRange: selected)
        XCTAssertTrue(editor.string.contains("**新内容**"))
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, source)
        var sent: String?
        composer.onSend = { text, _ in sent = text }
        editor.onSubmit?()
        XCTAssertEqual(sent, source)
        XCTAssertEqual(editor.string, "")
        editor.insertText("新消息", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(try (attributes("新消息")[.font] as? NSFont)?.pointSize, composer.typography.composerInputFontSize)
    }

    @MainActor
    func testComposerMarkdownWaitsForInputMethodCommit() async throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 480, height: 160))
        let editor = composer.textView
        editor.setMarkedText(
            "**pin**", selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(editor.hasMarkedText())
        let storage = try XCTUnwrap(editor.textStorage)
        XCTAssertNotEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .clear)
        editor.insertText("**拼音**", replacementRange: editor.markedRange())
        XCTAssertEqual(editor.string, "**拼音**")
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .clear)
    }

    @MainActor
    func testComposerPastesImagesAsAttachmentsBeforePathText() throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 640, height: 180))
        let editor = composer.textView
        editor.string = "draft"
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
        board.setString("/tmp/example.png", forType: .string)
        board.setData(png, forType: .png)
        XCTAssertTrue(editor.readSelection(from: board))
        XCTAssertEqual(editor.string, "draft")
        let image = try XCTUnwrap(composer.attachments.first)
        XCTAssertTrue(image.isImage)
        XCTAssertEqual(try Data(contentsOf: image.url), png)

        composer.clearAttachments()
        board.clearContents()
        board.writeObjects([image.url as NSURL])
        board.setString(image.url.path, forType: .string)
        XCTAssertTrue(editor.readSelection(from: board))
        XCTAssertEqual(composer.attachments.map(\.url), [image.url])
        XCTAssertEqual(editor.string, "draft")

        board.clearContents()
        board.setString("/tmp/example.png", forType: .string)
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        XCTAssertTrue(editor.readSelection(from: board))
        XCTAssertEqual(editor.string, "draft/tmp/example.png")
    }

    @MainActor
    func testComposerConvertsPastedTIFFToPNGAndPreservesJPEG() throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 640, height: 180))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
            samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        board.setData(try XCTUnwrap(bitmap.tiffRepresentation), forType: .tiff)
        XCTAssertTrue(composer.textView.readSelection(from: board))
        let png = try XCTUnwrap(composer.attachments.first)
        XCTAssertEqual(png.mimeType, "image/png")
        XCTAssertNotNil(NSBitmapImageRep(data: try Data(contentsOf: png.url)))

        board.clearContents()
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        board.setData(jpeg, forType: NSPasteboard.PasteboardType("public.jpeg"))
        XCTAssertTrue(composer.textView.readSelection(from: board))
        let image = try XCTUnwrap(composer.attachments.last)
        XCTAssertEqual(image.mimeType, "image/jpeg")
        XCTAssertEqual(try Data(contentsOf: image.url), jpeg)
        XCTAssertEqual(composer.textView.string, "")
    }

    @MainActor
    func testComposerScrollsToLastLineOfLongDraft() throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 640, height: 100))
        let window = NSWindow(contentRect: composer.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = composer
        composer.layoutSubtreeIfNeeded()
        let editor = composer.textView
        let draft = String(repeating: "一行较长的输入文本，请保留所有内容。", count: 80) + "最后一行"
        editor.insertText(draft, replacementRange: editor.selectedRange())
        window.setContentSize(NSSize(width: 640, height: composer.preferredHeight(forWidth: 640)))
        composer.layoutSubtreeIfNeeded()

        let manager = try XCTUnwrap(editor.layoutManager)
        let container = try XCTUnwrap(editor.textContainer)
        manager.ensureLayout(for: container)
        let bottom = manager.usedRect(for: container).maxY + editor.textContainerOrigin.y
        XCTAssertGreaterThan(bottom, editor.visibleRect.height)
        editor.scrollRangeToVisible(editor.selectedRange())
        XCTAssertGreaterThanOrEqual(editor.visibleRect.maxY, bottom)

        _ = composer.preferredHeight(forWidth: 640)
        composer.needsLayout = true
        composer.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(editor.visibleRect.maxY, bottom)

        editor.scroll(.zero)
        XCTAssertEqual(editor.visibleRect.minY, 0)
        editor.insertText("短文本", replacementRange: NSRange(location: 0, length: draft.utf16.count))
        composer.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.frame.height, editor.visibleRect.height)
    }

    @MainActor
    func testComposerRemovesAddButtonHighlightsOnFileDragAndDisplaysDroppedFilesAtTop() throws {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 640, height: 180))
        composer.layoutSubtreeIfNeeded()

        // Verify the bottom-left '+' New Session button was removed.
        func collectButtons(in view: NSView) -> [NSButton] {
            var result: [NSButton] = []
            if let button = view as? NSButton { result.append(button) }
            for sub in view.subviews { result.append(contentsOf: collectButtons(in: sub)) }
            return result
        }
        let buttons = collectButtons(in: composer)
        XCTAssertFalse(buttons.contains { $0.toolTip?.contains("New Session") == true })

        let baseHeight = composer.preferredHeight(forWidth: 640)
        XCTAssertFalse(composer.isDropHighlighted)
        XCTAssertTrue(composer.attachments.isEmpty)

        // Create temporary test files (one PNG image, one Swift file).
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-drop-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let imageURL = root.appendingPathComponent("preview.png")
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
        try XCTUnwrap(Data(base64Encoded: pngBase64)).write(to: imageURL)

        let codeURL = root.appendingPathComponent("Example.swift")
        try Data("let x = 1\n".utf8).write(to: codeURL)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("santty-drop-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.writeObjects([imageURL as NSURL, codeURL as NSURL])

        final class MockDraggingInfo: NSObject, NSDraggingInfo {
            let pasteboard: NSPasteboard
            init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard }
            var draggingDestinationWindow: NSWindow? { nil }
            var draggingSourceOperationMask: NSDragOperation { .copy }
            var draggingLocation: NSPoint { .zero }
            var draggedImageLocation: NSPoint { .zero }
            var draggedImage: NSImage? { nil }
            var draggingPasteboard: NSPasteboard { pasteboard }
            var draggingSource: Any? { nil }
            var draggingSequenceNumber: Int { 0 }
            func slideDraggedImage(to screenPoint: NSPoint) {}
            var draggingFormation: NSDraggingFormation { get { .default } set {} }
            var animatesToDestination: Bool { get { false } set {} }
            var numberOfValidItemsForDrop: Int { get { 2 } set {} }
            func enumerateDraggingItems(
                options enumOpts: NSDraggingItemEnumerationOptions,
                for view: NSView?,
                classes classArray: [AnyClass],
                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
            ) {}
            var springLoadingHighlight: NSSpringLoadingHighlight { .none }
            func resetSpringLoading() {}
        }

        let dragInfo = MockDraggingInfo(pasteboard: pasteboard)

        // Drag entering textView highlights composer; exiting clears highlight.
        XCTAssertEqual(composer.textView.draggingEntered(dragInfo), .copy)
        XCTAssertTrue(composer.isDropHighlighted)
        composer.textView.draggingExited(dragInfo)
        XCTAssertFalse(composer.isDropHighlighted)

        // Drag entering inner card (input + model/permission footer) highlights only inner card;
        // dropping clears highlight and attaches files.
        XCTAssertEqual(composer.completionAnchorView.draggingEntered(dragInfo), .copy)
        XCTAssertTrue(composer.isDropHighlighted)
        XCTAssertEqual(composer.overlayCardAnchorView.layer?.borderWidth, 1)
        XCTAssertEqual(composer.completionAnchorView.layer?.borderWidth, 1.5)
        XCTAssertTrue(composer.completionAnchorView.performDragOperation(dragInfo))
        XCTAssertFalse(composer.isDropHighlighted)
        XCTAssertEqual(composer.completionAnchorView.layer?.borderWidth, 1)
        XCTAssertEqual(composer.attachments.count, 2)
        XCTAssertTrue(composer.attachments[0].isImage)
        XCTAssertFalse(composer.attachments[1].isImage)

        // Dropping duplicates does not duplicate entries.
        XCTAssertTrue(composer.addAttachments(urls: [imageURL]))
        XCTAssertEqual(composer.attachments.count, 2)

        // Top attachment strip increases preferred height.
        let withAttachmentsHeight = composer.preferredHeight(forWidth: 640)
        XCTAssertGreaterThan(withAttachmentsHeight, baseHeight)

        // Prompt composition formats relative paths and preserves accompanying text.
        let composed = AgentSessionPaneController.composeUserPromptText(
            trimmedText: "Please inspect these",
            attachments: composer.attachments,
            workingDirectory: root.path
        )
        XCTAssertEqual(composed, "@preview.png @Example.swift\nPlease inspect these")

        // Removing an attachment updates state; submitting clears remaining attachments.
        composer.removeAttachment(id: composer.attachments[1].id)
        XCTAssertEqual(composer.attachments.count, 1)

        var sentPayload: (String, [AgentPromptAttachment])?
        composer.onSend = { text, attachments in
            sentPayload = (text, attachments)
        }
        composer.textView.onSubmit?()
        XCTAssertEqual(sentPayload?.0, "")
        XCTAssertEqual(sentPayload?.1.map(\.url), [imageURL.standardizedFileURL])
        XCTAssertTrue(composer.attachments.isEmpty)
        XCTAssertEqual(composer.preferredHeight(forWidth: 640), baseHeight)
    }

    @MainActor
    func testSessionHostPaneAcceptsFileDropAnywhereAndHighlightsComposer() throws {
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 720, height: 520))
        host.layoutSubtreeIfNeeded()

        XCTAssertTrue(host.registeredDraggedTypes.contains(.fileURL))
        XCTAssertFalse(host.composerView.isDropHighlighted)

        // Decorative NSImageViews inside the pane should not register dragged types and steal file drops.
        func collectImageViews(in view: NSView) -> [NSImageView] {
            var result: [NSImageView] = []
            if let imageView = view as? NSImageView { result.append(imageView) }
            for sub in view.subviews { result.append(contentsOf: collectImageViews(in: sub)) }
            return result
        }
        let imageViews = collectImageViews(in: host)
        XCTAssertFalse(imageViews.isEmpty)
        for imageView in imageViews {
            XCTAssertTrue(
                imageView.registeredDraggedTypes.isEmpty,
                "Decorative NSImageView should unregister dragged types so pane-wide file drop is uninterrupted"
            )
        }

        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("santty-pane-drop-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("Notes.md")
        try Data("# Notes\n".utf8).write(to: fileURL)

        let filePasteboard = NSPasteboard(name: NSPasteboard.Name("santty-pane-drop-file-\(UUID().uuidString)"))
        filePasteboard.clearContents()
        filePasteboard.writeObjects([fileURL as NSURL])

        let textPasteboard = NSPasteboard(name: NSPasteboard.Name("santty-pane-drop-text-\(UUID().uuidString)"))
        textPasteboard.clearContents()
        textPasteboard.setString("plain text", forType: .string)

        final class MockPaneDraggingInfo: NSObject, NSDraggingInfo {
            let pasteboard: NSPasteboard
            init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard }
            var draggingDestinationWindow: NSWindow? { nil }
            var draggingSourceOperationMask: NSDragOperation { .copy }
            var draggingLocation: NSPoint { .zero }
            var draggedImageLocation: NSPoint { .zero }
            var draggedImage: NSImage? { nil }
            var draggingPasteboard: NSPasteboard { pasteboard }
            var draggingSource: Any? { nil }
            var draggingSequenceNumber: Int { 0 }
            func slideDraggedImage(to screenPoint: NSPoint) {}
            var draggingFormation: NSDraggingFormation { get { .default } set {} }
            var animatesToDestination: Bool { get { false } set {} }
            var numberOfValidItemsForDrop: Int { get { 1 } set {} }
            func enumerateDraggingItems(
                options enumOpts: NSDraggingItemEnumerationOptions,
                for view: NSView?,
                classes classArray: [AnyClass],
                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
            ) {}
            var springLoadingHighlight: NSSpringLoadingHighlight { .none }
            func resetSpringLoading() {}
        }

        let textDrag = MockPaneDraggingInfo(pasteboard: textPasteboard)
        XCTAssertEqual(host.draggingEntered(textDrag), [])
        XCTAssertFalse(host.composerView.isDropHighlighted)

        let fileDrag = MockPaneDraggingInfo(pasteboard: filePasteboard)
        XCTAssertEqual(host.draggingEntered(fileDrag), .copy)
        XCTAssertTrue(host.composerView.isDropHighlighted)
        XCTAssertEqual(host.composerView.overlayCardAnchorView.layer?.borderWidth, 1)
        XCTAssertEqual(host.composerView.completionAnchorView.layer?.borderWidth, 1.5)

        host.draggingExited(fileDrag)
        XCTAssertFalse(host.composerView.isDropHighlighted)
        XCTAssertEqual(host.composerView.completionAnchorView.layer?.borderWidth, 1)

        var focusRequested = false
        host.composerView.onFocusRequest = { focusRequested = true }

        XCTAssertEqual(host.draggingUpdated(fileDrag), .copy)
        XCTAssertTrue(host.composerView.isDropHighlighted)
        XCTAssertTrue(host.prepareForDragOperation(fileDrag))
        XCTAssertTrue(host.performDragOperation(fileDrag))
        XCTAssertFalse(host.composerView.isDropHighlighted)
        XCTAssertTrue(focusRequested)
        XCTAssertEqual(host.composerView.attachments.map(\.url), [fileURL.standardizedFileURL])
    }

    // MARK: - Model Persistence & Selection Resolution

    @MainActor
    func testLastUsedModelPersistsPerProviderAndResolvesSelection() {
        let suiteName = "Santty.LastUsedModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("santty-last-used-model-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = NativeAgentSettingsStore(
            defaults: defaults,
            installer: ManagedAdapterInstaller(baseDirectory: tempDir)
        )

        XCTAssertNil(store.lastUsedModelSelection(for: .antigravity))
        XCTAssertNil(store.lastUsedModelSelection(for: .codex))

        store.recordLastUsedModel("gemini-4-neon", reasoningEffort: "high", for: .antigravity)
        store.recordLastUsedModel("gpt-5.3-codex", reasoningEffort: "xhigh", for: .codex)

        XCTAssertEqual(
            store.lastUsedModelSelection(for: .antigravity),
            NativeAgentModelSelection(modelID: "gemini-4-neon", reasoningEffort: "high")
        )
        XCTAssertEqual(
            store.lastUsedModelSelection(for: .codex),
            NativeAgentModelSelection(modelID: "gpt-5.3-codex", reasoningEffort: "xhigh")
        )

        let reloaded = NativeAgentSettingsStore(
            defaults: defaults,
            installer: ManagedAdapterInstaller(baseDirectory: tempDir)
        )
        XCTAssertEqual(
            reloaded.lastUsedModelSelection(for: .antigravity),
            NativeAgentModelSelection(modelID: "gemini-4-neon", reasoningEffort: "high")
        )
        XCTAssertEqual(
            reloaded.lastUsedModelSelection(for: .codex),
            NativeAgentModelSelection(modelID: "gpt-5.3-codex", reasoningEffort: "xhigh")
        )

        // Removing a custom agent cleans up its remembered model entry.
        let customID = NativeAgentProviderID(rawValue: "custom-model-test")
        store.addCustomAgent(CustomACPAgentConfig(
            id: customID.rawValue,
            name: "Custom",
            executablePath: "/bin/echo",
            arguments: []
        ))
        store.recordLastUsedModel("custom-m1", reasoningEffort: nil, for: customID)
        XCTAssertEqual(
            store.lastUsedModelSelection(for: customID),
            NativeAgentModelSelection(modelID: "custom-m1", reasoningEffort: nil)
        )
        store.removeCustomAgent(id: customID.rawValue)
        XCTAssertNil(store.lastUsedModelSelection(for: customID))

        // Selection resolution against available models.
        let models: [NativeAgentModelInfo] = [
            NativeAgentModelInfo(
                id: "gemini-4-neon",
                displayName: "Gemini 4 Neon",
                reasoningOptions: [
                    .init(id: "medium", variantModelID: "gemini-4-neon-medium"),
                    .init(id: "high", variantModelID: "gemini-4-neon-high"),
                ],
                defaultReasoningID: "medium"
            ),
            NativeAgentModelInfo(
                id: "claude-sonnet",
                displayName: "Claude Sonnet",
                reasoningOptions: [],
                defaultReasoningID: nil
            ),
        ]

        let exact = NativeAgentModelInfo.resolveSelection(
            requestedModelID: "gemini-4-neon",
            requestedReasoningEffort: "HIGH",
            in: models
        )
        XCTAssertEqual(exact?.modelID, "gemini-4-neon")
        XCTAssertEqual(exact?.reasoningEffort, "high")

        let invalidEffort = NativeAgentModelInfo.resolveSelection(
            requestedModelID: "gemini-4-neon",
            requestedReasoningEffort: "xhigh",
            in: models
        )
        XCTAssertEqual(invalidEffort?.modelID, "gemini-4-neon")
        XCTAssertEqual(invalidEffort?.reasoningEffort, "medium")

        let legacyVariant = NativeAgentModelInfo.resolveSelection(
            requestedModelID: "gemini-4-neon-high",
            requestedReasoningEffort: nil,
            in: models
        )
        XCTAssertEqual(legacyVariant?.modelID, "gemini-4-neon")
        XCTAssertEqual(legacyVariant?.reasoningEffort, "high")

        let nonReasoning = NativeAgentModelInfo.resolveSelection(
            requestedModelID: "claude-sonnet",
            requestedReasoningEffort: "high",
            in: models
        )
        XCTAssertEqual(nonReasoning?.modelID, "claude-sonnet")
        XCTAssertNil(nonReasoning?.reasoningEffort)

        XCTAssertNil(NativeAgentModelInfo.resolveSelection(
            requestedModelID: "removed-model",
            requestedReasoningEffort: "high",
            in: models
        ))

        let emptyListPassthrough = NativeAgentModelInfo.resolveSelection(
            requestedModelID: "custom-model",
            requestedReasoningEffort: "low",
            in: []
        )
        XCTAssertEqual(emptyListPassthrough?.modelID, "custom-model")
        XCTAssertEqual(emptyListPassthrough?.reasoningEffort, "low")
    }

    @MainActor
    func testLastUsedPermissionModePersistenceAndPaneControllerInheritance() async throws {
        let suiteName = "Santty.LastUsedPermissionModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("santty-last-used-perm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let store = NativeAgentSettingsStore(
            defaults: defaults,
            installer: ManagedAdapterInstaller(baseDirectory: tempDir)
        )

        // Fresh store defaults to `.ask`.
        XCTAssertNil(store.lastUsedPermissionMode)
        XCTAssertNil(store.lastUsedPermissionMode(for: .antigravity))
        XCTAssertEqual(store.resolvedDefaultPermissionMode(for: .antigravity), .ask)

        // Recording for Antigravity persists both per-provider and global fallback.
        store.recordLastUsedPermissionMode(.auto, for: .antigravity)
        XCTAssertEqual(store.lastUsedPermissionMode, .auto)
        XCTAssertEqual(store.lastUsedPermissionMode(for: .antigravity), .auto)
        XCTAssertEqual(store.resolvedDefaultPermissionMode(for: .antigravity), .auto)
        XCTAssertEqual(store.resolvedDefaultPermissionMode(for: .codex), .auto)

        // Recording a different mode for Codex preserves Antigravity's saved mode.
        store.recordLastUsedPermissionMode(.autoEdit, for: .codex)
        XCTAssertEqual(store.resolvedDefaultPermissionMode(for: .antigravity), .auto)
        XCTAssertEqual(store.resolvedDefaultPermissionMode(for: .codex), .autoEdit)
        XCTAssertEqual(store.resolvedDefaultPermissionMode(for: .opencode), .autoEdit)

        // Reloading from UserDefaults restores persisted modes.
        let reloaded = NativeAgentSettingsStore(
            defaults: defaults,
            installer: ManagedAdapterInstaller(baseDirectory: tempDir)
        )
        XCTAssertEqual(reloaded.lastUsedPermissionMode, .autoEdit)
        XCTAssertEqual(reloaded.resolvedDefaultPermissionMode(for: .antigravity), .auto)
        XCTAssertEqual(reloaded.resolvedDefaultPermissionMode(for: .codex), .autoEdit)

        // Removing a custom agent cleans up its per-provider permission mode entry.
        let customID = NativeAgentProviderID(rawValue: "custom-perm-test")
        reloaded.addCustomAgent(CustomACPAgentConfig(
            id: customID.rawValue,
            name: "Custom",
            executablePath: "/bin/echo",
            arguments: []
        ))
        reloaded.recordLastUsedPermissionMode(.fullAccess, for: customID)
        XCTAssertEqual(reloaded.lastUsedPermissionMode(for: customID), .fullAccess)
        reloaded.removeCustomAgent(id: customID.rawValue)
        XCTAssertNil(reloaded.lastUsedPermissionMode(for: customID))

        // Pane controller inherits the remembered mode and records user selections.
        let pane1 = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            settingsStore: reloaded,
            adapterFactory: { _ in nil }
        )
        XCTAssertEqual(pane1.state.permissionMode, .auto)

        pane1.selectPermissionMode(.fullAccess)
        XCTAssertEqual(reloaded.lastUsedPermissionMode(for: .antigravity), .fullAccess)

        let pane2 = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            settingsStore: reloaded,
            adapterFactory: { _ in nil }
        )
        XCTAssertEqual(pane2.state.permissionMode, .fullAccess)

        // Switching providers restores the target provider's remembered permission mode.
        await pane2.switchProviderAsync(to: .codex)
        XCTAssertEqual(pane2.state.permissionMode, .autoEdit)
    }

    @MainActor
    func testNewSessionNewPaneAndProviderSwitchRetainLastUsedModel() async throws {
        actor RecordingModelAdapter: AgentProviderAdapter {
            nonisolated let providerID: NativeAgentProviderID
            nonisolated let events: AsyncStream<AgentSessionEvent>
            private let continuation: AsyncStream<AgentSessionEvent>.Continuation
            private let models: [NativeAgentModelInfo]
            private let defaultModelID: String
            private let defaultReasoning: String?
            private(set) var startedRequests: [AgentSessionStartRequest] = []

            init(
                providerID: NativeAgentProviderID,
                models: [NativeAgentModelInfo],
                defaultModelID: String,
                defaultReasoning: String?
            ) {
                self.providerID = providerID
                self.models = models
                self.defaultModelID = defaultModelID
                self.defaultReasoning = defaultReasoning
                let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
                self.events = stream
                self.continuation = continuation
            }

            func startSession(_ request: AgentSessionStartRequest) async throws -> AgentSessionStartResult {
                startedRequests.append(request)
                let resolved = NativeAgentModelInfo.resolveSelection(
                    requestedModelID: request.modelID,
                    requestedReasoningEffort: request.reasoningEffort,
                    in: models
                )
                let selectedModel = resolved?.modelID ?? defaultModelID
                let selectedReasoning = resolved != nil ? resolved?.reasoningEffort : defaultReasoning
                let result = AgentSessionStartResult(
                    sessionID: "sess-\(providerID.rawValue)-\(startedRequests.count)",
                    serverName: "Mock",
                    serverVersion: "1.0",
                    capabilities: NativeAgentCapabilities(supportsResume: true, supportsModelSelection: true),
                    models: models,
                    selectedModelID: selectedModel,
                    selectedReasoningEffort: selectedReasoning
                )
                continuation.yield(.sessionReady(
                    sessionID: result.sessionID,
                    serverName: result.serverName,
                    serverVersion: result.serverVersion,
                    capabilities: result.capabilities,
                    models: result.models,
                    selectedModelID: result.selectedModelID,
                    selectedReasoningEffort: result.selectedReasoningEffort
                ))
                return result
            }

            func sendPrompt(_ request: AgentPromptRequest) async throws {}
            func cancelTurn() async throws {}
            func respondToApproval(requestID: String, decision: AgentApprovalDecision) async throws {}
            func setModel(_ modelID: String, reasoningEffort: String?) async throws {
                continuation.yield(.modelChanged(modelID: modelID, reasoningEffort: reasoningEffort))
            }
            func setPermissionMode(_ mode: NativeAgentPermissionMode) async throws {}
            func stop() async {
                continuation.finish()
            }
        }

        let suiteName = "Santty.RetainModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("santty-retain-model-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsStore = NativeAgentSettingsStore(
            defaults: defaults,
            installer: ManagedAdapterInstaller(baseDirectory: tempDir.appendingPathComponent("Adapters", isDirectory: true))
        )
        let threadStore = AgentThreadStore(baseDirectory: tempDir.appendingPathComponent("Threads", isDirectory: true))

        let agyModels = [
            NativeAgentModelInfo(
                id: "gemini-4-carbon",
                displayName: "Gemini 4 Carbon",
                reasoningOptions: [.init(id: "medium")],
                defaultReasoningID: "medium"
            ),
            NativeAgentModelInfo(
                id: "gemini-4-neon",
                displayName: "Gemini 4 Neon",
                reasoningOptions: [.init(id: "medium"), .init(id: "high")],
                defaultReasoningID: "medium"
            ),
        ]
        let codexModels = [
            NativeAgentModelInfo(
                id: "gpt-5.2-codex",
                displayName: "GPT-5.2 Codex",
                reasoningOptions: [.init(id: "medium"), .init(id: "high")],
                defaultReasoningID: "medium"
            ),
            NativeAgentModelInfo(
                id: "gpt-5.3-codex",
                displayName: "GPT-5.3 Codex",
                reasoningOptions: [.init(id: "high"), .init(id: "xhigh")],
                defaultReasoningID: "high"
            ),
        ]

        var createdAdapters: [RecordingModelAdapter] = []
        let factory: AgentSessionPaneController.AdapterFactory = { providerID in
            let adapter: RecordingModelAdapter
            switch providerID {
            case .codex:
                adapter = RecordingModelAdapter(
                    providerID: .codex,
                    models: codexModels,
                    defaultModelID: "gpt-5.2-codex",
                    defaultReasoning: "medium"
                )
            default:
                adapter = RecordingModelAdapter(
                    providerID: providerID,
                    models: agyModels,
                    defaultModelID: "gemini-4-carbon",
                    defaultReasoning: "medium"
                )
            }
            createdAdapters.append(adapter)
            return adapter
        }

        let pane = AgentSessionPaneController(
            providerID: .antigravity,
            workingDirectory: tempDir.path,
            threadStore: threadStore,
            settingsStore: settingsStore,
            adapterFactory: factory
        )
        pane.startIfNeeded()
        for _ in 0..<40 {
            if case .ready = pane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(pane.state.selectedModelID, "gemini-4-carbon")

        // User chooses a non-default model + reasoning.
        pane.selectModel("gemini-4-neon", reasoningEffort: "high")
        XCTAssertEqual(
            settingsStore.lastUsedModelSelection(for: .antigravity),
            NativeAgentModelSelection(modelID: "gemini-4-neon", reasoningEffort: "high")
        )

        // Starting a new conversation (/new) must keep the selected model instead of reverting to default.
        await pane.startNewSessionAsync(saveCurrent: false)
        for _ in 0..<40 {
            if case .ready = pane.state.connectionState { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterNewReq = await createdAdapters.last?.startedRequests.first
        XCTAssertEqual(afterNewReq?.modelID, "gemini-4-neon")
        XCTAssertEqual(afterNewReq?.reasoningEffort, "high")
        XCTAssertEqual(pane.state.selectedModelID, "gemini-4-neon")
        XCTAssertEqual(pane.state.selectedReasoningEffort, "high")

        // Switching to Codex (no saved Codex model yet) starts with Codex's default; selecting one persists for Codex.
        await pane.switchProviderAsync(to: .codex)
        let firstCodexReq = await createdAdapters.last?.startedRequests.first
        XCTAssertNil(firstCodexReq?.modelID)
        XCTAssertEqual(pane.state.selectedModelID, "gpt-5.2-codex")
        pane.selectModel("gpt-5.3-codex", reasoningEffort: "xhigh")

        // Switching back to Antigravity restores Antigravity's remembered model.
        await pane.switchProviderAsync(to: .antigravity)
        let backToAgyReq = await createdAdapters.last?.startedRequests.first
        XCTAssertEqual(backToAgyReq?.modelID, "gemini-4-neon")
        XCTAssertEqual(backToAgyReq?.reasoningEffort, "high")
        XCTAssertEqual(pane.state.selectedModelID, "gemini-4-neon")
        XCTAssertEqual(pane.state.selectedReasoningEffort, "high")

        // Creating a brand-new Agent Chat pane via WorkspaceViewController inherits the provider's remembered model.
        let workspace = WorkspaceViewController()
        workspace.nativeAgentSettingsStore = settingsStore
        workspace.nativeAgentAdapterFactoryForTesting = factory
        workspace.debugLoadForTesting()

        settingsStore.recordLastUsedProvider(.codex)
        workspace.newAgentSessionPane(nil)
        let newPane = try XCTUnwrap(workspace.debugFocusedAgentSessionPaneController)
        XCTAssertEqual(newPane.providerID, .codex)
        XCTAssertEqual(newPane.restorationSnapshot.modelID, "gpt-5.3-codex")
        XCTAssertEqual(newPane.restorationSnapshot.reasoningEffort, "xhigh")

        try await pane.closeHandle.finish(.terminate)
        try await newPane.closeHandle.finish(.terminate)
    }

    func testAdaptersApplyAvailableModelAndFallbackWhenRememberedModelIsMissing() async throws {
        final class InlineTestTransport: AgentLineTransport, @unchecked Sendable {
            let incomingLines: AsyncStream<Data>
            private let continuation: AsyncStream<Data>.Continuation
            private let lock = NSLock()
            private var sentJSONs: [[String: Any]] = []
            private var onSend: (@Sendable ([String: Any]) -> Void)?

            init() {
                let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
                self.incomingLines = stream
                self.continuation = continuation
            }

            func setOnSend(_ handler: @escaping @Sendable ([String: Any]) -> Void) {
                lock.withLock { onSend = handler }
            }

            func push(_ object: [String: Any]) {
                if let data = try? JSONSerialization.data(withJSONObject: object) {
                    continuation.yield(data)
                }
            }

            func recordedSent() -> [[String: Any]] {
                lock.withLock { sentJSONs }
            }

            func sendLine(_ line: Data) async throws {
                let obj = (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? [:]
                let handler = lock.withLock { () -> (@Sendable ([String: Any]) -> Void)? in
                    sentJSONs.append(obj)
                    return onSend
                }
                handler?(obj)
            }

            func recentStderr() async -> String { "" }
            func close() async { continuation.finish() }
        }

        // 1. ACPAdapter: unavailable remembered model should NOT call session/set_model and must return backend default.
        let acpMissingTransport = InlineTestTransport()
        acpMissingTransport.setOnSend { [weak acpMissingTransport] obj in
            guard let id = obj["id"], let method = obj["method"] as? String else { return }
            switch method {
            case "initialize":
                acpMissingTransport?.push([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["protocolVersion": 1, "agentCapabilities": [:]],
                ])
            case "session/new":
                acpMissingTransport?.push([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "sessionId": "acp-s1",
                        "models": [
                            "currentModelId": "gemini-4-carbon-medium",
                            "availableModels": [
                                ["modelId": "gemini-4-carbon-medium", "name": "Gemini 4 Carbon (Medium)"],
                                ["modelId": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"],
                            ],
                        ],
                    ],
                ])
            default:
                break
            }
        }
        let acpMissing = ACPAdapter(providerID: .antigravity) { _ in acpMissingTransport }
        let acpMissingResult = try await acpMissing.startSession(.init(
            workingDirectory: "/tmp",
            modelID: "deprecated-model",
            reasoningEffort: "high"
        ))
        XCTAssertEqual(acpMissingResult.selectedModelID, "gemini-4-carbon")
        XCTAssertEqual(acpMissingResult.selectedReasoningEffort, "medium")
        XCTAssertFalse(acpMissingTransport.recordedSent().contains { ($0["method"] as? String) == "session/set_model" })
        await acpMissing.stop()

        // 2. ACPAdapter: valid remembered model calls session/set_model with the wire variant ID.
        let acpValidTransport = InlineTestTransport()
        acpValidTransport.setOnSend { [weak acpValidTransport] obj in
            guard let id = obj["id"], let method = obj["method"] as? String else { return }
            switch method {
            case "initialize":
                acpValidTransport?.push([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["protocolVersion": 1, "agentCapabilities": [:]],
                ])
            case "session/new":
                acpValidTransport?.push([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "sessionId": "acp-s2",
                        "models": [
                            "currentModelId": "gemini-4-carbon-medium",
                            "availableModels": [
                                ["modelId": "gemini-4-carbon-medium", "name": "Gemini 4 Carbon (Medium)"],
                                ["modelId": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"],
                            ],
                        ],
                    ],
                ])
            case "session/set_model":
                acpValidTransport?.push(["jsonrpc": "2.0", "id": id, "result": [:]])
            default:
                break
            }
        }
        let acpValid = ACPAdapter(providerID: .antigravity) { _ in acpValidTransport }
        let acpValidResult = try await acpValid.startSession(.init(
            workingDirectory: "/tmp",
            modelID: "gemini-4-neon",
            reasoningEffort: "high"
        ))
        XCTAssertEqual(acpValidResult.selectedModelID, "gemini-4-neon")
        XCTAssertEqual(acpValidResult.selectedReasoningEffort, "high")
        let setModelCall = acpValidTransport.recordedSent().first { ($0["method"] as? String) == "session/set_model" }
        XCTAssertEqual((setModelCall?["params"] as? [String: Any])?["modelId"] as? String, "gemini-4-neon-high")
        await acpValid.stop()

        // 3. CodexAppServerAdapter: unavailable remembered model falls back to isDefault model cleanly.
        let codexTransport = InlineTestTransport()
        codexTransport.setOnSend { [weak codexTransport] obj in
            guard let id = obj["id"], let method = obj["method"] as? String else { return }
            switch method {
            case "initialize":
                codexTransport?.push(["jsonrpc": "2.0", "id": id, "result": ["version": "0.1"]])
            case "model/list":
                codexTransport?.push([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "data": [
                            [
                                "id": "gpt-5.2-codex",
                                "displayName": "GPT-5.2 Codex",
                                "isDefault": true,
                                "defaultReasoningEffort": "medium",
                                "supportedReasoningEfforts": [
                                    ["reasoningEffort": "medium"],
                                    ["reasoningEffort": "high"],
                                ],
                            ],
                        ],
                    ],
                ])
            case "thread/start":
                codexTransport?.push(["jsonrpc": "2.0", "id": id, "result": ["thread": ["id": "codex-t1"]]])
            case "skills/list":
                codexTransport?.push(["jsonrpc": "2.0", "id": id, "result": ["data": []]])
            default:
                break
            }
        }
        let codexAdapter = CodexAppServerAdapter { _ in codexTransport }
        let codexResult = try await codexAdapter.startSession(.init(
            workingDirectory: "/tmp",
            modelID: "removed-codex-model",
            reasoningEffort: "xhigh"
        ))
        XCTAssertEqual(codexResult.selectedModelID, "gpt-5.2-codex")
        XCTAssertEqual(codexResult.selectedReasoningEffort, "medium")
        let threadStart = codexTransport.recordedSent().first { ($0["method"] as? String) == "thread/start" }
        XCTAssertEqual((threadStart?["params"] as? [String: Any])?["model"] as? String, "gpt-5.2-codex")
        await codexAdapter.stop()
    }

    @MainActor
    func testComposerAndPaletteAreSeparateCardsWithMatchingSurfaceAndAnimations() async throws {
        let host = AgentSessionHostView(frame: NSRect(x: 0, y: 0, width: 920, height: 640))
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        let state = AgentThreadState(providerID: .codex, workingDirectory: "/tmp")
        host.composerView.update(state: state)
        host.layoutSubtreeIfNeeded()

        let composer = host.composerView
        let composerCard = composer.composerCardAnchorView
        let overlayCard = composer.overlayCardAnchorView
        let restingHeight = composer.frame.height
        let restingComposerRectInHost = host.convert(composerCard.bounds, from: composerCard)

        // Resting state: only the Composer card is visible; overlay card is hidden and separated.
        XCTAssertFalse(composer.hasOverlayContent)
        XCTAssertFalse(composer.isOverlayCardVisible)
        XCTAssertFalse(composerCard.isDescendant(of: overlayCard))
        XCTAssertFalse(overlayCard.isDescendant(of: composerCard))
        XCTAssertEqual(composerCard.layer?.cornerRadius, AgentComposerView.cardCornerRadius)
        XCTAssertEqual(overlayCard.layer?.cornerRadius, AgentComposerView.cardCornerRadius)
        XCTAssertEqual(composerCard.layer?.borderColor, overlayCard.layer?.borderColor)

        // Showing Composer Palette reveals the separate overlay card 8pt above Composer without moving Composer.
        composer.showCommandPalette(page: AgentSessionsPalettePage.emptyPlaceholder())
        XCTAssertTrue(composer.hasOverlayContent)
        XCTAssertTrue(composer.isOverlayCardVisible)
        XCTAssertFalse(composer.embeddedCommandPaletteView.isHidden)
        XCTAssertGreaterThan(composer.frame.height, restingHeight + 120)

        let expandedComposerRectInHost = host.convert(composerCard.bounds, from: composerCard)
        let overlayRectInHost = host.convert(overlayCard.bounds, from: overlayCard)
        XCTAssertEqual(expandedComposerRectInHost.minX, restingComposerRectInHost.minX, accuracy: 0.5)
        XCTAssertEqual(expandedComposerRectInHost.minY, restingComposerRectInHost.minY, accuracy: 0.5)
        XCTAssertEqual(expandedComposerRectInHost.width, restingComposerRectInHost.width, accuracy: 0.5)
        XCTAssertEqual(expandedComposerRectInHost.height, restingComposerRectInHost.height, accuracy: 0.5)
        XCTAssertEqual(
            expandedComposerRectInHost.minY - overlayRectInHost.maxY,
            AgentComposerView.overlaySpacing,
            accuracy: 0.5,
            "Palette card should float cleanly above Composer with a dedicated gap"
        )

        // Transparent gap between Palette and Composer passes hit-testing through to timeline.
        let gapPointInHost = NSPoint(
            x: overlayRectInHost.midX,
            y: overlayRectInHost.maxY + AgentComposerView.overlaySpacing / 2
        )
        XCTAssertNil(composer.hitTest(gapPointInHost))

        // Rapid close and reopen should settle cleanly without lingering snapshot layers or broken opacity.
        composer.hideCommandPalette()
        XCTAssertFalse(composer.hasOverlayContent)
        XCTAssertFalse(composer.isOverlayCardVisible)
        XCTAssertTrue(composer.embeddedCommandPaletteView.isHidden)
        XCTAssertEqual(composer.frame.height, restingHeight, accuracy: 0.5)

        composer.showCommandPalette(page: AgentSessionsPalettePage.emptyPlaceholder())
        XCTAssertTrue(composer.hasOverlayContent)
        XCTAssertTrue(composer.isOverlayCardVisible)

        try await Task.sleep(for: .milliseconds(280))
        XCTAssertEqual(composer.embeddedCommandPaletteView.alphaValue, 1, accuracy: 0.01)

        composer.hideCommandPalette()
        try await Task.sleep(for: .milliseconds(240))
        XCTAssertFalse(composer.hasOverlayContent)
        XCTAssertFalse(composer.isOverlayCardVisible)
        let finalComposerRectInHost = host.convert(composerCard.bounds, from: composerCard)
        XCTAssertEqual(finalComposerRectInHost.minY, restingComposerRectInHost.minY, accuracy: 0.5)
        XCTAssertEqual(finalComposerRectInHost.height, restingComposerRectInHost.height, accuracy: 0.5)
    }
}
