import AppKit
import CoreText
import Foundation

/// Persisted typography preferences for Native Agent panes (body font, code font,
/// and base font size). Mirrors `TerminalSettings` with injectable `UserDefaults`
/// accessors for isolated testing and `didChangeNotification` for live updates.
@MainActor
enum NativeAgentFontSettings {
    static let didChangeNotification = Notification.Name("NativeAgentFontSettings.didChangeNotification")

    private static let bodyFontFamilyKey = "nativeAgents.bodyFontFamily"
    private static let codeFontFamilyKey = "nativeAgents.codeFontFamily"
    private static let baseFontSizeKey = "nativeAgents.baseFontSize"
    private static let userDefaults = UserDefaults.standard

    nonisolated static let defaultBaseFontSize: CGFloat = 13
    nonisolated static let fontSizeRange: ClosedRange<CGFloat> = 8...32
    nonisolated static let defaultBodyFontLabel = "System Font"
    nonisolated static let defaultCodeFontLabel = "System Monospaced"

    /// `nil` means macOS system font (SF Pro).
    static var bodyFontFamily: String? {
        get { readBodyFontFamily(from: userDefaults) }
        set { setBodyFontFamily(newValue, defaults: userDefaults) }
    }

    /// `nil` means macOS monospaced system font (SF Mono).
    static var codeFontFamily: String? {
        get { readCodeFontFamily(from: userDefaults) }
        set { setCodeFontFamily(newValue, defaults: userDefaults) }
    }

    static var baseFontSize: CGFloat {
        get { readBaseFontSize(from: userDefaults) }
        set { setBaseFontSize(newValue, defaults: userDefaults) }
    }

    static func readBodyFontFamily(from defaults: UserDefaults) -> String? {
        normalizedFontFamily(defaults.string(forKey: bodyFontFamilyKey))
    }

    static func setBodyFontFamily(_ family: String?, defaults: UserDefaults) {
        if let normalized = normalizedFontFamily(family) {
            defaults.set(normalized, forKey: bodyFontFamilyKey)
        } else {
            defaults.removeObject(forKey: bodyFontFamilyKey)
        }
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func resetBodyFontFamily(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: bodyFontFamilyKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func readCodeFontFamily(from defaults: UserDefaults) -> String? {
        normalizedFontFamily(defaults.string(forKey: codeFontFamilyKey))
    }

    static func setCodeFontFamily(_ family: String?, defaults: UserDefaults) {
        if let normalized = normalizedFontFamily(family) {
            defaults.set(normalized, forKey: codeFontFamilyKey)
        } else {
            defaults.removeObject(forKey: codeFontFamilyKey)
        }
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func resetCodeFontFamily(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: codeFontFamilyKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func readBaseFontSize(from defaults: UserDefaults) -> CGFloat {
        guard defaults.object(forKey: baseFontSizeKey) != nil else {
            return defaultBaseFontSize
        }
        return clampedFontSize(CGFloat(defaults.double(forKey: baseFontSizeKey)))
    }

    static func setBaseFontSize(_ size: CGFloat, defaults: UserDefaults) {
        defaults.set(Double(clampedFontSize(size)), forKey: baseFontSizeKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func resetBaseFontSize(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: baseFontSizeKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func currentTypography(
        zoomScale: CGFloat? = nil,
        defaults: UserDefaults = .standard
    ) -> AgentPaneTypography {
        AgentPaneTypography.from(
            zoomScale: zoomScale,
            baseFontSize: readBaseFontSize(from: defaults),
            bodyFontFamily: readBodyFontFamily(from: defaults),
            codeFontFamily: readCodeFontFamily(from: defaults)
        )
    }

    nonisolated static func normalizedFontFamily(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix(".") else { return nil }
        return trimmed
    }

    nonisolated static func clampedFontSize(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return defaultBaseFontSize }
        return min(fontSizeRange.upperBound, max(fontSizeRange.lowerBound, value))
    }
}

/// Thread-safe resolver for body, code, and monospaced-digit `NSFont`s in Native Agent panes
/// with a bounded cache so timeline layout and streaming stay fast.
enum NativeAgentFontResolver {
    private enum Kind: Hashable {
        case body
        case code
        case monospacedDigit
    }

    private struct CacheKey: Hashable {
        let kind: Kind
        let family: String?
        let sizeTenths: Int
        let weightRaw: Int
    }

    private final class FontCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CacheKey: NSFont] = [:]

        func value(for key: CacheKey) -> NSFont? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func insert(_ font: NSFont, for key: CacheKey) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= maxCacheEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[key] = font
        }
    }

    private static let cache = FontCache()
    private static let maxCacheEntries = 256

    static func bodyFont(
        family: String?,
        size: CGFloat,
        weight: NSFont.Weight = .regular
    ) -> NSFont {
        cachedFont(kind: .body, family: family, size: size, weight: weight) { normalizedFamily in
            if let normalizedFamily, let custom = resolveCustomFont(family: normalizedFamily, size: size, weight: weight) {
                return custom
            }
            return NSFont.systemFont(ofSize: size, weight: weight)
        }
    }

    static func codeFont(
        family: String?,
        size: CGFloat,
        weight: NSFont.Weight = .regular
    ) -> NSFont {
        cachedFont(kind: .code, family: family, size: size, weight: weight) { normalizedFamily in
            if let normalizedFamily, let custom = resolveCustomFont(family: normalizedFamily, size: size, weight: weight) {
                return custom
            }
            return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        }
    }

    static func monospacedDigitFont(
        family: String?,
        size: CGFloat,
        weight: NSFont.Weight = .regular
    ) -> NSFont {
        cachedFont(kind: .monospacedDigit, family: family, size: size, weight: weight) { normalizedFamily in
            if let normalizedFamily, let custom = resolveCustomFont(family: normalizedFamily, size: size, weight: weight) {
                let tabularDescriptor = custom.fontDescriptor.addingAttributes([
                    .featureSettings: [
                        [
                            NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                            NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
                        ]
                    ]
                ])
                return NSFont(descriptor: tabularDescriptor, size: size) ?? custom
            }
            return NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        }
    }

    static func resolveCustomFont(
        family: String,
        size: CGFloat,
        weight: NSFont.Weight
    ) -> NSFont? {
        let familyDescriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFamilyNameAttribute: family
        ] as CFDictionary)
        if let matches = CTFontDescriptorCreateMatchingFontDescriptors(familyDescriptor, nil) as? [CTFontDescriptor],
           !matches.isEmpty {
            return bestMatchingFont(from: matches, size: size, weight: weight)
        }
        if let byName = NSFont(name: family, size: size) {
            if let resolvedFamily = byName.familyName, !resolvedFamily.hasPrefix(".") {
                let resolvedFamilyDescriptor = CTFontDescriptorCreateWithAttributes([
                    kCTFontFamilyNameAttribute: resolvedFamily
                ] as CFDictionary)
                if let matches = CTFontDescriptorCreateMatchingFontDescriptors(resolvedFamilyDescriptor, nil) as? [CTFontDescriptor],
                   !matches.isEmpty {
                    return bestMatchingFont(from: matches, size: size, weight: weight)
                }
            }
            return byName
        }
        return nil
    }

    private static func bestMatchingFont(
        from descriptors: [CTFontDescriptor],
        size: CGFloat,
        weight: NSFont.Weight
    ) -> NSFont {
        let target = weight.rawValue
        var bestDescriptor: CTFontDescriptor?
        var bestScore = Double.greatestFiniteMagnitude
        for descriptor in descriptors {
            let traits = (CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any]) ?? [:]
            let symbolic = CTFontSymbolicTraits(rawValue: (traits[kCTFontSymbolicTrait] as? UInt32) ?? 0)
            if symbolic.contains(.traitItalic) || symbolic.contains(.traitCondensed) || symbolic.contains(.traitExpanded) {
                continue
            }
            let candidateWeight = (traits[kCTFontWeightTrait] as? Double) ?? 0.0
            let overBoldPenalty = (target < NSFont.Weight.semibold.rawValue && symbolic.contains(.traitBold)) ? 0.35 : 0.0
            let score = abs(candidateWeight - target) + overBoldPenalty
            if score < bestScore {
                bestScore = score
                bestDescriptor = descriptor
            }
        }
        return CTFontCreateWithFontDescriptor(bestDescriptor ?? descriptors[0], size, nil) as NSFont
    }

    private static func cachedFont(
        kind: Kind,
        family: String?,
        size: CGFloat,
        weight: NSFont.Weight,
        make: (String?) -> NSFont
    ) -> NSFont {
        let normalizedFamily = NativeAgentFontSettings.normalizedFontFamily(family)
        let key = CacheKey(
            kind: kind,
            family: normalizedFamily,
            sizeTenths: Int((size * 10).rounded()),
            weightRaw: Int((weight.rawValue * 1000).rounded())
        )
        if let hit = cache.value(for: key) {
            return hit
        }
        let font = make(normalizedFamily)
        cache.insert(font, for: key)
        return font
    }
}
