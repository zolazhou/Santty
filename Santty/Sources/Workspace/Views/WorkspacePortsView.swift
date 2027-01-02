import SwiftUI

struct WorkspacePortsView: View {
    let ports: WorkspacePorts
    let remote: HerdrRemote
    let owner: UUID
    @State private var target: String
    @State private var number = ""
    @State private var settings = false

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
                Button("Connection settings", systemImage: "gearshape") { settings.toggle() }
                    .buttonStyle(.borderless).labelStyle(.iconOnly).help("Connection settings")
            }
            if settings {
                LabeledContent("Relay target") {
                    TextField("Target name", text: $target).accessibilityLabel("Relay target")
                }
            }
            HStack {
                TextField("Remote port", text: $number).onSubmit(submit)
                Button("Forward", action: submit).disabled(port == nil || name.isEmpty)
            }
            Divider()
            if rows.isEmpty {
                Text("Enter a port or ⌘-click a localhost link in this workspace. You can pair this Mac here if needed.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ViewThatFits(in: .vertical) {
                    list(rows)
                    ScrollView { list(rows) }.frame(height: 280)
                }.frame(maxHeight: 280).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16).frame(width: 374)
    }

    private func list(_ rows: [WorkspacePorts.Forward]) -> some View {
        VStack(spacing: 14) {
            ForEach(rows) { row in
                WorkspacePortRow(row: row, ports: ports, remote: remote, owner: owner, target: name)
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

private struct WorkspacePortRow: View {
    let row: WorkspacePorts.Forward
    let ports: WorkspacePorts
    let remote: HerdrRemote
    let owner: UUID
    let target: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(String(row.remotePort)) · \(row.target)").monospacedDigit().lineLimit(1)
                Spacer()
                switch row.state {
                case .connecting: Text("Connecting…").foregroundStyle(.secondary)
                case .reconnecting: Text("Reconnecting…").foregroundStyle(.secondary)
                case .authorizing: Text("Setting up…").foregroundStyle(.secondary)
                case .ready(let port):
                    if let url = URL(string: "http://127.0.0.1:\(port)/") {
                        Text("127.0.0.1:\(String(port))").monospacedDigit().foregroundStyle(.secondary)
                        Button("Copy URL", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }.help("Copy URL")
                        Button("Open in Browser", systemImage: "safari") {
                            NSWorkspace.shared.open(url)
                        }.help("Open in Browser")
                    }
                case .failed:
                    Button("Retry", systemImage: "arrow.clockwise") {
                        ports.forward(row.remotePort, remote: remote, owner: owner, target: target)
                    }.disabled(target.isEmpty).help("Retry")
                case .needsPairing, .needsGrant: EmptyView()
                }
                Button("Remove Port", systemImage: "xmark.circle") {
                    ports.stop(owner: owner, id: row.id)
                }.help("Remove Port from This Workspace").disabled(row.state == .authorizing)
            }.buttonStyle(.borderless).labelStyle(.iconOnly)
            switch row.state {
            case .needsPairing where remote.relayHostID != nil:
                Text("Check your paired target in Settings → Herdr → Relay Workspace.")
            case .needsGrant where remote.relayHostID != nil:
                Text("Allow this port on the host with santty server mobile ports, then retry.")
            case .needsPairing:
                Text("Pair this Mac with \(remote.name) using your workspace connection. Pairing grants access to the host’s mobile APIs. You’ll approve the port separately.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Pair This Mac", action: approve).buttonStyle(.borderedProminent).disabled(ports.isAuthorizing)
            case .needsGrant:
                Text("Allow this Mac to connect to any service on port \(String(row.remotePort)) on \(remote.name)? Access stays enabled after forwarding stops.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Allow & Forward", action: approve).buttonStyle(.borderedProminent).disabled(ports.isAuthorizing)
            case .failed(let reason):
                Text(reason).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            default: EmptyView()
            }
        }
    }

    private func approve() {
        Task { await ports.approve(row.id, remote: remote, owner: owner) }
    }
}
