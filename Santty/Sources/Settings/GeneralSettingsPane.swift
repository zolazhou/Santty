import SwiftUI

struct GeneralSettingsPane: View {
    @Binding var detail: SettingsDetail?
    @State private var cliEnabled = CLIControlServer.isEnabled
    @State private var cliControlEnabled = CLICommandRouter.controlEnabled
    @State private var cliInputEnabled = CLICommandRouter.inputEnabled
    @State private var installationMessage: String?
    @State private var installed = CLIInstaller.isInstalled()
    @State private var confirming = false
    @State private var automaticallyChecksForUpdates = AppUpdater.shared.automaticallyChecksForUpdates

    var body: some View {
        Form {
            if detail == .shell {
                Section("Command Line Tool") { installer }
                Section {
                    copyCommand("export PATH=\"$HOME/.local/bin:$PATH\"")
                } header: {
                    Text("Shell Configuration")
                } footer: {
                    Text("If your shell can’t find santty, add this to your shell profile (e.g. ~/.zshrc).")
                }
                Section("Verify Installation") { copyCommand("santty --help") }
            } else {
                Section {
                    HStack(spacing: 12) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Santty").font(.headline)
                            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
                            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
                            Text("Version \(version) (\(build))").foregroundStyle(.secondary)
                        }
                        Spacer()
                        if AppUpdater.shared.isAvailable {
                            Button("Check for Updates") { AppUpdater.shared.checkForUpdates() }
                                .help(AppUpdater.shared.lastUpdateCheckDate.map { "Last checked \($0.formatted())" } ?? "Check for Updates")
                        }
                    }
                    if AppUpdater.shared.isAvailable {
                        Toggle("Automatically check for updates", isOn: $automaticallyChecksForUpdates)
                            .onChange(of: automaticallyChecksForUpdates) {
                                AppUpdater.shared.automaticallyChecksForUpdates = automaticallyChecksForUpdates
                            }
                            .settingsTarget("Automatically check for updates")
                    }
                }
                Section("Command Line") {
                    installer
                    SettingsLink(page: .shell, detail: $detail, symbol: "terminal")
                }
                Section("CLI Permissions") {
                    permission("Read terminal panes", "Local tools can read terminal contents.", $cliEnabled)
                        .onChange(of: cliEnabled) {
                            if CLIControlServer.isEnabled != cliEnabled { CLIControlServer.isEnabled = cliEnabled }
                        }
                    permission("Manage panes and layout", "Includes creating and closing sessions.", $cliControlEnabled)
                        .disabled(!cliEnabled)
                        .onChange(of: cliControlEnabled) { CLICommandRouter.controlEnabled = cliControlEnabled }
                    permission("Send terminal input", "Can run commands in local and remote terminals.", $cliInputEnabled)
                        .disabled(!cliEnabled)
                        .onChange(of: cliInputEnabled) { CLICommandRouter.inputEnabled = cliInputEnabled }
                }
                if cliEnabled {
                    ForEach(CLIControlServer.shared.workspace?.cliWorkspaces ?? []) { grant in
                        RemoteCLISettings(grant: grant, control: cliControlEnabled, input: cliInputEnabled)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            installed = CLIInstaller.isInstalled()
        }
        .alert(installed ? "Reinstall santty?" : "Install santty?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button(installed ? "Reinstall" : "Install") {
                do {
                    try Self.installAndEnableCLI()
                    installed = true
                    cliEnabled = true
                    installationMessage = nil
                } catch { installationMessage = error.localizedDescription }
            }
        } message: {
            Text("Links ~/.local/bin/santty to this app and enables CLI access with your selected permissions.")
        }
    }

    static func installAndEnableCLI(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        enableAccess: () -> Void = { CLIControlServer.isEnabled = true }
    ) throws {
        try CLIInstaller.install(homeURL: homeURL)
        enableAccess()
    }

    @ViewBuilder
    private var installer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("santty").font(.body.monospaced())
                Text("~/.local/bin/santty").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if installed { Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            Button(installed ? "Reinstall…" : "Install…") { confirming = true }
        }
        .settingsTarget("Command Line")
        if let installationMessage { Text(installationMessage).foregroundStyle(.red).textSelection(.enabled) }
    }

    private func permission(_ title: String, _ note: String, _ grant: Binding<Bool>) -> some View {
        Toggle(isOn: grant) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .settingsTarget(title)
    }

    private func copyCommand(_ command: String) -> some View {
        LabeledContent {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
        } label: {
            Text(command).font(.body.monospaced()).textSelection(.enabled)
        }
    }
}

private struct RemoteCLISettings: View {
    let grant: CLIWorkspaceGrant
    let control: Bool
    let input: Bool
    @AppStorage private var read: Bool
    @AppStorage private var manage: Bool
    @AppStorage private var send: Bool
    @AppStorage private var relay: Bool

    init(grant: CLIWorkspaceGrant, control: Bool, input: Bool) {
        self.grant = grant
        self.control = control
        self.input = input
        _read = AppStorage(wrappedValue: false, grant.key + ".read")
        _manage = AppStorage(wrappedValue: false, grant.key + ".control")
        _send = AppStorage(wrappedValue: false, grant.key + ".input")
        _relay = AppStorage(wrappedValue: false, grant.key + ".relay")
    }

    var body: some View {
        Section {
            Toggle("Allow daemon to read this workspace", isOn: $read)
            if read {
                Toggle("Manage panes and layout", isOn: $manage).disabled(!control)
                Toggle("Send input and run commands", isOn: $send).disabled(!input)
                Toggle("Include paired Relay devices", isOn: $relay)
            }
        } header: {
            Text("Remote CLI · \(grant.name) · \(grant.remote?.name ?? "This Mac")")
        } footer: {
            Text("Applies to all processes under your account on this host. Enabling Relay shares these permissions with all paired devices.")
        }
        .onChange(of: [read, relay]) { CLIControlServer.shared.refreshAppControl() }
    }
}
