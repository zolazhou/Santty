import AppKit
import SwiftUI

@MainActor
struct HerdrSettingsPane: View {
    @ObservedObject var client: HerdrCoreClient = .shared
    var createWorkspace: ((HerdrRemote) -> Bool)?
    @Binding var detail: SettingsDetail?
    @State private var useCustomPath = false
    @State private var executablePath = HerdrSettings.shared.executablePath ?? ""
    @State private var historyLines = HerdrSettings.shared.historyLines
    @State private var isBusy = false
    @State private var message: String?
    @State private var copiedDiagnostics = false
    @State private var relayName = ""
    @State private var pairingJSON = ""
    @State private var relayMessage: String?
    @State private var openingRelay = false

    private var normalizedPath: String? {
        guard useCustomPath else { return nil }
        let path = executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    var body: some View {
        Form {
            if detail == .connection {
                connection
            } else {
                overview
            }
        }
        .task {
            executablePath = client.configuredExecutablePath ?? ""
            useCustomPath = client.configuredExecutablePath != nil
            historyLines = client.settings.historyLines
            perform { _ = try await client.configuredMachines() }
        }
    }

    private var busy: Bool { isBusy || client.isReconnecting }

    private var status: some View {
        HStack(spacing: 6) {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Circle().fill(client.details == nil ? Color.secondary : .green).frame(width: 8, height: 8)
            }
            Text(client.details == nil ? "Disconnected" : "Connected")
        }
    }

    @ViewBuilder
    private var errorMessage: some View {
        if let error = message ?? client.lastError?.localizedDescription {
            Text(error).foregroundStyle(.red).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var connection: some View {
        Section("hc Executable") {
            Picker("Locate hc", selection: $useCustomPath) {
                Text("Automatic").tag(false)
                Text("Custom path").tag(true)
            }
            if useCustomPath {
                HStack {
                    TextField("Path", text: $executablePath, prompt: Text("/opt/homebrew/bin/hc"))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("herdr.executablePath")
                    Button("Choose…", action: chooseExecutable)
                }
            }
            LabeledContent("Connection") {
                Button("Apply and Reconnect") {
                    let path = normalizedPath
                    perform { try await client.applyExecutablePath(path) }
                }
                .disabled((useCustomPath && normalizedPath == nil) || normalizedPath == client.configuredExecutablePath)
            }
            errorMessage
        }
        .disabled(busy)
        Section("Current Connection") {
            LabeledContent("Status") { status }
            if let details = client.details {
                connectionValue("Executable", details.executablePath)
                connectionValue("Core", details.coreName)
                connectionValue("Core ID", details.coreID)
                connectionValue("Session", details.session)
            }
        }
    }

    @ViewBuilder
    private var overview: some View {
        Section {
            HStack(spacing: 12) {
                if let icon = BrandIcon.herdr.image(size: 38) { Image(nsImage: icon) }
                VStack(alignment: .leading, spacing: 3) {
                    Text("herdr-core").font(.headline)
                    if let version = client.details?.version {
                        Text("Version \(version)").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                status
            }
            SettingsLink(page: .connection, detail: $detail, symbol: "terminal",
                         value: client.configuredExecutablePath ?? "Automatic")
            HStack {
                Spacer()
                Button("Check Connection") { perform { _ = try await client.configuredMachines() } }
                Button("Reconnect") { perform { try await client.reconnect() } }
            }
            .disabled(busy)
            errorMessage
        }
        Section {
            LabeledContent("Lines to restore on attach") {
                Stepper("\(historyLines)", value: $historyLines, in: HerdrSettings.historyRange, step: 500)
                    .accessibilityLabel("History lines to restore")
                    .onChange(of: historyLines) { client.settings.historyLines = historyLines }
            }
            .settingsTarget("Lines to restore on attach")
        } header: {
            HStack {
                Text("Terminal History")
                Spacer()
                Button("Reset") { historyLines = HerdrSettings.defaultHistoryLines }
            }
        }
        Section {
            TextField("Relay target", text: $relayName, prompt: Text("linux"))
            SecureField("Pairing JSON", text: $pairingJSON, prompt: Text("Leave empty for an existing target"))
            HStack {
                if openingRelay { ProgressView().controlSize(.small) }
                Spacer()
                Button(pairingJSON.isEmpty ? "Create Relay Workspace" : "Pair and Create Workspace", action: openRelay)
                    .disabled(createWorkspace == nil || !HerdrRelayTarget.validName(relayName))
            }
            if let relayMessage { Text(relayMessage).foregroundStyle(.red).textSelection(.enabled) }
        } header: {
            Text("Relay Workspace")
        } footer: {
            Text("Use a paired target or paste the output of santty server mobile pair --json from a trusted host. Terminal and Agent Chat connect over Relay without SSH.")
        }
        .disabled(openingRelay)
        .settingsTarget("Relay Workspace")
        Section {
            if client.machines.isEmpty {
                Text(client.details == nil ? "Check the connection to load machines." : "No machines configured. Add one with hc machine add.")
                    .foregroundStyle(.secondary)
            }
            ForEach(client.machines, id: \.id) { machine in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(machine.name, systemImage: "network")
                        Spacer()
                        Button("Create Workspace") {
                            if createWorkspace?(machine.reference) != true {
                                message = "A workspace could not be created. Close a workspace or finish the current close operation, then retry."
                            }
                        }
                        .disabled(createWorkspace == nil || isBusy || client.details == nil || client.isReconnecting)
                        .accessibilityLabel("Create Workspace on \(machine.name)")
                    }
                    Text(machine.destination + " · hc " + (machine.version ?? "Unknown"))
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Text(machine.status)
                        .font(.caption).foregroundStyle(machine.state == "connected" ? Color.secondary : Color.orange)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }
        } header: {
            HStack {
                Text("Remote Machines")
                Spacer()
                Button("Refresh") { perform { _ = try await client.configuredMachines() } }
                    .disabled(busy)
            }
            .settingsTarget("Remote Machines")
        } footer: {
            Text("Manage machines with hc machine.")
        }
        Section {
            LabeledContent("Diagnostics") {
                Button(copiedDiagnostics ? "Diagnostics Copied" : "Copy Diagnostics") {
                    NSPasteboard.general.clearContents()
                    copiedDiagnostics = NSPasteboard.general.setString(client.diagnosticText, forType: .string)
                }
                .help("Copies connection identity, versions, machine states and the latest error category.")
            }
            .settingsTarget("Diagnostics")
        }
    }

    private func connectionValue(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        }
    }

    private func openRelay() {
        let name = relayName
        let payload = Data(pairingJSON.utf8)
        pairingJSON = ""
        relayMessage = nil
        openingRelay = true
        Task {
            defer { openingRelay = false }
            if !payload.isEmpty {
                do {
                    guard payload.count <= 65536 else { throw CocoaError(.fileReadTooLarge) }
                    try await WorkspacePorts.pair(target: name, data: payload)
                } catch {
                    relayMessage = "Pairing failed. Use a new target name and fresh pairing JSON."
                    return
                }
            }
            do {
                let remote = try await SanttyAgentServiceRegistry.shared.connectRelay(name: name)
                if createWorkspace?(remote) != true {
                    relayMessage = "Workspace unavailable. Finish closing panes or close another workspace and retry."
                }
            } catch {
                relayMessage = (error as? HerdrCoreError)?.message ?? "Could not reach the paired host. Check Relay and retry with the saved target."
            }
        }
    }

    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose hc"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        executablePath = url.path
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !isBusy, !client.isReconnecting else { return }
        isBusy = true
        message = nil
        copiedDiagnostics = false
        Task { @MainActor in
            defer { isBusy = false }
            do { try await operation() }
            catch { message = error.localizedDescription }
        }
    }
}
