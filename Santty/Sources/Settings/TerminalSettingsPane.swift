import SwiftUI

struct TerminalSettingsPane: View {
    @State private var fontPanel = FontPanelTarget()
    @State private var themeName = TerminalSettings.themeName
    @State private var family = TerminalSettings.fontFamily
    @State private var size = TerminalSettings.fontSize
    @State private var padding = TerminalSettings.padding
    @State private var fill = TerminalSettings.paddingFill
    @State private var engine = TerminalSettings.renderingEngine
    @State private var historyLines = HerdrSettings.shared.historyLines
    private static let names = TerminalDefaults.availableThemeNames

    var body: some View {
        Form {
            let theme = try? TerminalDefaults.settings().theme
            if let theme {
                preview(theme)
            }
            Section("Text & Color") {
                LabeledContent("Theme") {
                    HStack(spacing: 4) {
                        if let theme {
                            ForEach(1...6, id: \.self) { index in
                                if let color = theme.palette[UInt8(index)] {
                                    Circle().fill(Color(nsColor: color.nsColor)).frame(width: 10, height: 10)
                                }
                            }
                        }
                        Picker("Theme", selection: $themeName) {
                            ForEach(Self.names, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 230, alignment: .trailing)
                        .onChange(of: themeName) { if themeName != TerminalSettings.themeName { TerminalSettings.themeName = themeName } }
                    }
                }
                .contextMenu { Button("Reset to Default") { TerminalSettings.resetThemeName() } }
                .settingsTarget("Theme")
                LabeledContent("Font") {
                    Text(family).lineLimit(1).truncationMode(.middle)
                    Button("Choose…") {
                        fontPanel.showFontPanel(family: family, size: size) { font in
                            TerminalSettings.fontFamily = font.familyName ?? font.fontName
                            TerminalSettings.fontSize = font.pointSize.rounded()
                        }
                    }
                }
                .contextMenu { Button("Reset to Default") { TerminalSettings.resetFontFamily() } }
                .settingsTarget("Font")
                LabeledContent("Size") {
                    Stepper("\(Int(size)) pt", value: $size, in: TerminalSettings.fontSizeRange)
                        .monospacedDigit()
                        .accessibilityLabel("Font size")
                        .onChange(of: size) { if size != TerminalSettings.fontSize { TerminalSettings.fontSize = size } }
                }
                .contextMenu { Button("Reset to Default") { TerminalSettings.resetFontSize() } }
                .settingsTarget("Font size")
            }
            Section("Display") {
                SettingsSlider(title: "Padding", value: $padding, range: TerminalSettings.paddingRange,
                               unit: "pt", reset: TerminalSettings.resetPadding)
                    .onChange(of: padding) { if padding != TerminalSettings.padding { TerminalSettings.padding = padding } }
                    .settingsTarget("Padding")
                Picker("Padding fill", selection: $fill) {
                    ForEach(TerminalPaddingFill.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: fill) { if fill != TerminalSettings.paddingFill { TerminalSettings.paddingFill = fill } }
                .contextMenu { Button("Reset to Default") { TerminalSettings.resetPaddingFill() } }
                .settingsTarget("Padding fill")
                Picker("Rendering engine", selection: $engine) {
                    ForEach(TerminalSettings.RenderingEngine.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: engine) { if engine != TerminalSettings.renderingEngine { TerminalSettings.renderingEngine = engine } }
                .contextMenu { Button("Reset to Default") { TerminalSettings.resetRenderingEngine() } }
                .settingsTarget("Rendering engine")
            }
            Section {
                LabeledContent("History lines to restore") {
                    Stepper("\(historyLines)", value: $historyLines, in: HerdrSettings.historyRange, step: 500)
                        .monospacedDigit()
                        .accessibilityLabel("History lines to restore")
                        .onChange(of: historyLines) { HerdrSettings.shared.historyLines = historyLines }
                }
                .contextMenu { Button("Reset to Default") { historyLines = HerdrSettings.defaultHistoryLines } }
                .settingsTarget("History lines to restore")
            } footer: {
                Text("Applies when reconnecting to persistent or remote terminals. Set to 0 to restore only the current screen.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TerminalSettings.didChangeNotification)) { _ in
            themeName = TerminalSettings.themeName
            family = TerminalSettings.fontFamily
            size = TerminalSettings.fontSize
            padding = TerminalSettings.padding
            fill = TerminalSettings.paddingFill
            engine = TerminalSettings.renderingEngine
        }
        .settingsReset("terminal") {
            TerminalSettings.resetThemeName()
            TerminalSettings.resetFontFamily()
            TerminalSettings.resetFontSize()
            TerminalSettings.resetPadding()
            TerminalSettings.resetPaddingFill()
            TerminalSettings.resetRenderingEngine()
            historyLines = HerdrSettings.defaultHistoryLines
        }
    }

    private func preview(_ theme: NativeTerminalTheme) -> some View {
        func color(_ index: UInt8) -> Color {
            Color(nsColor: (theme.palette[index] ?? theme.foreground).nsColor)
        }
        let prompt = Text("➜ ").foregroundColor(color(2)) + Text("santty ").foregroundColor(color(6))
            + Text("git:(main) ").foregroundColor(color(5))
        return VStack(alignment: .leading, spacing: 5) {
            prompt + Text("git status")
            Text("On branch main")
            Text("Your branch is up to date with 'origin/main'.")
            HStack(spacing: 0) {
                prompt
                Rectangle().fill(Color(nsColor: (theme.cursor ?? theme.foreground).nsColor))
                    .frame(width: size * 0.6, height: size)
            }
            .padding(.top, 10)
        }
        .font(.custom(family, fixedSize: size))
        .foregroundStyle(Color(nsColor: theme.foreground.nsColor))
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: theme.background.nsColor).padding(-10))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Terminal preview, \(theme.name), \(family), \(Int(size)) pt")
    }
}
