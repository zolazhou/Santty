import Foundation

/// Lightweight local `SKILL.md` name resolver used to classify ACP `available_commands_update`
/// entries whose wire schema does not carry a `kind`/`source` discriminator.
public enum LocalSkillNameIndex {
    /// Discovers installed skill names (lowercased) across workspace-local and standard user
    /// skill directories, following symlinked skill folders and reading `SKILL.md` frontmatter `name`.
    public static func discoverSkillNames(
        workingDirectory: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        additionalSkillRoots: [URL] = []
    ) -> Set<String> {
        var skillRoots: [URL] = additionalSkillRoots
        var pluginRoots: [URL] = []

        if let workingDirectory, !workingDirectory.isEmpty {
            let cwdURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
            skillRoots.append(contentsOf: [
                cwdURL.appendingPathComponent(".agents/skills", isDirectory: true),
                cwdURL.appendingPathComponent(".claude/skills", isDirectory: true),
                cwdURL.appendingPathComponent(".gemini/skills", isDirectory: true),
                cwdURL.appendingPathComponent(".codex/skills", isDirectory: true),
                cwdURL.appendingPathComponent(".opencode/skills", isDirectory: true),
                cwdURL.appendingPathComponent(".pi/skills", isDirectory: true),
            ])
        }

        skillRoots.append(contentsOf: [
            homeDirectory.appendingPathComponent(".agents/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/config/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/antigravity-cli/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".gemini/antigravity-cli/builtin/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".claude/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".codex/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".pi/agent/skills", isDirectory: true),
            homeDirectory.appendingPathComponent(".config/opencode/skills", isDirectory: true),
        ])

        pluginRoots.append(contentsOf: [
            homeDirectory.appendingPathComponent(".gemini/config/plugins", isDirectory: true),
            homeDirectory.appendingPathComponent(".claude/plugins", isDirectory: true),
        ])

        let fm = FileManager.default
        for pluginRoot in pluginRoots {
            guard let children = try? fm.contentsOfDirectory(
                at: pluginRoot,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for pluginDir in children {
                let skillsDir = pluginDir.resolvingSymlinksInPath().appendingPathComponent("skills", isDirectory: true)
                skillRoots.append(skillsDir)
            }
        }

        var names = Set<String>()
        for root in skillRoots {
            collectSkillNames(in: root, into: &names, fileManager: fm)
        }
        return names
    }

    private static func collectSkillNames(
        in root: URL,
        into names: inout Set<String>,
        fileManager fm: FileManager
    ) {
        let resolvedRoot = root.resolvingSymlinksInPath()
        guard let entries = try? fm.contentsOfDirectory(
            at: resolvedRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        for entry in entries {
            let resolvedEntry = entry.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolvedEntry.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let skillFile = resolvedEntry.appendingPathComponent("SKILL.md", isDirectory: false)
            guard fm.fileExists(atPath: skillFile.path) else { continue }

            let folderName = entry.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !folderName.isEmpty {
                names.insert(folderName)
            }
            let resolvedFolderName = resolvedEntry.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !resolvedFolderName.isEmpty {
                names.insert(resolvedFolderName)
            }
            if let frontmatterName = parseFrontmatterName(from: skillFile) {
                names.insert(frontmatterName.lowercased())
            }
        }
    }

    /// Extracts `name:` from YAML frontmatter (`--- ... ---`) at the top of `SKILL.md`.
    public static func parseFrontmatterName(from fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 2048),
              let content = String(data: data, encoding: .utf8)
        else { return nil }
        return parseFrontmatterName(fromContent: content)
    }

    public static func parseFrontmatterName(fromContent content: String) -> String? {
        let lines = content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let first = lines.first,
              first.trimmingCharacters(in: .whitespaces) == "---"
        else { return nil }

        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                break
            }
            if trimmed.lowercased().hasPrefix("name:") {
                let rawValue = trimmed.dropFirst("name:".count)
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return rawValue.isEmpty ? nil : rawValue
            }
        }
        return nil
    }
}
