import AppKit
import SwiftUI

struct MachinesSettingsPane: View {
    @State private var machines: [PairedMachine] = []
    @State private var adding = false
    @State private var editing: PairedMachine?
    @State private var removing: PairedMachine?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Form {
            HStack(spacing: 12) {
                Text(machines.isEmpty ? "Pair a Mac or Linux host for Terminal and Agent Chat." :
                    "New connections try transports from top to bottom.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Add Machine…", systemImage: "plus") { adding = true }
            }
            .settingsTarget("Add Machine")
            ForEach(machines) { machine in
                Section {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(machine.name).font(.headline).lineLimit(1)
                            Text(String(machine.id.prefix(12))).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Add Transport…", systemImage: "plus") { editing = machine }
                            .accessibilityLabel("Add transport to \(machine.name)")
                        Button("Remove Machine", systemImage: "trash", role: .destructive) { removing = machine }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Remove \(machine.name)").accessibilityLabel("Remove \(machine.name)")
                    }
                    if machine.transports.isEmpty {
                        Text("No transports. Add one to connect.").foregroundStyle(.secondary)
                    }
                    TransportRows(routes: machine.transports) { routes in
                        save { try await SanttyAgentServiceRegistry.shared.saveMachine(machine.replacingTransports(routes)) }
                    }
                }
            }
        }
        .disabled(busy)
        .onAppear(perform: reload)
        .sheet(isPresented: $adding, onDismiss: reload) { AddMachineSheet(existing: machines) }
        .sheet(item: $editing, onDismiss: reload) { machine in AddTransportSheet(machine: machine) }
        .confirmationDialog("Remove \(removing?.name ?? "machine") from this Mac?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { machine in
            Button("Remove Machine", role: .destructive) {
                save { try await SanttyAgentServiceRegistry.shared.removeMachine(machine) }
            }
        } message: { _ in
            Text("This disconnects open sessions and removes the saved credentials and transports. Remote programs keep running. Pair again to reconnect.")
        }
        .alert("Couldn’t update machine", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
    }

    private func reload() { machines = PairedMachine.saved() }

    private func save(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { reload(); busy = false }
            do { try await operation() }
            catch { self.error = (error as? HerdrCoreError)?.message ?? "Check the machine’s file permissions." }
        }
    }
}

private struct TransportRows: View {
    let routes: [MachineTransport]
    let change: ([MachineTransport]) -> Void

    var body: some View {
        ForEach(Array(routes.enumerated()), id: \.element.id) { index, route in
            TransportRow(route: route, index: index, count: routes.count) { destination in
                var updated = routes
                if let destination {
                    updated.swapAt(index, destination)
                } else {
                    updated.remove(at: index)
                }
                change(updated)
            }
        }
    }
}

private struct TransportRow: View {
    let route: MachineTransport
    let index: Int
    let count: Int
    let moveOrRemove: (Int?) -> Void
    @State private var confirming = false

    var body: some View {
        HStack(spacing: 10) {
            Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 18)
            Text(route.kind.rawValue).fontWeight(.medium).frame(width: 70, alignment: .leading)
            Text(route.address).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(route.address)
            Spacer(minLength: 4)
            Button("Move Up", systemImage: "chevron.up") { moveOrRemove(index - 1) }
                .disabled(index == 0).help("Move Up")
                .accessibilityLabel("Move \(route.address) up")
            Button("Move Down", systemImage: "chevron.down") { moveOrRemove(index + 1) }
                .disabled(index == count - 1).help("Move Down")
                .accessibilityLabel("Move \(route.address) down")
            Button("Remove Transport", systemImage: "minus.circle", role: .destructive) { confirming = true }
                .help("Remove Transport").accessibilityLabel("Remove \(route.address)")
                .confirmationDialog("Remove transport?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Remove Transport", role: .destructive) { moveOrRemove(nil) }
                } message: {
                    Text(count == 1 ? "Removing \(route.address) leaves this machine offline until you add another transport." : route.address)
                }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}

private struct AddTransportSheet: View {
    let machine: PairedMachine
    @Environment(\.dismiss) private var dismiss
    @State private var kind = MachineTransport.Kind.lan
    @State private var host = ""
    @State private var port = String(MobileEndpointKind.defaultPort)
    @State private var relay = ""
    @State private var token = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Transport").font(.title2.bold())
            LabeledContent("Machine", value: machine.name)
            Picker("Transport", selection: $kind) {
                ForEach(MachineTransport.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            if kind == .relay {
                LabeledContent("Relay URL") { TextField("https://relay.example.com", text: $relay) }
                LabeledContent("Client token") { SecureField("Optional", text: $token) }
            } else {
                LabeledContent("IPv4 address") { TextField(kind == .lan ? "192.168.1.10" : "100.64.0.10", text: $host) }
                LabeledContent("Port") { TextField("Port", text: $port).frame(width: 90) }
                Text(kind == .lan ? "LAN is unencrypted. Only use a trusted network and the paired machine’s address." :
                    "Use the paired machine’s Tailscale IPv4 address.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Transport", action: add).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 448)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onChange(of: kind) { error = nil }
    }

    private func add() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let route = try kind == .relay
                    ? MachineTransport.relay(relay, token: token)
                    : MachineTransport.direct(kind, host: host, port: UInt16(port) ?? 0)
                let updated = try machine.replacingTransports(machine.transports + [route])
                try await SanttyAgentServiceRegistry.shared.saveMachine(updated)
                dismiss()
            } catch {
                self.error = (error as? HerdrCoreError)?.message ?? "Couldn’t save this transport."
            }
        }
    }
}

private struct AddMachineSheet: View {
    let existing: [PairedMachine]
    @Environment(\.dismiss) private var dismiss
    @State private var pairing: PairedMachine.Pairing?
    @State private var routes: [MachineTransport] = []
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
                Text("Transport priority").font(.headline)
                ScrollView {
                    VStack(spacing: 10) {
                        TransportRows(routes: routes) { routes = $0 }
                    }
                }.frame(height: min(180, CGFloat(routes.count) * 34))
                if routes.isEmpty {
                    Text("Paste pairing JSON again to restore the addresses.").foregroundStyle(.secondary)
                }
                if routes.contains(where: { $0.kind == .lan }) {
                    Text("LAN is unencrypted. Remove LAN addresses on untrusted networks.").foregroundStyle(.secondary)
                }
                if existing.contains(where: { $0.id == machine.id }) {
                    Text("Pairing again replaces the saved credentials and transport list with the addresses above.")
                        .foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let pairing {
                    Button(existing.contains(where: { $0.id == pairing.machine.id }) ? "Pair Again" : "Add Machine") { add(pairing) }
                        .disabled(routes.isEmpty).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24).frame(width: 480)
        .disabled(busy).interactiveDismissDisabled(busy)
    }

    private func paste() {
        pairing = nil
        error = nil
        do {
            let parsed = try PairedMachine.Pairing(NSPasteboard.general.string(forType: .string) ?? "")
            routes = parsed.machine.transports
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
                let machine = try await pairing.pair(using: routes)
                try await SanttyAgentServiceRegistry.shared.saveMachine(machine)
                dismiss()
            } catch {
                self.error = (error as? HerdrCoreError)?.message ?? "Couldn’t save the machine. Check the permissions on your Santty targets directory."
            }
        }
    }
}
