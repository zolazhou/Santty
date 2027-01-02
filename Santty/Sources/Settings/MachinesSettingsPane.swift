import AppKit
import SwiftUI

struct MachinesSettingsPane: View {
    let createWorkspace: ((HerdrRemote) -> Bool)?
    @State private var machines: [PairedMachine] = []
    @State private var adding = false
    @State private var busyID: String?
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    Label("Remote Machines", systemImage: "desktopcomputer")
                    Spacer()
                    Button("Add Machine…", systemImage: "plus") { adding = true }
                        .disabled(busyID != nil)
                        .settingsTarget("Add Machine")
                }
                if machines.isEmpty {
                    Text("Pair a Mac or Linux host to use Terminal and Agent Chat without SSH.")
                        .foregroundStyle(.secondary)
                }
            } footer: {
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            ForEach(machines) { machine in
                Section {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(machine.name).font(.headline).lineLimit(1)
                            Text(String(machine.id.prefix(12))).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if busyID == machine.id { ProgressView().controlSize(.small) }
                        Button("Create Workspace") { open(machine) }
                            .disabled(createWorkspace == nil)
                            .accessibilityLabel("Create Workspace on \(machine.name)")
                    }
                    MachineTransportPicker(machine: machine, selection: Binding(
                        get: { machine.transport }, set: { change(machine, to: $0) }
                    ))
                }
                .disabled(busyID != nil)
            }
            OtherConnectionsSection(createWorkspace: createWorkspace)
        }
        .onAppear { machines = PairedMachine.saved() }
        .sheet(isPresented: $adding, onDismiss: {
            machines = PairedMachine.saved()
            error = nil
        }) {
            AddMachineSheet(existing: Set(machines.map(\.id)))
        }
    }

    private func open(_ machine: PairedMachine) {
        busyID = machine.id
        error = nil
        Task {
            defer { busyID = nil }
            do {
                let remote = try await SanttyAgentServiceRegistry.shared.connectMachine(machine)
                if createWorkspace?(remote) != true {
                    error = "Finish closing panes or close another workspace and retry."
                }
            } catch {
                self.error = (error as? HerdrCoreError)?.message ?? "Couldn’t connect to \(machine.name). Check its transport or pair again."
            }
        }
    }

    private func change(_ machine: PairedMachine, to transport: MachineTransport) {
        guard transport != machine.transport else { return }
        busyID = machine.id
        error = nil
        Task {
            defer { busyID = nil }
            do {
                try await SanttyAgentServiceRegistry.shared.saveMachine(machine.selecting(transport))
                machines = PairedMachine.saved()
            } catch {
                self.error = "Couldn’t update the transport. Check this machine’s profile."
            }
        }
    }
}

private struct OtherConnectionsSection: View {
    let createWorkspace: ((HerdrRemote) -> Bool)?
    @ObservedObject private var client = HerdrCoreClient.shared
    @State private var failed = false

    var body: some View {
        if !client.machines.isEmpty {
            Section {
                DisclosureGroup("Other Connections") {
                    ForEach(client.machines, id: \.id) { machine in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(machine.name).lineLimit(1)
                                Text((machine.via == true ? "Custom" : "SSH") + " · " + machine.status)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Create Workspace") { failed = createWorkspace?(machine.reference) != true }
                                .disabled(createWorkspace == nil || client.details == nil || client.isReconnecting)
                                .accessibilityLabel("Create Workspace on \(machine.name)")
                        }
                    }
                    if failed { Text("Finish closing panes or close another workspace and retry.").foregroundStyle(.red) }
                }
            }
        }
    }
}

private struct MachineTransportPicker: View {
    let machine: PairedMachine
    @Binding var selection: MachineTransport

    var body: some View {
        if machine.transports.count > 1 {
            Picker("Transport", selection: $selection) {
                ForEach([MachineTransport.automatic] + machine.transports, id: \.self) { kind in
                    Text(kind.rawValue).tag(kind)
                }
            }
        } else if let only = machine.transports.first {
            LabeledContent("Transport", value: only.rawValue)
        }
        if selection == .automatic && machine.transports.count > 1 {
            Text("Tries " + machine.transports.map(\.rawValue).joined(separator: " → "))
                .font(.caption).foregroundStyle(.secondary)
        }
        if machine.transports.contains(.lan) && (selection == .lan || selection == .automatic) {
            Text("LAN is unencrypted. Use it only on trusted networks.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AddMachineSheet: View {
    let existing: Set<String>
    @Environment(\.dismiss) private var dismiss
    @State private var pairing: PairedMachine.Pairing?
    @State private var transport = MachineTransport.automatic
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Machine").font(.title2.bold())
            Text("Run this command on the trusted host, then copy the full JSON.")
                .fixedSize(horizontal: false, vertical: true)
            Text("santty server mobile pair --json").font(.body.monospaced()).textSelection(.enabled)
            Button("Paste Pairing JSON", systemImage: "doc.on.clipboard", action: paste)
                .keyboardShortcut("v", modifiers: .command)
            if let machine = pairing?.machine {
                Divider()
                LabeledContent("Machine", value: machine.name)
                LabeledContent("Identity", value: String(machine.id.prefix(12)))
                MachineTransportPicker(machine: machine, selection: $transport)
                if existing.contains(machine.id) {
                    Text("This machine is already paired. Pair again to refresh its credentials and transports.")
                        .foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let pairing {
                    Button(existing.contains(pairing.machine.id) ? "Pair Again" : "Add Machine") { add(pairing) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24).frame(width: 442)
        .disabled(busy).interactiveDismissDisabled(busy)
    }

    private func paste() {
        pairing = nil
        error = nil
        do {
            let parsed = try PairedMachine.Pairing(NSPasteboard.general.string(forType: .string) ?? "")
            transport = parsed.machine.transport
            pairing = parsed
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func add(_ pairing: PairedMachine.Pairing) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let machine = try await pairing.pair(using: transport)
                try await SanttyAgentServiceRegistry.shared.saveMachine(machine)
                dismiss()
            } catch {
                self.error = (error as? HerdrCoreError)?.message ?? "Couldn’t save the machine. Check the permissions on your Santty targets directory."
            }
        }
    }
}
