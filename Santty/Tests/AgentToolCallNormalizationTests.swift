import AppKit
import Foundation
import XCTest
@testable import Santty

final class AgentToolCallNormalizationTests: XCTestCase {

    // MARK: - Shell Launcher Unwrapping & POSIX Quote Handling

    func testUnwrapsZshLoginCommandWithAdjacentQuoteConcatenation() {
        let raw = #"/bin/zsh -lc "rtk git status --short && rtk sed -n '1,465p' 'src/routes/admin/"'$resource.tsx'"'""#
        let normalized = AgentShellCommandNormalizer.normalize(raw)

        XCTAssertTrue(normalized.didUnwrapShell)
        XCTAssertEqual(
            normalized.displayCommand,
            "rtk git status --short && rtk sed -n '1,465p' 'src/routes/admin/$resource.tsx'"
        )
        XCTAssertEqual(normalized.primaryExecutable, "git")
        XCTAssertEqual(normalized.wrapperChain, ["rtk"])
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: normalized), .git)
    }

    func testUnwrapsVariousShellWrappersAndNestedShells() {
        let bashCmd = AgentShellCommandNormalizer.normalize(#"/bin/bash -c 'python3 scripts/export.py --all'"#)
        XCTAssertTrue(bashCmd.didUnwrapShell)
        XCTAssertEqual(bashCmd.displayCommand, "python3 scripts/export.py --all")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: bashCmd), .python)

        let envBash = AgentShellCommandNormalizer.normalize(#"/usr/bin/env bash -euo pipefail -c "node dist/index.js""#)
        XCTAssertTrue(envBash.didUnwrapShell)
        XCTAssertEqual(envBash.displayCommand, "node dist/index.js")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: envBash), .node)

        let nested = AgentShellCommandNormalizer.normalize(#"sh -c 'zsh -lc "cargo test --workspace"'"#)
        XCTAssertTrue(nested.didUnwrapShell)
        XCTAssertEqual(nested.displayCommand, "cargo test --workspace")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: nested), .rust)

        let argvWrapped = AgentShellCommandNormalizer.normalize(argv: ["/bin/zsh", "-lc", "swift test --filter Foo"])
        XCTAssertTrue(argvWrapped.didUnwrapShell)
        XCTAssertEqual(argvWrapped.displayCommand, "swift test --filter Foo")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: argvWrapped), .swift)
    }

    func testStripsLeadingSetupBoilerplateForDisplayAndPreservesRawCommand() {
        let raw = #"/bin/zsh -lc "cd /Users/zola/repo && python3 scripts/train.py --epochs 5""#
        let normalized = AgentShellCommandNormalizer.normalize(raw)

        XCTAssertEqual(normalized.displayCommand, "python3 scripts/train.py --epochs 5")
        XCTAssertEqual(normalized.rawCommand, raw)
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: normalized), .python)

        let chainedSetup = AgentShellCommandNormalizer.normalize(
            "set -euo pipefail && cd /repo && source .venv/bin/activate && pytest tests/unit"
        )
        XCTAssertEqual(chainedSetup.displayCommand, "pytest tests/unit")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: chainedSetup), .python)

        let subshell = AgentShellCommandNormalizer.normalize("(cd web && pnpm vitest run)")
        XCTAssertEqual(subshell.displayCommand, "pnpm vitest run")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: subshell), .vitest)

        // Standalone `cd` with no following command is kept as-is.
        let cdOnly = AgentShellCommandNormalizer.normalize("cd /Users/zola/repo")
        XCTAssertEqual(cdOnly.displayCommand, "cd /Users/zola/repo")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: cdOnly), .terminal)
    }

    func testStrategyAFirstMeaningfulSegmentAndWrapperPeeling() {
        // Screenshot row 2: `rtk cat ... && rtk sed ... && rtk rg ...` -> first meaningful cmd is `cat` -> `.terminal`
        let catThenRg = AgentShellCommandNormalizer.normalize(
            #"/bin/zsh -lc "rtk cat /Users/zola/.codex/RTK.md && rtk sed -n '1,110p' SKILL.md && rtk rg -n 'Model'""#
        )
        XCTAssertEqual(
            catThenRg.displayCommand,
            "rtk cat /Users/zola/.codex/RTK.md && rtk sed -n '1,110p' SKILL.md && rtk rg -n 'Model'"
        )
        XCTAssertEqual(catThenRg.primaryExecutable, "cat")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: catThenRg), .terminal)

        // `rtk rg` as first segment -> `.search`
        let rtkRg = AgentShellCommandNormalizer.normalize("rtk rg -n 'OrderHistory' src/")
        XCTAssertEqual(rtkRg.primaryExecutable, "rg")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: rtkRg), .search)

        // `rtk gain` internal subcommand -> `.terminal`
        let rtkGain = AgentShellCommandNormalizer.normalize("rtk gain")
        XCTAssertEqual(rtkGain.primaryExecutable, "rtk")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: rtkGain), .terminal)

        // Various wrappers & runtimes
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("rtk python3.12 -m pytest")),
            .python
        )
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("uv run custom-cli --flag")),
            .python
        )
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("sudo timeout 30 NODE_ENV=prod node server.mjs 2>&1 | tee log.txt")),
            .node
        )
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("npx -y tsx scripts/seed.ts")),
            .typescript
        )
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("mise exec -- swift test")),
            .swift
        )
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("./scripts/migrate.py --dry-run")),
            .python
        )
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("docker compose up -d")),
            .docker
        )
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("psql -c 'SELECT 1'")),
            .database
        )
        XCTAssertEqual(
            AgentToolCallClassifier.iconKind(for: AgentShellCommandNormalizer.normalize("curl -sSL https://example.com")),
            .web
        )
    }

    func testHeredocAndTruncatedStreamingCommandsStayResilient() {
        let heredoc = """
        /bin/zsh -lc "python3 - <<'PY'
        import json
        print(json.dumps({'ok': True}))
        PY"
        """
        let parsedHeredoc = AgentShellCommandNormalizer.normalize(heredoc)
        XCTAssertEqual(parsedHeredoc.displayCommand, "python3 - <<'PY' …")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: parsedHeredoc), .python)

        // Unclosed quote during streaming does not crash or return empty.
        let truncated = AgentShellCommandNormalizer.normalize(#"/bin/zsh -lc "rtk git diff --stat"#)
        XCTAssertEqual(truncated.displayCommand, "rtk git diff --stat")
        XCTAssertEqual(AgentToolCallClassifier.iconKind(for: truncated), .git)
    }

    // MARK: - MCP Ingestion & Fallback Detection

    func testMCPToolCallsAcrossProvidersAndLegacyPersistence() {
        // Codex `mcpToolCall`
        let codexItem: AgentJSONValue = .object([
            "id": .string("mcp-1"),
            "type": .string("mcpToolCall"),
            "server": .string("heroui-pro"),
            "tool": .string("get_component_docs"),
            "status": .string("completed"),
            "arguments": .object(["component": .string("Table")]),
        ])
        let codexSnap = CodexAppServerProtocol.parseToolCall(from: codexItem, fallbackStatus: .completed)
        XCTAssertEqual(codexSnap?.kind, .mcp)
        XCTAssertEqual(codexSnap?.title, "heroui-pro/get_component_docs")

        if let codexSnap {
            let pres = AgentToolCallPresentation.format(call: codexSnap)
            guard case let .action(verb, iconKind, summary, showShield, showChevron) = pres.style else {
                return XCTFail("Expected action presentation for MCP tool call")
            }
            XCTAssertEqual(verb, "Called")
            XCTAssertEqual(iconKind, .mcp)
            XCTAssertEqual(summary, "heroui-pro/get_component_docs")
            XCTAssertFalse(showShield)
            XCTAssertTrue(showChevron)
            XCTAssertEqual(AgentToolCallPresentation.presentContinuousHeadline(for: codexSnap), "Calling heroui-pro/get_component_docs")
        }

        // ACP `tool_call` with `mcp__server__tool` naming
        let acpParams: AgentJSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("acp-mcp-1"),
                "title": .string("mcp__github__create_issue"),
                "kind": .string("other"),
                "status": .string("in_progress"),
            ]),
        ])
        if case let .toolCallStarted(_, acpCall) = ACPProtocol.parseSessionUpdate(acpParams, activeTurnID: "t1") {
            XCTAssertEqual(acpCall.kind, .mcp)
            let pres = AgentToolCallPresentation.format(call: acpCall)
            guard case let .action(verb, iconKind, summary, _, _) = pres.style else {
                return XCTFail("Expected action style")
            }
            XCTAssertEqual(verb, "Calling")
            XCTAssertEqual(iconKind, .mcp)
            XCTAssertEqual(summary, "github/create_issue")
        } else {
            XCTFail("Expected toolCallStarted for ACP MCP call")
        }

        // Pi RPC explicit MCP naming
        XCTAssertEqual(PiRPCProtocol.toolKind(for: "mcp:context7/query-docs"), .mcp)
        XCTAssertEqual(PiRPCProtocol.toolKind(for: "mcp__linear__list_issues"), .mcp)

        // Legacy persisted Codex MCP call (`kind: .other`, `rawInput: nil`) still classifies as `.mcp`
        let legacyMCP = AgentToolCallSnapshot(
            id: "legacy-mcp",
            title: "heroui-pro/get_component_docs",
            kind: .other,
            status: .completed
        )
        let legacyPres = AgentToolCallPresentation.format(call: legacyMCP)
        guard case let .action(legacyVerb, legacyIcon, legacySummary, _, _) = legacyPres.style else {
            return XCTFail("Expected action style for legacy MCP call")
        }
        XCTAssertEqual(legacyVerb, "Called")
        XCTAssertEqual(legacyIcon, .mcp)
        XCTAssertEqual(legacySummary, "heroui-pro/get_component_docs")

        // File-like `.other` paths must NOT be misclassified as MCP
        let fileLikeOther = AgentToolCallSnapshot(
            id: "not-mcp",
            title: "src/index.ts",
            kind: .other,
            status: .completed
        )
        let fileLikePres = AgentToolCallPresentation.format(call: fileLikeOther)
        if case let .action(_, iconKind, _, _, _) = fileLikePres.style {
            XCTAssertNotEqual(iconKind, .mcp)
        }
    }

    // MARK: - Presentation & Vector Icon Rendering

    @MainActor
    func testActionIconRenderingAndAttributedRowLayout() {
        for iconKind in AgentToolIconKind.allActionCases {
            let img = AgentToolIconRenderer.image(for: iconKind, pointSize: 14)
            XCTAssertGreaterThan(img.size.width, 0, "Expected non-zero width for \(iconKind)")
            XCTAssertGreaterThan(img.size.height, 0, "Expected non-zero height for \(iconKind)")
        }

        let codexCmd = AgentToolCallSnapshot(
            id: "cmd-1",
            title: #"/bin/zsh -lc "cd /repo && python3 scripts/check.py""#,
            kind: .execute,
            status: .completed,
            rawInput: .object(["command": .string(#"/bin/zsh -lc "cd /repo && python3 scripts/check.py""#)])
        )
        let presentation = AgentToolCallPresentation.format(call: codexCmd)
        guard case let .action(verb, iconKind, summary, showShield, showChevron) = presentation.style else {
            return XCTFail("Expected action style")
        }
        XCTAssertEqual(verb, "Ran")
        XCTAssertEqual(iconKind, .python)
        XCTAssertEqual(summary, "python3 scripts/check.py")
        XCTAssertTrue(showShield)
        XCTAssertTrue(showChevron)
        XCTAssertEqual(presentation.toolTip, #"/bin/zsh -lc "cd /repo && python3 scripts/check.py""#)
        XCTAssertEqual(
            AgentToolCallPresentation.presentContinuousHeadline(for: codexCmd),
            "Running python3 scripts/check.py"
        )

        // Scheme A layout: attributed header contains verb, inline icon attachment, and normalized summary.
        let attributed = AgentActivityStepCellView.attributedHeaderTitle(
            for: presentation,
            isExpanded: false,
            typography: .default
        )
        XCTAssertTrue(attributed.string.contains("Ran"))
        XCTAssertTrue(attributed.string.contains("python3 scripts/check.py"))
        XCTAssertFalse(attributed.string.contains("/bin/zsh -lc"))
        XCTAssertFalse(attributed.string.contains("cd /repo"))

        var attachmentCount = 0
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
            if value is NSTextAttachment {
                attachmentCount += 1
            }
        }
        // 1 action icon + 1 shield + 1 disclosure chevron = 3 attachments
        XCTAssertEqual(attachmentCount, 3)
    }
}
