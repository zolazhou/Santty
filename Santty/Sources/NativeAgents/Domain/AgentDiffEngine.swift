import Foundation
import os

struct AgentDiffStats: Sendable, Equatable, Hashable {
    let added: Int
    let removed: Int

    static let zero = AgentDiffStats(added: 0, removed: 0)

    var isEmpty: Bool {
        added == 0 && removed == 0
    }

    static func + (lhs: AgentDiffStats, rhs: AgentDiffStats) -> AgentDiffStats {
        AgentDiffStats(added: lhs.added + rhs.added, removed: lhs.removed + rhs.removed)
    }
}

enum AgentDiffLineKind: Sendable, Equatable, Hashable {
    case context
    case added
    case removed
    case hunkSeparator
    case fileHeader
    case truncated
}

struct AgentDiffLine: Sendable, Equatable {
    let kind: AgentDiffLineKind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    let text: String
    let language: String?
    let wordHighlights: [NSRange]
    let filePath: String?
    let fileStats: AgentDiffStats?

    init(
        kind: AgentDiffLineKind,
        oldLineNumber: Int? = nil,
        newLineNumber: Int? = nil,
        text: String,
        language: String? = nil,
        wordHighlights: [NSRange] = [],
        filePath: String? = nil,
        fileStats: AgentDiffStats? = nil
    ) {
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.text = text
        self.language = language
        self.wordHighlights = wordHighlights
        self.filePath = filePath
        self.fileStats = fileStats
    }
}

struct AgentDiffFileSummary: Sendable, Equatable {
    let path: String
    let stats: AgentDiffStats
}

struct AgentDiffDocument: Sendable, Equatable {
    let files: [AgentDiffFileSummary]
    let lines: [AgentDiffLine]
    let stats: AgentDiffStats
    let hasLineNumbers: Bool
    let maxOldLineNumber: Int
    let maxNewLineNumber: Int
    let copyablePatch: String

    var isEmpty: Bool { lines.isEmpty }
    var isMultiFile: Bool { files.count > 1 }
}

/// Lightweight, zero-dependency diff engine powering both Timeline tool call cards
/// and Permission Approval previews. Computes Myers line diffs, 3-line context hunks,
/// intra-line token highlights, and unified patch parsing with bounded complexity and caching.
enum AgentDiffEngine {
    private static let contextLines = 3
    private static let maxExactDiffSideLines = 1_500
    private static let maxExactDiffProduct = 350_000
    private static let maxRenderedLinesPerChunk = 400
    private static let maxRenderedLinesTotal = 1_200
    private static let maxReviewLinesPerChunk = 4_000
    private static let maxReviewLinesTotal = 8_000
    private static let maxWordDiffBlockSize = 12
    private static let maxWordDiffLineLength = 500
    private static let maxWordDiffTokens = 160
    private static let maxCacheEntries = 256

    private struct CacheState: Sendable {
        var order: [Int] = []
        var documents: [Int: (diffs: [AgentFileDiff], doc: AgentDiffDocument)] = [:]
    }

    private static let cache = OSAllocatedUnfairLock(initialState: CacheState())

    static func buildDocument(from diffs: [AgentFileDiff]) -> AgentDiffDocument {
        guard !diffs.isEmpty else {
            return AgentDiffDocument(
                files: [],
                lines: [],
                stats: .zero,
                hasLineNumbers: false,
                maxOldLineNumber: 0,
                maxNewLineNumber: 0,
                copyablePatch: ""
            )
        }

        var hasher = Hasher()
        hasher.combine(diffs)
        let key = hasher.finalize()

        if let hit = cache.withLock({ state -> AgentDiffDocument? in
            if let entry = state.documents[key], entry.diffs == diffs {
                return entry.doc
            }
            return nil
        }) {
            return hit
        }

        let built = computeDocument(from: diffs)
        cache.withLock { state in
            if state.documents[key] == nil {
                state.order.append(key)
            }
            state.documents[key] = (diffs, built)
            while state.order.count > maxCacheEntries {
                let evicted = state.order.removeFirst()
                state.documents.removeValue(forKey: evicted)
            }
        }
        return built
    }

    static func buildReviewDocument(from diffs: [AgentFileDiff]) -> AgentDiffDocument {
        guard !diffs.isEmpty else {
            return AgentDiffDocument(
                files: [],
                lines: [],
                stats: .zero,
                hasLineNumbers: false,
                maxOldLineNumber: 0,
                maxNewLineNumber: 0,
                copyablePatch: ""
            )
        }
        return computeDocument(
            from: diffs,
            maxLinesPerChunk: maxReviewLinesPerChunk,
            maxLinesTotal: maxReviewLinesTotal
        )
    }

    static func stats(for diffs: [AgentFileDiff]) -> AgentDiffStats {
        guard !diffs.isEmpty else { return .zero }
        return buildDocument(from: diffs).stats
    }

    static func language(forPath path: String) -> String? {
        let lowerName = (path as NSString).lastPathComponent.lowercased()
        if lowerName == "dockerfile" || lowerName.hasPrefix("dockerfile.") { return "sh" }
        if lowerName == "makefile" || lowerName == "justfile" { return "sh" }
        let ext = (lowerName as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        switch ext {
        case "swift": return "swift"
        case "ts", "mts", "cts", "tsx": return "ts"
        case "js", "mjs", "cjs", "jsx": return "js"
        case "py", "pyi": return "py"
        case "rs": return "rs"
        case "go": return "go"
        case "sh", "zsh", "bash", "fish": return "sh"
        case "json", "jsonc", "jsonl": return "json"
        case "yml", "yaml": return "yaml"
        case "toml": return "toml"
        case "rb": return "rb"
        default: return ext
        }
    }

    // MARK: - Core Computation

    private struct RawFileSection {
        let path: String
        var chunks: [AgentFileDiff]
    }

    private static func computeDocument(
        from diffs: [AgentFileDiff],
        maxLinesPerChunk: Int = maxRenderedLinesPerChunk,
        maxLinesTotal: Int = maxRenderedLinesTotal
    ) -> AgentDiffDocument {
        // Group consecutive or matching file paths in order of first appearance.
        var sections: [RawFileSection] = []
        var sectionIndexByPath: [String: Int] = [:]
        for diff in diffs {
            if let idx = sectionIndexByPath[diff.path] {
                sections[idx].chunks.append(diff)
            } else {
                sectionIndexByPath[diff.path] = sections.count
                sections.append(RawFileSection(path: diff.path, chunks: [diff]))
            }
        }

        let isMultiFile = sections.count > 1
        var allLines: [AgentDiffLine] = []
        var fileSummaries: [AgentDiffFileSummary] = []
        var totalStats = AgentDiffStats.zero
        var anyLineNumbers = false
        var maxOld = 0
        var maxNew = 0
        var patchParts: [String] = []

        for section in sections {
            let lang = language(forPath: section.path)
            var sectionLines: [AgentDiffLine] = []
            var sectionStats = AgentDiffStats.zero
            var sectionPatchChunks: [String] = []

            for (chunkIdx, chunk) in section.chunks.enumerated() {
                let rendered = computeChunk(chunk, language: lang, maxLinesPerChunk: maxLinesPerChunk)
                if chunkIdx > 0, !sectionLines.isEmpty, !rendered.lines.isEmpty {
                    let firstKind = rendered.lines.first?.kind
                    if firstKind != .hunkSeparator {
                        sectionLines.append(AgentDiffLine(
                            kind: .hunkSeparator,
                            text: "···"
                        ))
                    }
                }
                sectionLines.append(contentsOf: rendered.lines)
                sectionStats = sectionStats + rendered.stats
                if !rendered.patchText.isEmpty {
                    sectionPatchChunks.append(rendered.patchText)
                }
            }

            fileSummaries.append(AgentDiffFileSummary(path: section.path, stats: sectionStats))
            totalStats = totalStats + sectionStats

            if isMultiFile {
                allLines.append(AgentDiffLine(
                    kind: .fileHeader,
                    text: section.path,
                    filePath: section.path,
                    fileStats: sectionStats
                ))
            }

            for line in sectionLines {
                if allLines.count >= maxLinesTotal {
                    let remaining = sectionLines.count
                    allLines.append(AgentDiffLine(
                        kind: .truncated,
                        text: "··· Diff truncated (\(remaining) more lines omitted) ···"
                    ))
                    break
                }
                if let oldNum = line.oldLineNumber {
                    anyLineNumbers = true
                    maxOld = max(maxOld, oldNum)
                }
                if let newNum = line.newLineNumber {
                    anyLineNumbers = true
                    maxNew = max(maxNew, newNum)
                }
                allLines.append(line)
            }

            if !sectionPatchChunks.isEmpty {
                let header = "--- a/\(section.path)\n+++ b/\(section.path)\n"
                patchParts.append(header + sectionPatchChunks.joined(separator: "\n"))
            }
        }

        return AgentDiffDocument(
            files: fileSummaries,
            lines: allLines,
            stats: totalStats,
            hasLineNumbers: anyLineNumbers,
            maxOldLineNumber: maxOld,
            maxNewLineNumber: maxNew,
            copyablePatch: patchParts.joined(separator: "\n\n")
        )
    }

    private struct ChunkResult {
        let lines: [AgentDiffLine]
        let stats: AgentDiffStats
        let patchText: String
    }

    private static func computeChunk(
        _ diff: AgentFileDiff,
        language: String?,
        maxLinesPerChunk: Int = maxRenderedLinesPerChunk
    ) -> ChunkResult {
        if let patch = diff.unifiedPatch, !patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return parseUnifiedPatch(patch, language: language, maxLines: maxLinesPerChunk)
        }
        // Backward compatibility with persisted Codex diffs where a unified patch was stored in `newText` with `oldText == nil`.
        if diff.oldText == nil, looksLikeUnifiedPatch(diff.newText) {
            return parseUnifiedPatch(diff.newText, language: language, maxLines: maxLinesPerChunk)
        }
        return computeTextDiff(
            oldText: diff.oldText,
            newText: diff.newText,
            startLine: diff.startLine,
            language: language
        )
    }

    private static func looksLikeUnifiedPatch(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", maxSplits: 8, omittingEmptySubsequences: false)
        for line in lines {
            if line.hasPrefix("@@ -") && line.contains(" @@") {
                return true
            }
            if line.hasPrefix("diff --git ") {
                return true
            }
        }
        return false
    }

    // MARK: - Unified Patch Parser

    private static func parseUnifiedPatch(
        _ patch: String,
        language: String?,
        maxLines: Int = maxRenderedLinesPerChunk
    ) -> ChunkResult {
        let rawLines = splitLines(patch)
        var parsed: [AgentDiffLine] = []
        var addedCount = 0
        var removedCount = 0
        var oldLine: Int?
        var newLine: Int?
        var sawHunk = false

        for raw in rawLines {
            if parsed.count >= maxLines {
                let remaining = rawLines.count - parsed.count
                parsed.append(AgentDiffLine(
                    kind: .truncated,
                    text: "··· \(max(1, remaining)) more lines omitted ···"
                ))
                break
            }

            if raw.hasPrefix("diff --git ") || raw.hasPrefix("index ") || raw.hasPrefix("--- ") || raw.hasPrefix("+++ ")
                || raw.hasPrefix("new file mode") || raw.hasPrefix("deleted file mode")
                || raw.hasPrefix("rename from ") || raw.hasPrefix("rename to ")
                || raw.hasPrefix("similarity index ") {
                continue
            }

            if raw.hasPrefix("@@") {
                let headerInfo = parseHunkHeader(raw)
                oldLine = headerInfo.oldStart
                newLine = headerInfo.newStart
                if sawHunk {
                    let display = headerInfo.context.isEmpty ? raw : "··· \(headerInfo.context) ···"
                    parsed.append(AgentDiffLine(kind: .hunkSeparator, text: display))
                } else if !headerInfo.context.isEmpty {
                    parsed.append(AgentDiffLine(kind: .hunkSeparator, text: headerInfo.context))
                }
                sawHunk = true
                continue
            }

            if raw.hasPrefix("\\ No newline at end of file") {
                continue
            }

            if raw.hasPrefix("+") {
                let content = String(raw.dropFirst())
                parsed.append(AgentDiffLine(
                    kind: .added,
                    oldLineNumber: nil,
                    newLineNumber: newLine,
                    text: content,
                    language: language
                ))
                if let n = newLine { newLine = n + 1 }
                addedCount += 1
            } else if raw.hasPrefix("-") {
                let content = String(raw.dropFirst())
                parsed.append(AgentDiffLine(
                    kind: .removed,
                    oldLineNumber: oldLine,
                    newLineNumber: nil,
                    text: content,
                    language: language
                ))
                if let o = oldLine { oldLine = o + 1 }
                removedCount += 1
            } else if raw.hasPrefix(" ") {
                let content = String(raw.dropFirst())
                parsed.append(AgentDiffLine(
                    kind: .context,
                    oldLineNumber: oldLine,
                    newLineNumber: newLine,
                    text: content,
                    language: language
                ))
                if let o = oldLine { oldLine = o + 1 }
                if let n = newLine { newLine = n + 1 }
            } else if !raw.isEmpty || sawHunk {
                parsed.append(AgentDiffLine(
                    kind: .context,
                    oldLineNumber: oldLine,
                    newLineNumber: newLine,
                    text: raw,
                    language: language
                ))
                if let o = oldLine { oldLine = o + 1 }
                if let n = newLine { newLine = n + 1 }
            }
        }

        let highlighted = applyWordHighlights(to: parsed)
        return ChunkResult(
            lines: highlighted,
            stats: AgentDiffStats(added: addedCount, removed: removedCount),
            patchText: patch
        )
    }

    private static func parseHunkHeader(_ line: String) -> (oldStart: Int?, newStart: Int?, context: String) {
        // Format: @@ -oldStart[,oldCount] +newStart[,newCount] @@ [optional context]
        guard line.hasPrefix("@@") else { return (nil, nil, "") }
        let afterOpen = line.dropFirst(2)
        guard let closeRange = afterOpen.range(of: "@@") else { return (nil, nil, "") }
        let spec = afterOpen[..<closeRange.lowerBound].trimmingCharacters(in: .whitespaces)
        let context = afterOpen[closeRange.upperBound...].trimmingCharacters(in: .whitespaces)

        var oldStart: Int?
        var newStart: Int?
        for token in spec.split(separator: " ") {
            if token.hasPrefix("-") {
                let numPart = token.dropFirst().split(separator: ",").first
                oldStart = numPart.flatMap { Int($0) }
            } else if token.hasPrefix("+") {
                let numPart = token.dropFirst().split(separator: ",").first
                newStart = numPart.flatMap { Int($0) }
            }
        }
        return (oldStart, newStart, context)
    }

    // MARK: - Before/After Text Diff

    private enum RawOp {
        case equal(oldIdx: Int, newIdx: Int, text: String)
        case delete(oldIdx: Int, text: String)
        case insert(newIdx: Int, text: String)
    }

    private static func computeTextDiff(
        oldText: String?,
        newText: String,
        startLine: Int?,
        language: String?
    ) -> ChunkResult {
        let newLines = newText.isEmpty ? [] : splitLines(newText)

        // New file creation (`oldText == nil` or empty)
        guard let oldText, !oldText.isEmpty else {
            let base = startLine ?? 1
            var out: [AgentDiffLine] = []
            var patchLines: [String] = ["@@ -0,0 +\(base),\(newLines.count) @@"]
            let capped = min(newLines.count, maxRenderedLinesPerChunk)
            for idx in 0..<capped {
                out.append(AgentDiffLine(
                    kind: .added,
                    oldLineNumber: nil,
                    newLineNumber: base + idx,
                    text: newLines[idx],
                    language: language
                ))
                patchLines.append("+\(newLines[idx])")
            }
            if newLines.count > capped {
                out.append(AgentDiffLine(
                    kind: .truncated,
                    text: "··· \(newLines.count - capped) more added lines omitted ···"
                ))
            }
            return ChunkResult(
                lines: out,
                stats: AgentDiffStats(added: newLines.count, removed: 0),
                patchText: patchLines.joined(separator: "\n")
            )
        }

        let oldLines = splitLines(oldText)

        // File deletion (`newText` empty)
        if newLines.isEmpty {
            let base = startLine
            var out: [AgentDiffLine] = []
            let patchStart = base ?? 1
            var patchLines: [String] = ["@@ -\(patchStart),\(oldLines.count) +0,0 @@"]
            let capped = min(oldLines.count, maxRenderedLinesPerChunk)
            for idx in 0..<capped {
                out.append(AgentDiffLine(
                    kind: .removed,
                    oldLineNumber: base.map { $0 + idx },
                    newLineNumber: nil,
                    text: oldLines[idx],
                    language: language
                ))
                patchLines.append("-\(oldLines[idx])")
            }
            if oldLines.count > capped {
                out.append(AgentDiffLine(
                    kind: .truncated,
                    text: "··· \(oldLines.count - capped) more removed lines omitted ···"
                ))
            }
            return ChunkResult(
                lines: out,
                stats: AgentDiffStats(added: 0, removed: oldLines.count),
                patchText: patchLines.joined(separator: "\n")
            )
        }

        // Identical text
        if oldLines == newLines {
            return ChunkResult(lines: [], stats: .zero, patchText: "")
        }

        // Trim common prefix & suffix first so large files with localized edits stay O(N) and tiny for Myers.
        var prefixLen = 0
        let minLen = min(oldLines.count, newLines.count)
        while prefixLen < minLen && oldLines[prefixLen] == newLines[prefixLen] {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < (minLen - prefixLen)
            && oldLines[oldLines.count - 1 - suffixLen] == newLines[newLines.count - 1 - suffixLen] {
            suffixLen += 1
        }

        let midOld = Array(oldLines[prefixLen..<(oldLines.count - suffixLen)])
        let midNew = Array(newLines[prefixLen..<(newLines.count - suffixLen)])

        var ops: [RawOp] = []
        ops.reserveCapacity(oldLines.count + newLines.count)

        for idx in 0..<prefixLen {
            ops.append(.equal(oldIdx: idx, newIdx: idx, text: oldLines[idx]))
        }

        let product = midOld.count * midNew.count
        if midOld.count <= maxExactDiffSideLines && midNew.count <= maxExactDiffSideLines && product <= maxExactDiffProduct {
            let diff = midNew.difference(from: midOld)
            var removedOffsets = Set<Int>()
            var insertedByOffset: [Int: [(Int, String)]] = [:]
            for change in diff {
                switch change {
                case let .remove(offset, _, _):
                    removedOffsets.insert(offset)
                case let .insert(offset, element, _):
                    insertedByOffset[offset, default: []].append((offset, element))
                }
            }

            // Reconstruct ordered Myers edit script by walking old & new cursors.
            var oldCursor = 0
            var newCursor = 0
            let insertedOffsets = Set(diff.insertions.compactMap { change -> Int? in
                if case let .insert(offset, _, _) = change { return offset }
                return nil
            })
            while oldCursor < midOld.count || newCursor < midNew.count {
                if oldCursor < midOld.count, removedOffsets.contains(oldCursor) {
                    ops.append(.delete(oldIdx: prefixLen + oldCursor, text: midOld[oldCursor]))
                    oldCursor += 1
                } else if newCursor < midNew.count, insertedOffsets.contains(newCursor) {
                    ops.append(.insert(newIdx: prefixLen + newCursor, text: midNew[newCursor]))
                    newCursor += 1
                } else if oldCursor < midOld.count, newCursor < midNew.count {
                    ops.append(.equal(oldIdx: prefixLen + oldCursor, newIdx: prefixLen + newCursor, text: midOld[oldCursor]))
                    oldCursor += 1
                    newCursor += 1
                } else if oldCursor < midOld.count {
                    ops.append(.delete(oldIdx: prefixLen + oldCursor, text: midOld[oldCursor]))
                    oldCursor += 1
                } else {
                    ops.append(.insert(newIdx: prefixLen + newCursor, text: midNew[newCursor]))
                    newCursor += 1
                }
            }
        } else {
            // Complexity safeguard for massive rewrites: emit trimmed mid block directly without quadratic work.
            for idx in 0..<midOld.count {
                ops.append(.delete(oldIdx: prefixLen + idx, text: midOld[idx]))
            }
            for idx in 0..<midNew.count {
                ops.append(.insert(newIdx: prefixLen + idx, text: midNew[idx]))
            }
        }

        let oldSuffixStart = oldLines.count - suffixLen
        let newSuffixStart = newLines.count - suffixLen
        for idx in 0..<suffixLen {
            ops.append(.equal(
                oldIdx: oldSuffixStart + idx,
                newIdx: newSuffixStart + idx,
                text: oldLines[oldSuffixStart + idx]
            ))
        }

        return buildHunks(from: ops, startLine: startLine, language: language)
    }

    private static func buildHunks(
        from ops: [RawOp],
        startLine: Int?,
        language: String?
    ) -> ChunkResult {
        var addedCount = 0
        var removedCount = 0
        var changeIndices: [Int] = []

        for (idx, op) in ops.enumerated() {
            switch op {
            case .equal: break
            case .delete:
                removedCount += 1
                changeIndices.append(idx)
            case .insert:
                addedCount += 1
                changeIndices.append(idx)
            }
        }

        guard !changeIndices.isEmpty else {
            return ChunkResult(lines: [], stats: .zero, patchText: "")
        }

        // Group changed op indices into contiguous hunks with `contextLines` padding.
        var hunkRanges: [ClosedRange<Int>] = []
        for idx in changeIndices {
            let lower = max(0, idx - contextLines)
            let upper = min(ops.count - 1, idx + contextLines)
            if let last = hunkRanges.last, lower <= last.upperBound + 1 {
                hunkRanges[hunkRanges.count - 1] = last.lowerBound...max(last.upperBound, upper)
            } else {
                hunkRanges.append(lower...upper)
            }
        }

        var displayLines: [AgentDiffLine] = []
        var patchLines: [String] = []
        var truncated = false

        for (hunkIdx, range) in hunkRanges.enumerated() {
            if hunkIdx > 0 {
                let prevEnd = hunkRanges[hunkIdx - 1].upperBound
                let skipped = range.lowerBound - prevEnd - 1
                if skipped > 0 {
                    let label = skipped == 1
                        ? "··· 1 unchanged line ···"
                        : "··· \(skipped) unchanged lines ···"
                    displayLines.append(AgentDiffLine(kind: .hunkSeparator, text: label))
                }
            }

            // Build patch hunk header
            var hunkOldStart: Int?
            var hunkNewStart: Int?
            var hunkOldCount = 0
            var hunkNewCount = 0
            var hunkPatchBody: [String] = []

            for idx in range {
                switch ops[idx] {
                case let .equal(oldIdx, newIdx, text):
                    if hunkOldStart == nil { hunkOldStart = (startLine ?? 1) + oldIdx }
                    if hunkNewStart == nil { hunkNewStart = (startLine ?? 1) + newIdx }
                    hunkOldCount += 1
                    hunkNewCount += 1
                    hunkPatchBody.append(" \(text)")

                    if !truncated {
                        if displayLines.count >= maxRenderedLinesPerChunk {
                            truncated = true
                        } else {
                            displayLines.append(AgentDiffLine(
                                kind: .context,
                                oldLineNumber: startLine.map { $0 + oldIdx },
                                newLineNumber: startLine.map { $0 + newIdx },
                                text: text,
                                language: language
                            ))
                        }
                    }

                case let .delete(oldIdx, text):
                    if hunkOldStart == nil { hunkOldStart = (startLine ?? 1) + oldIdx }
                    hunkOldCount += 1
                    hunkPatchBody.append("-\(text)")

                    if !truncated {
                        if displayLines.count >= maxRenderedLinesPerChunk {
                            truncated = true
                        } else {
                            displayLines.append(AgentDiffLine(
                                kind: .removed,
                                oldLineNumber: startLine.map { $0 + oldIdx },
                                newLineNumber: nil,
                                text: text,
                                language: language
                            ))
                        }
                    }

                case let .insert(newIdx, text):
                    if hunkNewStart == nil { hunkNewStart = (startLine ?? 1) + newIdx }
                    hunkNewCount += 1
                    hunkPatchBody.append("+\(text)")

                    if !truncated {
                        if displayLines.count >= maxRenderedLinesPerChunk {
                            truncated = true
                        } else {
                            displayLines.append(AgentDiffLine(
                                kind: .added,
                                oldLineNumber: nil,
                                newLineNumber: startLine.map { $0 + newIdx },
                                text: text,
                                language: language
                            ))
                        }
                    }
                }
            }

            let oStart = hunkOldStart ?? (startLine ?? 1)
            let nStart = hunkNewStart ?? (startLine ?? 1)
            patchLines.append("@@ -\(oStart),\(hunkOldCount) +\(nStart),\(hunkNewCount) @@")
            patchLines.append(contentsOf: hunkPatchBody)
        }

        if truncated {
            displayLines.append(AgentDiffLine(
                kind: .truncated,
                text: "··· Diff truncated at \(maxRenderedLinesPerChunk) lines ···"
            ))
        }

        let highlighted = applyWordHighlights(to: displayLines)
        return ChunkResult(
            lines: highlighted,
            stats: AgentDiffStats(added: addedCount, removed: removedCount),
            patchText: patchLines.joined(separator: "\n")
        )
    }

    // MARK: - Word-Level Intra-Line Highlights

    private static func applyWordHighlights(to lines: [AgentDiffLine]) -> [AgentDiffLine] {
        var result = lines
        var i = 0
        while i < result.count {
            guard result[i].kind == .removed else {
                i += 1
                continue
            }
            let remStart = i
            while i < result.count, result[i].kind == .removed { i += 1 }
            let remEnd = i

            let addStart = i
            while i < result.count, result[i].kind == .added { i += 1 }
            let addEnd = i

            let remCount = remEnd - remStart
            let addCount = addEnd - addStart
            guard remCount > 0, addCount > 0,
                  remCount <= maxWordDiffBlockSize,
                  addCount <= maxWordDiffBlockSize else {
                continue
            }

            let pairCount = min(remCount, addCount)
            for offset in 0..<pairCount {
                let rIdx = remStart + offset
                let aIdx = addStart + offset
                let (remRanges, addRanges) = computeWordDiffRanges(
                    oldLine: result[rIdx].text,
                    newLine: result[aIdx].text
                )
                if !remRanges.isEmpty {
                    let old = result[rIdx]
                    result[rIdx] = AgentDiffLine(
                        kind: old.kind,
                        oldLineNumber: old.oldLineNumber,
                        newLineNumber: old.newLineNumber,
                        text: old.text,
                        language: old.language,
                        wordHighlights: remRanges,
                        filePath: old.filePath,
                        fileStats: old.fileStats
                    )
                }
                if !addRanges.isEmpty {
                    let new = result[aIdx]
                    result[aIdx] = AgentDiffLine(
                        kind: new.kind,
                        oldLineNumber: new.oldLineNumber,
                        newLineNumber: new.newLineNumber,
                        text: new.text,
                        language: new.language,
                        wordHighlights: addRanges,
                        filePath: new.filePath,
                        fileStats: new.fileStats
                    )
                }
            }
        }
        return result
    }

    private struct LineToken: Equatable {
        let text: String
        let range: NSRange
        let isWhitespace: Bool
    }

    private static func computeWordDiffRanges(oldLine: String, newLine: String) -> ([NSRange], [NSRange]) {
        guard !oldLine.isEmpty, !newLine.isEmpty, oldLine != newLine else { return ([], []) }
        let oldNS = oldLine as NSString
        let newNS = newLine as NSString
        guard oldNS.length <= maxWordDiffLineLength, newNS.length <= maxWordDiffLineLength else {
            return ([], [])
        }

        let oldTokens = tokenize(oldNS)
        let newTokens = tokenize(newNS)
        guard !oldTokens.isEmpty, !newTokens.isEmpty,
              oldTokens.count <= maxWordDiffTokens,
              newTokens.count <= maxWordDiffTokens else {
            return ([], [])
        }

        let oldTexts = oldTokens.map(\.text)
        let newTexts = newTokens.map(\.text)
        let diff = newTexts.difference(from: oldTexts)

        var removedIdx = Set<Int>()
        var insertedIdx = Set<Int>()
        for change in diff {
            switch change {
            case let .remove(offset, _, _): removedIdx.insert(offset)
            case let .insert(offset, _, _): insertedIdx.insert(offset)
            }
        }

        // Skip word highlight when the two lines are almost completely unrelated (noise reduction).
        var sharedNonSpaceChars = 0
        var totalOldNonSpaceChars = 0
        for (idx, token) in oldTokens.enumerated() where !token.isWhitespace {
            totalOldNonSpaceChars += token.range.length
            if !removedIdx.contains(idx) {
                sharedNonSpaceChars += token.range.length
            }
        }
        var totalNewNonSpaceChars = 0
        for token in newTokens where !token.isWhitespace {
            totalNewNonSpaceChars += token.range.length
        }
        let denom = max(1, max(totalOldNonSpaceChars, totalNewNonSpaceChars))
        guard Double(sharedNonSpaceChars) / Double(denom) >= 0.25 else {
            return ([], [])
        }

        let oldRanges = coalesceRanges(
            oldTokens.enumerated().compactMap { removedIdx.contains($0.offset) ? $0.element.range : nil }
        )
        let newRanges = coalesceRanges(
            newTokens.enumerated().compactMap { insertedIdx.contains($0.offset) ? $0.element.range : nil }
        )
        return (oldRanges, newRanges)
    }

    private static func tokenize(_ text: NSString) -> [LineToken] {
        var tokens: [LineToken] = []
        let length = text.length
        var i = 0
        while i < length {
            let start = i
            let ch = text.character(at: i)
            if ch == 32 || ch == 9 {
                while i < length, text.character(at: i) == 32 || text.character(at: i) == 9 { i += 1 }
                let range = NSRange(location: start, length: i - start)
                tokens.append(LineToken(text: text.substring(with: range), range: range, isWhitespace: true))
            } else if isWordChar(ch) {
                while i < length, isWordChar(text.character(at: i)) { i += 1 }
                let range = NSRange(location: start, length: i - start)
                tokens.append(LineToken(text: text.substring(with: range), range: range, isWhitespace: false))
            } else {
                i += 1
                let range = NSRange(location: start, length: 1)
                tokens.append(LineToken(text: text.substring(with: range), range: range, isWhitespace: false))
            }
        }
        return tokens
    }

    private static func isWordChar(_ ch: unichar) -> Bool {
        (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || (ch >= 48 && ch <= 57) || ch == 95
    }

    private static func coalesceRanges(_ ranges: [NSRange]) -> [NSRange] {
        guard !ranges.isEmpty else { return [] }
        var merged: [NSRange] = [ranges[0]]
        for range in ranges.dropFirst() {
            let last = merged[merged.count - 1]
            if range.location <= NSMaxRange(last) {
                let end = max(NSMaxRange(last), NSMaxRange(range))
                merged[merged.count - 1] = NSRange(location: last.location, length: end - last.location)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private static func splitLines(_ text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.count > 1, lines.last == "" {
            lines.removeLast()
        }
        return lines
    }
}
