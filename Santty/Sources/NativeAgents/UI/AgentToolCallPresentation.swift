import AppKit
import Foundation

// MARK: - Semantic File Icon Renderer (Vector-Drawn, Retina-Sharp)

enum AgentFileIconKind: String, Sendable, Equatable, Hashable {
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
    case json
    case markdown
    case config
    case python
    case go
    case rust
    case shell
    case css
    case html
    case sql
    case env
    case cFamily
    case generic

    static func resolve(for filename: String) -> AgentFileIconKind {
        let lower = (filename as NSString).lastPathComponent.lowercased()

        // Special config / tool filenames first
        if lower == "package.json" || lower == "package-lock.json" {
            return .nodePackage
        }
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.") || lower.hasSuffix(".dockerfile") || lower == "containerfile" {
            return .docker
        }
        if lower.hasPrefix("vitest.config.") || lower == "vitest.workspace.ts" || lower == "vitest.workspace.js" {
            return .vitest
        }
        if lower.hasPrefix("vite.config.") {
            return .vite
        }
        if lower == ".env" || lower.hasPrefix(".env.") {
            return .env
        }
        if lower.hasPrefix("tsconfig") && lower.hasSuffix(".json") {
            return .typescript
        }
        if lower == "makefile" || lower == "cmakelists.txt" {
            return .shell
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
        case "json", "jsonc", "json5":
            return .json
        case "md", "mdx", "markdown":
            return .markdown
        case "yml", "yaml", "toml", "ini", "plist", "conf":
            return .config
        case "py", "pyi":
            return .python
        case "go":
            return .go
        case "rs":
            return .rust
        case "sh", "zsh", "bash", "fish":
            return .shell
        case "css", "scss", "sass", "less":
            return .css
        case "html", "htm", "xml", "svg":
            return .html
        case "sql", "sqlite":
            return .sql
        case "c", "h", "cpp", "cc", "cxx", "hpp", "m", "mm":
            return .cFamily
        default:
            return .generic
        }
    }
}

@MainActor
enum AgentFileIconRenderer {
    private struct CacheKey: Hashable {
        let kind: AgentFileIconKind
        let pixelSize: Int
    }

    private static var cache: [CacheKey: NSImage] = [:]
    private static var shieldCache: [Int: NSImage] = [:]

    static func image(for kind: AgentFileIconKind, pointSize: CGFloat) -> NSImage {
        let quantized = max(10, Int((pointSize * 2).rounded()))
        let key = CacheKey(kind: kind, pixelSize: quantized)
        if let hit = cache[key] {
            return hit
        }
        let size = CGFloat(quantized) / 2.0
        let img = render(kind: kind, size: size)
        cache[key] = img
        return img
    }

    static func shieldImage(pointSize: CGFloat) -> NSImage {
        let quantized = max(10, Int((pointSize * 2).rounded()))
        if let hit = shieldCache[quantized] {
            return hit
        }
        let size = CGFloat(quantized) / 2.0
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .light)
        let symbol = NSImage(systemSymbolName: "shield", accessibilityDescription: "Protected execution")?
            .withSymbolConfiguration(config)
        let rendered = NSImage(size: NSSize(width: size + 1, height: size + 1), flipped: false) { rect in
            if let symbol {
                let tinted = symbol.copy() as? NSImage ?? symbol
                let symSize = tinted.size
                let drawRect = NSRect(
                    x: (rect.width - symSize.width) / 2,
                    y: (rect.height - symSize.height) / 2,
                    width: symSize.width,
                    height: symSize.height
                )
                NSColor.white.withAlphaComponent(0.36).set()
                tinted.draw(in: drawRect)
                NSColor.white.withAlphaComponent(0.36).setFill()
                drawRect.fill(using: .sourceAtop)
            }
            return true
        }
        rendered.isTemplate = false
        shieldCache[quantized] = rendered
        return rendered
    }

    private static func render(kind: AgentFileIconKind, size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            switch kind {
            case .typescript:
                drawMonogram("TS", color: NSColor(srgbRed: 0.25, green: 0.56, blue: 0.87, alpha: 1), in: rect)
            case .typescriptTest:
                drawMonogram("TS", color: NSColor(srgbRed: 0.89, green: 0.52, blue: 0.24, alpha: 1), in: rect)
            case .javascript:
                drawMonogram("JS", color: NSColor(srgbRed: 0.94, green: 0.83, blue: 0.24, alpha: 1), in: rect)
            case .javascriptTest:
                drawMonogram("JS", color: NSColor(srgbRed: 0.89, green: 0.52, blue: 0.24, alpha: 1), in: rect)
            case .nodePackage:
                drawNodeHexagon(in: rect)
            case .react:
                drawReactAtom(in: rect)
            case .vite:
                drawViteBolt(in: rect)
            case .vitest:
                drawVitestMark(in: rect)
            case .docker:
                drawDockerWhale(in: rect)
            case .swift:
                drawMonogram("SW", color: NSColor(srgbRed: 0.95, green: 0.36, blue: 0.24, alpha: 1), in: rect)
            case .json:
                drawMonogram("{}", color: NSColor(srgbRed: 0.85, green: 0.78, blue: 0.32, alpha: 1), in: rect)
            case .markdown:
                drawMonogram("M↓", color: NSColor(srgbRed: 0.38, green: 0.65, blue: 0.82, alpha: 1), in: rect)
            case .config:
                drawMonogram("⚙", color: NSColor(srgbRed: 0.72, green: 0.56, blue: 0.88, alpha: 1), in: rect)
            case .python:
                drawMonogram("PY", color: NSColor(srgbRed: 0.31, green: 0.62, blue: 0.86, alpha: 1), in: rect)
            case .go:
                drawMonogram("GO", color: NSColor(srgbRed: 0.16, green: 0.72, blue: 0.86, alpha: 1), in: rect)
            case .rust:
                drawMonogram("RS", color: NSColor(srgbRed: 0.87, green: 0.59, blue: 0.44, alpha: 1), in: rect)
            case .shell:
                drawMonogram(">_", color: NSColor(srgbRed: 0.39, green: 0.78, blue: 0.42, alpha: 1), in: rect)
            case .css:
                drawMonogram("#", color: NSColor(srgbRed: 0.30, green: 0.66, blue: 0.96, alpha: 1), in: rect)
            case .html:
                drawMonogram("<>", color: NSColor(srgbRed: 0.91, green: 0.42, blue: 0.24, alpha: 1), in: rect)
            case .sql:
                drawMonogram("DB", color: NSColor(srgbRed: 0.30, green: 0.76, blue: 0.72, alpha: 1), in: rect)
            case .env:
                drawMonogram("•=", color: NSColor(srgbRed: 0.92, green: 0.81, blue: 0.30, alpha: 1), in: rect)
            case .cFamily:
                drawMonogram("C", color: NSColor(srgbRed: 0.42, green: 0.62, blue: 0.88, alpha: 1), in: rect)
            case .generic:
                drawGenericDoc(in: rect)
            }
            return true
        }
        img.isTemplate = false
        return img
    }

    private static func drawMonogram(_ text: String, color: NSColor, in rect: NSRect) {
        let fontSize = rect.height * (text.count >= 2 ? 0.62 : 0.74)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let measured = str.size()
        let drawPoint = NSPoint(
            x: floor((rect.width - measured.width) / 2),
            y: floor((rect.height - measured.height) / 2)
        )
        str.draw(at: drawPoint)
    }

    private static func drawNodeHexagon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let cx = rect.midX
        let cy = rect.midY
        let r = s * 0.43
        let hex = NSBezierPath()
        for i in 0..<6 {
            let angle = CGFloat(i) * (.pi / 3.0) - (.pi / 2.0)
            let pt = NSPoint(x: cx + r * cos(angle), y: cy + r * sin(angle))
            if i == 0 { hex.move(to: pt) } else { hex.line(to: pt) }
        }
        hex.close()
        let green = NSColor(srgbRed: 0.45, green: 0.74, blue: 0.44, alpha: 1)
        green.setStroke()
        hex.lineWidth = max(1.0, s * 0.095)
        hex.stroke()

        let font = NSFont.systemFont(ofSize: s * 0.40, weight: .bold)
        let str = NSAttributedString(string: "JS", attributes: [.font: font, .foregroundColor: green])
        let sz = str.size()
        str.draw(at: NSPoint(x: cx - sz.width / 2, y: cy - sz.height / 2))
    }

    private static func drawReactAtom(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let cx = rect.midX
        let cy = rect.midY
        let cyan = NSColor(srgbRed: 0.38, green: 0.78, blue: 0.96, alpha: 1)
        cyan.setStroke()
        cyan.setFill()

        let rx = s * 0.42
        let ry = s * 0.17
        for deg in [0.0, 60.0, 120.0] {
            NSGraphicsContext.saveGraphicsState()
            let t = NSAffineTransform()
            t.translateX(by: cx, yBy: cy)
            t.rotate(byDegrees: deg)
            t.concat()
            let oval = NSBezierPath(ovalIn: NSRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2))
            oval.lineWidth = max(0.85, s * 0.075)
            oval.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
        let dotR = s * 0.095
        NSBezierPath(ovalIn: NSRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)).fill()
    }

    private static func drawViteBolt(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let purple = NSColor(srgbRed: 0.64, green: 0.45, blue: 0.98, alpha: 1)
        let yellow = NSColor(srgbRed: 1.0, green: 0.80, blue: 0.24, alpha: 1)

        // Outer V shield
        let v = NSBezierPath()
        v.move(to: NSPoint(x: rect.minX + s * 0.12, y: rect.minY + s * 0.18))
        v.line(to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.10))
        v.line(to: NSPoint(x: rect.maxX - s * 0.12, y: rect.minY + s * 0.18))
        v.line(to: NSPoint(x: rect.midX, y: rect.minY + s * 0.30))
        v.close()
        purple.setFill()
        v.fill()

        // Inner lightning bolt
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: rect.midX + s * 0.04, y: rect.minY + s * 0.10))
        bolt.line(to: NSPoint(x: rect.midX - s * 0.14, y: rect.midY + s * 0.02))
        bolt.line(to: NSPoint(x: rect.midX + s * 0.01, y: rect.midY + s * 0.02))
        bolt.line(to: NSPoint(x: rect.midX - s * 0.05, y: rect.maxY - s * 0.22))
        bolt.line(to: NSPoint(x: rect.midX + s * 0.14, y: rect.midY - s * 0.06))
        bolt.line(to: NSPoint(x: rect.midX, y: rect.midY - s * 0.06))
        bolt.close()
        yellow.setFill()
        bolt.fill()
    }

    private static func drawVitestMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let green = NSColor(srgbRed: 0.56, green: 0.78, blue: 0.26, alpha: 1)
        let yellow = NSColor(srgbRed: 0.99, green: 0.82, blue: 0.24, alpha: 1)

        let check = NSBezierPath()
        check.move(to: NSPoint(x: rect.minX + s * 0.14, y: rect.midY + s * 0.02))
        check.line(to: NSPoint(x: rect.midX - s * 0.02, y: rect.maxY - s * 0.16))
        check.line(to: NSPoint(x: rect.maxX - s * 0.12, y: rect.minY + s * 0.22))
        check.lineWidth = max(1.5, s * 0.14)
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        green.setStroke()
        check.stroke()

        let spark = NSBezierPath()
        spark.move(to: NSPoint(x: rect.midX + s * 0.02, y: rect.minY + s * 0.10))
        spark.line(to: NSPoint(x: rect.midX - s * 0.12, y: rect.midY - s * 0.02))
        spark.line(to: NSPoint(x: rect.midX + s * 0.01, y: rect.midY - s * 0.02))
        spark.line(to: NSPoint(x: rect.midX - s * 0.04, y: rect.midY + s * 0.22))
        spark.line(to: NSPoint(x: rect.midX + s * 0.12, y: rect.midY - s * 0.08))
        spark.line(to: NSPoint(x: rect.midX, y: rect.midY - s * 0.08))
        spark.close()
        yellow.setFill()
        spark.fill()
    }

    private static func drawDockerWhale(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let blue = NSColor(srgbRed: 0.19, green: 0.62, blue: 0.95, alpha: 1)
        blue.setFill()

        // Container boxes on top
        let box = s * 0.14
        let gap = s * 0.04
        let baseY = rect.midY - box * 0.6
        for i in 0..<3 {
            let x = rect.minX + s * 0.18 + CGFloat(i) * (box + gap)
            NSBezierPath(roundedRect: NSRect(x: x, y: baseY, width: box, height: box), xRadius: 0.8, yRadius: 0.8).fill()
        }
        NSBezierPath(roundedRect: NSRect(x: rect.minX + s * 0.18 + box + gap, y: baseY - box - gap, width: box, height: box), xRadius: 0.8, yRadius: 0.8).fill()

        // Whale body
        let body = NSBezierPath()
        body.move(to: NSPoint(x: rect.minX + s * 0.10, y: rect.midY + s * 0.08))
        body.line(to: NSPoint(x: rect.maxX - s * 0.14, y: rect.midY + s * 0.08))
        body.curve(
            to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.14),
            controlPoint1: NSPoint(x: rect.maxX - s * 0.14, y: rect.maxY - s * 0.14),
            controlPoint2: NSPoint(x: rect.maxX - s * 0.30, y: rect.maxY - s * 0.14)
        )
        body.curve(
            to: NSPoint(x: rect.minX + s * 0.10, y: rect.midY + s * 0.08),
            controlPoint1: NSPoint(x: rect.minX + s * 0.16, y: rect.maxY - s * 0.14),
            controlPoint2: NSPoint(x: rect.minX + s * 0.10, y: rect.maxY - s * 0.24)
        )
        body.close()
        body.fill()
    }

    private static func drawGenericDoc(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let color = NSColor.white.withAlphaComponent(0.45)
        let doc = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.20, y: rect.minY + s * 0.12, width: s * 0.60, height: s * 0.76),
            xRadius: s * 0.10,
            yRadius: s * 0.10
        )
        doc.lineWidth = max(1.0, s * 0.085)
        color.setStroke()
        doc.stroke()

        for row in 0..<2 {
            let y = rect.minY + s * (0.40 + CGFloat(row) * 0.20)
            let line = NSBezierPath()
            line.move(to: NSPoint(x: rect.minX + s * 0.34, y: y))
            line.line(to: NSPoint(x: rect.maxX - s * 0.34, y: y))
            line.lineWidth = max(0.9, s * 0.08)
            line.stroke()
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
                toolTip: fileRef.fullPath
            )
        }

        let (verb, summary) = formatActionVerbAndSummary(for: call, isRunning: isRunning)
        let isCommandBacked = call.kind == .execute
            || approvedToolCallIDs.contains(call.id)
            || hasCommandInput(call.rawInput)
            || (call.kind == .search && verb == "Ran")
        let showChevron = hasDetails || call.kind == .execute || call.kind == .search

        return AgentToolCallPresentation(
            style: .action(
                verb: verb,
                summary: summary,
                showShield: isCommandBacked,
                showChevron: showChevron
            ),
            isRunning: isRunning,
            isFailed: isFailed,
            hasDetails: hasDetails,
            toolTip: call.title
        )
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
            case let .action(verb, summary, _, _):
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

        let clean = stripLeadingVerb(from: call.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let body = clean.isEmpty ? call.title : clean
        switch call.kind {
        case .execute:
            return "Running \(body)"
        case .search:
            if body.lowercased().hasPrefix("search ") {
                return "Searching \(String(body.dropFirst("search ".count)))"
            }
            return "Searching \(body)"
        case .fetch:
            return "Fetching \(body)"
        case .think:
            return "Thinking"
        case .read:
            return "Reading \(body)"
        case .edit:
            return "Editing \(body)"
        case .delete:
            return "Deleting \(body)"
        case .move:
            return "Moving \(body)"
        case .other:
            return call.title.isEmpty ? "Working" : call.title
        }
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
            case .fetch, .think, .other: others += 1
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
        case .execute, .search, .think, .fetch:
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

    private static func resolveFileReference(for call: AgentToolCallSnapshot) -> AgentParsedFileReference? {
        if let firstLoc = call.locations.first,
           let parsed = AgentParsedFileReference.parse(location: firstLoc) {
            if parsed.lineAnchor == nil, let range = ACPProtocol.extractLineRange(from: call.rawInput) {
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

        if let inputPath = ACPProtocol.extractFilePath(from: call.rawInput),
           let parsed = AgentParsedFileReference.parse(location: inputPath) {
            if let range = ACPProtocol.extractLineRange(from: call.rawInput) {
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
        isRunning: Bool
    ) -> (verb: String?, summary: String) {
        let singleLine = call.title
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitle = singleLine.isEmpty ? "Tool" : singleLine
        let stripped = stripLeadingVerb(from: rawTitle)

        switch call.kind {
        case .execute:
            return (isRunning ? "Running" : "Ran", stripped.isEmpty ? rawTitle : stripped)

        case .search:
            let lower = stripped.lowercased()
            if lower.hasPrefix("search ") || lower.hasPrefix("find ") || lower.hasPrefix("list ") || lower.hasPrefix("grep ") {
                return (isRunning ? "Running" : "Ran", stripped)
            }
            if rawTitle.lowercased().hasPrefix("search:") {
                let query = String(rawTitle.dropFirst("search:".count)).trimmingCharacters(in: .whitespaces)
                return (isRunning ? "Searching" : "Searched", query.isEmpty ? rawTitle : query)
            }
            return (isRunning ? "Searching" : "Searched", stripped.isEmpty ? rawTitle : stripped)

        case .fetch:
            return (isRunning ? "Fetching" : "Fetched", stripped.isEmpty ? rawTitle : stripped)

        case .think:
            return (isRunning ? "Thinking" : "Thought", stripped.isEmpty ? rawTitle : stripped)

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
            ]
            for (prefix, verb) in recognizedPrefixes where lower.hasPrefix(prefix) {
                let rest = String(rawTitle.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    return (verb, rest)
                }
            }
            return (nil, rawTitle)
        }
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

    private static func hasCommandInput(_ rawInput: AgentJSONValue?) -> Bool {
        guard let rawInput else { return false }
        return rawInput["command"] != nil
            || rawInput["CommandLine"] != nil
            || rawInput["commandLine"] != nil
            || rawInput["cmd"] != nil
    }
}
