import Foundation
import Network
import Observation

struct SavedMobileHost: Codable, Sendable, Equatable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var daemonID: String
    var deviceID: String
    var host: String
    var alternateHosts: [String]
    var port: UInt16
    var useTLS: Bool
    var lastConnectedAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        daemonID: String,
        deviceID: String,
        host: String,
        alternateHosts: [String] = [],
        port: UInt16 = 47821,
        useTLS: Bool = false,
        lastConnectedAt: Date? = Date()
    ) {
        self.id = id
        self.name = name
        self.daemonID = daemonID
        self.deviceID = deviceID
        self.host = host
        self.alternateHosts = alternateHosts
        self.port = port
        self.useTLS = useTLS
        self.lastConnectedAt = lastConnectedAt
    }

    var displayAddress: String {
        "\(host):\(port)"
    }
}

struct DiscoveredBonjourHost: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }
}

@MainActor
@Observable
final class BonjourHostBrowser {
    private(set) var discovered: [DiscoveredBonjourHost] = []
    private(set) var isBrowsing = false
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_santty._tcp", domain: "local.")
        let nwBrowser = NWBrowser(for: descriptor, using: params)
        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let items: [DiscoveredBonjourHost] = results.compactMap { result in
                if case let .service(name, type, domain, _) = result.endpoint {
                    return DiscoveredBonjourHost(
                        id: "\(name).\(type).\(domain)",
                        name: name,
                        endpoint: result.endpoint
                    )
                }
                return nil
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            Task { @MainActor [weak self] in
                self?.discovered = items
            }
        }
        nwBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                switch state {
                case .ready: self?.isBrowsing = true
                case .failed, .cancelled: self?.isBrowsing = false
                default: break
                }
            }
        }
        nwBrowser.start(queue: DispatchQueue(label: "Santty.ios.bonjour"))
        browser = nwBrowser
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isBrowsing = false
    }

    /// Resolves a Bonjour service endpoint to its concrete IPv4/host and TCP port using `NWConnection`.
    static func resolve(_ endpoint: NWEndpoint) async -> (host: String, port: UInt16)? {
        final class ResolveGate: @unchecked Sendable {
            private let lock = NSLock()
            private var finished = false
            private let connection: NWConnection
            private let continuation: CheckedContinuation<(host: String, port: UInt16)?, Never>

            init(connection: NWConnection, continuation: CheckedContinuation<(host: String, port: UInt16)?, Never>) {
                self.connection = connection
                self.continuation = continuation
            }

            func finish(_ value: (host: String, port: UInt16)?) {
                let shouldResume: Bool = lock.withLock {
                    guard !finished else { return false }
                    finished = true
                    return true
                }
                guard shouldResume else { return }
                connection.cancel()
                continuation.resume(returning: value)
            }
        }

        return await withCheckedContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: .tcp)
            let gate = ResolveGate(connection: connection, continuation: continuation)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let remote = connection.currentPath?.remoteEndpoint,
                       case let .hostPort(host, port) = remote {
                        let rawHost: String
                        switch host {
                        case let .ipv4(addr): rawHost = "\(addr)"
                        case let .ipv6(addr): rawHost = "\(addr)"
                        case let .name(name, _): rawHost = name
                        @unknown default: rawHost = ""
                        }
                        let cleanHost = rawHost.split(separator: "%", maxSplits: 1).first.map(String.init) ?? rawHost
                        if !cleanHost.isEmpty {
                            gate.finish((cleanHost, port.rawValue))
                            return
                        }
                    }
                    gate.finish(nil)
                case .failed, .cancelled:
                    gate.finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: DispatchQueue(label: "Santty.ios.bonjour.resolve"))
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) {
                gate.finish(nil)
            }
        }
    }
}
