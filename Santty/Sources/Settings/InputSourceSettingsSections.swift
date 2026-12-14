import Carbon.HIToolbox
import SwiftUI

@MainActor
struct InputSourceSettingsSections: View {
    @State private var settings = InputSourceSettings.configuration
    @State private var sources = SystemInputSources.available
    @ObservedObject private var coordinator = PaneInputSourceCoordinator.shared

    var body: some View {
        Form {
            Section {
                sourcePicker("English input source", selection: $settings.englishInputSourceID)
                    .settingsTarget("English input source")
                if !sourceIsAvailable(settings.englishInputSourceID) {
                    Text("Choose an enabled English input source. Unavailable sources cannot be selected.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            Section("Command Palette") {
                Toggle("Switch to English when opened", isOn: $settings.commandPaletteEnglish)
                    .settingsTarget("Command Palette")
            }
            Section("Terminal Panes") {
                Toggle("Switch by foreground program", isOn: $settings.paneRulesEnabled)
                    .settingsTarget("Switch by foreground program")
            }
            Section {
                HStack {
                    Text("Program")
                    Spacer()
                    Text("Input Source").padding(.trailing, 24)
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .settingsTarget("Program Rules")
                ForEach($settings.rules) { $rule in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            TextField("Program", text: $rule.program, prompt: Text("e.g. nvim"))
                                .labelsHidden()
                                .textFieldStyle(.plain)
                                .multilineTextAlignment(.leading)
                                .font(.body.monospaced())
                                .accessibilityLabel("Program name")
                            sourcePicker("Input Source", selection: $rule.inputSourceID, includeEnglish: true)
                                .labelsHidden()
                                .accessibilityLabel("Input source for \(rule.program)")
                            Button {
                                let id = rule.id
                                settings.rules.removeAll { $0.id == id }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove Rule")
                            .accessibilityLabel("Remove rule for \(rule.program)")
                        }
                        if let message = ruleWarning(rule) {
                            Text(message).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                Button("Add Rule", systemImage: "plus") {
                    settings.rules.append(.init(program: "", inputSourceID: InputSourceSettings.english))
                }
                if let error = coordinator.lastError {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            } header: {
                Text("Program Rules")
            } footer: {
                Text("Unlisted programs keep the current input source.")
            }
        }
        .onChange(of: settings) { _, value in InputSourceSettings.configuration = value }
        .onAppear { sources = SystemInputSources.available }
        .onReceive(DistributedNotificationCenter.default.publisher(
            for: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String))) { _ in
                sources = SystemInputSources.available
            }
    }

    @ViewBuilder
    private func sourcePicker(_ title: String, selection: Binding<String>, includeEnglish: Bool = false) -> some View {
        Picker(title, selection: selection) {
            Text("Choose Input Source…").tag("")
            if includeEnglish { Text("English Input Source").tag(InputSourceSettings.english) }
            ForEach(sources) { source in Text(source.name).tag(source.id) }
            if !selection.wrappedValue.isEmpty,
               !(includeEnglish && selection.wrappedValue == InputSourceSettings.english),
               !sources.contains(where: { $0.id == selection.wrappedValue }) {
                Text("Unavailable Input Source").tag(selection.wrappedValue)
            }
        }
        .accessibilityLabel(title)
    }

    private func ruleWarning(_ rule: InputSourceSettings.Rule) -> String? {
        let program = InputSourceForeground.Process.normalized(rule.program)
        if program.isEmpty || program.contains(where: \.isWhitespace) {
            return "Enter an executable name without arguments."
        }
        if settings.rules.first(where: { InputSourceForeground.Process.normalized($0.program) == program })?.id != rule.id {
            return "The first rule for this program takes precedence."
        }
        if settings.sourceID(for: rule).isEmpty { return "Choose an input source for this rule." }
        if !sourceIsAvailable(settings.sourceID(for: rule)) {
            return "Enable this input source in System Settings, or choose another."
        }
        return nil
    }

    private func sourceIsAvailable(_ id: String) -> Bool {
        sources.contains { $0.id == id }
    }
}
