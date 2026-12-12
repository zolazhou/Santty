import Foundation

/// Source-control hosting integration via installed `gh` (GitHub) and `glab` (GitLab) CLIs.
/// Executes directly on the target host (local macOS or remote Linux `santtyd`).
public enum GitChangeRequestProvider {
    private static let githubTemplatePaths = [
        ".github/pull_request_template.md",
        ".github/PULL_REQUEST_TEMPLATE.md",
        "docs/pull_request_template.md",
        "pull_request_template.md",
        "PULL_REQUEST_TEMPLATE.md",
    ]

    private static let gitlabTemplatePaths = [
        ".gitlab/merge_request_templates/Default.md",
        ".gitlab/merge_request_templates/default.md",
    ]

    public static func detectHostKind(
        in workingDirectory: String,
        remoteName: String? = nil
    ) async -> GitChangeRequestHostKind? {
        let resolvedRemote: String?
        if let remoteName {
            resolvedRemote = remoteName
        } else {
            resolvedRemote = await GitVcsEngine.resolvePrimaryRemoteName(in: workingDirectory)
        }
        guard let remote = resolvedRemote else { return nil }
        guard let urlRes = try? await GitProcessRunner.runGit(
            ["remote", "get-url", remote],
            workingDirectory: workingDirectory,
            timeoutSeconds: 10
        ), urlRes.exitCode == 0 else {
            return nil
        }
        let url = urlRes.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if url.contains("gitlab") {
            return .gitlab
        }
        if url.contains("github") {
            return .github
        }
        // Check installed CLI as fallback for self-hosted GitHub Enterprise / GitLab instances.
        if (try? LoginShellEnvironment.resolveExecutable(named: "gh")) != nil {
            return .github
        }
        if (try? LoginShellEnvironment.resolveExecutable(named: "glab")) != nil {
            return .gitlab
        }
        return nil
    }

    public static func readChangeRequestTemplate(
        in workingDirectory: String,
        hostKind: GitChangeRequestHostKind,
        treeish: String
    ) async -> String? {
        let candidates = hostKind == .gitlab ? gitlabTemplatePaths : githubTemplatePaths
        for candidate in candidates {
            if let result = try? await GitProcessRunner.runGit(
                ["show", "\(treeish):\(candidate)"],
                workingDirectory: workingDirectory,
                timeoutSeconds: 10,
                maxStdoutBytes: 32_000
            ), result.exitCode == 0 {
                let text = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
            // Fall back to working tree file if treeish doesn't contain it yet.
            let fullPath = URL(fileURLWithPath: workingDirectory).appendingPathComponent(candidate).path
            if let data = FileManager.default.contents(atPath: fullPath),
               data.count <= 32_000,
               let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
        }
        return nil
    }

    public static func findOpenChangeRequest(
        in workingDirectory: String,
        hostKind: GitChangeRequestHostKind,
        headBranch: String,
        baseBranch: String? = nil,
        cliOverridePath: String? = nil
    ) async -> GitPullRequestSummary? {
        switch hostKind {
        case .github:
            return await findOpenGitHubPR(
                in: workingDirectory,
                headBranch: headBranch,
                baseBranch: baseBranch,
                cliOverridePath: cliOverridePath
            )
        case .gitlab:
            return await findOpenGitLabMR(
                in: workingDirectory,
                headBranch: headBranch,
                baseBranch: baseBranch,
                cliOverridePath: cliOverridePath
            )
        }
    }

    public static func createChangeRequest(
        in workingDirectory: String,
        hostKind: GitChangeRequestHostKind,
        baseBranch: String,
        headBranch: String,
        title: String,
        body: String,
        cliOverridePath: String? = nil
    ) async throws -> GitPullRequestSummary {
        let cliName = hostKind == .github ? "gh" : "glab"
        let resolved: (url: URL, environment: [String: String])
        do {
            resolved = try LoginShellEnvironment.resolveExecutable(named: cliName, overridePath: cliOverridePath)
        } catch {
            throw GitWorkflowError(
                .cliNotInstalled,
                "\(cliName) CLI is required to create a \(hostKind.singularLabel) but was not found on PATH."
            )
        }

        let bodyFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("santty-pr-body-\(UUID().uuidString).md")
        try body.write(to: bodyFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        let args: [String]
        switch hostKind {
        case .github:
            args = [
                "pr", "create",
                "--base", baseBranch,
                "--head", headBranch,
                "--title", title,
                "--body-file", bodyFile.path,
            ]
        case .gitlab:
            args = [
                "mr", "create",
                "--target-branch", baseBranch,
                "--source-branch", headBranch,
                "--title", title,
                "--description", body,
                "--yes",
            ]
        }

        let result = try await GitProcessRunner.run(
            executableURL: resolved.url,
            arguments: args,
            workingDirectory: workingDirectory,
            environment: resolved.environment,
            timeoutSeconds: 120
        )
        guard result.exitCode == 0 else {
            let detail = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitWorkflowError(
                .commandFailed,
                !detail.isEmpty ? detail : (!fallback.isEmpty ? fallback : "Failed to create \(hostKind.singularLabel).")
            )
        }

        // Best-effort lookup to obtain PR number and canonical metadata.
        if let created = await findOpenChangeRequest(
            in: workingDirectory,
            hostKind: hostKind,
            headBranch: headBranch,
            baseBranch: baseBranch,
            cliOverridePath: cliOverridePath
        ) {
            return created
        }

        // Parse URL from stdout if lookup didn't return metadata immediately.
        let url = extractFirstURL(from: result.stdoutText) ?? extractFirstURL(from: result.stderrText) ?? ""
        let number = extractPRNumber(from: url) ?? 0
        return GitPullRequestSummary(
            number: number,
            title: title,
            url: url,
            baseBranch: baseBranch,
            headBranch: headBranch,
            hostKind: hostKind
        )
    }

    // MARK: - GitHub / GitLab Lookup Helpers

    private struct GitHubPRItem: Decodable {
        let number: Int
        let title: String
        let url: String
        let baseRefName: String
        let headRefName: String
    }

    private static func findOpenGitHubPR(
        in workingDirectory: String,
        headBranch: String,
        baseBranch: String?,
        cliOverridePath: String?
    ) async -> GitPullRequestSummary? {
        guard let resolved = try? LoginShellEnvironment.resolveExecutable(named: "gh", overridePath: cliOverridePath) else {
            return nil
        }
        var args = [
            "pr", "list",
            "--state", "open",
            "--head", headBranch,
            "--json", "number,title,url,baseRefName,headRefName",
            "--limit", "5",
        ]
        if let baseBranch {
            args.append(contentsOf: ["--base", baseBranch])
        }
        guard let result = try? await GitProcessRunner.run(
            executableURL: resolved.url,
            arguments: args,
            workingDirectory: workingDirectory,
            environment: resolved.environment,
            timeoutSeconds: 20
        ), result.exitCode == 0,
        let items = try? JSONDecoder().decode([GitHubPRItem].self, from: result.stdoutData),
        let first = items.first else {
            return nil
        }
        return GitPullRequestSummary(
            number: first.number,
            title: first.title,
            url: first.url,
            baseBranch: first.baseRefName,
            headBranch: first.headRefName,
            hostKind: .github
        )
    }

    private struct GitLabMRItem: Decodable {
        let iid: Int
        let title: String
        let web_url: String
        let target_branch: String
        let source_branch: String
    }

    private static func findOpenGitLabMR(
        in workingDirectory: String,
        headBranch: String,
        baseBranch: String?,
        cliOverridePath: String?
    ) async -> GitPullRequestSummary? {
        guard let resolved = try? LoginShellEnvironment.resolveExecutable(named: "glab", overridePath: cliOverridePath) else {
            return nil
        }
        var args = [
            "mr", "list",
            "--source-branch", headBranch,
            "--output", "json",
        ]
        if let baseBranch {
            args.append(contentsOf: ["--target-branch", baseBranch])
        }
        guard let result = try? await GitProcessRunner.run(
            executableURL: resolved.url,
            arguments: args,
            workingDirectory: workingDirectory,
            environment: resolved.environment,
            timeoutSeconds: 20
        ), result.exitCode == 0,
        let items = try? JSONDecoder().decode([GitLabMRItem].self, from: result.stdoutData),
        let first = items.first else {
            return nil
        }
        return GitPullRequestSummary(
            number: first.iid,
            title: first.title,
            url: first.web_url,
            baseBranch: first.target_branch,
            headBranch: first.source_branch,
            hostKind: .gitlab
        )
    }

    private static func extractFirstURL(from text: String) -> String? {
        let pattern = #"https?://[^\s]+"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return String(text[range])
    }

    private static func extractPRNumber(from url: String) -> Int? {
        let pattern = #"/(?:pull|merge_requests)/(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: url, range: NSRange(url.startIndex..<url.endIndex, in: url)),
              let range = Range(match.range(at: 1), in: url)
        else {
            return nil
        }
        return Int(url[range])
    }
}
