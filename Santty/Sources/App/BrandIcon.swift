import AppKit

enum BrandIcon: String, CaseIterable, Sendable {
    case herdr = "BrandHerdr"
    case codex = "BrandCodex"
    case claudeCode = "BrandClaudeCode"
    case pi = "BrandPi"
    case opencode = "BrandOpenCode"
    case hermes = "BrandHermes"
    case freehand = "BrandFreehand"
    case copilot = "BrandGitHubCopilot"
    case antigravity = "BrandAntigravity"

    private struct CacheKey: Hashable {
        let icon: BrandIcon
        let sizeTenths: Int
    }

    @MainActor
    private static var imageCache: [CacheKey: NSImage] = [:]

    /// Returns a cached, pre-rasterized 2x image for the requested point size so
    /// PDF-backed assets (notably `BrandAntigravity.pdf`) are decoded once instead
    /// of re-parsing PDF/zlib bitmaps on every UI refresh.
    @MainActor
    func image(size: CGFloat = 18) -> NSImage? {
        let clampedSize = max(1, size)
        let key = CacheKey(icon: self, sizeTenths: Int((clampedSize * 10).rounded()))
        if let cached = Self.imageCache[key] {
            return cached
        }
        guard let source = NSImage(named: rawValue) else { return nil }
        let targetSize = NSSize(width: clampedSize, height: clampedSize)
        let scale: CGFloat = 2
        let pixelSize = max(1, Int(ceil(clampedSize * scale)))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            guard let fallback = source.copy() as? NSImage else { return nil }
            fallback.size = targetSize
            Self.imageCache[key] = fallback
            return fallback
        }
        rep.size = targetSize

        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            source.draw(
                in: NSRect(origin: .zero, size: targetSize),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            context.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()

        let rendered = NSImage(size: targetSize)
        rendered.addRepresentation(rep)
        rendered.isTemplate = source.isTemplate
        Self.imageCache[key] = rendered
        return rendered
    }
}
