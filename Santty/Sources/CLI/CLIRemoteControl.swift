import Foundation
import SanttyAgentClient

struct CLIWorkspaceGrant: Identifiable {
    let id: UUID
    let name: String
    let remote: HerdrRemote?

    var key: String { "remoteCLI.\(id.uuidString).\(remote?.id ?? "local")" }
    var read: Bool { UserDefaults.standard.bool(forKey: key + ".read") }
    var control: Bool { UserDefaults.standard.bool(forKey: key + ".control") }
    var input: Bool { UserDefaults.standard.bool(forKey: key + ".input") }
    var relay: Bool { UserDefaults.standard.bool(forKey: key + ".relay") }
}

struct CLIOrigin {
    let remoteID: String?
    let relay: Bool

    func grants(in workspaces: [CLIWorkspaceGrant]) -> [CLIWorkspaceGrant] {
        workspaces.filter { $0.remote?.id == remoteID && $0.read && (!relay || $0.relay) }
    }

    @MainActor func authorize(_ request: CLIRequest, owner: UUID?, grants: [CLIWorkspaceGrant]) throws {
        guard CLIControlServer.isEnabled, !grants.isEmpty else {
            throw CLIError("Remote CLI disabled.", code: "permission_denied")
        }
        if request.command == "list" || request.command == "capabilities" { return }
        guard let grant = grants.first(where: { $0.id == owner }),
              !request.isMutation || (request.isInput ? grant.input : grant.control) else {
            throw CLIError("Remote command outside granted scope.", code: "permission_denied")
        }
    }
}

extension CLIControlServer {
    static let appID: UUID = {
        let key = "cliAppID"
        if let value = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: value) { return id }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }()

    func refreshAppControl() {
        let grants = Self.isEnabled ? workspace?.cliWorkspaces.filter { $0.read } ?? [] : []
        let groups = Dictionary(grouping: grants) { $0.remote?.id }
        for (id, entry) in registrations where groups[id] == nil {
            registrations.removeValue(forKey: id)
            Task {
                try? await entry.client.configureAppControl(appID: Self.appID, instanceID: router.instanceID,
                    relay: false, handler: nil, delivered: { _ in })
            }
        }
        for (id, group) in groups {
            let relay = group.contains { $0.relay }
            if let entry = registrations[id], entry.relay == relay { continue }
            let remote = group.first?.remote
            Task { [weak self] in
                guard let self else { return }
                let registry = SanttyAgentServiceRegistry.shared
                let client: SanttyDaemonClient
                if let remote {
                    guard let resolved = await registry.resolveRemoteService(for: remote, using: .shared)
                        as? SanttyDaemonClient else { return }
                    client = resolved
                } else { client = registry.daemonClient }
                guard Self.isEnabled, workspace?.cliWorkspaces.contains(where: { $0.read && $0.remote?.id == id }) == true else { return }
                if let entry = registrations[id], entry.client === client && entry.relay == relay { return }
                await registerAppControl(client: client, remoteID: id, relay: relay)
            }
        }
    }

    func registerAppControl(client: SanttyDaemonClient, remoteID id: String?, relay: Bool) async {
        registrations[id] = (client, relay)
        do {
            try await client.configureAppControl(appID: Self.appID, instanceID: router.instanceID, relay: relay,
                handler: { [weak self, weak client] request, paired in
                    guard let self, let client else { return .null }
                    return await self.invoke(request, from: CLIOrigin(remoteID: id, relay: paired), client: client)
                }, delivered: { [weak self] token in
                    await self?.workspace?.finishCLIReply(requestID: token)
                })
        } catch {
            if registrations[id]?.client === client { registrations.removeValue(forKey: id) }
            NSLog("Unable to register Santty CLI control. Check daemon availability and version.")
        }
    }

    private func invoke(_ value: AgentJSONValue, from origin: CLIOrigin, client: SanttyDaemonClient) async -> AgentJSONValue {
        do {
            guard let workspace, registrations[origin.remoteID]?.client === client else {
                throw CLIError("Disconnected.", code: "target_unavailable")
            }
            let data = try JSONEncoder().encode(value)
            guard data.count <= CLITransport.maximumRequestBytes else { throw CLIError("Request too large.") }
            let request = try JSONDecoder().decode(CLIRequest.self, from: data)
            let result = await router.handle(request, workspace: workspace, origin: origin)
            return try SanttyDaemonWireCodec.encodeValue(result)
        } catch {
            return (try? SanttyDaemonWireCodec.encodeValue(CLIResponse.failure(error))) ?? .null
        }
    }
}
