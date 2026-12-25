import BeautifulMermaid
import CoreGraphics
import Foundation
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Recognizes fenced Markdown code blocks authored in Mermaid syntax.
enum MermaidBlockDetector {
    static func isMermaidLanguage(_ language: String?) -> Bool {
        guard let language else { return false }
        let normalized = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "mermaid" || normalized == "mmd"
    }
}

/// Successful native Mermaid rasterization with its logical (1x) diagram dimensions.
struct RenderedMermaidDiagram: @unchecked Sendable {
    let image: PlatformImage
    let intrinsicSize: CGSize
    let renderScale: CGFloat
}

/// Cached outcome for a finalized Mermaid code block.
enum MermaidRenderOutcome: @unchecked Sendable {
    case rendered(RenderedMermaidDiagram)
    case fallback(reason: String)

    var renderedDiagram: RenderedMermaidDiagram? {
        if case let .rendered(diagram) = self { return diagram }
        return nil
    }

    var fallbackReason: String? {
        if case let .fallback(reason) = self { return reason }
        return nil
    }
}

/// Maps Santty's 5 dark Markdown color schemes onto `BeautifulMermaid.DiagramTheme`
/// using opaque dark bases so `ColorMix` derivations remain crisp and high-contrast.
enum MermaidThemeMapper {
    static func diagramTheme(
        for scheme: MarkdownColorScheme,
        fontFamily: String? = nil,
        fontSize: CGFloat = 13.5,
        transparentBackground: Bool = true
    ) -> DiagramTheme {
        let palette = paletteColors(for: scheme.id)
        let font = NativeAgentSharedFontResolver.bodyFont(
            family: fontFamily,
            size: fontSize,
            weight: .regular
        )
        var theme = DiagramTheme(
            background: palette.background,
            foreground: scheme.primaryText,
            line: palette.line,
            accent: scheme.link,
            muted: scheme.secondaryText,
            surface: palette.surface,
            border: palette.border,
            font: font,
            lineWidth: 1.5,
            cornerRadius: 8
        )
        theme.transparent = transparentBackground
        return theme
    }

    private struct Palette {
        let background: PlatformColor
        let surface: PlatformColor
        let border: PlatformColor
        let line: PlatformColor
    }

    private static func paletteColors(for id: MarkdownColorSchemeID) -> Palette {
        switch id {
        case .santtyDark:
            return Palette(
                background: PlatformColor.srgb(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0),
                surface: PlatformColor.srgb(red: 0.14, green: 0.15, blue: 0.18, alpha: 1.0),
                border: PlatformColor.srgb(red: 0.30, green: 0.33, blue: 0.39, alpha: 1.0),
                line: PlatformColor.srgb(red: 0.56, green: 0.60, blue: 0.68, alpha: 1.0)
            )
        case .tokyoNight:
            return Palette(
                background: PlatformColor.srgb(red: 0.09, green: 0.10, blue: 0.16, alpha: 1.0),
                surface: PlatformColor.srgb(red: 0.14, green: 0.16, blue: 0.24, alpha: 1.0),
                border: PlatformColor.srgb(red: 0.34, green: 0.39, blue: 0.56, alpha: 1.0),
                line: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 1.0)
            )
        case .catppuccinMocha:
            return Palette(
                background: PlatformColor.srgb(red: 0.10, green: 0.10, blue: 0.15, alpha: 1.0),
                surface: PlatformColor.srgb(red: 0.16, green: 0.16, blue: 0.23, alpha: 1.0),
                border: PlatformColor.srgb(red: 0.36, green: 0.38, blue: 0.50, alpha: 1.0),
                line: PlatformColor.srgb(red: 0.58, green: 0.62, blue: 0.78, alpha: 1.0)
            )
        case .nord:
            return Palette(
                background: PlatformColor.srgb(red: 0.14, green: 0.16, blue: 0.21, alpha: 1.0),
                surface: PlatformColor.srgb(red: 0.20, green: 0.23, blue: 0.29, alpha: 1.0),
                border: PlatformColor.srgb(red: 0.36, green: 0.42, blue: 0.52, alpha: 1.0),
                line: PlatformColor.srgb(red: 0.53, green: 0.68, blue: 0.76, alpha: 1.0)
            )
        case .gruvboxDark:
            return Palette(
                background: PlatformColor.srgb(red: 0.13, green: 0.12, blue: 0.11, alpha: 1.0),
                surface: PlatformColor.srgb(red: 0.20, green: 0.19, blue: 0.17, alpha: 1.0),
                border: PlatformColor.srgb(red: 0.42, green: 0.38, blue: 0.33, alpha: 1.0),
                line: PlatformColor.srgb(red: 0.66, green: 0.60, blue: 0.52, alpha: 1.0)
            )
        }
    }
}

/// Shared native Mermaid renderer and cache for macOS (`NSTableView`) and iOS (`SwiftUI`).
/// Runs layout and CoreGraphics rasterization off the main thread while providing O(1)
/// synchronous cache lookups for virtualized row height measurement.
@MainActor
final class MermaidDiagramRenderer {
    static let shared = MermaidDiagramRenderer()

    private struct CacheKey: Hashable, Sendable {
        let source: String
        let schemeID: MarkdownColorSchemeID
        let bodyFontFamily: String?
        let scaleBucket: Int
        let transparentBackground: Bool
    }

    private var cache: [CacheKey: MermaidRenderOutcome] = [:]
    private var cacheOrder: [CacheKey] = []
    private var inFlightCallbacks: [CacheKey: [(MermaidRenderOutcome) -> Void]] = [:]
    private var generation: UInt64 = 0
    private let maxCacheEntries = 64

    /// Maximum pixel dimension for inline/lightbox rasterization to protect memory on huge diagrams.
    private nonisolated static let maxInlinePixelDimension: CGFloat = 3072
    private nonisolated static let maxLightboxPixelDimension: CGFloat = 4096

    func cachedOutcome(
        for source: String,
        scheme: MarkdownColorScheme? = nil,
        bodyFontFamily: String? = nil,
        scale: CGFloat = 2.0,
        transparentBackground: Bool = true
    ) -> MermaidRenderOutcome? {
        let key = makeKey(
            source: source,
            scheme: scheme ?? .current,
            bodyFontFamily: bodyFontFamily,
            scale: scale,
            transparentBackground: transparentBackground
        )
        return cache[key]
    }

    /// Requests asynchronous rendering on a background thread. Coalesces duplicate in-flight
    /// requests for the same diagram key and delivers the result on `@MainActor`.
    func requestRender(
        source: String,
        scheme: MarkdownColorScheme? = nil,
        bodyFontFamily: String? = nil,
        scale: CGFloat = 2.0,
        transparentBackground: Bool = true,
        completion: @escaping @MainActor (MermaidRenderOutcome) -> Void
    ) {
        let activeScheme = scheme ?? .current
        let normalizedFamily = NativeAgentSharedFontResolver.normalizedFontFamily(bodyFontFamily)
        let key = makeKey(
            source: source,
            scheme: activeScheme,
            bodyFontFamily: normalizedFamily,
            scale: scale,
            transparentBackground: transparentBackground
        )

        if let hit = cache[key] {
            completion(hit)
            return
        }

        if inFlightCallbacks[key] != nil {
            inFlightCallbacks[key]?.append(completion)
            return
        }

        inFlightCallbacks[key] = [completion]
        let capturedGeneration = generation
        let theme = MermaidThemeMapper.diagramTheme(
            for: activeScheme,
            fontFamily: normalizedFamily,
            transparentBackground: transparentBackground
        )
        let clampedScale = max(1.0, min(4.0, scale))
        let maxPixels = transparentBackground ? Self.maxInlinePixelDimension : Self.maxLightboxPixelDimension

        Task.detached(priority: .userInitiated) {
            let outcome = Self.renderOffMainThread(
                source: source,
                theme: theme,
                requestedScale: clampedScale,
                maxPixelDimension: maxPixels
            )
            await MainActor.run {
                let callbacks = self.inFlightCallbacks.removeValue(forKey: key) ?? []
                if self.generation == capturedGeneration {
                    self.store(outcome, for: key)
                }
                for callback in callbacks {
                    callback(outcome)
                }
            }
        }
    }

    /// Async convenience wrapper around `requestRender`.
    func render(
        source: String,
        scheme: MarkdownColorScheme? = nil,
        bodyFontFamily: String? = nil,
        scale: CGFloat = 2.0,
        transparentBackground: Bool = true
    ) async -> MermaidRenderOutcome {
        await withCheckedContinuation { continuation in
            requestRender(
                source: source,
                scheme: scheme,
                bodyFontFamily: bodyFontFamily,
                scale: scale,
                transparentBackground: transparentBackground
            ) { outcome in
                continuation.resume(returning: outcome)
            }
        }
    }

    /// Synchronous render helper for tests and on-demand high-resolution lightbox/export rendering.
    func renderSynchronously(
        source: String,
        scheme: MarkdownColorScheme? = nil,
        bodyFontFamily: String? = nil,
        scale: CGFloat = 2.0,
        transparentBackground: Bool = true,
        cacheable: Bool = true
    ) -> MermaidRenderOutcome {
        let activeScheme = scheme ?? .current
        let normalizedFamily = NativeAgentSharedFontResolver.normalizedFontFamily(bodyFontFamily)
        let key = makeKey(
            source: source,
            scheme: activeScheme,
            bodyFontFamily: normalizedFamily,
            scale: scale,
            transparentBackground: transparentBackground
        )
        if cacheable, let hit = cache[key] {
            return hit
        }
        let theme = MermaidThemeMapper.diagramTheme(
            for: activeScheme,
            fontFamily: normalizedFamily,
            transparentBackground: transparentBackground
        )
        let clampedScale = max(1.0, min(4.0, scale))
        let maxPixels = transparentBackground ? Self.maxInlinePixelDimension : Self.maxLightboxPixelDimension
        let outcome = Self.renderOffMainThread(
            source: source,
            theme: theme,
            requestedScale: clampedScale,
            maxPixelDimension: maxPixels
        )
        if cacheable {
            store(outcome, for: key)
        }
        return outcome
    }

    /// Generates a standalone themed SVG string for copy/export actions.
    func renderSVG(
        source: String,
        scheme: MarkdownColorScheme? = nil,
        bodyFontFamily: String? = nil,
        transparentBackground: Bool = false
    ) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let activeScheme = scheme ?? .current
        let normalizedFamily = NativeAgentSharedFontResolver.normalizedFontFamily(bodyFontFamily)
        let theme = MermaidThemeMapper.diagramTheme(
            for: activeScheme,
            fontFamily: normalizedFamily,
            transparentBackground: transparentBackground
        )
        let renderer = MermaidImageRenderer(theme: theme)
        return try? renderer.renderSVG(from: trimmed)
    }

    func invalidateCache() {
        generation &+= 1
        cache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
    }

    private func makeKey(
        source: String,
        scheme: MarkdownColorScheme,
        bodyFontFamily: String?,
        scale: CGFloat,
        transparentBackground: Bool
    ) -> CacheKey {
        let normalizedFamily = NativeAgentSharedFontResolver.normalizedFontFamily(bodyFontFamily)
        let clampedScale = max(1.0, min(4.0, scale))
        let scaleBucket = Int((clampedScale * 2).rounded())
        return CacheKey(
            source: source,
            schemeID: scheme.id,
            bodyFontFamily: normalizedFamily,
            scaleBucket: scaleBucket,
            transparentBackground: transparentBackground
        )
    }

    private func store(_ outcome: MermaidRenderOutcome, for key: CacheKey) {
        if cache[key] == nil {
            cacheOrder.append(key)
        }
        cache[key] = outcome
        while cacheOrder.count > maxCacheEntries {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    private nonisolated static func renderOffMainThread(
        source: String,
        theme: DiagramTheme,
        requestedScale: CGFloat,
        maxPixelDimension: CGFloat
    ) -> MermaidRenderOutcome {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .fallback(reason: "Empty Mermaid diagram")
        }

        do {
            let positioned = try MermaidRenderer.layout(trimmed)
            let logicalWidth = max(1, ceil(positioned.width))
            let logicalHeight = max(1, ceil(positioned.height))
            let maxLogicalEdge = max(logicalWidth, logicalHeight)
            let safeScale = min(requestedScale, max(1.0, maxPixelDimension / maxLogicalEdge))

            #if canImport(AppKit)
            // `BeautifulMermaid.MermaidImageRenderer._renderPrepared` creates a raw bottom-left
            // CGContext on macOS without flipping Y, whereas `DiagramRenderer` expects a top-left
            // coordinate system (y=0 at top, matching UIKit / MermaidView / MermaidLayer).
            let pixelWidth = max(1, Int((logicalWidth * safeScale).rounded()))
            let pixelHeight = max(1, Int((logicalHeight * safeScale).rounded()))
            guard let ctx = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                return .fallback(reason: "Failed to create Mermaid bitmap context")
            }

            let logicalBounds = CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight)
            ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
            ctx.scaleBy(x: safeScale, y: -safeScale)

            if !theme.transparent {
                ctx.setFillColor(theme.background.cgColor)
                ctx.fill(logicalBounds)
            }

            let diagramRenderer = DiagramRenderer(theme: theme)
            diagramRenderer.render(positioned, in: ctx, bounds: logicalBounds)

            guard let cgImage = ctx.makeImage() else {
                return .fallback(reason: "Failed to rasterize Mermaid diagram")
            }
            let image = NSImage(cgImage: cgImage, size: NSSize(width: logicalWidth, height: logicalHeight))
            #else
            let renderer = MermaidImageRenderer(theme: theme)
            renderer.scale = safeScale
            guard let image = renderer.renderImage(from: positioned, scale: safeScale) else {
                return .fallback(reason: "Failed to rasterize Mermaid diagram")
            }
            #endif

            return .rendered(RenderedMermaidDiagram(
                image: image,
                intrinsicSize: CGSize(width: logicalWidth, height: logicalHeight),
                renderScale: safeScale
            ))
        } catch {
            return .fallback(reason: error.localizedDescription)
        }
    }
}
