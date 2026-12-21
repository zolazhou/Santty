import Foundation
import Observation
import SanttyAgentClient

@MainActor
@Observable
final class MobileTerminalSettingsStore {
    private static let themeKey = "ios.terminal.themeName"
    private static let fontSizeKey = "ios.terminal.fontSize"
    private static let engineKey = "ios.terminal.renderingEngine"
    private static let observeByDefaultKey = "ios.terminal.observeByDefault"

    let catalog: NativeThemeCatalog?
    var themeName: String {
        didSet { UserDefaults.standard.set(themeName, forKey: Self.themeKey) }
    }
    var fontSize: Double {
        didSet { UserDefaults.standard.set(fontSize, forKey: Self.fontSizeKey) }
    }
    var renderingEngine: TerminalSettings.RenderingEngine {
        didSet { UserDefaults.standard.set(renderingEngine.rawValue, forKey: Self.engineKey) }
    }
    var observeByDefault: Bool {
        didSet { UserDefaults.standard.set(observeByDefault, forKey: Self.observeByDefaultKey) }
    }

    init() {
        let loadedCatalog = try? NativeThemeCatalog.bundled()
        self.catalog = loadedCatalog
        self.themeName = UserDefaults.standard.string(forKey: Self.themeKey) ?? NativeThemeCatalog.defaultName
        let savedSize = UserDefaults.standard.double(forKey: Self.fontSizeKey)
        self.fontSize = savedSize >= 8 && savedSize <= 32 ? savedSize : 12
        let rawEngine = UserDefaults.standard.string(forKey: Self.engineKey)
        self.renderingEngine = rawEngine.flatMap(TerminalSettings.RenderingEngine.init(rawValue:)) ?? .coreGraphics
        if UserDefaults.standard.object(forKey: Self.observeByDefaultKey) == nil {
            self.observeByDefault = true
        } else {
            self.observeByDefault = UserDefaults.standard.bool(forKey: Self.observeByDefaultKey)
        }
    }

    var currentTheme: NativeTerminalTheme {
        if let catalog, let match = catalog.theme(named: themeName) {
            return match
        }
        if let catalog {
            return catalog.defaultTheme
        }
        return NativeTerminalTheme(
            name: "Fallback Dark",
            foreground: NativeRGB(red: 205, green: 214, blue: 244),
            background: NativeRGB(red: 30, green: 30, blue: 46),
            cursor: NativeRGB(red: 245, green: 224, blue: 220),
            cursorText: NativeRGB(red: 30, green: 30, blue: 46),
            selectionForeground: nil,
            selectionBackground: NativeRGB(red: 88, green: 91, blue: 112),
            palette: [:]
        )
    }

    func makeSettings(fontSizeOverride: CGFloat? = nil) -> NativeTerminalSettings {
        NativeTerminalSettings(
            theme: currentTheme,
            fontFamily: "Menlo",
            fontSize: fontSizeOverride ?? CGFloat(fontSize),
            padding: 4,
            paddingFill: .automatic,
            backgroundOpacity: 1.0,
            cursorShape: .block,
            cursorBlink: true
        )
    }
}
