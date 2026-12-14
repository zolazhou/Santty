import AppKit

enum SanttyColors {
    static let textPrimary = NSColor.white.withAlphaComponent(0.94)
    static let textSecondary = NSColor.white.withAlphaComponent(0.62)
    static let textTertiary = NSColor.white.withAlphaComponent(0.42)
    static let rowBackground = NSColor.white.withAlphaComponent(0.06)

    static var border: NSColor { NSColor.separatorColor.withAlphaComponent(0.45) }
    @MainActor static var selectedRowBackground: NSColor {
        AppAppearanceSettings.accentColor.withAlphaComponent(0.30)
    }
}
