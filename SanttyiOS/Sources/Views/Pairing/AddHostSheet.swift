import SanttyAgentClient
import SwiftUI
import UIKit

struct AddHostSheet: View {
    @Environment(SanttyMobileAppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// When non-nil, re-authorizes this existing virtual device in-place without losing saved routes.
    let repairingHost: SavedMobileHost?

    @State private var hostAddress = ""
    @State private var portText = "47821"
    @State private var useTLS = false
    @State private var wsPath = "/ws"
    @State private var showAdvanced = false
    @State private var pairingCode = ""
    @State private var deviceName = UIDevice.current.name
    @State private var showQRScanner = false
    @State private var isPairing = false
    @State private var statusText: String?
    @State private var errorMessage: String?

    init(repairingHost: SavedMobileHost? = nil) {
        self.repairingHost = repairingHost
    }

    private var canPair: Bool {
        !isPairing
            && !hostAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if let repairingHost {
                    Section {
                        Text("Re-pair \"\(repairingHost.name)\" to refresh its access token. All saved LAN, Tailscale, and custom routes will be kept.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button {
                        showQRScanner = true
                    } label: {
                        HStack {
                            Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                                .font(.body.weight(.medium))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .disabled(isPairing)
                } footer: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("On your Mac, open Santty → Settings → Mobile.")
                        Text("On Linux, run `santtyd mobile pair`.")
                    }
                    .padding(.top, 2)
                }

                if !store.bonjourBrowser.discovered.isEmpty {
                    Section("On Your Network") {
                        ForEach(store.bonjourBrowser.discovered) { item in
                            let alreadyPaired = item.hostID.map { hid in
                                store.hosts.contains(where: { $0.hostID == hid })
                            } ?? false
                            Button {
                                resolveBonjour(item)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: MobileSystemPresentation.hostSymbol(for: item.name))
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .foregroundStyle(.primary)
                                            .font(.body.weight(.medium))
                                        if alreadyPaired {
                                            Text("Already paired · tap to re-pair")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .tint(.primary)
                            .disabled(isPairing)
                        }
                    }
                }

                Section("Pair Manually") {
                    LabeledContent("Host") {
                        TextField("IP address or MagicDNS", text: $hostAddress)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("Port") {
                        TextField("47821", text: $portText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                            .monospacedDigit()
                    }
                    LabeledContent("Pairing code") {
                        TextField("000-000", text: $pairingCode)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                    }
                    LabeledContent("Device") {
                        TextField("iPhone", text: $deviceName)
                            .multilineTextAlignment(.trailing)
                    }
                    DisclosureGroup("Advanced (TLS / Custom Path)", isExpanded: $showAdvanced) {
                        Toggle("Use TLS (https / wss)", isOn: $useTLS)
                        LabeledContent("WebSocket Path") {
                            TextField("/ws", text: $wsPath)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.body.monospaced())
                        }
                    }
                }

                if let statusText {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(statusText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task { await pairManually() }
                    } label: {
                        HStack {
                            Spacer()
                            if isPairing {
                                ProgressView()
                                    .tint(.white)
                                    .padding(.trailing, 6)
                            }
                            Text(isPairing ? "Pairing…" : (repairingHost == nil ? "Pair & Connect" : "Re-pair & Connect"))
                                .font(.headline)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(!canPair)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle(repairingHost == nil ? "Add Host" : "Re-pair Host")
            .navigationBarTitleDisplayMode(.inline)
            .presentationDragIndicator(.visible)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close")
                }
            }
            .onAppear {
                store.bonjourBrowser.start()
                prefillFromRepairTargetIfNeeded()
            }
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet { raw in
                    handleQRPayload(raw)
                }
            }
        }
    }

    private func prefillFromRepairTargetIfNeeded() {
        guard hostAddress.isEmpty, let repairingHost else { return }
        if let primary = repairingHost.primaryEndpoint,
           case let .webSocket(host, port, tls, path) = primary.transport {
            hostAddress = host
            portText = "\(port)"
            useTLS = tls
            wsPath = path
            if tls || path != "/ws" {
                showAdvanced = true
            }
        }
    }

    private func resolveBonjour(_ item: DiscoveredBonjourHost) {
        statusText = "Resolving \(item.name)…"
        errorMessage = nil
        Task {
            defer { statusText = nil }
            if let resolved = await BonjourHostBrowser.resolve(item.endpoint) {
                hostAddress = resolved.host
                portText = "\(resolved.port)"
                useTLS = false
                wsPath = "/ws"
            } else {
                errorMessage = "Could not resolve \(item.name) on the local network."
            }
        }
    }

    private func handleQRPayload(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let qr = try? JSONDecoder().decode(MobilePairingQRPayload.self, from: data) else {
            errorMessage = "Unrecognized QR code format."
            return
        }
        let candidateHosts = qr.endpoints?.map(\.host).filter { !$0.isEmpty } ?? qr.hosts
        hostAddress = candidateHosts.first ?? ""
        portText = "\(qr.port)"
        useTLS = false
        wsPath = "/ws"
        pairingCode = qr.pairingCode
        Task {
            await pairWithCandidates(
                hosts: candidateHosts,
                port: qr.port,
                useTLS: false,
                path: "/ws",
                code: qr.pairingCode
            )
        }
    }

    private func pairManually() async {
        let host = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 47821
        let code = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath = SanttyMobilePairingClient.normalizedWebSocketPath(wsPath)
        await pairWithCandidates(
            hosts: [host],
            port: port,
            useTLS: useTLS,
            path: normalizedPath,
            code: code
        )
    }

    private func pairWithCandidates(
        hosts: [String],
        port: UInt16,
        useTLS: Bool,
        path: String,
        code: String
    ) async {
        let candidates = hosts.filter { !$0.isEmpty }
        guard !candidates.isEmpty else {
            errorMessage = "Enter a host IP or Tailscale address."
            return
        }
        isPairing = true
        errorMessage = nil
        defer {
            isPairing = false
            statusText = nil
        }

        var failures: [(address: String, message: String)] = []
        for address in candidates {
            statusText = "Pairing with \(address):\(port)…"
            do {
                let response = try await SanttyMobilePairingClient.pair(
                    host: address,
                    port: port,
                    pairingCode: code,
                    deviceName: deviceName.trimmingCharacters(in: .whitespacesAndNewlines),
                    useTLS: useTLS,
                    path: path
                )
                try store.addPairedHost(
                    response: response,
                    primaryAddress: address,
                    alternateAddresses: candidates,
                    port: port,
                    useTLS: useTLS,
                    path: path,
                    updatingExistingHostID: repairingHost?.id
                )
                dismiss()
                return
            } catch let transportError as AgentTransportError where transportError.kind == .remoteError {
                // Server was reached and rejected the pairing request (e.g. invalid/expired code);
                // don't mask that response by trying unreachable fallback addresses.
                errorMessage = transportError.localizedDescription
                return
            } catch {
                failures.append((address: address, message: error.localizedDescription))
            }
        }
        errorMessage = Self.formatPairingFailures(failures)
    }

    static func formatPairingFailures(_ failures: [(address: String, message: String)]) -> String {
        guard !failures.isEmpty else { return "Unable to reach host" }
        if failures.count == 1 {
            return failures[0].message
        }
        return failures
            .map { "\($0.address): \($0.message)" }
            .joined(separator: "\n")
    }
}
