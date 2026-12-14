import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct AgentSkillSettingsSection: View {
    @AppStorage("customSkillDirectory") private var customDirectory = ""
    @State private var selectingDirectory = false

    private static let locations: [(String, String, BrandIcon)] = [
        ("Codex", ".agents/skills", .codex), ("Claude Code", ".claude/skills", .claudeCode),
    ]

    static var installedNames: String {
        let installer = AgentSkillInstaller()
        return locations.compactMap { name, path, _ in
            installer.status(in: home(path)) == .installed ? name : nil
        }.joined(separator: ", ")
    }

    private var access: String {
        guard CLIControlServer.isEnabled else { return "Off" }
        var labels = ["Read"]
        if CLICommandRouter.controlEnabled { labels.append("Manage") }
        if CLICommandRouter.inputEnabled { labels.append("Input") }
        return labels.joined(separator: ", ")
    }

    var body: some View {
        Section("Install for") {
            ForEach(Self.locations, id: \.0) { name, path, icon in
                AgentSkillInstallationRow(name: name, directory: Self.home(path), icon: icon)
            }
            if !customDirectory.isEmpty {
                AgentSkillInstallationRow(
                    name: "Custom", directory: URL(fileURLWithPath: customDirectory)
                )
                .id(customDirectory)
            }
            LabeledContent("Custom directory") {
                Button("Choose…") { selectingDirectory = true }
            }
            .fileImporter(isPresented: $selectingDirectory, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { customDirectory = url.path }
            }
        }
        Section {
            LabeledContent("CLI permissions", value: access)
        } header: {
            Text("Access")
        } footer: {
            Text("Installing the skill doesn’t grant terminal access.")
        }
    }

    private static func home(_ path: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(path)
    }
}

@MainActor
private struct AgentSkillInstallationRow: View {
    let name: String
    let directory: URL
    var icon: BrandIcon?
    @State private var confirmingRemoval = false
    @State private var status: AgentSkillInstaller.Status = .missing
    @State private var message: String?
    private let installer = AgentSkillInstaller()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let image = icon?.image(size: 22) { Image(nsImage: image) }
                Text(name).fontWeight(.medium)
                Spacer()
                switch status {
                case .missing:
                    Button("Install") { perform { try installer.install(in: directory) } }
                case .installed:
                    Text("Installed").foregroundStyle(.secondary)
                    Button("Remove…") { confirmingRemoval = true }
                case .otherApp(_, let broken):
                    Button(broken ? "Repair with This Version" : "Use This Version") {
                        perform { try installer.install(in: directory, replacingOtherApp: true) }
                    }
                    Button("Remove Link…") { confirmingRemoval = true }
                case .conflict:
                    Text("Name Conflict").foregroundStyle(.secondary)
                }
            }
            Text(directory.appendingPathComponent("santty").path)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if case .otherApp(let path, let broken) = status {
                Text("\(broken ? "Broken link" : "Linked to another app"): \(path)")
                    .font(.caption).textSelection(.enabled)
            }
            if status == .conflict {
                Text("An unrelated item already exists here. Move it to install the skill.")
                    .font(.caption)
            }
            if let message { Text(message).font(.caption).textSelection(.enabled) }
        }
        .alert("Remove the \(name) skill link?", isPresented: $confirmingRemoval) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { perform { try installer.remove(from: directory) } }
        }
        .onAppear { refresh() }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in refresh() }
    }

    private func refresh() { status = installer.status(in: directory) }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            message = nil
        } catch { message = error.localizedDescription }
        refresh()
    }
}
