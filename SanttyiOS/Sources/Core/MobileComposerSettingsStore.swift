import Foundation
import Observation

/// Persists iOS Agent Composer preferences (slash trigger behavior and palette button visibility).
@MainActor
@Observable
final class MobileComposerSettingsStore {
    private static let slashTriggerKey = "ios.composer.slashPaletteTrigger"
    private static let showsPaletteButtonKey = "ios.composer.showsPaletteButton"

    private let defaults: UserDefaults

    var slashPaletteTrigger: ComposerSlashPaletteTrigger {
        didSet { defaults.set(slashPaletteTrigger.rawValue, forKey: Self.slashTriggerKey) }
    }

    var showsPaletteButton: Bool {
        didSet { defaults.set(showsPaletteButton, forKey: Self.showsPaletteButtonKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Self.slashTriggerKey),
           let parsed = ComposerSlashPaletteTrigger(rawValue: raw) {
            self.slashPaletteTrigger = parsed
        } else {
            self.slashPaletteTrigger = .atStart
        }
        if defaults.object(forKey: Self.showsPaletteButtonKey) != nil {
            self.showsPaletteButton = defaults.bool(forKey: Self.showsPaletteButtonKey)
        } else {
            // Touch-first default: keep the quick-access palette button visible on iOS.
            self.showsPaletteButton = true
        }
    }
}
