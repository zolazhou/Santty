import SwiftUI

struct WorkspacePortsView: View {
    let ports: WorkspacePorts
    let remote: HerdrRemote
    let owner: UUID
    @State private var target: String
    @State private var number = ""

    init(ports: WorkspacePorts, remote: HerdrRemote, owner: UUID) {
        self.ports = ports
        self.remote = remote
        self.owner = owner
        _target = State(initialValue: ports.target(for: remote))
    }

    private var name: String { target.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var port: UInt16? {
        guard number.allSatisfy({ $0.isASCII && $0.isNumber }), let port = UInt16(number), port > 0 else { return nil }
        return port
    }

    private func submit() {
        guard let port, !name.isEmpty else { return }
        ports.forward(port, remote: remote, owner: owner, target: name)
        number = ""
    }

    var body: some View {
        let rows = ports.forwards.filter { $0.owners.contains(owner) }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Ports", systemImage: "network").font(.headline)
                Spacer()
                Text(remote.name).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack {
                TextField("Relay target", text: $target).accessibilityLabel("Paired Relay target")
                TextField("Remote port", text: $number).frame(width: 100).onSubmit(submit)
                Button("Forward", action: submit).disabled(port == nil || name.isEmpty)
            }
            Divider()
            if rows.isEmpty {
                Text("Forward a remote port or ⌘-click a localhost link in this workspace.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ViewThatFits(in: .vertical) {
                    list(rows)
                    ScrollView { list(rows) }
                }
                .frame(maxHeight: 260)
            }
            Text("On the remote machine, santty server mobile ports <device-id> <ports…> replaces the device’s entire list of allowed ports.")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: 410)
    }

    private func list(_ rows: [WorkspacePorts.Forward]) -> some View {
        VStack(spacing: 12) {
            ForEach(rows) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(String(row.remotePort)) · \(row.target)").font(.system(.body, design: .monospaced))
                            .lineLimit(1)
                        switch row.state {
                        case .connecting: Text("Connecting…").foregroundStyle(.secondary)
                        case .reconnecting: Text("Reconnecting…").foregroundStyle(.secondary)
                        case .ready(let port):
                            Text("127.0.0.1:\(String(port))").monospacedDigit().foregroundStyle(.secondary)
                        case .failed(let reason):
                            Text(reason).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    if case .ready(let port) = row.state, let url = URL(string: "http://127.0.0.1:\(port)/") {
                        Button("Copy URL", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }.help("Copy URL")
                        Button("Open in Browser", systemImage: "safari") {
                            NSWorkspace.shared.open(url)
                        }.help("Open in Browser")
                    } else if case .failed = row.state {
                        Button("Retry", systemImage: "arrow.clockwise") {
                            ports.forward(row.remotePort, remote: remote, owner: owner, target: name)
                        }.disabled(name.isEmpty).help("Retry")
                    }
                    Button("Stop Forwarding", systemImage: "xmark.circle") {
                        ports.stop(owner: owner, id: row.id)
                    }.help("Stop Forwarding for This Workspace")
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    func popover() -> NSPopover {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = NSHostingController(rootView: self)
        return popover
    }
}
