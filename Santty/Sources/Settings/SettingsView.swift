import SwiftUI

struct SettingsView: View {
    var createHerdrWorkspace: ((HerdrRemote) -> Bool)?
    @State private var destination = SettingsDestination(section: .appearance)
    @State private var search = ""

    var body: some View {
        NavigationSplitView {
            let results = SettingsDestination.results(for: search)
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
            .searchable(text: $search, placement: .sidebar)
            .onChange(of: search) { destination.row = nil }
            .navigationSplitViewColumnWidth(min: 170, ideal: 208, max: 260)
        } detail: {
            ScrollViewReader { proxy in
                pane
                    .formStyle(.grouped)
                    .toggleStyle(.switch)
                    .environment(\.settingsHighlight, destination.row)
                    .task(id: destination) {
                        guard let row = destination.row else { return }
                        await Task.yield()
                        if !Task.isCancelled { proxy.scrollTo(row, anchor: .center) }
                    }
            }
            .navigationTitle(destination.detail?.rawValue ?? destination.section.title)
            .toolbar {
                if destination.detail != nil {
                    ToolbarItem(placement: .navigation) {
                        Button("Back", systemImage: "chevron.left") {
                            destination.detail = nil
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
            search.isEmpty ? SettingsDestination(section: destination.section) : destination
        } set: { value in
            if let value { destination = value }
        }
    }

    @ViewBuilder
    private var pane: some View {
        switch destination.section {
        case .general: GeneralSettingsPane(detail: $destination.detail)
        case .appearance: AppearanceSettingsPane()
        case .terminal: TerminalSettingsPane()
        case .inputSources: InputSourceSettingsSections()
        case .keybindings: KeybindingSettingsPane()
        case .agents: AgentsSettingsPane(detail: $destination.detail)
        case .machines: MachinesSettingsPane(createWorkspace: createHerdrWorkspace)
        case .herdr: HerdrSettingsPane(createWorkspace: createHerdrWorkspace, detail: $destination.detail)
        case .mobile: MobileSettingsPane()
        }
    }
}
