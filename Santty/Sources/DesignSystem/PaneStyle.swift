import AppKit

@MainActor
enum PaneStyle {
    static func makeVibrancyView() -> NSVisualEffectView {
        AppAppearanceDefaults.makeVibrancyView(tintViewAlpha: AppAppearanceDefaults.vibrancyTintAlpha)
    }

    static func borderColor(isFocused: Bool) -> NSColor {
        if isFocused { return AppAppearanceSettings.accentColor }
        return AppAppearanceSettings.isWindowHidden ? SanttyColors.border : SanttyColors.border.withAlphaComponent(0.20)
    }

    static func apply(
        to host: NSView, vibrancyView: NSVisualEffectView, isFocused: Bool, isFloating: Bool
    ) {
        let hiddenWindow = AppAppearanceSettings.isWindowHidden
        vibrancyView.isHidden = !(hiddenWindow || isFloating)
        vibrancyView.blendingMode = isFloating
            ? AppAppearanceDefaults.floatingPaneVibrancyBlendingMode : AppAppearanceDefaults.vibrancyBlendingMode
        vibrancyView.material = isFloating
            ? AppAppearanceDefaults.floatingPaneVibrancyMaterial : AppAppearanceDefaults.vibrancyMaterial
        let tintAlpha = isFloating
            ? AppAppearanceDefaults.floatingPaneVibrancyTintAlpha : AppAppearanceDefaults.vibrancyTintAlpha
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            vibrancyView.subviews.first { $0.identifier == AppAppearanceDefaults.vibrancyTintIdentifier }?
                .layer?.backgroundColor = NSColor.black.withAlphaComponent(tintAlpha).cgColor
            host.layer?.masksToBounds = true
            host.layer?.cornerRadius = AppAppearanceSettings.paneCornerRadius
            host.layer?.borderWidth = isFocused ? AppAppearanceSettings.activePaneBorderWidth : 1
            host.layer?.borderColor = borderColor(isFocused: isFocused).cgColor
            host.layer?.backgroundColor = NSColor.black.withAlphaComponent(hiddenWindow ? 0 : 0.5).cgColor
        }
    }
}
