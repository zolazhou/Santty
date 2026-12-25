import Foundation
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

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
    let headingText: PlatformColor
    let primaryText: PlatformColor
    let secondaryText: PlatformColor
    let thematicBreak: PlatformColor
    let link: PlatformColor
    let inlineCodeText: PlatformColor
    let inlineCodeBackground: PlatformColor

    // Table
    let tableCardBackground: PlatformColor
    let tableCardBorder: PlatformColor
    let tableHeaderText: PlatformColor
    let tableHeaderBackground: PlatformColor
    let tableHeaderDivider: PlatformColor
    let tableGridBorder: PlatformColor
    let tableZebraBackground: PlatformColor
    let tableCopyButtonBackground: PlatformColor
    let tableCopyButtonBorder: PlatformColor

    // Code block & syntax highlighting
    let codeCardBackground: PlatformColor
    let codeCardHeaderBackground: PlatformColor
    let codeCardBorder: PlatformColor
    let codeBase: PlatformColor
    let codeKeyword: PlatformColor
    let codeString: PlatformColor
    let codeComment: PlatformColor
    let codeNumber: PlatformColor
    let codeTypeOrKey: PlatformColor
    let diffAddedText: PlatformColor
    let diffAddedBackground: PlatformColor
    let diffRemovedText: PlatformColor
    let diffRemovedBackground: PlatformColor
    let diffHunkText: PlatformColor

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
            MermaidDiagramRenderer.shared.invalidateCache()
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
        headingText: PlatformColor.whiteAlpha(0.97),
        primaryText: PlatformColor.whiteAlpha(0.93),
        secondaryText: PlatformColor.whiteAlpha(0.68),
        thematicBreak: PlatformColor.whiteAlpha(0.24),
        link: PlatformColor.srgb(red: 0.47, green: 0.76, blue: 0.98, alpha: 1.0),
        inlineCodeText: PlatformColor.srgb(red: 0.94, green: 0.78, blue: 0.56, alpha: 1.0),
        inlineCodeBackground: PlatformColor.whiteAlpha(0.11),
        tableCardBackground: PlatformColor.blackAlpha(0.32),
        tableCardBorder: PlatformColor.whiteAlpha(0.10),
        tableHeaderText: PlatformColor.whiteAlpha(0.97),
        tableHeaderBackground: PlatformColor.whiteAlpha(0.055),
        tableHeaderDivider: PlatformColor.whiteAlpha(0.16),
        tableGridBorder: PlatformColor.whiteAlpha(0.09),
        tableZebraBackground: PlatformColor.whiteAlpha(0.022),
        tableCopyButtonBackground: PlatformColor(white: 0.12, alpha: 0.92),
        tableCopyButtonBorder: PlatformColor.whiteAlpha(0.16),
        codeCardBackground: PlatformColor.blackAlpha(0.38),
        codeCardHeaderBackground: PlatformColor.whiteAlpha(0.04),
        codeCardBorder: PlatformColor.whiteAlpha(0.09),
        codeBase: PlatformColor.whiteAlpha(0.90),
        codeKeyword: PlatformColor.srgb(red: 0.78, green: 0.57, blue: 0.96, alpha: 1.0),
        codeString: PlatformColor.srgb(red: 0.62, green: 0.85, blue: 0.56, alpha: 1.0),
        codeComment: PlatformColor.whiteAlpha(0.42),
        codeNumber: PlatformColor.srgb(red: 0.94, green: 0.73, blue: 0.45, alpha: 1.0),
        codeTypeOrKey: PlatformColor.srgb(red: 0.47, green: 0.78, blue: 0.97, alpha: 1.0),
        diffAddedText: PlatformColor.srgb(red: 0.58, green: 0.92, blue: 0.64, alpha: 1.0),
        diffAddedBackground: PlatformColor.srgb(red: 0.15, green: 0.42, blue: 0.22, alpha: 0.30),
        diffRemovedText: PlatformColor.srgb(red: 0.98, green: 0.56, blue: 0.56, alpha: 1.0),
        diffRemovedBackground: PlatformColor.srgb(red: 0.52, green: 0.16, blue: 0.16, alpha: 0.30),
        diffHunkText: PlatformColor.srgb(red: 0.54, green: 0.82, blue: 0.98, alpha: 1.0)
    )

    static let tokyoNight = MarkdownColorScheme(
        id: .tokyoNight,
        headingText: PlatformColor.srgb(red: 0.84, green: 0.88, blue: 0.99, alpha: 1.0),
        primaryText: PlatformColor.srgb(red: 0.75, green: 0.79, blue: 0.96, alpha: 1.0),
        secondaryText: PlatformColor.srgb(red: 0.56, green: 0.60, blue: 0.76, alpha: 1.0),
        thematicBreak: PlatformColor.srgb(red: 0.34, green: 0.37, blue: 0.54, alpha: 0.45),
        link: PlatformColor.srgb(red: 0.49, green: 0.81, blue: 1.00, alpha: 1.0),
        inlineCodeText: PlatformColor.srgb(red: 0.45, green: 0.85, blue: 0.79, alpha: 1.0),
        inlineCodeBackground: PlatformColor.srgb(red: 0.25, green: 0.28, blue: 0.42, alpha: 0.42),
        tableCardBackground: PlatformColor.srgb(red: 0.09, green: 0.10, blue: 0.16, alpha: 0.62),
        tableCardBorder: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 0.18),
        tableHeaderText: PlatformColor.srgb(red: 0.86, green: 0.90, blue: 1.00, alpha: 1.0),
        tableHeaderBackground: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 0.11),
        tableHeaderDivider: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 0.24),
        tableGridBorder: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 0.12),
        tableZebraBackground: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 0.035),
        tableCopyButtonBackground: PlatformColor.srgb(red: 0.14, green: 0.16, blue: 0.24, alpha: 0.94),
        tableCopyButtonBorder: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 0.24),
        codeCardBackground: PlatformColor.srgb(red: 0.08, green: 0.09, blue: 0.15, alpha: 0.72),
        codeCardHeaderBackground: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 0.08),
        codeCardBorder: PlatformColor.srgb(red: 0.48, green: 0.56, blue: 0.86, alpha: 0.16),
        codeBase: PlatformColor.srgb(red: 0.75, green: 0.79, blue: 0.96, alpha: 1.0),
        codeKeyword: PlatformColor.srgb(red: 0.73, green: 0.60, blue: 0.97, alpha: 1.0),
        codeString: PlatformColor.srgb(red: 0.62, green: 0.81, blue: 0.42, alpha: 1.0),
        codeComment: PlatformColor.srgb(red: 0.34, green: 0.37, blue: 0.54, alpha: 1.0),
        codeNumber: PlatformColor.srgb(red: 1.00, green: 0.62, blue: 0.39, alpha: 1.0),
        codeTypeOrKey: PlatformColor.srgb(red: 0.48, green: 0.64, blue: 0.97, alpha: 1.0),
        diffAddedText: PlatformColor.srgb(red: 0.45, green: 0.85, blue: 0.79, alpha: 1.0),
        diffAddedBackground: PlatformColor.srgb(red: 0.13, green: 0.35, blue: 0.33, alpha: 0.34),
        diffRemovedText: PlatformColor.srgb(red: 0.97, green: 0.46, blue: 0.56, alpha: 1.0),
        diffRemovedBackground: PlatformColor.srgb(red: 0.46, green: 0.14, blue: 0.20, alpha: 0.34),
        diffHunkText: PlatformColor.srgb(red: 0.49, green: 0.81, blue: 1.00, alpha: 1.0)
    )

    static let catppuccinMocha = MarkdownColorScheme(
        id: .catppuccinMocha,
        headingText: PlatformColor.srgb(red: 0.89, green: 0.91, blue: 0.98, alpha: 1.0),
        primaryText: PlatformColor.srgb(red: 0.80, green: 0.84, blue: 0.96, alpha: 1.0),
        secondaryText: PlatformColor.srgb(red: 0.65, green: 0.68, blue: 0.78, alpha: 1.0),
        thematicBreak: PlatformColor.srgb(red: 0.42, green: 0.44, blue: 0.53, alpha: 0.45),
        link: PlatformColor.srgb(red: 0.54, green: 0.71, blue: 0.98, alpha: 1.0),
        inlineCodeText: PlatformColor.srgb(red: 0.98, green: 0.70, blue: 0.53, alpha: 1.0),
        inlineCodeBackground: PlatformColor.srgb(red: 0.27, green: 0.28, blue: 0.35, alpha: 0.48),
        tableCardBackground: PlatformColor.srgb(red: 0.10, green: 0.10, blue: 0.15, alpha: 0.62),
        tableCardBorder: PlatformColor.srgb(red: 0.71, green: 0.75, blue: 0.99, alpha: 0.16),
        tableHeaderText: PlatformColor.srgb(red: 0.89, green: 0.91, blue: 0.98, alpha: 1.0),
        tableHeaderBackground: PlatformColor.srgb(red: 0.71, green: 0.75, blue: 0.99, alpha: 0.09),
        tableHeaderDivider: PlatformColor.srgb(red: 0.71, green: 0.75, blue: 0.99, alpha: 0.22),
        tableGridBorder: PlatformColor.srgb(red: 0.71, green: 0.75, blue: 0.99, alpha: 0.11),
        tableZebraBackground: PlatformColor.srgb(red: 0.71, green: 0.75, blue: 0.99, alpha: 0.03),
        tableCopyButtonBackground: PlatformColor.srgb(red: 0.16, green: 0.16, blue: 0.23, alpha: 0.94),
        tableCopyButtonBorder: PlatformColor.srgb(red: 0.71, green: 0.75, blue: 0.99, alpha: 0.22),
        codeCardBackground: PlatformColor.srgb(red: 0.09, green: 0.09, blue: 0.14, alpha: 0.72),
        codeCardHeaderBackground: PlatformColor.srgb(red: 0.71, green: 0.75, blue: 0.99, alpha: 0.07),
        codeCardBorder: PlatformColor.srgb(red: 0.71, green: 0.75, blue: 0.99, alpha: 0.14),
        codeBase: PlatformColor.srgb(red: 0.80, green: 0.84, blue: 0.96, alpha: 1.0),
        codeKeyword: PlatformColor.srgb(red: 0.80, green: 0.65, blue: 0.97, alpha: 1.0),
        codeString: PlatformColor.srgb(red: 0.65, green: 0.89, blue: 0.63, alpha: 1.0),
        codeComment: PlatformColor.srgb(red: 0.42, green: 0.44, blue: 0.53, alpha: 1.0),
        codeNumber: PlatformColor.srgb(red: 0.98, green: 0.70, blue: 0.53, alpha: 1.0),
        codeTypeOrKey: PlatformColor.srgb(red: 0.54, green: 0.86, blue: 0.92, alpha: 1.0),
        diffAddedText: PlatformColor.srgb(red: 0.65, green: 0.89, blue: 0.63, alpha: 1.0),
        diffAddedBackground: PlatformColor.srgb(red: 0.18, green: 0.39, blue: 0.24, alpha: 0.32),
        diffRemovedText: PlatformColor.srgb(red: 0.95, green: 0.55, blue: 0.66, alpha: 1.0),
        diffRemovedBackground: PlatformColor.srgb(red: 0.46, green: 0.17, blue: 0.24, alpha: 0.32),
        diffHunkText: PlatformColor.srgb(red: 0.54, green: 0.71, blue: 0.98, alpha: 1.0)
    )

    static let nord = MarkdownColorScheme(
        id: .nord,
        headingText: PlatformColor.srgb(red: 0.93, green: 0.94, blue: 0.96, alpha: 1.0),
        primaryText: PlatformColor.srgb(red: 0.85, green: 0.87, blue: 0.91, alpha: 1.0),
        secondaryText: PlatformColor.srgb(red: 0.64, green: 0.69, blue: 0.77, alpha: 1.0),
        thematicBreak: PlatformColor.srgb(red: 0.45, green: 0.51, blue: 0.60, alpha: 0.45),
        link: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 1.0),
        inlineCodeText: PlatformColor.srgb(red: 0.92, green: 0.80, blue: 0.55, alpha: 1.0),
        inlineCodeBackground: PlatformColor.srgb(red: 0.30, green: 0.34, blue: 0.42, alpha: 0.48),
        tableCardBackground: PlatformColor.srgb(red: 0.14, green: 0.16, blue: 0.21, alpha: 0.60),
        tableCardBorder: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 0.18),
        tableHeaderText: PlatformColor.srgb(red: 0.93, green: 0.94, blue: 0.96, alpha: 1.0),
        tableHeaderBackground: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 0.09),
        tableHeaderDivider: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 0.22),
        tableGridBorder: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 0.12),
        tableZebraBackground: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 0.03),
        tableCopyButtonBackground: PlatformColor.srgb(red: 0.20, green: 0.23, blue: 0.29, alpha: 0.94),
        tableCopyButtonBorder: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 0.24),
        codeCardBackground: PlatformColor.srgb(red: 0.13, green: 0.15, blue: 0.20, alpha: 0.70),
        codeCardHeaderBackground: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 0.07),
        codeCardBorder: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 0.15),
        codeBase: PlatformColor.srgb(red: 0.85, green: 0.87, blue: 0.91, alpha: 1.0),
        codeKeyword: PlatformColor.srgb(red: 0.51, green: 0.63, blue: 0.76, alpha: 1.0),
        codeString: PlatformColor.srgb(red: 0.64, green: 0.75, blue: 0.55, alpha: 1.0),
        codeComment: PlatformColor.srgb(red: 0.42, green: 0.47, blue: 0.56, alpha: 1.0),
        codeNumber: PlatformColor.srgb(red: 0.71, green: 0.56, blue: 0.68, alpha: 1.0),
        codeTypeOrKey: PlatformColor.srgb(red: 0.56, green: 0.74, blue: 0.73, alpha: 1.0),
        diffAddedText: PlatformColor.srgb(red: 0.64, green: 0.75, blue: 0.55, alpha: 1.0),
        diffAddedBackground: PlatformColor.srgb(red: 0.22, green: 0.34, blue: 0.22, alpha: 0.32),
        diffRemovedText: PlatformColor.srgb(red: 0.75, green: 0.38, blue: 0.42, alpha: 1.0),
        diffRemovedBackground: PlatformColor.srgb(red: 0.42, green: 0.17, blue: 0.20, alpha: 0.32),
        diffHunkText: PlatformColor.srgb(red: 0.53, green: 0.75, blue: 0.82, alpha: 1.0)
    )

    static let gruvboxDark = MarkdownColorScheme(
        id: .gruvboxDark,
        headingText: PlatformColor.srgb(red: 0.98, green: 0.95, blue: 0.78, alpha: 1.0),
        primaryText: PlatformColor.srgb(red: 0.92, green: 0.86, blue: 0.70, alpha: 1.0),
        secondaryText: PlatformColor.srgb(red: 0.66, green: 0.60, blue: 0.52, alpha: 1.0),
        thematicBreak: PlatformColor.srgb(red: 0.57, green: 0.51, blue: 0.45, alpha: 0.45),
        link: PlatformColor.srgb(red: 0.51, green: 0.65, blue: 0.60, alpha: 1.0),
        inlineCodeText: PlatformColor.srgb(red: 0.98, green: 0.74, blue: 0.18, alpha: 1.0),
        inlineCodeBackground: PlatformColor.srgb(red: 0.31, green: 0.29, blue: 0.27, alpha: 0.55),
        tableCardBackground: PlatformColor.srgb(red: 0.14, green: 0.13, blue: 0.12, alpha: 0.64),
        tableCardBorder: PlatformColor.srgb(red: 0.84, green: 0.77, blue: 0.63, alpha: 0.16),
        tableHeaderText: PlatformColor.srgb(red: 0.98, green: 0.95, blue: 0.78, alpha: 1.0),
        tableHeaderBackground: PlatformColor.srgb(red: 0.84, green: 0.77, blue: 0.63, alpha: 0.09),
        tableHeaderDivider: PlatformColor.srgb(red: 0.84, green: 0.77, blue: 0.63, alpha: 0.22),
        tableGridBorder: PlatformColor.srgb(red: 0.84, green: 0.77, blue: 0.63, alpha: 0.11),
        tableZebraBackground: PlatformColor.srgb(red: 0.84, green: 0.77, blue: 0.63, alpha: 0.03),
        tableCopyButtonBackground: PlatformColor.srgb(red: 0.22, green: 0.20, blue: 0.19, alpha: 0.94),
        tableCopyButtonBorder: PlatformColor.srgb(red: 0.84, green: 0.77, blue: 0.63, alpha: 0.22),
        codeCardBackground: PlatformColor.srgb(red: 0.12, green: 0.11, blue: 0.11, alpha: 0.74),
        codeCardHeaderBackground: PlatformColor.srgb(red: 0.84, green: 0.77, blue: 0.63, alpha: 0.07),
        codeCardBorder: PlatformColor.srgb(red: 0.84, green: 0.77, blue: 0.63, alpha: 0.14),
        codeBase: PlatformColor.srgb(red: 0.92, green: 0.86, blue: 0.70, alpha: 1.0),
        codeKeyword: PlatformColor.srgb(red: 0.98, green: 0.29, blue: 0.20, alpha: 1.0),
        codeString: PlatformColor.srgb(red: 0.72, green: 0.73, blue: 0.15, alpha: 1.0),
        codeComment: PlatformColor.srgb(red: 0.57, green: 0.51, blue: 0.45, alpha: 1.0),
        codeNumber: PlatformColor.srgb(red: 0.83, green: 0.53, blue: 0.61, alpha: 1.0),
        codeTypeOrKey: PlatformColor.srgb(red: 0.56, green: 0.75, blue: 0.49, alpha: 1.0),
        diffAddedText: PlatformColor.srgb(red: 0.72, green: 0.73, blue: 0.15, alpha: 1.0),
        diffAddedBackground: PlatformColor.srgb(red: 0.30, green: 0.33, blue: 0.12, alpha: 0.34),
        diffRemovedText: PlatformColor.srgb(red: 0.98, green: 0.29, blue: 0.20, alpha: 1.0),
        diffRemovedBackground: PlatformColor.srgb(red: 0.45, green: 0.14, blue: 0.12, alpha: 0.34),
        diffHunkText: PlatformColor.srgb(red: 0.51, green: 0.65, blue: 0.60, alpha: 1.0)
    )
}
