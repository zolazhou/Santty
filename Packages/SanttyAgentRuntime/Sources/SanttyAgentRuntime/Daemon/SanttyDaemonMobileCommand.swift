import Foundation

extension SanttyDaemonCLI {
    static func runMobileCommand(_ args: [String]) async -> Int32 {
        let subcommand = args.first ?? "status"
        var socketPath = SanttyDaemonPaths.defaultSocketPath()
        var bindHost: String?
        var port: UInt16?
        var relayURL: String?
        var relayToken: String?
        var relayClientToken: String?
        var relayDisable = false
        var jsonOutput = false
        var positional: [String] = []

        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--socket" where i + 1 < args.count:
                socketPath = args[i + 1]
                i += 2
            case "--host" where i + 1 < args.count:
                bindHost = args[i + 1]
                i += 2
            case "--port" where i + 1 < args.count:
                if let parsed = UInt16(args[i + 1]), parsed >= 1024 {
                    port = parsed
                }
                i += 2
            case "--url" where i + 1 < args.count:
                relayURL = args[i + 1]
                i += 2
            case "--token" where i + 1 < args.count:
                relayToken = args[i + 1]
                i += 2
            case "--client-token" where i + 1 < args.count:
                relayClientToken = args[i + 1]
                i += 2
            case "--disable":
                relayDisable = true
                i += 1
            case "--json":
                jsonOutput = true
                i += 1
            case "-h", "--help":
                printMobileUsage()
                return 0
            default:
                positional.append(arg)
                i += 1
            }
        }

        if subcommand == "help" || subcommand == "-h" || subcommand == "--help" {
            printMobileUsage()
            return 0
        }

        let client = SanttyDaemonClient(
            socketPath: socketPath,
            autoLaunch: false,
            autoDrainOnVersionMismatch: false
        )
        defer { Task { await client.disconnect() } }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        do {
            switch subcommand {
            case "status":
                let status = try await client.mobileStatus()
                if jsonOutput {
                    if let data = try? encoder.encode(status), let text = String(data: data, encoding: .utf8) {
                        print(text)
                    }
                } else {
                    print("Mobile gateway: \(status.enabled ? (status.listening ? "listening" : "enabled (not listening)") : "disabled")")
                    if let hostID = status.hostID, !hostID.isEmpty {
                        print("Host ID: \(hostID)")
                    }
                    print("Bind: \(status.bindHost):\(status.port)")
                    if !status.addresses.isEmpty {
                        print("Addresses: \(status.addresses.joined(separator: ", "))")
                    }
                    print("Paired devices: \(status.devices.count)")
                    if let relay = status.relay {
                        let rtt = relay.latencyMs.map { " (\($0) ms)" } ?? ""
                        print("Relay: \(relay.state)\(rtt)")
                        if let url = relay.relayURL, !url.isEmpty {
                            print("Relay URL: \(url)")
                        }
                        if let rid = relay.relayHostID, !rid.isEmpty {
                            print("Relay Host ID: \(rid)")
                        }
                        if let err = relay.lastError, !err.isEmpty {
                            print("Relay error: \(err)")
                        }
                    }
                    if let err = status.lastError {
                        print("Last error: \(err)")
                    }
                }
                return 0

            case "relay":
                let current = try await client.mobileStatus()
                let status = try await client.mobileConfigure(
                    MobileServerConfigureParams(
                        enabled: current.enabled,
                        relayEnabled: !relayDisable,
                        relayURL: relayURL,
                        relayHostToken: relayToken,
                        relayClientToken: relayClientToken
                    )
                )
                if jsonOutput, let data = try? encoder.encode(status), let text = String(data: data, encoding: .utf8) {
                    print(text)
                } else if relayDisable {
                    print("Self-hosted relay disabled.")
                } else {
                    print("Self-hosted relay configured: \(status.relay?.relayURL ?? "(unset)") [\(status.relay?.state ?? "unknown")]")
                    if let rid = status.relayHostID {
                        print("Relay Host ID: \(rid)")
                    }
                }
                return 0

            case "enable":
                let status = try await client.mobileConfigure(
                    MobileServerConfigureParams(enabled: true, bindHost: bindHost, port: port)
                )
                if jsonOutput, let data = try? encoder.encode(status), let text = String(data: data, encoding: .utf8) {
                    print(text)
                } else {
                    print("Mobile gateway enabled on \(status.bindHost):\(status.port)")
                    if !status.addresses.isEmpty {
                        print("Reachable at: \(status.addresses.map { "\($0):\(status.port)" }.joined(separator: ", "))")
                    }
                }
                return 0

            case "disable":
                let status = try await client.mobileConfigure(
                    MobileServerConfigureParams(enabled: false)
                )
                if jsonOutput, let data = try? encoder.encode(status), let text = String(data: data, encoding: .utf8) {
                    print(text)
                } else {
                    print("Mobile gateway disabled.")
                }
                return 0

            case "pair":
                let pair = try await client.mobileCreatePairing()
                if jsonOutput, let data = try? encoder.encode(pair), let text = String(data: data, encoding: .utf8) {
                    print(text)
                } else {
                    print("Pairing code: \(pair.payload.pairingCode) (valid for 5 minutes)")
                    print("Host: \(pair.payload.hostName)")
                    print("Port: \(pair.payload.port)")
                    if !pair.payload.hosts.isEmpty {
                        print("Addresses: \(pair.payload.hosts.joined(separator: ", "))")
                    }
                }
                return 0

            case "devices":
                let status = try await client.mobileStatus()
                if jsonOutput, let data = try? encoder.encode(status.devices), let text = String(data: data, encoding: .utf8) {
                    print(text)
                } else if status.devices.isEmpty {
                    print("No paired mobile devices.")
                } else {
                    for dev in status.devices {
                        print("\(dev.id)  \(dev.name)")
                    }
                }
                return 0

            case "revoke":
                guard let deviceID = positional.first, !deviceID.isEmpty else {
                    fputs("santtyd mobile revoke: missing <device-id>\n", stderr)
                    return 2
                }
                let status = try await client.mobileRevokeDevice(deviceID: deviceID)
                if jsonOutput, let data = try? encoder.encode(status), let text = String(data: data, encoding: .utf8) {
                    print(text)
                } else {
                    print("Revoked device \(deviceID). Remaining paired devices: \(status.devices.count)")
                }
                return 0

            default:
                fputs("santtyd mobile: unknown subcommand '\(subcommand)'\n", stderr)
                printMobileUsage()
                return 2
            }
        } catch {
            fputs("santtyd mobile \(subcommand): \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func printMobileUsage() {
        print("""
        USAGE:
          \(commandName) mobile <status|enable|disable|relay|pair|devices|revoke> [OPTIONS]

        SUBCOMMANDS:
          status                Show mobile gateway status and reachable LAN/Tailscale/Relay addresses
          enable                Enable WebSocket gateway (--host <ip>, --port <port>)
          disable               Disable WebSocket gateway and disconnect active mobile clients
          relay                 Configure self-hosted relay (--url <url>, --token <host-token>, --client-token <tok>, --disable)
          pair                  Generate a 5-minute one-time pairing code for Santty iOS
          devices               List paired mobile devices
          revoke <device-id>    Revoke a paired device token and disconnect it immediately
        """)
    }
}
