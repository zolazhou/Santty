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
            case needsPairing, needsGrant(device: UUID, key: String, selfService: Bool? = nil), authorizing
        }

        let id = UUID()
        let core: String
        let pairedID: String?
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
        let deviceID: UUID?
        let hostPubKey: String?
        let selfService: Bool?
        let error: String?

        var message: String {
            switch error {
            case "Invalid target name", "Forwarding requires a paired Relay target":
                "Choose a different Relay target in Connection settings."
            case "Relay target does not match the workspace core":
                "Could not verify this workspace. Check the target and remote machine."
            case "Paired device changed":
                "The paired device changed. Retry to check access."
            case "Port excluded or grant limit reached":
                "The gateway port is excluded. Each device can have up to 64 allowed ports."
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
    var onAttention: ((Set<UUID>) -> Void)?
    var mobile: ((String, [String]) async throws -> Data)?
    var isAuthorizing: Bool { forwards.contains { $0.state == .authorizing } }

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/santty"),
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.executable = executable
        self.openURL = openURL
    }

    func target(for remote: HerdrRemote) -> String {
        if remote.pairedID != nil { return remote.pairedTarget }
        if let saved = UserDefaults.standard.string(forKey: "RelayTarget." + remote.id) { return saved }
        guard remote.name.wholeMatch(of: /[a-zA-Z0-9_-]+/) != nil,
              !["local", "daemon"].contains(remote.name) else { return "workspace-" + remote.id }
        return remote.name
    }

    func forward(_ port: UInt16, remote: HerdrRemote, owner: UUID, target: String? = nil,
                 opening: WorkspacePortLink? = nil) {
        start(port, remote: remote, owner: owner, target: target, opening: opening, approval: nil)
    }

    private func start(_ port: UInt16, remote: HerdrRemote, owner: UUID, target: String?,
                       opening: WorkspacePortLink?, approval: UUID?) {
        guard port > 0 else { return }
        let name = remote.pairedID == nil ? (target ?? self.target(for: remote)) : remote.pairedTarget
        var owners: Set<UUID> = [owner]
        var pending = opening.map { (owner: owner, link: $0) }
        if let index = forwards.firstIndex(where: {
            $0.core == remote.id && $0.remotePort == port && $0.pairedID == remote.pairedID
                && (remote.pairedID == nil || $0.target == name)
        }) {
            forwards[index].owners.insert(owner)
            switch forwards[index].state {
            case .ready(let localPort):
                if let url = opening?.localURL(localPort) { openURL(url) }
                return
            case .connecting, .reconnecting, .authorizing:
                if let opening { forwards[index].pending = (owner, opening) }
                return
            case .failed, .needsPairing, .needsGrant:
                if pending == nil { pending = forwards[index].pending }
                owners = forwards.remove(at: index).owners
            }
        }

        let pipe = Pipe()
        let row = Forward(core: remote.id, pairedID: remote.pairedID, remotePort: port, target: name, owners: owners,
                          control: pipe.fileHandleForWriting, pending: pending)
        forwards.append(row)
        // The child owns the listener. Closing the last writer ends it even if the app crashes.
        Task.detached { [weak self, executable, input = pipe.fileHandleForReading, id = row.id] in
            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            var arguments = ["--target=\(name)", "forward", String(port), "--workspace-core=\(remote.id)", "--json"]
            if let host = remote.pairedID { arguments.append("--workspace-host=\(host)") }
            if let approval { arguments.append("--allow-device=\(approval.uuidString)") }
            process.arguments = arguments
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
        switch forwards[i].state {
        case .failed, .needsGrant, .needsPairing, .authorizing: return
        default: break
        }
        if event?.status == "reconnecting" {
            forwards[i].state = .reconnecting
        } else if event?.status == "forwarding", event?.remotePort == forwards[i].remotePort,
                  let local = event?.localPort, local > 0 {
            if forwards[i].state == .connecting, forwards[i].pairedID == nil {
                UserDefaults.standard.set(forwards[i].target, forKey: "RelayTarget." + forwards[i].core)
            }
            forwards[i].state = .ready(local)
            let url = forwards[i].pending?.link.localURL(local)
            forwards[i].pending = nil
            if let url { openURL(url) }
        } else {
            try? forwards[i].control.close()
            if event?.error == "Unknown target" {
                forwards[i].state = .needsPairing
            } else if event?.status == "needsGrant", let device = event?.deviceID,
                      let key = event?.hostPubKey, !key.isEmpty {
                forwards[i].state = .needsGrant(device: device, key: key, selfService: event?.selfService)
            } else {
                forwards[i].state = .failed(event?.message ?? "The forwarding helper stopped. Retry the connection.")
            }
            onAttention?(forwards[i].owners)
        }
    }

    func approve(_ id: UUID, remote: HerdrRemote, owner: UUID) async {
        guard !isAuthorizing, let i = forwards.firstIndex(where: {
            $0.id == id && $0.core == remote.id && $0.pairedID == remote.pairedID && $0.owners.contains(owner)
        }) else { return }
        let row = forwards[i]
        if remote.pairedID != nil {
            guard row.target == remote.pairedTarget, case .needsGrant(let device, _, _) = row.state else { return }
            start(row.remotePort, remote: remote, owner: owner, target: row.target, opening: nil, approval: device)
            return
        }
        guard let mobile else { return }
        switch row.state {
        case .needsPairing, .needsGrant: forwards[i].state = .authorizing
        default: return
        }
        func active() -> Bool {
            forwards.contains { $0.id == id && $0.owners.contains(owner) && $0.state == .authorizing }
        }
        var problem = "Could not reach the remote Santty server through this workspace."
        do {
            let status = try await mobile(remote.id, ["status"])
            guard active() else { return }
            struct Host: Decodable {
                struct Relay: Decodable { let state: String }
                let listening: Bool
                let hostPubKey: String
                let port: UInt16
                let relay: Relay?
            }
            let host = try JSONDecoder().decode(Host.self, from: status)
            problem = "Relay is offline. Check the remote machine’s Relay connection and retry."
            guard host.listening, host.relay?.state == "connected" else { throw SetupError() }
            problem = "The remote gateway port cannot be forwarded."
            guard host.port != row.remotePort else { throw SetupError() }
            switch row.state {
            case .needsPairing:
                problem = "Pairing failed. Check Relay on the remote machine and retry."
                let data = try await mobile(remote.id, ["pair"])
                guard active() else { return }
                struct Pair: Decodable {
                    struct Payload: Decodable { let hostPubKey: String }
                    let payload: Payload
                }
                guard try JSONDecoder().decode(Pair.self, from: data).payload.hostPubKey == host.hostPubKey
                else { throw SetupError() }
                try await Self.pair(executable: executable, target: row.target, data: data)
            case .needsGrant(let device, let key, _):
                problem = "The remote identity changed. Check the Relay target."
                guard host.hostPubKey == key else { throw SetupError() }
                problem = "Could not update the paired device’s allowed ports. Retry to check access."
                let args = ["ports", device.uuidString]
                struct Grant: Decodable, Equatable {
                    let deviceID: UUID
                    let ports: [UInt16]
                }
                func grant(_ arguments: [String]) async throws -> Grant {
                    let data = try await mobile(remote.id, arguments)
                    return try JSONDecoder().decode(Grant.self, from: data)
                }
                let current = try await grant(args)
                guard current.deviceID == device, active() else { throw SetupError() }
                if !current.ports.contains(row.remotePort) {
                    // The existing host API replaces the entire list. Refuse a stale snapshot.
                    let ports = (current.ports + [row.remotePort]).sorted()
                    guard ports.count <= 64, try await grant(args) == current, active(),
                          try await grant(args + ports.map(String.init)) == Grant(deviceID: device, ports: ports)
                    else { throw SetupError() }
                }
            default: return
            }
            guard active(), let index = forwards.firstIndex(where: { $0.id == id }) else { return }
            forwards[index].state = row.state
            forward(row.remotePort, remote: remote, owner: owner, target: row.target)
            if row.state == .needsPairing {
                for other in forwards where other.core == remote.id && other.pairedID == nil && other.target == row.target
                    && other.state == .needsPairing {
                    if let existingOwner = other.owners.first {
                        forward(other.remotePort, remote: remote, owner: existingOwner, target: other.target)
                    }
                }
            }
        } catch {
            guard let index = forwards.firstIndex(where: { $0.id == id }) else { return }
            forwards[index].state = .failed(problem)
            onAttention?(forwards[index].owners)
        }
    }

    private struct SetupError: Error {}

    static func pair(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/santty"), target: String, data: Data,
                     environment: [String: String] = ProcessInfo.processInfo.environment) async throws {
        try await Task.detached {
            let task = Process()
            let input = Pipe()
            task.environment = environment
            task.executableURL = executable
            task.arguments = ["target", "add", "--relay", "--", target]
            task.standardInput = input
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try task.run()
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw SetupError() }
        }.value
    }

    func cancelOpen(owner: UUID) {
        for i in forwards.indices where forwards[i].pending?.owner == owner { forwards[i].pending = nil }
    }

    func stop(owner: UUID, id: UUID? = nil) {
        for i in forwards.indices.reversed() where id == nil || forwards[i].id == id {
            guard forwards[i].owners.contains(owner) else { continue }
            if forwards[i].state == .authorizing { forwards[i].state = .failed("Setup interrupted. Retry to check access.") }
            if forwards[i].pending?.owner == owner { forwards[i].pending = nil }
            forwards[i].owners.remove(owner)
            if forwards[i].owners.isEmpty { try? forwards.remove(at: i).control.close() }
        }
    }

    func stop(target: String) {
        for i in forwards.indices.reversed() where forwards[i].target == target {
            try? forwards.remove(at: i).control.close()
        }
    }

    func stopAll() {
        for row in forwards { try? row.control.close() }
        forwards.removeAll()
    }
}
