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
                if remote.pairedID == nil {
                    Button("Connection settings", systemImage: "gearshape") { settings.toggle() }
                        .buttonStyle(.borderless).labelStyle(.iconOnly).help("Connection settings")
                }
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
                Text("Enter a port or ⌘-click a localhost link in this workspace.")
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

    func popover(for anchor: NSView? = nil) -> NSPopover {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        let host = PortsHostingController(rootView: self)
        host.anchor = anchor
        popover.contentViewController = host
        popover.contentSize = host.view.fittingSize
        return popover
    }
}

private final class PortsHostingController: NSHostingController<WorkspacePortsView> {
    weak var anchor: NSView?

    override func viewDidAppear() {
        super.viewDidAppear()
        guard let window = view.window else { return }
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keepOnScreen), name: name, object: window)
        }
        keepOnScreen()
    }

    override func viewWillDisappear() {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: view.window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didMoveNotification, object: view.window)
        super.viewWillDisappear()
    }

    @objc private func keepOnScreen() {
        guard let window = view.window, let screen = anchor?.window?.screen ?? window.screen else { return }
        let bounds = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        let frame = window.frame
        let origin = NSPoint(x: max(bounds.minX, min(frame.minX, bounds.maxX - frame.width)),
                             y: max(bounds.minY, min(frame.minY, bounds.maxY - frame.height)))
        if origin != frame.origin { window.setFrameOrigin(origin) }
    }
}

private struct WorkspacePortRow: View {
    let row: WorkspacePorts.Forward
    let ports: WorkspacePorts
    let remote: HerdrRemote
    let owner: UUID
    let target: String
    @State private var copiedSetup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(remote.pairedID == nil ? "\(row.remotePort) · \(row.target)" : String(row.remotePort))
                    .monospacedDigit().lineLimit(1)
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
            case .needsPairing where remote.pairedID != nil:
                Text("Check the machine’s Relay connection in Settings → Machines.")
            case .needsGrant(let device, _, let enabled) where remote.pairedID != nil && enabled != true:
                let command = "santty server mobile ports \(device.uuidString) --self-service on"
                if enabled == nil {
                    Text("Update santtyd on \(remote.name) to 1.5.21 or later first.")
                }
                Text("Run the setup command once on \(remote.name) to let this Mac approve its own ports. Then click Allow to save and forward port \(String(row.remotePort)).")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(copiedSetup ? "Command Copied" : "Copy Setup Command") {
                        NSPasteboard.general.clearContents()
                        copiedSetup = NSPasteboard.general.setString(command, forType: .string)
                    }.help(command)
                    Button("Allow", action: approve).buttonStyle(.borderedProminent).disabled(ports.isAuthorizing)
                }
            case .needsPairing:
                Text("Pair this Mac with \(remote.name) using your workspace connection. Pairing grants access to the host’s mobile APIs. You’ll approve the port separately.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Pair This Mac", action: approve).buttonStyle(.borderedProminent).disabled(ports.isAuthorizing)
            case .needsGrant:
                Text("Allow this Mac to connect to any service on port \(String(row.remotePort)) on \(remote.name)? Access stays enabled after forwarding stops.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Allow", action: approve).buttonStyle(.borderedProminent).disabled(ports.isAuthorizing)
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
