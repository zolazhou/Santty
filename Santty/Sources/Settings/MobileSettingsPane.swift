import AppKit
import CoreImage.CIFilterBuiltins
import SanttyAgentRuntime
import SwiftUI

@MainActor
struct MobileSettingsPane: View {
    @State private var status: MobileServerStatus?
    @State private var isEnabled = false
    @State private var portText = "\(MobileServerConfiguration.defaultPort)"
    @State private var relayEnabled = false
    @State private var relayURLText = ""
    @State private var relayHostTokenDraft = ""
    @State private var relayClientTokenDraft = ""
    @State private var pairing: MobilePairCreateResult?
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var launchAgentInstalled = MobileLaunchAgentManager.isInstalled()

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $isEnabled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Allow Santty iOS Access")
                        Text("Runs a local WebSocket gateway in santtyd for LAN (Bonjour) and Tailscale connections.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .settingsTarget("Allow Santty iOS Access")
                .disabled(isBusy)
                .onChange(of: isEnabled) { _, newValue in
                    guard status?.enabled != newValue else { return }
                    applyConfiguration(enabled: newValue)
                }

                LabeledContent("Port") {
                    HStack(spacing: 8) {
                        TextField("", text: $portText, prompt: Text(verbatim: "47821"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                            .disabled(isBusy)
                        if let status, UInt16(portText) != status.port {
                            Button("Apply") {
                                applyConfiguration(enabled: isEnabled)
                            }
                            .disabled(isBusy || (UInt16(portText) ?? 0) < 1024)
                        }
                    }
                }
                .settingsTarget("Port")

                if let status {
                    LabeledContent("Status") {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(status.listening ? Color.green : Color.secondary)
                                .frame(width: 8, height: 8)
                            Text(status.listening ? "Listening on :\(String(status.port))" : "Off")
                        }
                    }

                    if let hostID = status.hostID, !hostID.isEmpty {
                        LabeledContent("Host ID") {
                            HStack(spacing: 6) {
                                Text(String(hostID.prefix(12)) + "…")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                Button("Copy") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(hostID, forType: .string)
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    let addressRows = Self.reachableAddressRows(for: status)
                    if status.listening, !addressRows.isEmpty {
                        LabeledContent("Reachable Addresses") {
                            VStack(alignment: .trailing, spacing: 6) {
                                ForEach(addressRows) { row in
                                    HStack(spacing: 8) {
                                        Text(verbatim: row.tagText)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(
                                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                    .fill(Color.primary.opacity(0.08))
                                            )
                                        Text(verbatim: row.address)
                                            .font(.caption.monospaced())
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .textSelection(.enabled)
                                        Button("Copy") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(row.address, forType: .string)
                                        }
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                    }
                }

                if let error = errorMessage ?? status?.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Mobile Gateway")
            }

            Section {
                Toggle(isOn: $relayEnabled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Enable Self-Hosted Relay")
                        Text("Connects outbound over HTTPS/WSS to your own santty-relay server with end-to-end encryption (Ed25519 + X25519 + ChaCha20-Poly1305).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .settingsTarget("Enable Self-Hosted Relay")
                .disabled(isBusy || !isEnabled)
                .onChange(of: relayEnabled) { _, newValue in
                    guard status?.relay?.enabled != newValue else { return }
                    if !newValue || !relayURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        applyRelayConfiguration(enabled: newValue)
                    }
                }

                LabeledContent("Relay URL") {
                    TextField("", text: $relayURLText, prompt: Text(verbatim: "https://relay.example.com"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 280)
                        .disabled(isBusy)
                }

                LabeledContent("Host Token") {
                    SecureField(
                        "",
                        text: $relayHostTokenDraft,
                        prompt: Text(verbatim: status?.relay?.hasHostToken == true ? "Saved (enter to replace)" : "SANTTY_RELAY_TOKEN")
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 280)
                    .disabled(isBusy)
                }

                LabeledContent("Client Token") {
                    SecureField(
                        "",
                        text: $relayClientTokenDraft,
                        prompt: Text(verbatim: status?.relay?.hasClientToken == true ? "Saved (optional, enter to replace)" : "Optional (leave blank unless required)")
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 280)
                    .disabled(isBusy)
                }

                HStack {
                    if let relay = status?.relay {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(relayStateColor(relay.state))
                                .frame(width: 8, height: 8)
                            Text(relayStatusLabel(relay))
                                .font(.caption)
                                .foregroundStyle(relay.state == "error" ? .red : .secondary)
                        }
                    }
                    Spacer()
                    Button("Refresh") {
                        Task { await refreshStatus() }
                    }
                    .controlSize(.small)
                    .disabled(isBusy)
                    Button("Save & Apply") {
                        applyRelayConfiguration(enabled: relayEnabled)
                    }
                    .controlSize(.small)
                    .disabled(isBusy || !isEnabled)
                }

                if let relayHostID = status?.relayHostID, !relayHostID.isEmpty {
                    LabeledContent("Relay Host ID") {
                        HStack(spacing: 6) {
                            Text(relayHostID)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(relayHostID, forType: .string)
                            }
                            .controlSize(.small)
                        }
                    }
                }

                if let relayErr = status?.relay?.lastError, !relayErr.isEmpty {
                    Text(relayErr)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Self-Hosted Relay")
            }

            if status?.listening == true {
                Section("Pair iOS Device") {
                    if let pairing {
                        HStack(alignment: .top, spacing: 16) {
                            if let qrImage = Self.qrCodeImage(for: pairing.payload) {
                                Image(nsImage: qrImage)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 144, height: 144)
                                    .background(Color.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Scan with Santty iOS")
                                    .font(.headline)
                                Text("Or enter this one-time code manually:")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(pairing.payload.pairingCode)
                                    .font(.system(size: 24, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                Text("Expires at \(Date(timeIntervalSince1970: Double(pairing.expiresAtMs) / 1000).formatted(date: .omitted, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    Button("Copy Code") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(pairing.payload.pairingCode, forType: .string)
                                    }
                                    Button("Regenerate") {
                                        generatePairingCode()
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        HStack {
                            Text("Generate a 5-minute QR & pairing code to authorize an iPhone or iPad.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Generate Pairing Code") {
                                generatePairingCode()
                            }
                            .disabled(isBusy)
                        }
                    }
                }
            }

            Section("Paired Devices") {
                if let devices = status?.devices, !devices.isEmpty {
                    ForEach(devices) { device in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                let lastSeen = Date(timeIntervalSince1970: Double(device.lastSeenAtMs) / 1000)
                                Text("Last active \(lastSeen.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Revoke", role: .destructive) {
                                revokeDevice(device.id)
                            }
                            .controlSize(.small)
                            .disabled(isBusy)
                        }
                    }
                } else {
                    Text("No paired iOS devices.")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(isOn: $launchAgentInstalled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Keep santtyd Running at Login")
                        Text("Installs a user LaunchAgent so Santty iOS can reach this Mac even when the desktop app is closed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .settingsTarget("Keep santtyd Running at Login")
                .onChange(of: launchAgentInstalled) { _, shouldInstall in
                    do {
                        if shouldInstall {
                            try MobileLaunchAgentManager.install()
                        } else {
                            try MobileLaunchAgentManager.uninstall()
                        }
                        errorMessage = nil
                    } catch {
                        errorMessage = error.localizedDescription
                        launchAgentInstalled = MobileLaunchAgentManager.isInstalled()
                    }
                }
            } header: {
                Text("Background Availability")
            }
        }
        .task {
            await refreshStatus()
        }
    }

    private func refreshStatus() async {
        isBusy = true
        defer { isBusy = false }
        do {
            let fetched = try await SanttyAgentServiceRegistry.shared.daemonClient.mobileStatus()
            status = fetched
            isEnabled = fetched.enabled
            portText = "\(fetched.port)"
            relayEnabled = fetched.relay?.enabled ?? false
            if relayURLText.isEmpty, let url = fetched.relay?.relayURL {
                relayURLText = url
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func applyConfiguration(enabled: Bool) {
        let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines))
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let updated = try await SanttyAgentServiceRegistry.shared.daemonClient.mobileConfigure(
                    MobileServerConfigureParams(enabled: enabled, bindHost: "0.0.0.0", port: port)
                )
                status = updated
                isEnabled = updated.enabled
                portText = "\(updated.port)"
                relayEnabled = updated.relay?.enabled ?? false
                if !updated.listening {
                    pairing = nil
                }
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
                if let prev = status {
                    isEnabled = prev.enabled
                }
            }
        }
    }

    private func applyRelayConfiguration(enabled: Bool) {
        let trimmedURL = relayURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostToken: String? = relayHostTokenDraft.isEmpty ? nil : relayHostTokenDraft
        let clientToken: String? = relayClientTokenDraft.isEmpty ? nil : relayClientTokenDraft
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let updated = try await SanttyAgentServiceRegistry.shared.daemonClient.mobileConfigure(
                    MobileServerConfigureParams(
                        enabled: isEnabled,
                        relayEnabled: enabled,
                        relayURL: trimmedURL,
                        relayHostToken: hostToken,
                        relayClientToken: clientToken
                    )
                )
                status = updated
                relayEnabled = updated.relay?.enabled ?? enabled
                if let savedURL = updated.relay?.relayURL, !savedURL.isEmpty {
                    relayURLText = savedURL
                }
                relayHostTokenDraft = ""
                relayClientTokenDraft = ""
                // Refresh QR payload if open so it carries the updated relay route.
                if pairing != nil {
                    pairing = try? await SanttyAgentServiceRegistry.shared.daemonClient.mobileCreatePairing()
                }
                errorMessage = nil
                // Poll briefly after connecting so live "connected (RTT ms)" status shows up.
                if enabled {
                    try? await Task.sleep(for: .milliseconds(700))
                    if let refreshed = try? await SanttyAgentServiceRegistry.shared.daemonClient.mobileStatus() {
                        status = refreshed
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
                if let prev = status?.relay {
                    relayEnabled = prev.enabled
                }
            }
        }
    }

    private func relayStateColor(_ state: String) -> Color {
        switch state {
        case "connected": return .green
        case "connecting": return .orange
        case "error": return .red
        default: return .secondary
        }
    }

    private func relayStatusLabel(_ relay: MobileRelayStatus) -> String {
        switch relay.state {
        case "connected":
            let rtt = relay.latencyMs.map { " · \($0) ms" } ?? ""
            let streams = relay.activeStreams > 0 ? " · \(relay.activeStreams) active" : ""
            return "Connected\(rtt)\(streams)"
        case "connecting":
            return "Connecting…"
        case "error":
            return "Disconnected (retrying)"
        default:
            return "Off"
        }
    }

    private func generatePairingCode() {
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                pairing = try await SanttyAgentServiceRegistry.shared.daemonClient.mobileCreatePairing()
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func revokeDevice(_ id: String) {
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                status = try await SanttyAgentServiceRegistry.shared.daemonClient.mobileRevokeDevice(deviceID: id)
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private struct ReachableAddressRow: Identifiable, Equatable {
        let id: String
        let tagText: String
        let address: String
    }

    private static func reachableAddressRows(for status: MobileServerStatus) -> [ReachableAddressRow] {
        let localEndpoints = (status.endpoints ?? []).filter { $0.kind != .relay }
        if !localEndpoints.isEmpty {
            return localEndpoints.map { endpoint in
                let address = "\(endpoint.host):\(endpoint.port)"
                let baseLabel = (endpoint.label?.trimmingCharacters(in: .whitespacesAndNewlines))
                    .flatMap { $0.isEmpty ? nil : $0 }
                    ?? fallbackLabel(for: endpoint.kind)
                let iface = endpoint.interfaceName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let tagText: String
                if let iface, !iface.isEmpty, !baseLabel.localizedCaseInsensitiveContains(iface) {
                    tagText = "\(baseLabel) · \(iface)"
                } else {
                    tagText = baseLabel
                }
                return ReachableAddressRow(
                    id: "\(address)#\(iface ?? "")",
                    tagText: tagText,
                    address: address
                )
            }
        }

        return status.addresses.map { ip in
            let address = "\(ip):\(status.port)"
            let kind = MobileAuthStore.classifyEndpointKind(for: ip)
            return ReachableAddressRow(
                id: address,
                tagText: fallbackLabel(for: kind),
                address: address
            )
        }
    }

    private static func fallbackLabel(for kind: MobileEndpointKind) -> String {
        switch kind {
        case .lan: "LAN"
        case .tailscale: "Tailscale"
        case .custom: "Direct"
        case .tunnel: "Tunnel"
        case .relay: "Relay"
        }
    }

    private static func qrCodeImage(for payload: MobilePairingQRPayload) -> NSImage? {
        guard let json = try? JSONEncoder().encode(payload) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = json
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 144, height: 144))
    }
}

private enum MobileLaunchAgentManager {
    private static let label = "dev.santty.santtyd"

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func isInstalled() -> Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func install() throws {
        guard let executable = SanttyDaemonClient.defaultDaemonExecutablePath() else {
            throw AgentTransportError("santtyd helper executable not found in app bundle.", kind: .notInstalled)
        }
        let dir = plistURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "run"],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Background",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plistURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["bootstrap", "gui/\(getuid())", plistURL.path]
        try? process.run()
        process.waitUntilExit()
    }

    static func uninstall() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["bootout", "gui/\(getuid())", plistURL.path]
        try? process.run()
        process.waitUntilExit()
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
    }
}
