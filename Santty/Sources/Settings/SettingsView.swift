import SwiftUI

@MainActor @Observable
final class SettingsNavigation {
    var destination = SettingsDestination(section: .appearance)
    var search = ""
}

struct SettingsView: View {
    @Bindable var navigation: SettingsNavigation
    var createWorkspace: ((HerdrRemote) -> Bool)?

    var body: some View {
        NavigationSplitView {
            let results = SettingsDestination.results(for: navigation.search)
            List(results, selection: selection) { result in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.title)
                        if result.title != result.section.title {
                            Text(result.section.title).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: result.section.systemImageName)
                }
                .tag(result)
            }
            .listStyle(.sidebar)
            .overlay {
                if results.isEmpty { Text("No results").foregroundStyle(.secondary) }
            }
            .searchable(text: $navigation.search, placement: .sidebar)
            .onChange(of: navigation.search) { navigation.destination.row = nil }
            .navigationSplitViewColumnWidth(min: 170, ideal: 208, max: 260)
        } detail: {
            ScrollViewReader { proxy in
                pane
                    .formStyle(.grouped)
                    .toggleStyle(.switch)
                    .environment(\.settingsHighlight, navigation.destination.row)
                    .task(id: navigation.destination) {
                        guard let row = navigation.destination.row else { return }
                        await Task.yield()
                        if !Task.isCancelled { proxy.scrollTo(row, anchor: .center) }
                    }
            }
            .navigationTitle(navigation.destination.detail?.rawValue ?? navigation.destination.section.title)
            .toolbar {
                if navigation.destination.detail != nil {
                    ToolbarItem(placement: .navigation) {
                        Button("Back", systemImage: "chevron.left") {
                            navigation.destination.detail = nil
                        }
                        .keyboardShortcut("[", modifiers: .command)
                    }
                }
            }
        }
        .navigationSplitViewStyle(.prominentDetail)
        .frame(minWidth: 720, idealWidth: 816, minHeight: 460, idealHeight: 614)
    }

    private var selection: Binding<SettingsDestination?> {
        Binding {
            navigation.search.isEmpty ? SettingsDestination(section: navigation.destination.section) : navigation.destination
        } set: { value in
            if let value { navigation.destination = value }
        }
    }

    @ViewBuilder
    private var pane: some View {
        switch navigation.destination.section {
        case .general: GeneralSettingsPane(detail: $navigation.destination.detail)
        case .appearance: AppearanceSettingsPane()
        case .terminal: TerminalSettingsPane()
        case .inputSources: InputSourceSettingsSections()
        case .keybindings: KeybindingSettingsPane()
        case .agents: AgentsSettingsPane(detail: $navigation.destination.detail)
        case .machines: MachinesSettingsPane(createWorkspace: createWorkspace)
        case .mobile: MobileSettingsPane()
        }
    }
}
