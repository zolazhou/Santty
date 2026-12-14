import SwiftUI

struct AppearanceSettingsPane: View {
    private typealias Appearance = AppAppearanceSettings
    @State private var style = Appearance.uiStyle
    @State private var accent = Color(nsColor: Appearance.accentColor)
    @State private var tabKind: ActiveTabBackgroundKind = .solid
    @State private var solid = Color(nsColor: Appearance.accentColor)
    @State private var start = Color(nsColor: Appearance.accentColor)
    @State private var end = Color(nsColor: Appearance.accentColor.withSystemEffect(.pressed))
    @State private var border = Appearance.activePaneBorderWidth
    @State private var radius = Appearance.paneCornerRadius
    @State private var padding = Appearance.workspaceEdgePadding
    @State private var divider = Appearance.workspaceDividerThickness
    @State private var hidden = Appearance.isWindowHidden
    @State private var windowRadius = Appearance.windowCornerRadius
    @State private var showingInfo = false

    var body: some View {
        Form {
            Section {
                if #available(macOS 26, *) {
                    HStack {
                        Text("Interface style")
                        Spacer()
                        HStack(spacing: 16) {
                            styleButton(.traditional, "Traditional")
                            styleButton(.liquidGlass, "Liquid Glass")
                        }
                        .padding(.vertical, 6)
                    }
                    .settingsTarget("Interface style")
                }
                LabeledContent("Accent color") {
                    accentPalette
                }
                .contextMenu { Button("Reset to Default") { Appearance.resetAccentColor() } }
                .settingsTarget("Accent color")
                LabeledContent("Active tab") {
                    HStack {
                        if tabKind == .solid {
                            ColorPicker("Tab color", selection: tabColor($solid)).labelsHidden()
                        } else {
                            ColorPicker("Start", selection: tabColor($start)).labelsHidden()
                            Image(systemName: "chevron.right").font(.caption2)
                            ColorPicker("End", selection: tabColor($end)).labelsHidden()
                        }
                        Picker("Active tab", selection: Binding(get: { tabKind }, set: {
                            tabKind = $0
                            saveTab()
                        })) {
                            ForEach(ActiveTabBackgroundKind.allCases) { kind in Text(kind.label).tag(kind) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                .contextMenu { Button("Reset to Default") { Appearance.resetActiveTabBackground() } }
                .settingsTarget("Active tab")
            }
            Section("Panes") {
                SettingsSlider(title: "Active border width", value: $border, range: Appearance.activePaneBorderWidthRange,
                               reset: Appearance.resetActivePaneBorderWidth)
                    .onChange(of: border) { if border != Appearance.activePaneBorderWidth { Appearance.activePaneBorderWidth = border } }
                    .settingsTarget("Active border width")
                SettingsSlider(title: "Corner radius", value: $radius, range: Appearance.paneCornerRadiusRange,
                               reset: Appearance.resetPaneCornerRadius)
                    .onChange(of: radius) { if radius != Appearance.paneCornerRadius { Appearance.paneCornerRadius = radius } }
                    .settingsTarget("Pane corner radius")
                SettingsSlider(title: "Edge padding", value: $padding, range: Appearance.workspaceEdgePaddingRange,
                               reset: Appearance.resetWorkspaceEdgePadding)
                    .onChange(of: padding) { if padding != Appearance.workspaceEdgePadding { Appearance.workspaceEdgePadding = padding } }
                    .settingsTarget("Edge padding")
                SettingsSlider(title: "Divider thickness", value: $divider, range: Appearance.workspaceDividerThicknessRange,
                               reset: Appearance.resetWorkspaceDividerThickness)
                    .onChange(of: divider) { if divider != Appearance.workspaceDividerThickness { Appearance.workspaceDividerThickness = divider } }
                    .settingsTarget("Divider thickness")
            }
            Section("Window") {
                Toggle(isOn: $hidden) {
                    HStack {
                        Text("Hide window frame")
                        Button("Window frame information", systemImage: "info.circle") { showingInfo.toggle() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .popover(isPresented: $showingInfo) {
                                Text("Makes the terminal window transparent and hides the title bar controls.")
                                    .frame(width: 230).padding(16)
                            }
                    }
                }
                .onChange(of: hidden) { if hidden != Appearance.isWindowHidden { Appearance.isWindowHidden = hidden } }
                .settingsTarget("Hide window frame")
                SettingsSlider(title: "Corner radius", value: $windowRadius, range: Appearance.windowCornerRadiusRange,
                               reset: Appearance.resetWindowCornerRadius)
                    .onChange(of: windowRadius) { if windowRadius != Appearance.windowCornerRadius { Appearance.windowCornerRadius = windowRadius } }
                    .disabled(!hidden)
                    .settingsTarget("Window corner radius")
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: Appearance.didChangeNotification)) { _ in refresh() }
        .settingsReset("appearance") {
            if #available(macOS 26, *) { Appearance.uiStyle = .traditional }
            Appearance.resetAccentColor()
            Appearance.resetActiveTabBackground()
            Appearance.resetActivePaneBorderWidth()
            Appearance.resetPaneCornerRadius()
            Appearance.resetWorkspaceEdgePadding()
            Appearance.resetWorkspaceDividerThickness()
            Appearance.resetWindowHidden()
            Appearance.resetWindowCornerRadius()
        }
    }

    private func refresh() {
        style = Appearance.uiStyle
        accent = Color(nsColor: Appearance.accentColor)
        border = Appearance.activePaneBorderWidth
        radius = Appearance.paneCornerRadius
        padding = Appearance.workspaceEdgePadding
        divider = Appearance.workspaceDividerThickness
        hidden = Appearance.isWindowHidden
        windowRadius = Appearance.windowCornerRadius
        switch Appearance.activeTabBackground {
        case .solid(let color):
            tabKind = .solid
            solid = Color(nsColor: color)
        case .gradient(let first, let last):
            tabKind = .gradient
            start = Color(nsColor: first)
            end = Color(nsColor: last)
        }
    }

    private func tabColor(_ color: Binding<Color>) -> Binding<Color> {
        Binding(get: { color.wrappedValue }, set: {
            color.wrappedValue = $0
            saveTab()
        })
    }

    private func saveTab() {
        Appearance.activeTabBackground = tabKind == .solid
            ? .solid(NSColor(solid)) : .gradient(NSColor(start), NSColor(end))
    }

    private var accentPalette: some View {
        let choices: [(String, NSColor)] = [
            ("Blue", .systemBlue), ("Purple", .systemPurple), ("Pink", .systemPink), ("Red", .systemRed),
            ("Orange", .systemOrange), ("Yellow", .systemYellow), ("Green", .systemGreen), ("Gray", .systemGray),
        ]
        return HStack(spacing: 10) {
            ForEach(choices, id: \.0) { name, color in
                let selected = NSColor(accent).isClose(to: color)
                Button { Appearance.accentColor = color } label: {
                    Circle().fill(Color(nsColor: color)).frame(width: 18, height: 18)
                        .overlay { if selected { Circle().stroke(.primary, lineWidth: 2).padding(-3) } }
                }
                .buttonStyle(.plain)
                .help(name)
                .accessibilityLabel(name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            ColorPicker("Custom accent color", selection: Binding(get: { accent }, set: {
                Appearance.accentColor = NSColor($0)
            })).labelsHidden()
        }
    }

    private func styleButton(_ choice: Appearance.UIStyle, _ name: String) -> some View {
        let glass = choice == .liquidGlass
        return Button { Appearance.uiStyle = choice } label: {
            VStack(spacing: 8) {
                VStack(spacing: 4) {
                    HStack(spacing: 3) {
                        ForEach([Color.red, .yellow, .green], id: \.self) { color in
                            Circle().fill(color).frame(width: 4, height: 4)
                        }
                        Capsule().fill(accent)
                        Capsule().fill(.white.opacity(0.25))
                    }
                    .frame(height: 6)
                    HStack(spacing: 4) {
                        ForEach(0..<2) { index in
                            VStack(alignment: .leading, spacing: 3) {
                                Image(systemName: "chevron.right").font(.system(size: 6, weight: .bold))
                                if index == 0 {
                                    Capsule().fill(.cyan).frame(width: 25, height: 2)
                                    Capsule().fill(.white).frame(width: 16, height: 2)
                                }
                            }
                            .padding(5)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .background(.black.opacity(glass ? 0.34 : 0.75), in: .rect(cornerRadius: glass ? 8 : 3))
                            .overlay { if index == 0 { RoundedRectangle(cornerRadius: glass ? 8 : 3).stroke(accent, lineWidth: 1.5) } }
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding(5)
                .background(.black.opacity(glass ? 0.15 : 0.72), in: .rect(cornerRadius: glass ? 12 : 6))
                .padding(7)
                .frame(width: 104, height: 66)
                .background(LinearGradient(colors: [.purple, .indigo, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: .rect(cornerRadius: 8))
                .overlay { if choice == style { RoundedRectangle(cornerRadius: 11).stroke(Color.accentColor, lineWidth: 3).padding(-3) } }
                Text(name).font(.caption)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(choice == style ? .isSelected : [])
    }
}

private extension NSColor {
    func isClose(to other: NSColor) -> Bool {
        guard let a = usingColorSpace(.sRGB), let b = other.usingColorSpace(.sRGB) else { return false }
        return zip(a.cgColor.components ?? [], b.cgColor.components ?? []).allSatisfy { abs($0 - $1) < 0.005 }
    }
}
