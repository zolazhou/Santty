import AppKit
import Foundation

// MARK: - Semantic File Icon Renderer (Vector-Drawn, Retina-Sharp)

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

@MainActor
enum AgentFileIconRenderer {
    private struct CacheKey: Hashable {
        let kind: AgentFileIconKind
        let pixelSize: Int
    }

    private struct ChevronCacheKey: Hashable {
        let isExpanded: Bool
        let pixelSize: Int
        let rgba: UInt32
    }

    private static var cache: [CacheKey: NSImage] = [:]
    private static var shieldCache: [Int: NSImage] = [:]
    private static var chevronCache: [ChevronCacheKey: NSImage] = [:]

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

    /// Renders a crisp inline disclosure chevron where collapsed (`>`) and expanded (`v`)
    /// are exact 90° rotations of the same vector path around the center of a square box.
    static func disclosureChevronImage(
        isExpanded: Bool,
        boxSize: CGFloat,
        color: NSColor
    ) -> NSImage {
        let quantized = max(16, Int((boxSize * 2).rounded()))
        let size = CGFloat(quantized) / 2.0
        let cacheKey = srgbColorKey(color).map {
            ChevronCacheKey(isExpanded: isExpanded, pixelSize: quantized, rgba: $0)
        }
        if let cacheKey, let hit = chevronCache[cacheKey] {
            return hit
        }

        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let cx = rect.midX
            let cy = rect.midY
            let arm = size * 0.26
            let depth = arm * 0.5
            let path = NSBezierPath()
            if isExpanded {
                // Exact 90° clockwise rotation of the right-pointing chevron around (cx, cy).
                path.move(to: NSPoint(x: cx - arm, y: cy + depth))
                path.line(to: NSPoint(x: cx, y: cy - depth))
                path.line(to: NSPoint(x: cx + arm, y: cy + depth))
            } else {
                path.move(to: NSPoint(x: cx - depth, y: cy + arm))
                path.line(to: NSPoint(x: cx + depth, y: cy))
                path.line(to: NSPoint(x: cx - depth, y: cy - arm))
            }
            path.lineWidth = max(1.15, size * 0.12)
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            color.setStroke()
            path.stroke()
            return true
        }
        img.isTemplate = false
        if let cacheKey {
            chevronCache[cacheKey] = img
        }
        return img
    }

    /// Builds `" "` + a vertically centered disclosure chevron attachment aligned to `font`'s
    /// visual midline so collapsed and expanded chevrons rotate in place without baseline drift.
    static func disclosureChevronAttributedString(
        isExpanded: Bool,
        font: NSFont,
        color: NSColor,
        paragraphStyle: NSParagraphStyle? = nil
    ) -> NSAttributedString {
        var spaceAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        if let paragraphStyle {
            spaceAttrs[.paragraphStyle] = paragraphStyle
        }

        let out = NSMutableAttributedString(string: " ", attributes: spaceAttrs)
        let boxSize = max(9, ceil(font.pointSize * 0.8))
        let image = disclosureChevronImage(isExpanded: isExpanded, boxSize: boxSize, color: color)
        let attachment = NSTextAttachment()
        attachment.image = image
        let targetCenter = (font.xHeight + font.capHeight) * 0.25
        let yOffset = ((targetCenter - boxSize * 0.5) * 2).rounded() / 2
        attachment.bounds = NSRect(x: 0, y: yOffset, width: boxSize, height: boxSize)

        let attachmentString = NSMutableAttributedString(attachment: attachment)
        attachmentString.addAttributes(spaceAttrs, range: NSRange(location: 0, length: attachmentString.length))
        out.append(attachmentString)
        return out
    }

    private static func srgbColorKey(_ color: NSColor) -> UInt32? {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        let r = UInt32((max(0, min(1, srgb.redComponent)) * 255).rounded())
        let g = UInt32((max(0, min(1, srgb.greenComponent)) * 255).rounded())
        let b = UInt32((max(0, min(1, srgb.blueComponent)) * 255).rounded())
        let a = UInt32((max(0, min(1, srgb.alphaComponent)) * 255).rounded())
        return (r << 24) | (g << 16) | (b << 8) | a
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
                drawSwiftBird(in: rect)
            case .vue:
                drawVueMark(in: rect)
            case .svelte:
                drawSvelteMark(in: rect)
            case .json:
                drawMonogram("{}", color: NSColor(srgbRed: 0.92, green: 0.82, blue: 0.34, alpha: 1), in: rect)
            case .yaml:
                drawYamlMark(in: rect)
            case .xml:
                drawMonogram("</>", color: NSColor(srgbRed: 0.92, green: 0.56, blue: 0.28, alpha: 1), in: rect)
            case .svg:
                drawSvgMark(in: rect)
            case .markdown:
                drawMarkdownMark(in: rect)
            case .config:
                drawGearIcon(color: NSColor(srgbRed: 0.72, green: 0.58, blue: 0.90, alpha: 1), in: rect)
            case .python:
                drawPythonMark(in: rect)
            case .go:
                drawMonogram("GO", color: NSColor(srgbRed: 0.16, green: 0.76, blue: 0.89, alpha: 1), in: rect)
            case .rust:
                drawGearIcon(color: NSColor(srgbRed: 0.88, green: 0.54, blue: 0.36, alpha: 1), in: rect)
            case .shell:
                drawShellPrompt(in: rect)
            case .css:
                drawMonogram("#", color: NSColor(srgbRed: 0.30, green: 0.66, blue: 0.96, alpha: 1), in: rect)
            case .scss:
                drawMonogram("#", color: NSColor(srgbRed: 0.88, green: 0.44, blue: 0.68, alpha: 1), in: rect)
            case .html:
                drawMonogram("<>", color: NSColor(srgbRed: 0.92, green: 0.43, blue: 0.26, alpha: 1), in: rect)
            case .sql:
                drawDatabaseIcon(in: rect)
            case .env:
                drawEnvKey(in: rect)
            case .git:
                drawGitBranch(in: rect)
            case .cFamily:
                drawMonogram("C", color: NSColor(srgbRed: 0.42, green: 0.64, blue: 0.92, alpha: 1), in: rect)
            case .java:
                drawMonogram("JV", color: NSColor(srgbRed: 0.92, green: 0.44, blue: 0.36, alpha: 1), in: rect)
            case .kotlin:
                drawKotlinMark(in: rect)
            case .ruby:
                drawRubyGem(in: rect)
            case .php:
                drawMonogram("PHP", color: NSColor(srgbRed: 0.54, green: 0.56, blue: 0.89, alpha: 1), in: rect)
            case .csharp:
                drawMonogram("C#", color: NSColor(srgbRed: 0.64, green: 0.48, blue: 0.92, alpha: 1), in: rect)
            case .graphql:
                drawGraphQLMark(in: rect)
            case .proto:
                drawMonogram("PB", color: NSColor(srgbRed: 0.34, green: 0.78, blue: 0.74, alpha: 1), in: rect)
            case .image:
                drawImageIcon(in: rect)
            case .pdf:
                drawPdfIcon(in: rect)
            case .archive:
                drawArchiveIcon(in: rect)
            case .lock:
                drawLockIcon(in: rect)
            case .text:
                drawTextDoc(in: rect)
            case .folder:
                drawFolderIcon(in: rect)
            case .generic:
                drawGenericDoc(in: rect)
            }
            return true
        }
        img.isTemplate = false
        return img
    }

    private static func drawMonogram(_ text: String, color: NSColor, in rect: NSRect) {
        let scale: CGFloat = switch text.count {
        case 3...: 0.46
        case 2: 0.62
        default: 0.74
        }
        let fontSize = rect.height * scale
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

    private static func drawSwiftBird(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let x0 = rect.minX
        let y0 = rect.minY
        let bird = NSBezierPath()
        bird.move(to: NSPoint(x: x0 + s * 0.60, y: y0 + s * 0.14))
        bird.curve(
            to: NSPoint(x: x0 + s * 0.84, y: y0 + s * 0.76),
            controlPoint1: NSPoint(x: x0 + s * 0.86, y: y0 + s * 0.30),
            controlPoint2: NSPoint(x: x0 + s * 0.90, y: y0 + s * 0.58)
        )
        bird.curve(
            to: NSPoint(x: x0 + s * 0.88, y: y0 + s * 0.86),
            controlPoint1: NSPoint(x: x0 + s * 0.90, y: y0 + s * 0.80),
            controlPoint2: NSPoint(x: x0 + s * 0.91, y: y0 + s * 0.84)
        )
        bird.curve(
            to: NSPoint(x: x0 + s * 0.12, y: y0 + s * 0.64),
            controlPoint1: NSPoint(x: x0 + s * 0.64, y: y0 + s * 0.92),
            controlPoint2: NSPoint(x: x0 + s * 0.28, y: y0 + s * 0.88)
        )
        bird.curve(
            to: NSPoint(x: x0 + s * 0.54, y: y0 + s * 0.66),
            controlPoint1: NSPoint(x: x0 + s * 0.28, y: y0 + s * 0.72),
            controlPoint2: NSPoint(x: x0 + s * 0.44, y: y0 + s * 0.72)
        )
        bird.curve(
            to: NSPoint(x: x0 + s * 0.18, y: y0 + s * 0.26),
            controlPoint1: NSPoint(x: x0 + s * 0.38, y: y0 + s * 0.54),
            controlPoint2: NSPoint(x: x0 + s * 0.24, y: y0 + s * 0.40)
        )
        bird.curve(
            to: NSPoint(x: x0 + s * 0.56, y: y0 + s * 0.48),
            controlPoint1: NSPoint(x: x0 + s * 0.32, y: y0 + s * 0.36),
            controlPoint2: NSPoint(x: x0 + s * 0.46, y: y0 + s * 0.44)
        )
        bird.curve(
            to: NSPoint(x: x0 + s * 0.34, y: y0 + s * 0.20),
            controlPoint1: NSPoint(x: x0 + s * 0.46, y: y0 + s * 0.38),
            controlPoint2: NSPoint(x: x0 + s * 0.38, y: y0 + s * 0.28)
        )
        bird.curve(
            to: NSPoint(x: x0 + s * 0.66, y: y0 + s * 0.44),
            controlPoint1: NSPoint(x: x0 + s * 0.48, y: y0 + s * 0.30),
            controlPoint2: NSPoint(x: x0 + s * 0.58, y: y0 + s * 0.38)
        )
        bird.curve(
            to: NSPoint(x: x0 + s * 0.60, y: y0 + s * 0.14),
            controlPoint1: NSPoint(x: x0 + s * 0.70, y: y0 + s * 0.32),
            controlPoint2: NSPoint(x: x0 + s * 0.68, y: y0 + s * 0.22)
        )
        bird.close()
        NSColor(srgbRed: 0.96, green: 0.38, blue: 0.22, alpha: 1).setFill()
        bird.fill()
    }

    private static func drawVueMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let outer = NSBezierPath()
        outer.move(to: NSPoint(x: rect.minX + s * 0.10, y: rect.minY + s * 0.18))
        outer.line(to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.12))
        outer.line(to: NSPoint(x: rect.maxX - s * 0.10, y: rect.minY + s * 0.18))
        outer.line(to: NSPoint(x: rect.maxX - s * 0.26, y: rect.minY + s * 0.18))
        outer.line(to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.34))
        outer.line(to: NSPoint(x: rect.minX + s * 0.26, y: rect.minY + s * 0.18))
        outer.close()
        NSColor(srgbRed: 0.26, green: 0.76, blue: 0.52, alpha: 1).setFill()
        outer.fill()

        let inner = NSBezierPath()
        inner.move(to: NSPoint(x: rect.minX + s * 0.26, y: rect.minY + s * 0.18))
        inner.line(to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.34))
        inner.line(to: NSPoint(x: rect.maxX - s * 0.26, y: rect.minY + s * 0.18))
        inner.line(to: NSPoint(x: rect.maxX - s * 0.38, y: rect.minY + s * 0.18))
        inner.line(to: NSPoint(x: rect.midX, y: rect.midY + s * 0.04))
        inner.line(to: NSPoint(x: rect.minX + s * 0.38, y: rect.minY + s * 0.18))
        inner.close()
        NSColor(srgbRed: 0.24, green: 0.44, blue: 0.56, alpha: 1).setFill()
        inner.fill()
    }

    private static func drawSvelteMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let ribbon = NSBezierPath()
        ribbon.move(to: NSPoint(x: rect.maxX - s * 0.24, y: rect.minY + s * 0.22))
        ribbon.curve(
            to: NSPoint(x: rect.minX + s * 0.24, y: rect.midY - s * 0.04),
            controlPoint1: NSPoint(x: rect.minX + s * 0.46, y: rect.minY + s * 0.10),
            controlPoint2: NSPoint(x: rect.minX + s * 0.18, y: rect.minY + s * 0.28)
        )
        ribbon.curve(
            to: NSPoint(x: rect.maxX - s * 0.24, y: rect.midY + s * 0.06),
            controlPoint1: NSPoint(x: rect.midX, y: rect.midY + s * 0.02),
            controlPoint2: NSPoint(x: rect.maxX - s * 0.16, y: rect.midY - s * 0.04)
        )
        ribbon.curve(
            to: NSPoint(x: rect.minX + s * 0.26, y: rect.maxY - s * 0.18),
            controlPoint1: NSPoint(x: rect.maxX - s * 0.18, y: rect.maxY - s * 0.18),
            controlPoint2: NSPoint(x: rect.midX, y: rect.maxY - s * 0.08)
        )
        ribbon.lineWidth = max(1.6, s * 0.16)
        ribbon.lineCapStyle = .round
        ribbon.lineJoinStyle = .round
        NSColor(srgbRed: 1.0, green: 0.34, blue: 0.16, alpha: 1).setStroke()
        ribbon.stroke()
    }

    private static func drawPythonMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let blue = NSColor(srgbRed: 0.28, green: 0.58, blue: 0.86, alpha: 1)
        let yellow = NSColor(srgbRed: 0.98, green: 0.80, blue: 0.26, alpha: 1)

        let upper = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.24, y: rect.minY + s * 0.14, width: s * 0.44, height: s * 0.34),
            xRadius: s * 0.12,
            yRadius: s * 0.12
        )
        blue.setFill()
        upper.fill()

        let upperStem = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.14, y: rect.minY + s * 0.30, width: s * 0.32, height: s * 0.24),
            xRadius: s * 0.09,
            yRadius: s * 0.09
        )
        upperStem.fill()

        let lower = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.32, y: rect.maxY - s * 0.48, width: s * 0.44, height: s * 0.34),
            xRadius: s * 0.12,
            yRadius: s * 0.12
        )
        yellow.setFill()
        lower.fill()

        let lowerStem = NSBezierPath(
            roundedRect: NSRect(x: rect.maxX - s * 0.46, y: rect.minY + s * 0.46, width: s * 0.32, height: s * 0.24),
            xRadius: s * 0.09,
            yRadius: s * 0.09
        )
        lowerStem.fill()

        NSColor(white: 0.12, alpha: 0.9).setFill()
        let eyeR = max(0.8, s * 0.048)
        NSBezierPath(ovalIn: NSRect(x: rect.minX + s * 0.35 - eyeR, y: rect.minY + s * 0.25 - eyeR, width: eyeR * 2, height: eyeR * 2)).fill()
        NSBezierPath(ovalIn: NSRect(x: rect.maxX - s * 0.35 - eyeR, y: rect.maxY - s * 0.25 - eyeR, width: eyeR * 2, height: eyeR * 2)).fill()
    }

    private static func drawMarkdownMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let blue = NSColor(srgbRed: 0.40, green: 0.68, blue: 0.88, alpha: 1)
        let box = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.09, y: rect.minY + s * 0.20, width: s * 0.82, height: s * 0.60),
            xRadius: s * 0.11,
            yRadius: s * 0.11
        )
        box.lineWidth = max(1.0, s * 0.085)
        blue.setStroke()
        box.stroke()

        let m = NSBezierPath()
        m.move(to: NSPoint(x: rect.minX + s * 0.23, y: rect.maxY - s * 0.33))
        m.line(to: NSPoint(x: rect.minX + s * 0.23, y: rect.minY + s * 0.35))
        m.line(to: NSPoint(x: rect.minX + s * 0.37, y: rect.midY + s * 0.03))
        m.line(to: NSPoint(x: rect.minX + s * 0.51, y: rect.minY + s * 0.35))
        m.line(to: NSPoint(x: rect.minX + s * 0.51, y: rect.maxY - s * 0.33))
        m.lineWidth = max(1.0, s * 0.085)
        m.lineCapStyle = .round
        m.lineJoinStyle = .round
        m.stroke()

        let arrow = NSBezierPath()
        let ax = rect.maxX - s * 0.26
        arrow.move(to: NSPoint(x: ax, y: rect.minY + s * 0.34))
        arrow.line(to: NSPoint(x: ax, y: rect.maxY - s * 0.33))
        arrow.move(to: NSPoint(x: ax - s * 0.09, y: rect.maxY - s * 0.42))
        arrow.line(to: NSPoint(x: ax, y: rect.maxY - s * 0.33))
        arrow.line(to: NSPoint(x: ax + s * 0.09, y: rect.maxY - s * 0.42))
        arrow.lineWidth = max(1.0, s * 0.085)
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        arrow.stroke()
    }

    private static func drawGearIcon(color: NSColor, in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let cx = rect.midX
        let cy = rect.midY
        color.setStroke()
        let outerR = s * 0.27
        let ring = NSBezierPath(ovalIn: NSRect(x: cx - outerR, y: cy - outerR, width: outerR * 2, height: outerR * 2))
        ring.lineWidth = max(1.3, s * 0.13)
        ring.stroke()

        let toothIn = s * 0.29
        let toothOut = s * 0.43
        let teeth = NSBezierPath()
        for i in 0..<8 {
            let angle = CGFloat(i) * (.pi / 4.0)
            teeth.move(to: NSPoint(x: cx + toothIn * cos(angle), y: cy + toothIn * sin(angle)))
            teeth.line(to: NSPoint(x: cx + toothOut * cos(angle), y: cy + toothOut * sin(angle)))
        }
        teeth.lineWidth = max(1.2, s * 0.12)
        teeth.lineCapStyle = .round
        teeth.stroke()
    }

    private static func drawYamlMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let rose = NSColor(srgbRed: 0.90, green: 0.42, blue: 0.56, alpha: 1)
        let soft = NSColor(srgbRed: 0.94, green: 0.64, blue: 0.72, alpha: 1)
        let rows: [(CGFloat, CGFloat, CGFloat)] = [
            (0.26, 0.18, 0.42),
            (0.50, 0.30, 0.56),
            (0.74, 0.30, 0.48),
        ]
        for (ry, xStart, width) in rows {
            let y = rect.minY + s * ry
            let dot = NSBezierPath(ovalIn: NSRect(x: rect.minX + s * (xStart - 0.04), y: y - s * 0.055, width: s * 0.11, height: s * 0.11))
            rose.setFill()
            dot.fill()

            let bar = NSBezierPath()
            bar.move(to: NSPoint(x: rect.minX + s * (xStart + 0.14), y: y))
            bar.line(to: NSPoint(x: rect.minX + s * min(0.88, xStart + width), y: y))
            bar.lineWidth = max(1.2, s * 0.105)
            bar.lineCapStyle = .round
            soft.setStroke()
            bar.stroke()
        }
    }

    private static func drawSvgMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let gold = NSColor(srgbRed: 0.98, green: 0.72, blue: 0.24, alpha: 1)
        let cx = rect.midX
        let cy = rect.midY
        let r = s * 0.36
        let diamond = NSBezierPath()
        diamond.move(to: NSPoint(x: cx, y: cy - r))
        diamond.line(to: NSPoint(x: cx + r, y: cy))
        diamond.line(to: NSPoint(x: cx, y: cy + r))
        diamond.line(to: NSPoint(x: cx - r, y: cy))
        diamond.close()
        diamond.lineWidth = max(1.1, s * 0.095)
        gold.setStroke()
        diamond.stroke()

        let dotR = max(1.0, s * 0.09)
        gold.setFill()
        for pt in [
            NSPoint(x: cx, y: cy - r),
            NSPoint(x: cx + r, y: cy),
            NSPoint(x: cx, y: cy + r),
            NSPoint(x: cx - r, y: cy),
        ] {
            NSBezierPath(ovalIn: NSRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2, height: dotR * 2)).fill()
        }
    }

    private static func drawShellPrompt(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let green = NSColor(srgbRed: 0.39, green: 0.82, blue: 0.46, alpha: 1)
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX + s * 0.16, y: rect.minY + s * 0.26))
        path.line(to: NSPoint(x: rect.midX - s * 0.04, y: rect.midY))
        path.line(to: NSPoint(x: rect.minX + s * 0.16, y: rect.maxY - s * 0.26))
        path.move(to: NSPoint(x: rect.midX + s * 0.04, y: rect.maxY - s * 0.26))
        path.line(to: NSPoint(x: rect.maxX - s * 0.14, y: rect.maxY - s * 0.26))
        path.lineWidth = max(1.25, s * 0.115)
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        green.setStroke()
        path.stroke()
    }

    private static func drawDatabaseIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let teal = NSColor(srgbRed: 0.30, green: 0.78, blue: 0.74, alpha: 1)
        teal.setStroke()
        let lw = max(1.0, s * 0.085)
        let left = rect.minX + s * 0.20
        let width = s * 0.60
        let capH = s * 0.22

        let topOval = NSBezierPath(ovalIn: NSRect(x: left, y: rect.minY + s * 0.14, width: width, height: capH))
        topOval.lineWidth = lw
        topOval.stroke()

        let body = NSBezierPath()
        body.move(to: NSPoint(x: left, y: rect.minY + s * 0.25))
        body.line(to: NSPoint(x: left, y: rect.maxY - s * 0.25))
        body.curve(
            to: NSPoint(x: left + width, y: rect.maxY - s * 0.25),
            controlPoint1: NSPoint(x: left, y: rect.maxY - s * 0.10),
            controlPoint2: NSPoint(x: left + width, y: rect.maxY - s * 0.10)
        )
        body.line(to: NSPoint(x: left + width, y: rect.minY + s * 0.25))
        body.move(to: NSPoint(x: left, y: rect.midY))
        body.curve(
            to: NSPoint(x: left + width, y: rect.midY),
            controlPoint1: NSPoint(x: left, y: rect.midY + s * 0.14),
            controlPoint2: NSPoint(x: left + width, y: rect.midY + s * 0.14)
        )
        body.lineWidth = lw
        body.stroke()
    }

    private static func drawEnvKey(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let gold = NSColor(srgbRed: 0.94, green: 0.80, blue: 0.28, alpha: 1)
        gold.setStroke()
        let lw = max(1.15, s * 0.10)
        let r = s * 0.19
        let headCenter = NSPoint(x: rect.minX + s * 0.34, y: rect.midY)
        let head = NSBezierPath(ovalIn: NSRect(x: headCenter.x - r, y: headCenter.y - r, width: r * 2, height: r * 2))
        head.lineWidth = lw
        head.stroke()

        let shaft = NSBezierPath()
        shaft.move(to: NSPoint(x: headCenter.x + r, y: headCenter.y))
        shaft.line(to: NSPoint(x: rect.maxX - s * 0.14, y: headCenter.y))
        shaft.move(to: NSPoint(x: rect.maxX - s * 0.22, y: headCenter.y))
        shaft.line(to: NSPoint(x: rect.maxX - s * 0.22, y: headCenter.y + s * 0.16))
        shaft.move(to: NSPoint(x: rect.maxX - s * 0.36, y: headCenter.y))
        shaft.line(to: NSPoint(x: rect.maxX - s * 0.36, y: headCenter.y + s * 0.12))
        shaft.lineWidth = lw
        shaft.lineCapStyle = .round
        shaft.stroke()
    }

    private static func drawGitBranch(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let coral = NSColor(srgbRed: 0.94, green: 0.38, blue: 0.26, alpha: 1)
        coral.setStroke()
        coral.setFill()

        let leftX = rect.minX + s * 0.32
        let rightX = rect.maxX - s * 0.28
        let topY = rect.minY + s * 0.24
        let botY = rect.maxY - s * 0.24
        let midY = rect.midY

        let lines = NSBezierPath()
        lines.move(to: NSPoint(x: leftX, y: topY))
        lines.line(to: NSPoint(x: leftX, y: botY))
        lines.move(to: NSPoint(x: rightX, y: topY + s * 0.06))
        lines.curve(
            to: NSPoint(x: leftX, y: botY - s * 0.04),
            controlPoint1: NSPoint(x: rightX, y: midY + s * 0.06),
            controlPoint2: NSPoint(x: leftX, y: midY + s * 0.02)
        )
        lines.lineWidth = max(1.1, s * 0.095)
        lines.lineCapStyle = .round
        lines.stroke()

        let r = max(1.2, s * 0.105)
        for pt in [
            NSPoint(x: leftX, y: topY),
            NSPoint(x: leftX, y: botY),
            NSPoint(x: rightX, y: topY + s * 0.06),
        ] {
            NSBezierPath(ovalIn: NSRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)).fill()
        }
    }

    private static func drawKotlinMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let pad = s * 0.16
        let box = NSRect(x: rect.minX + pad, y: rect.minY + pad, width: s - pad * 2, height: s - pad * 2)

        let upper = NSBezierPath()
        upper.move(to: NSPoint(x: box.minX, y: box.minY))
        upper.line(to: NSPoint(x: box.maxX, y: box.minY))
        upper.line(to: NSPoint(x: box.midX, y: box.midY))
        upper.line(to: NSPoint(x: box.minX, y: box.maxY))
        upper.close()
        NSColor(srgbRed: 0.64, green: 0.42, blue: 0.96, alpha: 1).setFill()
        upper.fill()

        let lower = NSBezierPath()
        lower.move(to: NSPoint(x: box.midX, y: box.midY))
        lower.line(to: NSPoint(x: box.maxX, y: box.maxY))
        lower.line(to: NSPoint(x: box.minX, y: box.maxY))
        lower.close()
        NSColor(srgbRed: 0.96, green: 0.46, blue: 0.24, alpha: 1).setFill()
        lower.fill()
    }

    private static func drawRubyGem(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let ruby = NSColor(srgbRed: 0.88, green: 0.26, blue: 0.34, alpha: 1)
        let gem = NSBezierPath()
        gem.move(to: NSPoint(x: rect.minX + s * 0.28, y: rect.minY + s * 0.20))
        gem.line(to: NSPoint(x: rect.maxX - s * 0.28, y: rect.minY + s * 0.20))
        gem.line(to: NSPoint(x: rect.maxX - s * 0.12, y: rect.midY - s * 0.04))
        gem.line(to: NSPoint(x: rect.midX, y: rect.maxY - s * 0.16))
        gem.line(to: NSPoint(x: rect.minX + s * 0.12, y: rect.midY - s * 0.04))
        gem.close()
        ruby.setFill()
        gem.fill()
    }

    private static func drawGraphQLMark(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let cx = rect.midX
        let cy = rect.midY
        let r = s * 0.38
        let pink = NSColor(srgbRed: 0.90, green: 0.24, blue: 0.66, alpha: 1)
        pink.setStroke()
        pink.setFill()

        var pts: [NSPoint] = []
        for i in 0..<6 {
            let angle = CGFloat(i) * (.pi / 3.0) - (.pi / 2.0)
            pts.append(NSPoint(x: cx + r * cos(angle), y: cy + r * sin(angle)))
        }

        let hex = NSBezierPath()
        for (idx, pt) in pts.enumerated() {
            if idx == 0 { hex.move(to: pt) } else { hex.line(to: pt) }
        }
        hex.close()
        hex.move(to: pts[0])
        hex.line(to: pts[2])
        hex.line(to: pts[4])
        hex.close()
        hex.lineWidth = max(0.85, s * 0.075)
        hex.stroke()

        let dotR = max(0.8, s * 0.07)
        for pt in pts {
            NSBezierPath(ovalIn: NSRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2, height: dotR * 2)).fill()
        }
    }

    private static func drawImageIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let emerald = NSColor(srgbRed: 0.34, green: 0.78, blue: 0.64, alpha: 1)
        let frame = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.14, y: rect.minY + s * 0.18, width: s * 0.72, height: s * 0.64),
            xRadius: s * 0.12,
            yRadius: s * 0.12
        )
        frame.lineWidth = max(1.0, s * 0.085)
        emerald.setStroke()
        frame.stroke()

        let sunR = max(0.9, s * 0.075)
        emerald.setFill()
        NSBezierPath(ovalIn: NSRect(x: rect.maxX - s * 0.34 - sunR, y: rect.minY + s * 0.34 - sunR, width: sunR * 2, height: sunR * 2)).fill()

        let mtn = NSBezierPath()
        mtn.move(to: NSPoint(x: rect.minX + s * 0.22, y: rect.maxY - s * 0.24))
        mtn.line(to: NSPoint(x: rect.minX + s * 0.44, y: rect.midY))
        mtn.line(to: NSPoint(x: rect.minX + s * 0.60, y: rect.maxY - s * 0.34))
        mtn.line(to: NSPoint(x: rect.minX + s * 0.72, y: rect.midY + s * 0.06))
        mtn.line(to: NSPoint(x: rect.maxX - s * 0.20, y: rect.maxY - s * 0.24))
        mtn.close()
        mtn.fill()
    }

    private static func drawPdfIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let red = NSColor(srgbRed: 0.90, green: 0.30, blue: 0.32, alpha: 1)
        let badge = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.10, y: rect.minY + s * 0.20, width: s * 0.80, height: s * 0.60),
            xRadius: s * 0.14,
            yRadius: s * 0.14
        )
        red.withAlphaComponent(0.24).setFill()
        badge.fill()
        badge.lineWidth = max(0.9, s * 0.08)
        red.setStroke()
        badge.stroke()
        drawMonogram("PDF", color: red, in: rect)
    }

    private static func drawArchiveIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let amber = NSColor(srgbRed: 0.88, green: 0.68, blue: 0.30, alpha: 1)
        let box = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.18, y: rect.minY + s * 0.16, width: s * 0.64, height: s * 0.68),
            xRadius: s * 0.10,
            yRadius: s * 0.10
        )
        box.lineWidth = max(1.0, s * 0.085)
        amber.setStroke()
        box.stroke()

        let zip = NSBezierPath()
        for step in 0..<3 {
            let y = rect.minY + s * (0.30 + CGFloat(step) * 0.18)
            let dx = (step % 2 == 0) ? -s * 0.06 : s * 0.06
            zip.move(to: NSPoint(x: rect.midX + dx - s * 0.06, y: y))
            zip.line(to: NSPoint(x: rect.midX + dx + s * 0.06, y: y))
        }
        zip.lineWidth = max(1.2, s * 0.10)
        zip.lineCapStyle = .round
        zip.stroke()
    }

    private static func drawLockIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let gold = NSColor(srgbRed: 0.82, green: 0.72, blue: 0.42, alpha: 1)
        gold.setStroke()
        let lw = max(1.0, s * 0.09)

        let shackle = NSBezierPath()
        let r = s * 0.17
        shackle.move(to: NSPoint(x: rect.midX - r, y: rect.midY - s * 0.04))
        shackle.line(to: NSPoint(x: rect.midX - r, y: rect.minY + s * 0.30))
        shackle.curve(
            to: NSPoint(x: rect.midX + r, y: rect.minY + s * 0.30),
            controlPoint1: NSPoint(x: rect.midX - r, y: rect.minY + s * 0.12),
            controlPoint2: NSPoint(x: rect.midX + r, y: rect.minY + s * 0.12)
        )
        shackle.line(to: NSPoint(x: rect.midX + r, y: rect.midY - s * 0.04))
        shackle.lineWidth = lw
        shackle.stroke()

        let body = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.22, y: rect.midY - s * 0.04, width: s * 0.56, height: s * 0.42),
            xRadius: s * 0.09,
            yRadius: s * 0.09
        )
        gold.withAlphaComponent(0.28).setFill()
        body.fill()
        body.lineWidth = lw
        body.stroke()
    }

    private static func drawTextDoc(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let color = NSColor.white.withAlphaComponent(0.62)
        let doc = NSBezierPath(
            roundedRect: NSRect(x: rect.minX + s * 0.20, y: rect.minY + s * 0.12, width: s * 0.60, height: s * 0.76),
            xRadius: s * 0.10,
            yRadius: s * 0.10
        )
        doc.lineWidth = max(1.0, s * 0.085)
        color.setStroke()
        doc.stroke()

        for row in 0..<3 {
            let y = rect.minY + s * (0.34 + CGFloat(row) * 0.16)
            let rightPad = row == 2 ? s * 0.42 : s * 0.32
            let line = NSBezierPath()
            line.move(to: NSPoint(x: rect.minX + s * 0.32, y: y))
            line.line(to: NSPoint(x: rect.maxX - rightPad, y: y))
            line.lineWidth = max(0.85, s * 0.075)
            line.lineCapStyle = .round
            line.stroke()
        }
    }

    private static func drawFolderIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let blue = NSColor(srgbRed: 0.46, green: 0.72, blue: 0.96, alpha: 1)
        let path = NSBezierPath()
        let x0 = rect.minX + s * 0.12
        let x1 = rect.maxX - s * 0.12
        let y0 = rect.minY + s * 0.22
        let y1 = rect.maxY - s * 0.18
        path.move(to: NSPoint(x: x0, y: y0 + s * 0.08))
        path.line(to: NSPoint(x: x0, y: y1 - s * 0.08))
        path.curve(to: NSPoint(x: x0 + s * 0.08, y: y1), controlPoint1: NSPoint(x: x0, y: y1), controlPoint2: NSPoint(x: x0, y: y1))
        path.line(to: NSPoint(x: x1 - s * 0.08, y: y1))
        path.curve(to: NSPoint(x: x1, y: y1 - s * 0.08), controlPoint1: NSPoint(x: x1, y: y1), controlPoint2: NSPoint(x: x1, y: y1))
        path.line(to: NSPoint(x: x1, y: y0 + s * 0.16))
        path.curve(to: NSPoint(x: x1 - s * 0.08, y: y0 + s * 0.08), controlPoint1: NSPoint(x: x1, y: y0 + s * 0.08), controlPoint2: NSPoint(x: x1, y: y0 + s * 0.08))
        path.line(to: NSPoint(x: rect.midX + s * 0.02, y: y0 + s * 0.08))
        path.line(to: NSPoint(x: rect.midX - s * 0.06, y: y0))
        path.line(to: NSPoint(x: x0 + s * 0.08, y: y0))
        path.curve(to: NSPoint(x: x0, y: y0 + s * 0.08), controlPoint1: NSPoint(x: x0, y: y0), controlPoint2: NSPoint(x: x0, y: y0))
        path.close()
        blue.withAlphaComponent(0.28).setFill()
        path.fill()
        path.lineWidth = max(1.0, s * 0.085)
        blue.setStroke()
        path.stroke()
    }
}

// MARK: - Semantic Tool Call Icon Renderer (Vector-Drawn, Retina-Sharp)

@MainActor
enum AgentToolIconRenderer {
    private struct CacheKey: Hashable {
        let kind: AgentToolIconKind
        let pixelSize: Int
    }

    private static var cache: [CacheKey: NSImage] = [:]

    static func image(for kind: AgentToolIconKind, pointSize: CGFloat) -> NSImage {
        if let mappedFileKind = delegatedFileIconKind(for: kind) {
            return AgentFileIconRenderer.image(for: mappedFileKind, pointSize: pointSize)
        }

        let quantized = max(10, Int((pointSize * 2).rounded()))
        let key = CacheKey(kind: kind, pixelSize: quantized)
        if let hit = cache[key] {
            return hit
        }

        let size = CGFloat(quantized) / 2.0
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            switch kind {
            case .terminal:
                drawTerminalIcon(in: rect)
            case .mcp:
                drawMCPIcon(in: rect)
            case .search:
                drawSearchIcon(in: rect)
            case .web:
                drawWebGlobeIcon(in: rect)
            case .agent:
                drawAgentSparkleIcon(in: rect)
            case .tool:
                drawGenericToolIcon(in: rect)
            default:
                drawGenericToolIcon(in: rect)
            }
            return true
        }
        img.isTemplate = false
        cache[key] = img
        return img
    }

    private static func delegatedFileIconKind(for kind: AgentToolIconKind) -> AgentFileIconKind? {
        switch kind {
        case let .file(fileKind): fileKind
        case .python: .python
        case .node: .nodePackage
        case .typescript: .typescript
        case .swift: .swift
        case .rust: .rust
        case .go: .go
        case .ruby: .ruby
        case .java: .java
        case .kotlin: .kotlin
        case .php: .php
        case .git: .git
        case .docker: .docker
        case .database: .sql
        case .vite: .vite
        case .vitest: .vitest
        case .terminal, .mcp, .search, .web, .agent, .tool: nil
        }
    }

    private static func drawTerminalIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let frameColor = NSColor(srgbRed: 0.64, green: 0.72, blue: 0.80, alpha: 0.92)
        let promptColor = NSColor(srgbRed: 0.40, green: 0.84, blue: 0.54, alpha: 1.0)

        let box = NSBezierPath(
            roundedRect: NSRect(
                x: rect.minX + s * 0.10,
                y: rect.minY + s * 0.16,
                width: s * 0.80,
                height: s * 0.68
            ),
            xRadius: s * 0.14,
            yRadius: s * 0.14
        )
        NSColor.white.withAlphaComponent(0.08).setFill()
        box.fill()
        box.lineWidth = max(0.95, s * 0.085)
        frameColor.setStroke()
        box.stroke()

        let prompt = NSBezierPath()
        prompt.move(to: NSPoint(x: rect.minX + s * 0.27, y: rect.minY + s * 0.36))
        prompt.line(to: NSPoint(x: rect.minX + s * 0.45, y: rect.midY))
        prompt.line(to: NSPoint(x: rect.minX + s * 0.27, y: rect.maxY - s * 0.36))
        prompt.move(to: NSPoint(x: rect.minX + s * 0.52, y: rect.maxY - s * 0.35))
        prompt.line(to: NSPoint(x: rect.maxX - s * 0.25, y: rect.maxY - s * 0.35))
        prompt.lineWidth = max(1.1, s * 0.095)
        prompt.lineCapStyle = .round
        prompt.lineJoinStyle = .round
        promptColor.setStroke()
        prompt.stroke()
    }

    /// Crisp geometric plug/node connector glyph representing Model Context Protocol (MCP).
    private static func drawMCPIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let violet = NSColor(srgbRed: 0.66, green: 0.56, blue: 0.98, alpha: 1.0)
        let cyan = NSColor(srgbRed: 0.42, green: 0.82, blue: 0.96, alpha: 1.0)

        // Left & right protocol nodes
        let leftCenter = NSPoint(x: rect.minX + s * 0.25, y: rect.midY)
        let rightTop = NSPoint(x: rect.maxX - s * 0.24, y: rect.minY + s * 0.28)
        let rightBot = NSPoint(x: rect.maxX - s * 0.24, y: rect.maxY - s * 0.28)
        let midHub = NSPoint(x: rect.midX + s * 0.02, y: rect.midY)

        let links = NSBezierPath()
        links.move(to: leftCenter)
        links.line(to: midHub)
        links.move(to: midHub)
        links.line(to: rightTop)
        links.move(to: midHub)
        links.line(to: rightBot)
        links.lineWidth = max(1.05, s * 0.095)
        links.lineCapStyle = .round
        links.lineJoinStyle = .round
        violet.setStroke()
        links.stroke()

        // Left source dot (cyan)
        let nodeR = max(1.3, s * 0.125)
        cyan.setFill()
        NSBezierPath(ovalIn: NSRect(
            x: leftCenter.x - nodeR,
            y: leftCenter.y - nodeR,
            width: nodeR * 2,
            height: nodeR * 2
        )).fill()

        // Hub & right tool endpoint dots (violet)
        let hubR = max(1.15, s * 0.105)
        violet.setFill()
        for pt in [midHub, rightTop, rightBot] {
            NSBezierPath(ovalIn: NSRect(
                x: pt.x - hubR,
                y: pt.y - hubR,
                width: hubR * 2,
                height: hubR * 2
            )).fill()
        }
    }

    private static func drawSearchIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let sky = NSColor(srgbRed: 0.44, green: 0.78, blue: 0.98, alpha: 1.0)
        let r = s * 0.27
        let center = NSPoint(x: rect.minX + s * 0.43, y: rect.minY + s * 0.43)
        let lens = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        sky.withAlphaComponent(0.16).setFill()
        lens.fill()
        lens.lineWidth = max(1.1, s * 0.095)
        sky.setStroke()
        lens.stroke()

        let handle = NSBezierPath()
        let offset = r * 0.72
        handle.move(to: NSPoint(x: center.x + offset, y: center.y + offset))
        handle.line(to: NSPoint(x: rect.maxX - s * 0.15, y: rect.maxY - s * 0.15))
        handle.lineWidth = max(1.3, s * 0.115)
        handle.lineCapStyle = .round
        handle.stroke()
    }

    private static func drawWebGlobeIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let blue = NSColor(srgbRed: 0.38, green: 0.72, blue: 0.96, alpha: 1.0)
        let r = s * 0.37
        let cx = rect.midX
        let cy = rect.midY
        let lw = max(0.95, s * 0.08)

        let outer = NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        blue.withAlphaComponent(0.14).setFill()
        outer.fill()
        outer.lineWidth = lw
        blue.setStroke()
        outer.stroke()

        let meridian = NSBezierPath(ovalIn: NSRect(x: cx - r * 0.46, y: cy - r, width: r * 0.92, height: r * 2))
        meridian.lineWidth = max(0.8, s * 0.068)
        meridian.stroke()

        let equator = NSBezierPath()
        equator.move(to: NSPoint(x: cx - r, y: cy))
        equator.line(to: NSPoint(x: cx + r, y: cy))
        equator.lineWidth = max(0.8, s * 0.068)
        equator.stroke()
    }

    private static func drawAgentSparkleIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let lavender = NSColor(srgbRed: 0.78, green: 0.58, blue: 0.98, alpha: 1.0)
        let cx = rect.midX - s * 0.06
        let cy = rect.midY + s * 0.04
        let arm = s * 0.34
        let pinch = s * 0.09

        let star = NSBezierPath()
        star.move(to: NSPoint(x: cx, y: cy - arm))
        star.curve(to: NSPoint(x: cx + arm, y: cy), controlPoint1: NSPoint(x: cx + pinch, y: cy - pinch), controlPoint2: NSPoint(x: cx + pinch, y: cy - pinch))
        star.curve(to: NSPoint(x: cx, y: cy + arm), controlPoint1: NSPoint(x: cx + pinch, y: cy + pinch), controlPoint2: NSPoint(x: cx + pinch, y: cy + pinch))
        star.curve(to: NSPoint(x: cx - arm, y: cy), controlPoint1: NSPoint(x: cx - pinch, y: cy + pinch), controlPoint2: NSPoint(x: cx - pinch, y: cy + pinch))
        star.curve(to: NSPoint(x: cx, y: cy - arm), controlPoint1: NSPoint(x: cx - pinch, y: cy - pinch), controlPoint2: NSPoint(x: cx - pinch, y: cy - pinch))
        star.close()
        lavender.setFill()
        star.fill()

        let miniX = rect.maxX - s * 0.24
        let miniY = rect.minY + s * 0.25
        let miniArm = s * 0.13
        let mini = NSBezierPath()
        mini.move(to: NSPoint(x: miniX, y: miniY - miniArm))
        mini.line(to: NSPoint(x: miniX + miniArm * 0.35, y: miniY - miniArm * 0.35))
        mini.line(to: NSPoint(x: miniX + miniArm, y: miniY))
        mini.line(to: NSPoint(x: miniX + miniArm * 0.35, y: miniY + miniArm * 0.35))
        mini.line(to: NSPoint(x: miniX, y: miniY + miniArm))
        mini.line(to: NSPoint(x: miniX - miniArm * 0.35, y: miniY + miniArm * 0.35))
        mini.line(to: NSPoint(x: miniX - miniArm, y: miniY))
        mini.line(to: NSPoint(x: miniX - miniArm * 0.35, y: miniY - miniArm * 0.35))
        mini.close()
        lavender.withAlphaComponent(0.85).setFill()
        mini.fill()
    }

    private static func drawGenericToolIcon(in rect: NSRect) {
        let s = min(rect.width, rect.height)
        let silver = NSColor(srgbRed: 0.72, green: 0.76, blue: 0.82, alpha: 0.92)
        let shaft = NSBezierPath()
        shaft.move(to: NSPoint(x: rect.minX + s * 0.22, y: rect.maxY - s * 0.22))
        shaft.line(to: NSPoint(x: rect.midX + s * 0.12, y: rect.midY - s * 0.12))
        shaft.lineWidth = max(1.6, s * 0.145)
        shaft.lineCapStyle = .round
        silver.setStroke()
        shaft.stroke()

        let headCenter = NSPoint(x: rect.maxX - s * 0.30, y: rect.minY + s * 0.30)
        let r = s * 0.20
        let head = NSBezierPath()
        head.appendArc(withCenter: headCenter, radius: r, startAngle: 60, endAngle: 330, clockwise: false)
        head.lineWidth = max(1.25, s * 0.105)
        head.lineCapStyle = .round
        head.stroke()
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
