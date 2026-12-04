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
        // Emails must NOT trigger `@` mention
        XCTAssertNil(AgentComposerTrigger.detect(in: "user@example.com", cursorUTF16Location: 16))
        // Completed mention followed by space dismisses trigger
        XCTAssertNil(AgentComposerTrigger.detect(in: "@App.swift ", cursorUTF16Location: 11))

        XCTAssertEqual(
            AgentComposerTrigger.detect(in: "/mod", cursorUTF16Location: 4),
            .slashCommand(tokenRange: NSRange(location: 0, length: 4), query: "mod")
        )
        XCTAssertNil(AgentComposerTrigger.detect(in: "open /tmp/file", cursorUTF16Location: 14))
        XCTAssertNil(AgentComposerTrigger.detect(in: "/model arg", cursorUTF16Location: 10))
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
    }
}
