import AppKit
import Foundation

/// Identifiers for selectable dark-mode Markdown color schemes used in Native Agent timelines.
enum MarkdownColorSchemeID: String, CaseIterable, Codable, Sendable, Equatable {
    case santtyDark = "santty-dark"
    case tokyoNight = "tokyo-night"
    case catppuccinMocha = "catppuccin-mocha"
    case nord = "nord"
    case gruvboxDark = "gruvbox-dark"

    var displayName: String {
        switch self {
        case .santtyDark: "Santty Dark"
        case .tokyoNight: "Tokyo Night"
        case .catppuccinMocha: "Catppuccin Mocha"
        case .nord: "Nord"
        case .gruvboxDark: "Gruvbox Dark"
        }
    }
}

/// Complete dark-mode color palette for Markdown prose, links, tables, code blocks, and diffs.
/// Independent of window `AppAppearanceSettings.accentColor` so Markdown stays harmonious
/// regardless of pane/tab highlight colors, and ready for user-selectable schemes in Settings.
struct MarkdownColorScheme: Sendable, Equatable {
    static let didChangeNotification = Notification.Name("MarkdownColorScheme.didChangeNotification")
    static let defaultSchemeID: MarkdownColorSchemeID = .santtyDark
    private static let schemeDefaultsKey = "nativeAgents.markdownColorScheme"

    let id: MarkdownColorSchemeID

    // Prose
    let headingText: NSColor
    let primaryText: NSColor
    let secondaryText: NSColor
    let thematicBreak: NSColor
    let link: NSColor
    let inlineCodeText: NSColor
    let inlineCodeBackground: NSColor

    // Table
    let tableCardBackground: NSColor
    let tableCardBorder: NSColor
    let tableHeaderText: NSColor
    let tableHeaderBackground: NSColor
    let tableHeaderDivider: NSColor
    let tableGridBorder: NSColor
    let tableZebraBackground: NSColor
    let tableCopyButtonBackground: NSColor
    let tableCopyButtonBorder: NSColor

    // Code block & syntax highlighting
    let codeCardBackground: NSColor
    let codeCardHeaderBackground: NSColor
    let codeCardBorder: NSColor
    let codeBase: NSColor
    let codeKeyword: NSColor
    let codeString: NSColor
    let codeComment: NSColor
    let codeNumber: NSColor
    let codeTypeOrKey: NSColor
    let diffAddedText: NSColor
    let diffAddedBackground: NSColor
    let diffRemovedText: NSColor
    let diffRemovedBackground: NSColor
    let diffHunkText: NSColor

    @MainActor
    static var currentID: MarkdownColorSchemeID {
        get {
            guard let raw = UserDefaults.standard.string(forKey: schemeDefaultsKey),
                  let parsed = MarkdownColorSchemeID(rawValue: raw) else {
                return defaultSchemeID
            }
            return parsed
        }
        set {
            let previous = currentID
            UserDefaults.standard.set(newValue.rawValue, forKey: schemeDefaultsKey)
            guard previous != newValue else { return }
            MarkdownAttributedRenderer.shared.invalidateCache()
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }

    @MainActor
    static var current: MarkdownColorScheme {
        scheme(for: currentID)
    }

    static func scheme(for id: MarkdownColorSchemeID) -> MarkdownColorScheme {
        switch id {
        case .santtyDark: santtyDark
        case .tokyoNight: tokyoNight
        case .catppuccinMocha: catppuccinMocha
        case .nord: nord
        case .gruvboxDark: gruvboxDark
        }
    }

    static let santtyDark = MarkdownColorScheme(
        id: .santtyDark,
        headingText: NSColor.white.withAlphaComponent(0.97),
        primaryText: NSColor.white.withAlphaComponent(0.93),
        secondaryText: NSColor.white.withAlphaComponent(0.68),
        thematicBreak: NSColor.white.withAlphaComponent(0.24),
        link: NSColor(srgbRed: 0.47, green: 0.76, blue: 0.98, alpha: 1.0),
        inlineCodeText: NSColor(srgbRed: 0.94, green: 0.78, blue: 0.56, alpha: 1.0),
        inlineCodeBackground: NSColor.white.withAlphaComponent(0.11),
        tableCardBackground: NSColor.black.withAlphaComponent(0.32),
        tableCardBorder: NSColor.white.withAlphaComponent(0.10),
        tableHeaderText: NSColor.white.withAlphaComponent(0.97),
        tableHeaderBackground: NSColor.white.withAlphaComponent(0.055),
        tableHeaderDivider: NSColor.white.withAlphaComponent(0.16),
        tableGridBorder: NSColor.white.withAlphaComponent(0.09),
        tableZebraBackground: NSColor.white.withAlphaComponent(0.022),
        tableCopyButtonBackground: NSColor(white: 0.12, alpha: 0.92),
        tableCopyButtonBorder: NSColor.white.withAlphaComponent(0.16),
        codeCardBackground: NSColor.black.withAlphaComponent(0.38),
        codeCardHeaderBackground: NSColor.white.withAlphaComponent(0.04),
        codeCardBorder: NSColor.white.withAlphaComponent(0.09),
        codeBase: NSColor.white.withAlphaComponent(0.90),
        codeKeyword: NSColor(srgbRed: 0.78, green: 0.57, blue: 0.96, alpha: 1.0),
        codeString: NSColor(srgbRed: 0.62, green: 0.85, blue: 0.56, alpha: 1.0),
        codeComment: NSColor.white.withAlphaComponent(0.42),
        codeNumber: NSColor(srgbRed: 0.94, green: 0.73, blue: 0.45, alpha: 1.0),
        codeTypeOrKey: NSColor(srgbRed: 0.47, green: 0.78, blue: 0.97, alpha: 1.0),
        diffAddedText: NSColor(srgbRed: 0.58, green: 0.92, blue: 0.64, alpha: 1.0),
        diffAddedBackground: NSColor(srgbRed: 0.15, green: 0.42, blue: 0.22, alpha: 0.30),
        diffRemovedText: NSColor(srgbRed: 0.98, green: 0.56, blue: 0.56, alpha: 1.0),
        diffRemovedBackground: NSColor(srgbRed: 0.52, green: 0.16, blue: 0.16, alpha: 0.30),
        diffHunkText: NSColor(srgbRed: 0.54, green: 0.82, blue: 0.98, alpha: 1.0)
    )

    static let tokyoNight = MarkdownColorScheme(
        id: .tokyoNight,
        headingText: NSColor(srgbRed: 0.84, green: 0.88, blue: 0.99, alpha: 1.0),
        primaryText: NSColor(srgbRed: 0.75, green: 0.79, blue: 0.96, alpha: 1.0),
        secondaryText: NSColor(srgbRed: 0.56, green: 0.60, blue: 0.76, alpha: 1.0),
        thematicBreak: NSColor(srgbRed: 0.34, green: 0.37, blue: 0.54, alpha: 0.45),
        link: NSColor(srgbRed: 0.49, green: 0.81, blue: 1.00, alpha: 1.0),
        inlineCodeText: NSColor(srgbRed: 0.45, green: 0.85, blue: 0.79, alpha: 1.0),
        inlineCodeBackground: NSColor(srgbRed: 0.25, green: 0.28, blue: 0.42, alpha: 0.42),
        tableCardBackground: NSColor(srgbRed: 0.09, green: 0.10, blue: 0.16, alpha: 0.62),
        tableCardBorder: NSColor(srgbRed: 0.48, green: 0.56, blue: 0.86, alpha: 0.18),
        tableHeaderText: NSColor(srgbRed: 0.86, green: 0.90, blue: 1.00, alpha: 1.0),
        tableHeaderBackground: NSColor(srgbRed: 0.48, green: 0.56, blue: 0.86, alpha: 0.11),
        tableHeaderDivider: NSColor(srgbRed: 0.48, green: 0.56, blue: 0.86, alpha: 0.24),
        tableGridBorder: NSColor(srgbRed: 0.48, green: 0.56, blue: 0.86, alpha: 0.12),
        tableZebraBackground: NSColor(srgbRed: 0.48, green: 0.56, blue: 0.86, alpha: 0.035),
        tableCopyButtonBackground: NSColor(srgbRed: 0.14, green: 0.16, blue: 0.24, alpha: 0.94),
        tableCopyButtonBorder: NSColor(srgbRed: 0.48, green: 0.56, blue: 0.86, alpha: 0.24),
        codeCardBackground: NSColor(srgbRed: 0.08, green: 0.09, blue: 0.15, alpha: 0.72),
        codeCardHeaderBackground: NSColor(srgbRed: 0.48, green: 0.56, blue: 0.86, alpha: 0.08),
        codeCardBorder: NSColor(srgbRed: 0.48, green: 0.56, blue: 0.86, alpha: 0.16),
        codeBase: NSColor(srgbRed: 0.75, green: 0.79, blue: 0.96, alpha: 1.0),
        codeKeyword: NSColor(srgbRed: 0.73, green: 0.60, blue: 0.97, alpha: 1.0),
        codeString: NSColor(srgbRed: 0.62, green: 0.81, blue: 0.42, alpha: 1.0),
        codeComment: NSColor(srgbRed: 0.34, green: 0.37, blue: 0.54, alpha: 1.0),
        codeNumber: NSColor(srgbRed: 1.00, green: 0.62, blue: 0.39, alpha: 1.0),
        codeTypeOrKey: NSColor(srgbRed: 0.48, green: 0.64, blue: 0.97, alpha: 1.0),
        diffAddedText: NSColor(srgbRed: 0.45, green: 0.85, blue: 0.79, alpha: 1.0),
        diffAddedBackground: NSColor(srgbRed: 0.13, green: 0.35, blue: 0.33, alpha: 0.34),
        diffRemovedText: NSColor(srgbRed: 0.97, green: 0.46, blue: 0.56, alpha: 1.0),
        diffRemovedBackground: NSColor(srgbRed: 0.46, green: 0.14, blue: 0.20, alpha: 0.34),
        diffHunkText: NSColor(srgbRed: 0.49, green: 0.81, blue: 1.00, alpha: 1.0)
    )

    static let catppuccinMocha = MarkdownColorScheme(
        id: .catppuccinMocha,
        headingText: NSColor(srgbRed: 0.89, green: 0.91, blue: 0.98, alpha: 1.0),
        primaryText: NSColor(srgbRed: 0.80, green: 0.84, blue: 0.96, alpha: 1.0),
        secondaryText: NSColor(srgbRed: 0.65, green: 0.68, blue: 0.78, alpha: 1.0),
        thematicBreak: NSColor(srgbRed: 0.42, green: 0.44, blue: 0.53, alpha: 0.45),
        link: NSColor(srgbRed: 0.54, green: 0.71, blue: 0.98, alpha: 1.0),
        inlineCodeText: NSColor(srgbRed: 0.98, green: 0.70, blue: 0.53, alpha: 1.0),
        inlineCodeBackground: NSColor(srgbRed: 0.27, green: 0.28, blue: 0.35, alpha: 0.48),
        tableCardBackground: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.15, alpha: 0.62),
        tableCardBorder: NSColor(srgbRed: 0.71, green: 0.75, blue: 0.99, alpha: 0.16),
        tableHeaderText: NSColor(srgbRed: 0.89, green: 0.91, blue: 0.98, alpha: 1.0),
        tableHeaderBackground: NSColor(srgbRed: 0.71, green: 0.75, blue: 0.99, alpha: 0.09),
        tableHeaderDivider: NSColor(srgbRed: 0.71, green: 0.75, blue: 0.99, alpha: 0.22),
        tableGridBorder: NSColor(srgbRed: 0.71, green: 0.75, blue: 0.99, alpha: 0.11),
        tableZebraBackground: NSColor(srgbRed: 0.71, green: 0.75, blue: 0.99, alpha: 0.03),
        tableCopyButtonBackground: NSColor(srgbRed: 0.16, green: 0.16, blue: 0.23, alpha: 0.94),
        tableCopyButtonBorder: NSColor(srgbRed: 0.71, green: 0.75, blue: 0.99, alpha: 0.22),
        codeCardBackground: NSColor(srgbRed: 0.09, green: 0.09, blue: 0.14, alpha: 0.72),
        codeCardHeaderBackground: NSColor(srgbRed: 0.71, green: 0.75, blue: 0.99, alpha: 0.07),
        codeCardBorder: NSColor(srgbRed: 0.71, green: 0.75, blue: 0.99, alpha: 0.14),
        codeBase: NSColor(srgbRed: 0.80, green: 0.84, blue: 0.96, alpha: 1.0),
        codeKeyword: NSColor(srgbRed: 0.80, green: 0.65, blue: 0.97, alpha: 1.0),
        codeString: NSColor(srgbRed: 0.65, green: 0.89, blue: 0.63, alpha: 1.0),
        codeComment: NSColor(srgbRed: 0.42, green: 0.44, blue: 0.53, alpha: 1.0),
        codeNumber: NSColor(srgbRed: 0.98, green: 0.70, blue: 0.53, alpha: 1.0),
        codeTypeOrKey: NSColor(srgbRed: 0.54, green: 0.86, blue: 0.92, alpha: 1.0),
        diffAddedText: NSColor(srgbRed: 0.65, green: 0.89, blue: 0.63, alpha: 1.0),
        diffAddedBackground: NSColor(srgbRed: 0.18, green: 0.39, blue: 0.24, alpha: 0.32),
        diffRemovedText: NSColor(srgbRed: 0.95, green: 0.55, blue: 0.66, alpha: 1.0),
        diffRemovedBackground: NSColor(srgbRed: 0.46, green: 0.17, blue: 0.24, alpha: 0.32),
        diffHunkText: NSColor(srgbRed: 0.54, green: 0.71, blue: 0.98, alpha: 1.0)
    )

    static let nord = MarkdownColorScheme(
        id: .nord,
        headingText: NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1.0),
        primaryText: NSColor(srgbRed: 0.85, green: 0.87, blue: 0.91, alpha: 1.0),
        secondaryText: NSColor(srgbRed: 0.64, green: 0.69, blue: 0.77, alpha: 1.0),
        thematicBreak: NSColor(srgbRed: 0.45, green: 0.51, blue: 0.60, alpha: 0.45),
        link: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 1.0),
        inlineCodeText: NSColor(srgbRed: 0.92, green: 0.80, blue: 0.55, alpha: 1.0),
        inlineCodeBackground: NSColor(srgbRed: 0.30, green: 0.34, blue: 0.42, alpha: 0.48),
        tableCardBackground: NSColor(srgbRed: 0.14, green: 0.16, blue: 0.21, alpha: 0.60),
        tableCardBorder: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 0.18),
        tableHeaderText: NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1.0),
        tableHeaderBackground: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 0.09),
        tableHeaderDivider: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 0.22),
        tableGridBorder: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 0.12),
        tableZebraBackground: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 0.03),
        tableCopyButtonBackground: NSColor(srgbRed: 0.20, green: 0.23, blue: 0.29, alpha: 0.94),
        tableCopyButtonBorder: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 0.24),
        codeCardBackground: NSColor(srgbRed: 0.13, green: 0.15, blue: 0.20, alpha: 0.70),
        codeCardHeaderBackground: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 0.07),
        codeCardBorder: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 0.15),
        codeBase: NSColor(srgbRed: 0.85, green: 0.87, blue: 0.91, alpha: 1.0),
        codeKeyword: NSColor(srgbRed: 0.51, green: 0.63, blue: 0.76, alpha: 1.0),
        codeString: NSColor(srgbRed: 0.64, green: 0.75, blue: 0.55, alpha: 1.0),
        codeComment: NSColor(srgbRed: 0.42, green: 0.47, blue: 0.56, alpha: 1.0),
        codeNumber: NSColor(srgbRed: 0.71, green: 0.56, blue: 0.68, alpha: 1.0),
        codeTypeOrKey: NSColor(srgbRed: 0.56, green: 0.74, blue: 0.73, alpha: 1.0),
        diffAddedText: NSColor(srgbRed: 0.64, green: 0.75, blue: 0.55, alpha: 1.0),
        diffAddedBackground: NSColor(srgbRed: 0.22, green: 0.34, blue: 0.22, alpha: 0.32),
        diffRemovedText: NSColor(srgbRed: 0.75, green: 0.38, blue: 0.42, alpha: 1.0),
        diffRemovedBackground: NSColor(srgbRed: 0.42, green: 0.17, blue: 0.20, alpha: 0.32),
        diffHunkText: NSColor(srgbRed: 0.53, green: 0.75, blue: 0.82, alpha: 1.0)
    )

    static let gruvboxDark = MarkdownColorScheme(
        id: .gruvboxDark,
        headingText: NSColor(srgbRed: 0.98, green: 0.95, blue: 0.78, alpha: 1.0),
        primaryText: NSColor(srgbRed: 0.92, green: 0.86, blue: 0.70, alpha: 1.0),
        secondaryText: NSColor(srgbRed: 0.66, green: 0.60, blue: 0.52, alpha: 1.0),
        thematicBreak: NSColor(srgbRed: 0.57, green: 0.51, blue: 0.45, alpha: 0.45),
        link: NSColor(srgbRed: 0.51, green: 0.65, blue: 0.60, alpha: 1.0),
        inlineCodeText: NSColor(srgbRed: 0.98, green: 0.74, blue: 0.18, alpha: 1.0),
        inlineCodeBackground: NSColor(srgbRed: 0.31, green: 0.29, blue: 0.27, alpha: 0.55),
        tableCardBackground: NSColor(srgbRed: 0.14, green: 0.13, blue: 0.12, alpha: 0.64),
        tableCardBorder: NSColor(srgbRed: 0.84, green: 0.77, blue: 0.63, alpha: 0.16),
        tableHeaderText: NSColor(srgbRed: 0.98, green: 0.95, blue: 0.78, alpha: 1.0),
        tableHeaderBackground: NSColor(srgbRed: 0.84, green: 0.77, blue: 0.63, alpha: 0.09),
        tableHeaderDivider: NSColor(srgbRed: 0.84, green: 0.77, blue: 0.63, alpha: 0.22),
        tableGridBorder: NSColor(srgbRed: 0.84, green: 0.77, blue: 0.63, alpha: 0.11),
        tableZebraBackground: NSColor(srgbRed: 0.84, green: 0.77, blue: 0.63, alpha: 0.03),
        tableCopyButtonBackground: NSColor(srgbRed: 0.22, green: 0.20, blue: 0.19, alpha: 0.94),
        tableCopyButtonBorder: NSColor(srgbRed: 0.84, green: 0.77, blue: 0.63, alpha: 0.22),
        codeCardBackground: NSColor(srgbRed: 0.12, green: 0.11, blue: 0.11, alpha: 0.74),
        codeCardHeaderBackground: NSColor(srgbRed: 0.84, green: 0.77, blue: 0.63, alpha: 0.07),
        codeCardBorder: NSColor(srgbRed: 0.84, green: 0.77, blue: 0.63, alpha: 0.14),
        codeBase: NSColor(srgbRed: 0.92, green: 0.86, blue: 0.70, alpha: 1.0),
        codeKeyword: NSColor(srgbRed: 0.98, green: 0.29, blue: 0.20, alpha: 1.0),
        codeString: NSColor(srgbRed: 0.72, green: 0.73, blue: 0.15, alpha: 1.0),
        codeComment: NSColor(srgbRed: 0.57, green: 0.51, blue: 0.45, alpha: 1.0),
        codeNumber: NSColor(srgbRed: 0.83, green: 0.53, blue: 0.61, alpha: 1.0),
        codeTypeOrKey: NSColor(srgbRed: 0.56, green: 0.75, blue: 0.49, alpha: 1.0),
        diffAddedText: NSColor(srgbRed: 0.72, green: 0.73, blue: 0.15, alpha: 1.0),
        diffAddedBackground: NSColor(srgbRed: 0.30, green: 0.33, blue: 0.12, alpha: 0.34),
        diffRemovedText: NSColor(srgbRed: 0.98, green: 0.29, blue: 0.20, alpha: 1.0),
        diffRemovedBackground: NSColor(srgbRed: 0.45, green: 0.14, blue: 0.12, alpha: 0.34),
        diffHunkText: NSColor(srgbRed: 0.51, green: 0.65, blue: 0.60, alpha: 1.0)
    )
}
