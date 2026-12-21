import CoreGraphics
import CoreText
import Foundation

#if canImport(AppKit)
import AppKit
typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
typealias PlatformFontWeight = NSFont.Weight
typealias PlatformImage = NSImage
#elseif canImport(UIKit)
import UIKit
typealias PlatformColor = UIColor
typealias PlatformFont = UIFont
typealias PlatformFontWeight = UIFont.Weight
typealias PlatformImage = UIImage
#endif

extension PlatformColor {
    static func srgb(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) -> PlatformColor {
        #if canImport(AppKit)
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
        #else
        UIColor(red: red, green: green, blue: blue, alpha: alpha)
        #endif
    }

    static func whiteAlpha(_ alpha: CGFloat) -> PlatformColor {
        PlatformColor.white.withAlphaComponent(alpha)
    }

    static func blackAlpha(_ alpha: CGFloat) -> PlatformColor {
        PlatformColor.black.withAlphaComponent(alpha)
    }
}

enum NativeAgentSharedFontResolver {
    static func normalizedFontFamily(_ raw: String?) -> String? {
        #if canImport(AppKit)
        return NativeAgentFontSettings.normalizedFontFamily(raw)
        #else
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
        #endif
    }

    static func bodyFont(
        family: String?,
        size: CGFloat,
        weight: PlatformFontWeight = .regular
    ) -> PlatformFont {
        #if canImport(AppKit)
        return NativeAgentFontResolver.bodyFont(family: family, size: size, weight: weight)
        #else
        return UIFont.systemFont(ofSize: size, weight: weight)
        #endif
    }

    static func codeFont(
        family: String?,
        size: CGFloat,
        weight: PlatformFontWeight = .regular
    ) -> PlatformFont {
        #if canImport(AppKit)
        return NativeAgentFontResolver.codeFont(family: family, size: size, weight: weight)
        #else
        return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        #endif
    }

    static func applyBoldOrItalic(bold: Bool, italic: Bool, to font: PlatformFont) -> PlatformFont {
        #if canImport(AppKit)
        var traits = font.fontDescriptor.symbolicTraits
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        let descriptor = font.fontDescriptor.withSymbolicTraits(traits)
        if let converted = NSFont(descriptor: descriptor, size: font.pointSize) {
            let okBold = !bold || converted.fontDescriptor.symbolicTraits.contains(.bold)
            let okItalic = !italic || converted.fontDescriptor.symbolicTraits.contains(.italic)
            if okBold && okItalic {
                return converted
            }
        }
        var ctMask: CTFontSymbolicTraits = []
        if bold { ctMask.insert(.traitBold) }
        if italic { ctMask.insert(.traitItalic) }
        if let copy = CTFontCreateCopyWithSymbolicTraits(font as CTFont, font.pointSize, nil, ctMask, ctMask) {
            return copy as NSFont
        }
        return font
        #else
        var traits = font.fontDescriptor.symbolicTraits
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: descriptor, size: font.pointSize)
        }
        return font
        #endif
    }

    static func isMonospaced(_ font: PlatformFont) -> Bool {
        #if canImport(AppKit)
        return font.fontDescriptor.symbolicTraits.contains(.monoSpace)
        #else
        return font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace)
        #endif
    }

    static func isItalic(_ font: PlatformFont) -> Bool {
        #if canImport(AppKit)
        return font.fontDescriptor.symbolicTraits.contains(.italic)
        #else
        return font.fontDescriptor.symbolicTraits.contains(.traitItalic)
        #endif
    }
}

/// Cross-platform semantic file-icon provider so Markdown file-link chips render
/// identical crisp vector file-type icons on both macOS and iOS.
@MainActor
enum PlatformFileIconBridge {
    static func paddedFileChipImage(
        for kind: AgentFileIconKind,
        pointSize: CGFloat,
        leadingPadding: CGFloat
    ) -> PlatformImage {
        #if canImport(AppKit)
        let rawIcon = AgentFileIconRenderer.image(for: kind, pointSize: pointSize)
        let padded = NSImage(size: NSSize(width: leadingPadding + pointSize, height: pointSize), flipped: false) { _ in
            rawIcon.draw(in: NSRect(x: leadingPadding, y: 0, width: pointSize, height: pointSize))
            return true
        }
        padded.isTemplate = false
        return padded
        #else
        return iOSFileIconCache.shared.paddedImage(for: kind, pointSize: pointSize, leadingPadding: leadingPadding)
        #endif
    }

    #if canImport(UIKit)
    static func iconImage(for kind: AgentFileIconKind, pointSize: CGFloat) -> UIImage {
        iOSFileIconCache.shared.iconImage(for: kind, pointSize: pointSize)
    }
    #endif
}

#if canImport(UIKit)
@MainActor
private final class iOSFileIconCache {
    static let shared = iOSFileIconCache()

    private struct Key: Hashable {
        let kind: AgentFileIconKind
        let quantizedSize: Int
        let quantizedPad: Int
    }

    private var cache: [Key: UIImage] = [:]

    func iconImage(for kind: AgentFileIconKind, pointSize: CGFloat) -> UIImage {
        paddedImage(for: kind, pointSize: pointSize, leadingPadding: 0)
    }

    func paddedImage(for kind: AgentFileIconKind, pointSize: CGFloat, leadingPadding: CGFloat) -> UIImage {
        let qSize = max(10, Int((pointSize * 2).rounded()))
        let qPad = max(0, Int((leadingPadding * 2).rounded()))
        let key = Key(kind: kind, quantizedSize: qSize, quantizedPad: qPad)
        if let hit = cache[key] { return hit }

        let size = CGFloat(qSize) / 2.0
        let pad = CGFloat(qPad) / 2.0
        let canvas = CGSize(width: pad + size, height: size)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = UIScreen.main.scale

        let image = UIGraphicsImageRenderer(size: canvas, format: format).image { ctx in
            let rect = CGRect(x: pad, y: 0, width: size, height: size)
            Self.draw(kind: kind, in: rect, context: ctx.cgContext)
        }.withRenderingMode(.alwaysOriginal)

        cache[key] = image
        return image
    }

    private static func draw(kind: AgentFileIconKind, in rect: CGRect, context: CGContext) {
        if let monogram = monogramSpec(for: kind) {
            let fontSize = rect.height * monogram.scale
            let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: monogram.color,
            ]
            let attr = NSAttributedString(string: monogram.text, attributes: attrs)
            let textSize = attr.size()
            let origin = CGPoint(
                x: rect.minX + (rect.width - textSize.width) / 2,
                y: rect.minY + (rect.height - textSize.height) / 2
            )
            attr.draw(at: origin)
            return
        }

        let spec = symbolSpec(for: kind)
        let config = UIImage.SymbolConfiguration(pointSize: rect.height * 0.82, weight: .semibold)
        if let sym = UIImage(systemName: spec.symbol, withConfiguration: config)?
            .withTintColor(spec.color, renderingMode: .alwaysOriginal) {
            let s = sym.size
            let aspect = s.width > 0 && s.height > 0 ? min(rect.width / s.width, rect.height / s.height) : 1
            let drawSize = CGSize(width: s.width * aspect, height: s.height * aspect)
            let drawRect = CGRect(
                x: rect.minX + (rect.width - drawSize.width) / 2,
                y: rect.minY + (rect.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            sym.draw(in: drawRect)
        }
    }

    private static func monogramSpec(for kind: AgentFileIconKind) -> (text: String, color: UIColor, scale: CGFloat)? {
        switch kind {
        case .typescript: ("TS", UIColor(red: 0.25, green: 0.56, blue: 0.87, alpha: 1), 0.56)
        case .typescriptTest: ("TS", UIColor(red: 0.89, green: 0.52, blue: 0.24, alpha: 1), 0.56)
        case .javascript: ("JS", UIColor(red: 0.94, green: 0.83, blue: 0.24, alpha: 1), 0.56)
        case .javascriptTest: ("JS", UIColor(red: 0.89, green: 0.52, blue: 0.24, alpha: 1), 0.56)
        case .json: ("{}", UIColor(red: 0.92, green: 0.82, blue: 0.34, alpha: 1), 0.62)
        case .xml: ("</>", UIColor(red: 0.92, green: 0.56, blue: 0.28, alpha: 1), 0.44)
        case .go: ("GO", UIColor(red: 0.16, green: 0.76, blue: 0.89, alpha: 1), 0.54)
        case .css: ("#", UIColor(red: 0.30, green: 0.66, blue: 0.96, alpha: 1), 0.70)
        case .scss: ("#", UIColor(red: 0.88, green: 0.44, blue: 0.68, alpha: 1), 0.70)
        case .html: ("<>", UIColor(red: 0.92, green: 0.43, blue: 0.26, alpha: 1), 0.56)
        case .cFamily: ("C", UIColor(red: 0.42, green: 0.64, blue: 0.92, alpha: 1), 0.72)
        case .java: ("JV", UIColor(red: 0.92, green: 0.44, blue: 0.36, alpha: 1), 0.54)
        case .php: ("PHP", UIColor(red: 0.54, green: 0.56, blue: 0.89, alpha: 1), 0.42)
        case .csharp: ("C#", UIColor(red: 0.64, green: 0.48, blue: 0.92, alpha: 1), 0.54)
        case .proto: ("PB", UIColor(red: 0.34, green: 0.78, blue: 0.74, alpha: 1), 0.54)
        case .markdown: ("M↓", UIColor(red: 0.47, green: 0.76, blue: 0.98, alpha: 1), 0.56)
        case .yaml: ("YML", UIColor(red: 0.88, green: 0.44, blue: 0.56, alpha: 1), 0.40)
        case .python: ("PY", UIColor(red: 0.32, green: 0.68, blue: 0.92, alpha: 1), 0.54)
        case .rust: ("RS", UIColor(red: 0.88, green: 0.54, blue: 0.36, alpha: 1), 0.54)
        default: nil
        }
    }

    private static func symbolSpec(for kind: AgentFileIconKind) -> (symbol: String, color: UIColor) {
        switch kind {
        case .swift: ("swift", UIColor(red: 0.96, green: 0.44, blue: 0.26, alpha: 1))
        case .react: ("atom", UIColor(red: 0.38, green: 0.84, blue: 0.98, alpha: 1))
        case .nodePackage: ("hexagon.fill", UIColor(red: 0.45, green: 0.78, blue: 0.38, alpha: 1))
        case .vite, .vitest: ("bolt.fill", UIColor(red: 0.95, green: 0.78, blue: 0.26, alpha: 1))
        case .docker: ("shippingbox.fill", UIColor(red: 0.22, green: 0.66, blue: 0.96, alpha: 1))
        case .vue: ("chevron.down", UIColor(red: 0.25, green: 0.78, blue: 0.55, alpha: 1))
        case .svelte: ("flame.fill", UIColor(red: 0.96, green: 0.40, blue: 0.20, alpha: 1))
        case .svg, .image: ("photo", UIColor(red: 0.68, green: 0.56, blue: 0.94, alpha: 1))
        case .config: ("gearshape.fill", UIColor(red: 0.72, green: 0.58, blue: 0.90, alpha: 1))
        case .shell: ("terminal", UIColor(red: 0.56, green: 0.84, blue: 0.54, alpha: 1))
        case .sql: ("cylinder.split.1x2", UIColor(red: 0.42, green: 0.72, blue: 0.96, alpha: 1))
        case .env: ("key.fill", UIColor(red: 0.94, green: 0.78, blue: 0.32, alpha: 1))
        case .git: ("arrow.triangle.branch", UIColor(red: 0.94, green: 0.46, blue: 0.32, alpha: 1))
        case .kotlin: ("k.square.fill", UIColor(red: 0.68, green: 0.46, blue: 0.96, alpha: 1))
        case .ruby: ("diamond.fill", UIColor(red: 0.90, green: 0.30, blue: 0.34, alpha: 1))
        case .graphql: ("hexagon", UIColor(red: 0.90, green: 0.34, blue: 0.68, alpha: 1))
        case .pdf: ("doc.richtext", UIColor(red: 0.92, green: 0.36, blue: 0.34, alpha: 1))
        case .archive: ("archivebox", UIColor(red: 0.84, green: 0.68, blue: 0.44, alpha: 1))
        case .lock: ("lock.fill", UIColor(red: 0.72, green: 0.72, blue: 0.76, alpha: 1))
        case .folder: ("folder.fill", UIColor(red: 0.47, green: 0.74, blue: 0.98, alpha: 1))
        case .text, .generic: ("doc.text", UIColor.secondaryLabel)
        default: ("doc.text", UIColor.secondaryLabel)
        }
    }
}
#endif
