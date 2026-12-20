import Foundation
import SanttyAgentClient

// MARK: - Semantic File Icon Kind

enum AgentFileIconKind: String, CaseIterable, Sendable, Equatable, Hashable {
    case typescript
    case typescriptTest
    case react
    case javascript
    case javascriptTest
    case nodePackage
    case vite
    case vitest
    case docker
    case swift
    case vue
    case svelte
    case json
    case yaml
    case xml
    case svg
    case markdown
    case config
    case python
    case go
    case rust
    case shell
    case css
    case scss
    case html
    case sql
    case env
    case git
    case cFamily
    case java
    case kotlin
    case ruby
    case php
    case csharp
    case graphql
    case proto
    case image
    case pdf
    case archive
    case lock
    case text
    case folder
    case generic

    static func resolve(for filename: String) -> AgentFileIconKind {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("/") && trimmed != "/" {
            return .folder
        }

        let lower = (trimmed as NSString).lastPathComponent.lowercased()

        // Special config / tool filenames first
        if lower == "package.json" || lower == "package-lock.json" {
            return .nodePackage
        }
        if lower == "dockerfile"
            || lower.hasPrefix("dockerfile.")
            || lower.hasSuffix(".dockerfile")
            || lower == "containerfile"
            || lower == "docker-compose.yml"
            || lower == "docker-compose.yaml"
            || lower == "compose.yml"
            || lower == "compose.yaml"
            || lower == ".dockerignore"
        {
            return .docker
        }
        if lower.hasPrefix("vitest.config.") || lower == "vitest.workspace.ts" || lower == "vitest.workspace.js" {
            return .vitest
        }
        if lower.hasPrefix("vite.config.") {
            return .vite
        }
        if lower == ".env" || lower.hasPrefix(".env.") || lower == ".npmrc" {
            return .env
        }
        if lower == ".gitignore" || lower == ".gitattributes" || lower == ".gitmodules" || lower == ".gitconfig" {
            return .git
        }
        if lower.hasPrefix("tsconfig") && lower.hasSuffix(".json") {
            return .typescript
        }
        if lower == "makefile" || lower == "gnumakefile" || lower == "cmakelists.txt" || lower == "justfile" {
            return .shell
        }
        if lower == "gemfile" || lower == "rakefile" || lower == "podfile" {
            return .ruby
        }
        if lower == "cargo.toml" {
            return .rust
        }
        if lower == "go.mod" || lower == "go.sum" {
            return .go
        }
        if lower == "pyproject.toml" || (lower.hasPrefix("requirements") && lower.hasSuffix(".txt")) {
            return .python
        }
        if lower == "package.resolved"
            || lower == "cargo.lock"
            || lower == "podfile.lock"
            || lower == "gemfile.lock"
            || lower == "yarn.lock"
            || lower == "pnpm-lock.yaml"
            || lower == "bun.lock"
            || lower == "bun.lockb"
            || lower == "poetry.lock"
            || lower == "uv.lock"
            || lower == "composer.lock"
        {
            return .lock
        }
        if lower == ".editorconfig" || lower.hasPrefix(".prettier") || lower.hasPrefix(".eslint") {
            return .config
        }

        // Test files get distinct warm accent badges (matching *.test.ts / *.spec.ts)
        let testSuffixes = [".test.ts", ".spec.ts", ".test.mts", ".spec.mts", ".test.tsx", ".spec.tsx"]
        if testSuffixes.contains(where: { lower.hasSuffix($0) }) {
            return .typescriptTest
        }
        let jsTestSuffixes = [".test.js", ".spec.js", ".test.mjs", ".spec.mjs", ".test.jsx", ".spec.jsx"]
        if jsTestSuffixes.contains(where: { lower.hasSuffix($0) }) {
            return .javascriptTest
        }

        let ext = (lower as NSString).pathExtension
        switch ext {
        case "tsx", "jsx":
            return .react
        case "ts", "mts", "cts":
            return .typescript
        case "js", "mjs", "cjs":
            return .javascript
        case "swift":
            return .swift
        case "vue":
            return .vue
        case "svelte":
            return .svelte
        case "json", "jsonc", "json5", "jsonl", "ndjson":
            return .json
        case "yml", "yaml":
            return .yaml
        case "md", "mdx", "markdown", "rst", "adoc":
            return .markdown
        case "toml", "ini", "conf", "cfg", "properties":
            return .config
        case "xml", "plist", "xcconfig", "entitlements", "xib", "storyboard", "xhtml":
            return .xml
        case "svg":
            return .svg
        case "py", "pyi", "pyw", "ipynb":
            return .python
        case "go":
            return .go
        case "rs":
            return .rust
        case "sh", "zsh", "bash", "fish", "ksh":
            return .shell
        case "css", "pcss":
            return .css
        case "scss", "sass", "less", "styl":
            return .scss
        case "html", "htm":
            return .html
        case "sql", "sqlite", "sqlite3", "db", "prisma":
            return .sql
        case "c", "h", "cpp", "cc", "cxx", "hpp", "hh", "m", "mm", "metal":
            return .cFamily
        case "java", "jar", "gradle":
            return .java
        case "kt", "kts":
            return .kotlin
        case "rb", "rake", "gemspec":
            return .ruby
        case "php":
            return .php
        case "cs", "csproj", "sln":
            return .csharp
        case "graphql", "gql":
            return .graphql
        case "proto":
            return .proto
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "avif", "ico", "icns", "bmp", "tif", "tiff":
            return .image
        case "pdf":
            return .pdf
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "pkg":
            return .archive
        case "lock":
            return .lock
        case "txt", "log", "csv", "tsv", "diff", "patch":
            return .text
        default:
            return .generic
        }
    }
}

// MARK: - Duration Formatting

enum AgentDurationFormatter {
    /// Formats a work or thinking duration into a compact human-readable label:
    /// `1s`, `28s`, `1m 15s`, `9m`, `1h 5m`.
    static func format(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        let totalSeconds = Int(clamped.rounded())
        if totalSeconds < 60 {
            return "\(max(1, totalSeconds))s"
        }
        let totalMinutes = totalSeconds / 60
        let remainingSeconds = totalSeconds % 60
        if totalMinutes < 60 {
            if totalMinutes >= 5 || remainingSeconds == 0 {
                return "\(totalMinutes)m"
            }
            return "\(totalMinutes)m \(remainingSeconds)s"
        }
        let hours = totalMinutes / 60
        let remainingMinutes = totalMinutes % 60
        if remainingMinutes == 0 {
            return "\(hours)h"
        }
        return "\(hours)h \(remainingMinutes)m"
    }

    static func workedTitle(startedAt: Date, finishedAt: Date?) -> String? {
        guard let finishedAt else { return nil }
        let elapsed = finishedAt.timeIntervalSince(startedAt)
        guard elapsed.isFinite, elapsed >= 0 else { return nil }
        return "Worked for \(format(elapsed))"
    }

    static func thinkingTitle(isStreaming: Bool, durationSeconds: TimeInterval?) -> String {
        if isStreaming {
            return "Thinking…"
        }
        if let durationSeconds, durationSeconds.isFinite, durationSeconds >= 0.5 {
            return "Thought for \(format(durationSeconds))"
        }
        return "Thought"
    }
}

// MARK: - Tool Call Presentation Formatter

struct AgentParsedFileReference: Sendable, Equatable {
    let fullPath: String
    let displayName: String
    let lineAnchor: String?
    let iconKind: AgentFileIconKind

    static func parse(location: String) -> AgentParsedFileReference? {
        let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Handle `#L1-60` or `#L42` suffix
        if let hashRange = trimmed.range(of: "#L", options: .backwards) {
            let pathPart = String(trimmed[..<hashRange.lowerBound])
            let anchorPart = String(trimmed[hashRange.lowerBound...])
            if !pathPart.isEmpty, isValidLineSpec(String(anchorPart.dropFirst(2))) {
                return makeRef(path: pathPart, anchor: anchorPart)
            }
        }

        // Handle `:1-60` or `:42` suffix (preserving Windows-like or URI prefixes)
        if let colonIdx = trimmed.lastIndex(of: ":") {
            let pathPart = String(trimmed[..<colonIdx])
            let specPart = String(trimmed[trimmed.index(after: colonIdx)...])
            if !pathPart.isEmpty, isValidLineSpec(specPart) {
                return makeRef(path: pathPart, anchor: "#L\(specPart)")
            }
        }

        return makeRef(path: trimmed, anchor: nil)
    }

    private static func makeRef(path: String, anchor: String?) -> AgentParsedFileReference? {
        var cleaned = path
        if cleaned.hasPrefix("file://") {
            cleaned = URL(string: cleaned)?.path ?? String(cleaned.dropFirst("file://".count))
        }
        let base = (cleaned as NSString).lastPathComponent
        guard !base.isEmpty, base != "/" else { return nil }
        return AgentParsedFileReference(
            fullPath: cleaned,
            displayName: base,
            lineAnchor: anchor,
            iconKind: AgentFileIconKind.resolve(for: base)
        )
    }

    private static func isValidLineSpec(_ spec: String) -> Bool {
        guard !spec.isEmpty else { return false }
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }
}

enum AgentToolCallDisplayStyle: Sendable, Equatable {
    case file(
        verb: String,
        reference: AgentParsedFileReference,
        showChevron: Bool
    )
    case action(
        verb: String?,
        iconKind: AgentToolIconKind,
        summary: String,
        showShield: Bool,
        showChevron: Bool
    )
}

struct AgentToolCallPresentation: Sendable, Equatable {
    let style: AgentToolCallDisplayStyle
    let isRunning: Bool
    let isFailed: Bool
    let hasDetails: Bool
    let toolTip: String?
    let diffStats: AgentDiffStats?

    static func format(
        call: AgentToolCallSnapshot,
        approvedToolCallIDs: Set<String> = []
    ) -> AgentToolCallPresentation {
        let isRunning = call.status == .inProgress || call.status == .pending
        let isFailed = call.status == .failed
        let hasDetails = call.rawInput != nil
            || call.outputText?.isEmpty == false
            || !call.diffs.isEmpty
            || !call.locations.isEmpty
        let computedDiffStats: AgentDiffStats? = {
            guard !call.diffs.isEmpty else { return nil }
            let stats = AgentDiffEngine.stats(for: call.diffs)
            return stats.isEmpty ? nil : stats
        }()

        if let fileRef = resolveFileReference(for: call), isFileOriented(call: call) {
            let verb = fileVerb(for: call.kind, isRunning: isRunning)
            let showChevron: Bool = switch call.kind {
            case .read:
                isFailed || !call.diffs.isEmpty
            case .edit, .delete, .move:
                hasDetails
            default:
                hasDetails
            }
            return AgentToolCallPresentation(
                style: .file(verb: verb, reference: fileRef, showChevron: showChevron),
                isRunning: isRunning,
                isFailed: isFailed,
                hasDetails: hasDetails,
                toolTip: fileRef.fullPath,
                diffStats: computedDiffStats
            )
        }

        let trimmedTitle = call.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedRaw = stripLeadingVerb(from: trimmedTitle)
        let classification = AgentToolCallClassifier.classify(
            call: call,
            strippedTitle: strippedRaw,
            approvedToolCallIDs: approvedToolCallIDs
        )
        let (verb, summary) = formatActionVerbAndSummary(
            for: call,
            classification: classification,
            isRunning: isRunning
        )
        let isCommandBacked = classification.isCommandBacked
            || (call.kind == .search && (verb == "Ran" || verb == "Running"))
        let showChevron = hasDetails
            || call.kind == .execute
            || call.kind == .search
            || classification.mcpReference != nil
        let toolTip = classification.normalizedCommand?.rawCommand ?? call.title

        return AgentToolCallPresentation(
            style: .action(
                verb: verb,
                iconKind: classification.iconKind,
                summary: summary,
                showShield: isCommandBacked,
                showChevron: showChevron
            ),
            isRunning: isRunning,
            isFailed: isFailed,
            hasDetails: hasDetails,
            toolTip: toolTip,
            diffStats: computedDiffStats
        )
    }

    static func activeTurnStatusTitle(for status: AgentTurnStatus?) -> String {
        switch status {
        case .waitingApproval:
            return "Waiting for user input"
        case let .failed(message):
            return "✕ \(message)"
        case .running, .completed, .none:
            return "Working…"
        }
    }

    static func liveActivitySummary(for turn: AgentTurn) -> String? {
        guard turn.status.isActive else { return nil }

        var trailingSteps: [AgentActivityStep] = []
        scan: for item in turn.items.reversed() {
            switch item {
            case let .toolCall(call):
                trailingSteps.append(.toolCall(call))
            case let .thinking(id, text, isStreaming, _, duration):
                trailingSteps.append(.thinking(
                    id: id,
                    text: text,
                    isStreaming: isStreaming,
                    durationSeconds: duration
                ))
            case let .assistantText(_, text, _):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if trailingSteps.isEmpty {
                        return "Working…"
                    }
                    break scan
                }
            case .approval, .question, .plan, .handoff, .notice, .error:
                continue
            }
        }

        guard !trailingSteps.isEmpty else {
            return "Working…"
        }

        // `trailingSteps` is ordered newest-first.
        let focus = trailingSteps.first(where: \.isActive) ?? trailingSteps[0]
        switch focus {
        case let .toolCall(call):
            return presentContinuousHeadline(for: call)
        case .thinking:
            return "Thinking…"
        }
    }

    static func groupHeaderTitle(
        for calls: [AgentToolCallSnapshot],
        isTurnActive: Bool,
        isExpanded: Bool
    ) -> String {
        groupHeaderTitle(
            forSteps: calls.map { .toolCall($0) },
            isTurnActive: isTurnActive,
            isExpanded: isExpanded,
            titleOverride: nil
        )
    }

    static func groupHeaderTitle(
        forSteps steps: [AgentActivityStep],
        isTurnActive: Bool,
        isExpanded: Bool,
        titleOverride: String? = nil
    ) -> String {
        if let titleOverride, !titleOverride.isEmpty {
            return titleOverride
        }
        guard !steps.isEmpty else { return "Activity" }

        let activeStep = steps.last(where: \.isActive)
        if isTurnActive || activeStep != nil {
            let focus = activeStep ?? steps.last!
            switch focus {
            case let .toolCall(call):
                return presentContinuousHeadline(for: call)
            case .thinking:
                return "Thinking…"
            }
        }

        let calls: [AgentToolCallSnapshot] = steps.compactMap { step in
            if case let .toolCall(call) = step { return call }
            return nil
        }

        if calls.isEmpty {
            let totalThinking = steps.reduce(0.0) { partial, step in
                if case let .thinking(_, _, _, duration) = step, let duration, duration.isFinite {
                    return partial + max(0, duration)
                }
                return partial
            }
            return AgentDurationFormatter.thinkingTitle(
                isStreaming: false,
                durationSeconds: totalThinking >= 0.5 ? totalThinking : nil
            )
        }

        if calls.count == 1, steps.count == 1, let only = calls.first {
            let pres = format(call: only)
            switch pres.style {
            case let .file(verb, ref, _):
                return "\(verb) \(ref.displayName)"
            case let .action(verb, _, summary, _, _):
                return verb.map { "\($0) \(summary)" } ?? summary
            }
        }

        return completedGroupSummary(for: calls)
    }

    static func presentContinuousHeadline(for call: AgentToolCallSnapshot) -> String {
        if let fileRef = resolveFileReference(for: call), isFileOriented(call: call) {
            let verb: String = switch call.kind {
            case .read: "Reading"
            case .edit: "Editing"
            case .delete: "Deleting"
            case .move: "Moving"
            default: "Reading"
            }
            return "\(verb) \(fileRef.displayName)"
        }

        let trimmedTitle = call.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedRaw = stripLeadingVerb(from: trimmedTitle)
        let classification = AgentToolCallClassifier.classify(call: call, strippedTitle: strippedRaw)

        if let mcpRef = classification.mcpReference {
            return "Calling \(mcpRef.displayName)"
        }

        let singleLine = singleLineSummary(from: call.title)
        let clean = stripLeadingVerb(from: singleLine).trimmingCharacters(in: .whitespacesAndNewlines)
        let body = clean.isEmpty ? singleLine : clean

        switch call.kind {
        case .execute:
            let displayBody = resolveCommandDisplaySummary(
                strippedRaw: strippedRaw,
                fallbackBody: body,
                normalized: classification.normalizedCommand,
                hasRawCommandInput: AgentShellCommandNormalizer.hasCommandInput(call.rawInput)
            )
            return displayBody.isEmpty ? "Running command" : "Running \(displayBody)"
        case .search:
            if body.lowercased().hasPrefix("search ") {
                return "Searching \(String(body.dropFirst("search ".count)))"
            }
            return body.isEmpty ? "Searching" : "Searching \(body)"
        case .fetch:
            if singleLine.lowercased().hasPrefix("search:") {
                let query = String(singleLine.dropFirst("search:".count)).trimmingCharacters(in: .whitespaces)
                return query.isEmpty ? "Searching" : "Searching \(query)"
            }
            return body.isEmpty ? "Fetching" : "Fetching \(body)"
        case .mcp:
            return body.isEmpty ? "Calling tool" : "Calling \(body)"
        case .think:
            return "Thinking…"
        case .read:
            return body.isEmpty ? "Reading" : "Reading \(body)"
        case .edit:
            return body.isEmpty ? "Editing" : "Editing \(body)"
        case .delete:
            return body.isEmpty ? "Deleting" : "Deleting \(body)"
        case .move:
            return body.isEmpty ? "Moving" : "Moving \(body)"
        case .other:
            if let normalized = classification.normalizedCommand,
               shouldUseNormalizedCommandDisplay(
                   strippedRaw: strippedRaw,
                   normalized: normalized,
                   hasRawCommandInput: AgentShellCommandNormalizer.hasCommandInput(call.rawInput)
               ),
               !normalized.displayCommand.isEmpty
            {
                return "Running \(normalized.displayCommand)"
            }
            return singleLine.isEmpty ? "Working…" : singleLine
        }
    }

    private static func singleLineSummary(from raw: String) -> String {
        raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func completedGroupSummary(for calls: [AgentToolCallSnapshot]) -> String {
        var reads = 0
        var edits = 0
        var commands = 0
        var searches = 0
        var others = 0

        for call in calls {
            switch call.kind {
            case .read: reads += 1
            case .edit, .delete, .move: edits += 1
            case .execute: commands += 1
            case .search: searches += 1
            case .fetch, .think, .mcp, .other: others += 1
            }
        }

        var parts: [String] = []
        if reads > 0 {
            parts.append(reads == 1 ? "Analyzed 1 file" : "Analyzed \(reads) files")
        }
        if edits > 0 {
            let prefix = parts.isEmpty ? "Edited" : "edited"
            parts.append(edits == 1 ? "\(prefix) 1 file" : "\(prefix) \(edits) files")
        }
        let ranCount = commands + searches
        if ranCount > 0 {
            let prefix = parts.isEmpty ? "Ran" : "ran"
            let noun = commands > 0 ? (ranCount == 1 ? "command" : "commands") : (ranCount == 1 ? "search" : "searches")
            parts.append("\(prefix) \(ranCount) \(noun)")
        }
        if others > 0 {
            let prefix = parts.isEmpty ? "Completed" : "completed"
            parts.append(others == 1 ? "\(prefix) 1 step" : "\(prefix) \(others) steps")
        }
        return parts.isEmpty ? "Completed \(calls.count) steps" : parts.joined(separator: ", ")
    }

    // MARK: - Private Helpers

    private static func isFileOriented(call: AgentToolCallSnapshot) -> Bool {
        switch call.kind {
        case .read, .edit, .delete, .move:
            return true
        case .other:
            let lower = call.title.lowercased()
            return lower.hasPrefix("read ") || lower.hasPrefix("view ") || lower.hasPrefix("analyzed ") || lower.hasPrefix("reading ")
        case .execute, .search, .think, .fetch, .mcp:
            return false
        }
    }

    private static func fileVerb(for kind: AgentToolCallKind, isRunning: Bool) -> String {
        switch kind {
        case .read, .other:
            return isRunning ? "Reading" : "Analyzed"
        case .edit:
            return isRunning ? "Editing" : "Edited"
        case .delete:
            return isRunning ? "Deleting" : "Deleted"
        case .move:
            return isRunning ? "Moving" : "Moved"
        default:
            return isRunning ? "Reading" : "Analyzed"
        }
    }

    private static func extractFilePath(from rawInput: AgentJSONValue?) -> String? {
        guard let rawInput else { return nil }
        let candidates = [
            rawInput["Path"]?.stringValue,
            rawInput["path"]?.stringValue,
            rawInput["file_path"]?.stringValue,
            rawInput["filePath"]?.stringValue,
            rawInput["TargetFile"]?.stringValue,
            rawInput["AbsolutePath"]?.stringValue,
            rawInput["file"]?.stringValue,
        ]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func extractLineRange(from rawInput: AgentJSONValue?) -> (start: Int, end: Int?)? {
        guard let rawInput else { return nil }
        let start = rawInput["StartLine"]?.intValue
            ?? rawInput["startLine"]?.intValue
            ?? rawInput["start_line"]?.intValue
            ?? rawInput["from_line"]?.intValue
            ?? rawInput["line"]?.intValue
        let end = rawInput["EndLine"]?.intValue
            ?? rawInput["endLine"]?.intValue
            ?? rawInput["end_line"]?.intValue
            ?? rawInput["to_line"]?.intValue

        if let start, start > 0 {
            if let end, end >= start {
                return (start, end)
            }
            if let limit = rawInput["limit"]?.intValue ?? rawInput["num_lines"]?.intValue ?? rawInput["line_count"]?.intValue,
               limit > 0 {
                return (start, start + limit - 1)
            }
            return (start, nil)
        }

        if let offset = rawInput["offset"]?.intValue, offset > 0 {
            if let limit = rawInput["limit"]?.intValue, limit > 0 {
                return (offset, offset + limit - 1)
            }
            return (offset, nil)
        }

        if let limit = rawInput["limit"]?.intValue, limit > 0 {
            return (1, limit)
        }

        return nil
    }

    private static func resolveFileReference(for call: AgentToolCallSnapshot) -> AgentParsedFileReference? {
        if let firstLoc = call.locations.first,
           let parsed = AgentParsedFileReference.parse(location: firstLoc) {
            if parsed.lineAnchor == nil, let range = extractLineRange(from: call.rawInput) {
                let anchor = range.end.map { "#L\(range.start)-\($0)" } ?? "#L\(range.start)"
                return AgentParsedFileReference(
                    fullPath: parsed.fullPath,
                    displayName: parsed.displayName,
                    lineAnchor: anchor,
                    iconKind: parsed.iconKind
                )
            }
            return parsed
        }

        if let firstDiff = call.diffs.first,
           let parsed = AgentParsedFileReference.parse(location: firstDiff.path) {
            return parsed
        }

        if let inputPath = extractFilePath(from: call.rawInput),
           let parsed = AgentParsedFileReference.parse(location: inputPath) {
            if let range = extractLineRange(from: call.rawInput) {
                let anchor = range.end.map { "#L\(range.start)-\($0)" } ?? "#L\(range.start)"
                return AgentParsedFileReference(
                    fullPath: parsed.fullPath,
                    displayName: parsed.displayName,
                    lineAnchor: anchor,
                    iconKind: parsed.iconKind
                )
            }
            return parsed
        }

        // Fallback: parse `Read foo/bar.ts` or `Analyzed foo.ts #L1-20` from title
        let stripped = stripLeadingVerb(from: call.title).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty, !stripped.contains("\n") {
            let tokens = stripped.split(separator: " ", maxSplits: 2)
            if let first = tokens.first {
                let candidate = String(first)
                if candidate.contains("/") || candidate.contains(".") {
                    var combined = candidate
                    if tokens.count >= 2, tokens[1].hasPrefix("#L") {
                        combined += String(tokens[1])
                    }
                    return AgentParsedFileReference.parse(location: combined)
                }
            }
        }

        return nil
    }

    private static func formatActionVerbAndSummary(
        for call: AgentToolCallSnapshot,
        classification: AgentToolCallClassification,
        isRunning: Bool
    ) -> (verb: String?, summary: String) {
        if let mcpRef = classification.mcpReference {
            return (isRunning ? "Calling" : "Called", mcpRef.displayName)
        }

        let trimmedTitle = call.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let singleLine = singleLineSummary(from: trimmedTitle)
        let rawTitle = singleLine.isEmpty ? "Tool" : singleLine
        let strippedRaw = stripLeadingVerb(from: trimmedTitle)
        let strippedSingle = stripLeadingVerb(from: rawTitle)
        let hasRawCmd = AgentShellCommandNormalizer.hasCommandInput(call.rawInput)

        switch call.kind {
        case .execute:
            let display = resolveCommandDisplaySummary(
                strippedRaw: strippedRaw,
                fallbackBody: strippedSingle.isEmpty ? rawTitle : strippedSingle,
                normalized: classification.normalizedCommand,
                hasRawCommandInput: hasRawCmd
            )
            return (isRunning ? "Running" : "Ran", display.isEmpty ? rawTitle : display)

        case .search:
            let lower = strippedSingle.lowercased()
            if lower.hasPrefix("search ") || lower.hasPrefix("find ") || lower.hasPrefix("list ") || lower.hasPrefix("grep ") {
                return (isRunning ? "Running" : "Ran", strippedSingle)
            }
            if rawTitle.lowercased().hasPrefix("search:") {
                let query = String(rawTitle.dropFirst("search:".count)).trimmingCharacters(in: .whitespaces)
                return (isRunning ? "Searching" : "Searched", query.isEmpty ? rawTitle : query)
            }
            return (isRunning ? "Searching" : "Searched", strippedSingle.isEmpty ? rawTitle : strippedSingle)

        case .fetch:
            if rawTitle.lowercased().hasPrefix("search:") {
                let query = String(rawTitle.dropFirst("search:".count)).trimmingCharacters(in: .whitespaces)
                return (isRunning ? "Searching" : "Searched", query.isEmpty ? rawTitle : query)
            }
            return (isRunning ? "Fetching" : "Fetched", strippedSingle.isEmpty ? rawTitle : strippedSingle)

        case .mcp:
            return (isRunning ? "Calling" : "Called", strippedSingle.isEmpty ? rawTitle : strippedSingle)

        case .think:
            return (isRunning ? "Thinking" : "Thought", strippedSingle.isEmpty ? rawTitle : strippedSingle)

        case .read, .edit, .delete, .move, .other:
            let lower = rawTitle.lowercased()
            let recognizedPrefixes = [
                ("ran ", "Ran"),
                ("running ", "Running"),
                ("analyzed ", "Analyzed"),
                ("reading ", "Reading"),
                ("searched ", "Searched"),
                ("searching ", "Searching"),
                ("edited ", "Edited"),
                ("fetched ", "Fetched"),
                ("called ", "Called"),
                ("calling ", "Calling"),
            ]
            for (prefix, verb) in recognizedPrefixes where lower.hasPrefix(prefix) {
                let rest = String(rawTitle.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    if let normalized = classification.normalizedCommand,
                       shouldUseNormalizedCommandDisplay(
                           strippedRaw: strippedRaw,
                           normalized: normalized,
                           hasRawCommandInput: hasRawCmd
                       ),
                       !normalized.displayCommand.isEmpty
                    {
                        return (verb, normalized.displayCommand)
                    }
                    return (verb, rest)
                }
            }
            if let normalized = classification.normalizedCommand,
               shouldUseNormalizedCommandDisplay(
                   strippedRaw: strippedRaw,
                   normalized: normalized,
                   hasRawCommandInput: hasRawCmd
               ),
               !normalized.displayCommand.isEmpty
            {
                return (isRunning ? "Running" : "Ran", normalized.displayCommand)
            }
            return (nil, rawTitle)
        }
    }

    private static func resolveCommandDisplaySummary(
        strippedRaw: String,
        fallbackBody: String,
        normalized: AgentNormalizedShellCommand?,
        hasRawCommandInput: Bool
    ) -> String {
        guard let normalized,
              !normalized.displayCommand.isEmpty,
              shouldUseNormalizedCommandDisplay(
                  strippedRaw: strippedRaw,
                  normalized: normalized,
                  hasRawCommandInput: hasRawCommandInput
              )
        else {
            return fallbackBody
        }
        return normalized.displayCommand
    }

    private static func shouldUseNormalizedCommandDisplay(
        strippedRaw: String,
        normalized: AgentNormalizedShellCommand,
        hasRawCommandInput: Bool
    ) -> Bool {
        let trimmed = strippedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if !hasRawCommandInput {
            return true
        }
        if AgentShellCommandNormalizer.isShellWrapped(trimmed) {
            return true
        }
        let singleTitle = singleLineSummary(from: trimmed)
        let singleRaw = singleLineSummary(from: normalized.rawCommand)
        let singleUnwrapped = singleLineSummary(from: normalized.unwrappedCommand)
        return singleTitle == singleRaw || singleTitle == singleUnwrapped
    }

    private static func stripLeadingVerb(from title: String) -> String {
        let prefixes = [
            "ran ", "run ", "running ",
            "read ", "reading ", "view ", "viewing ", "analyzed ", "analyze ", "analyzing ",
            "edit ", "editing ", "edited ",
            "delete ", "deleting ", "deleted ",
            "move ", "moving ", "moved ",
            "searched ", "searching ",
            "fetch ", "fetching ", "fetched ",
            "execute ", "executing ", "executed ",
            "bash: ", "shell: ", "command: ",
        ]
        let lower = title.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let trimmed = String(title.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return title
    }
}
