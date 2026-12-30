import AppKit
import Observation

struct WorkspacePortLink {
    private var components: URLComponents
    let port: UInt16?

    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(),
              ["localhost", "localhost.", "127.0.0.1", "[::1]", "0.0.0.0", "[::]"].contains(host)
        else { return nil }
        components = parts
        // Consume malformed loopback links too, so they never open on the Mac directly.
        let number = parts.port ?? (scheme == "https" ? 443 : 80)
        port = parts.user == nil && parts.password == nil && number > 0 ? UInt16(exactly: number) : nil
    }

    func localURL(_ port: UInt16) -> URL? {
        guard self.port != nil else { return nil }
        var parts = components
        parts.host = "127.0.0.1"
        parts.port = Int(port)
        return parts.url
    }
}

@MainActor @Observable
final class WorkspacePorts {
    struct Forward: Identifiable {
        enum State: Equatable {
            case connecting, ready(UInt16), reconnecting, failed(String)
        }

        let id = UUID()
        let core: String
        let remotePort: UInt16
        let target: String
        var owners: Set<UUID>
        var state = State.connecting
        fileprivate let control: FileHandle
        fileprivate var pending: (owner: UUID, link: WorkspacePortLink)?
    }

    private struct Event: Decodable {
        let status: String?
        let localPort: UInt16?
        let remotePort: UInt16?
        let error: String?

        var message: String {
            switch error {
            case "Unknown target", "Invalid target name", "Forwarding requires a paired Relay target":
                "Pair this Relay target on the Mac with santty target add <name> --relay."
            case "Relay target does not match the workspace core":
                "Could not verify this workspace. Check the target and remote Herdr core."
            case "Host does not support port forwarding":
                "Update santtyd on the remote machine."
            case let error? where error.hasPrefix("Relay device or port denied"):
                "Access denied. Check the device and port grant on the remote machine."
            default:
                "Relay unavailable. Check the target and network, then retry."
            }
        }
    }

    private(set) var forwards: [Forward] = []
    private let executable: URL
    private let openURL: (URL) -> Void
    var onFailure: ((Set<UUID>) -> Void)?

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/santty"),
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.executable = executable
        self.openURL = openURL
    }

    func target(for remote: HerdrRemote) -> String {
        UserDefaults.standard.string(forKey: "RelayTarget." + remote.id) ?? remote.name
    }

    func forward(_ port: UInt16, remote: HerdrRemote, owner: UUID, target: String? = nil,
                 opening: WorkspacePortLink? = nil) {
        guard port > 0 else { return }
        let name = target ?? self.target(for: remote)
        var owners: Set<UUID> = [owner]
        if let index = forwards.firstIndex(where: { $0.core == remote.id && $0.remotePort == port }) {
            forwards[index].owners.insert(owner)
            switch forwards[index].state {
            case .ready(let localPort):
                if let url = opening?.localURL(localPort) { openURL(url) }
                return
            case .connecting, .reconnecting:
                if let opening { forwards[index].pending = (owner, opening) }
                return
            case .failed:
                owners = forwards.remove(at: index).owners
            }
        }

        let pipe = Pipe()
        let row = Forward(core: remote.id, remotePort: port, target: name, owners: owners,
                          control: pipe.fileHandleForWriting, pending: opening.map { (owner, $0) })
        forwards.append(row)
        // The child owns the listener. Closing the last writer ends it even if the app crashes.
        Task.detached { [weak self, executable, input = pipe.fileHandleForReading, id = row.id, core = remote.id] in
            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = ["--target=\(name)", "forward", String(port), "--workspace-core=\(core)", "--json"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                try input.close()
                for try await line in output.fileHandleForReading.bytes.lines {
                    let event = try JSONDecoder().decode(Event.self, from: Data(line.utf8))
                    await self?.receive(event, id: id)
                }
            } catch { /* Report launch, read and decoding errors without exposing transport details. */ }
            await self?.receive(nil, id: id)
        }
    }

    private func receive(_ event: Event?, id: UUID) {
        guard let i = forwards.firstIndex(where: { $0.id == id }) else { return }
        if case .failed = forwards[i].state { return }
        if event?.status == "reconnecting" {
            forwards[i].state = .reconnecting
        } else if event?.status == "forwarding", event?.remotePort == forwards[i].remotePort,
                  let local = event?.localPort, local > 0 {
            if forwards[i].state == .connecting {
                UserDefaults.standard.set(forwards[i].target, forKey: "RelayTarget." + forwards[i].core)
            }
            forwards[i].state = .ready(local)
            let url = forwards[i].pending?.link.localURL(local)
            forwards[i].pending = nil
            if let url { openURL(url) }
        } else {
            try? forwards[i].control.close()
            forwards[i].pending = nil
            forwards[i].state = .failed(event?.message ?? "The forwarding helper stopped. Retry the connection.")
            onFailure?(forwards[i].owners)
        }
    }

    func cancelOpen(owner: UUID) {
        for i in forwards.indices where forwards[i].pending?.owner == owner { forwards[i].pending = nil }
    }

    func stop(owner: UUID, id: UUID? = nil) {
        for i in forwards.indices.reversed() where id == nil || forwards[i].id == id {
            if forwards[i].pending?.owner == owner { forwards[i].pending = nil }
            forwards[i].owners.remove(owner)
            if forwards[i].owners.isEmpty { try? forwards.remove(at: i).control.close() }
        }
    }

    func stopAll() {
        for row in forwards { try? row.control.close() }
        forwards.removeAll()
    }
}
