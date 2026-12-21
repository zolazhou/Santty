import AppKit
import CoreImage.CIFilterBuiltins
import SanttyAgentRuntime
import SwiftUI

@MainActor
struct MobileSettingsPane: View {
    @State private var status: MobileServerStatus?
    @State private var isEnabled = false
    @State private var portText = "\(MobileServerConfiguration.defaultPort)"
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
                        TextField("47821", text: $portText)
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
                            Text(status.listening ? "Listening on :\(status.port)" : "Off")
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

                    if status.listening, !status.addresses.isEmpty {
                        LabeledContent("Reachable Addresses") {
                            VStack(alignment: .trailing, spacing: 4) {
                                ForEach(status.addresses, id: \.self) { ip in
                                    HStack(spacing: 6) {
                                        Text("\(ip):\(status.port)")
                                            .font(.caption.monospaced())
                                            .textSelection(.enabled)
                                        Button("Copy") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString("\(ip):\(status.port)", forType: .string)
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
