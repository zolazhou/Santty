import SwiftUI

extension EnvironmentValues {
    @Entry var settingsHighlight: String?
}

private struct SettingsTarget: ViewModifier {
    @Environment(\.settingsHighlight) private var highlight
    let title: String

    func body(content: Content) -> some View {
        content
            .background {
                if highlight == title {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color.accentColor.opacity(0.15))
                        .stroke(Color.accentColor, lineWidth: 1.5)
                        .padding(-5)
                }
            }
            .id(title)
    }
}

extension View {
    func settingsTarget(_ title: String) -> some View {
        modifier(SettingsTarget(title: title))
    }

    func settingsReset(_ title: String, action: @escaping () -> Void) -> some View {
        modifier(SettingsReset(title: title, action: action))
    }
}

private struct SettingsReset: ViewModifier {
    let title: String
    let action: () -> Void
    @State private var confirming = false

    func body(content: Content) -> some View {
        content
            .toolbar {
                Button("Restore Defaults…") { confirming = true }
            }
            .alert("Restore \(title) defaults?", isPresented: $confirming) {
                Button("Cancel", role: .cancel) {}
                Button("Restore Defaults", role: .destructive, action: action)
            }
    }
}

struct SettingsLink: View {
    let page: SettingsDetail
    @Binding var detail: SettingsDetail?
    let symbol: String
    var value = ""

    var body: some View {
        Button {
            detail = page
        } label: {
            HStack(spacing: 9) {
                if page == .builtIn {
                    HStack(spacing: 4) {
                        ForEach(NativeAgentProviderDescriptor.builtInDefaults, id: \.id) { provider in
                            if let icon = provider.brandIcon?.image() { Image(nsImage: icon) }
                        }
                    }
                    .accessibilityHidden(true)
                } else {
                    Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
                }
                Text(page.rawValue)
                Spacer()
                Text(value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SettingsSlider: View {
    let title: String
    @Binding var value: CGFloat
    let range: ClosedRange<CGFloat>
    var unit = "px"
    let reset: () -> Void

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 12) {
                Slider(value: $value, in: range, step: 1) { Text(title) }
                    .labelsHidden()
                    .frame(maxWidth: 156)
                Text("\(Int(value)) \(unit)").monospacedDigit().frame(width: 44, alignment: .trailing)
            }
        }
        .contextMenu { Button("Reset to Default", action: reset) }
    }
}
