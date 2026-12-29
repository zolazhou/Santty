import Foundation
import SanttyAgentClient

struct CLIMachineGrant: Identifiable {
    let remote: HerdrRemote?
    let workspaceIDs: Set<UUID>

    static let localKey = "remoteCLI.thisMac"
    var id: String? { remote?.id }
    var key: String { remote.map { "remoteCLI.machine.\($0.id)" } ?? Self.localKey }
    // Local daemon calls already have the same account's global CLI permissions.
    var read: Bool { remote == nil || UserDefaults.standard.bool(forKey: key + ".read") }
    var control: Bool { remote == nil || UserDefaults.standard.bool(forKey: key + ".control") }
    var input: Bool { remote == nil || UserDefaults.standard.bool(forKey: key + ".input") }
    var relay: Bool { UserDefaults.standard.bool(forKey: key + ".relay") }

    func migrateWorkspacePermissions(in defaults: UserDefaults = .standard) {
        guard let remote, defaults.object(forKey: key + ".read") == nil else { return }
        let old = workspaceIDs.map { "remoteCLI.\($0.uuidString).\(remote.id)" }
        guard old.contains(where: { defaults.object(forKey: $0 + ".read") != nil }) else { return }
        // Only carry over permissions already shared by every workspace on this machine.
        let read = old.allSatisfy { defaults.bool(forKey: $0 + ".read") }
        for suffix in [".control", ".input", ".relay"] {
            defaults.set(read && old.allSatisfy { defaults.bool(forKey: $0 + suffix) }, forKey: key + suffix)
        }
        defaults.set(read, forKey: key + ".read")
    }
}

struct CLIOrigin {
    let remoteID: String?
    let relay: Bool

    @MainActor @discardableResult
    func authorize(_ request: CLIRequest, owner: UUID?, in workspace: WorkspaceViewController) throws -> CLIMachineGrant {
        guard CLIControlServer.isEnabled, let grant = workspace.cliMachines[remoteID],
              grant.read, !relay || grant.relay else {
            throw CLIError("Remote CLI disabled.", code: "permission_denied")
        }
        if request.command == "list" || request.command == "capabilities" { return grant }
        guard let owner, grant.workspaceIDs.contains(owner),
              !request.isMutation || (request.isInput ? grant.input : grant.control) else {
            throw CLIError("Remote command outside granted scope.", code: "permission_denied")
        }
        return grant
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
        let machines = workspace?.cliMachines ?? [:]
        for grant in machines.values { grant.migrateWorkspacePermissions() }
        let enabled = machines.filter { Self.isEnabled && $0.value.read }
        for (id, entry) in registrations where enabled[id] == nil {
            registrations.removeValue(forKey: id)
            Task {
                try? await entry.client.configureAppControl(appID: Self.appID, instanceID: router.instanceID,
                    relay: false, handler: nil, delivered: { _ in })
            }
        }
        for (id, grant) in enabled {
            if registrations[id]?.relay == grant.relay { continue }
            let remote = grant.remote
            Task { [weak self] in
                guard let self else { return }
                let registry = SanttyAgentServiceRegistry.shared
                let client: SanttyDaemonClient
                if let remote {
                    guard let resolved = await registry.resolveRemoteService(for: remote, using: .shared)
                        as? SanttyDaemonClient else { return }
                    client = resolved
                } else { client = registry.daemonClient }
                guard Self.isEnabled, let current = workspace?.cliMachines[id], current.read else { return }
                let relay = current.relay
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
