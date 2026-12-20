import SanttyAgentClient
import SwiftUI
import UIKit

struct AddHostSheet: View {
    @Environment(SanttyMobileAppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var hostAddress = ""
    @State private var portText = "47821"
    @State private var pairingCode = ""
    @State private var deviceName = UIDevice.current.name
    @State private var showQRScanner = false
    @State private var isPairing = false
    @State private var statusText: String?
    @State private var errorMessage: String?

    private var canPair: Bool {
        !isPairing
            && !hostAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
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
                            Button {
                                resolveBonjour(item)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: MobileSystemPresentation.hostSymbol(for: item.name))
                                        .foregroundStyle(.secondary)
                                    Text(item.name)
                                        .foregroundStyle(.primary)
                                        .font(.body.weight(.medium))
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
                            Text(isPairing ? "Pairing…" : "Pair & Connect")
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
            .navigationTitle("Add Host")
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
            .onAppear { store.bonjourBrowser.start() }
            .onDisappear { store.bonjourBrowser.stop() }
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet { raw in
                    handleQRPayload(raw)
                }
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
        hostAddress = qr.hosts.first ?? ""
        portText = "\(qr.port)"
        pairingCode = qr.pairingCode
        Task {
            await pairWithCandidates(hosts: qr.hosts, port: qr.port, code: qr.pairingCode)
        }
    }

    private func pairManually() async {
        let host = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 47821
        let code = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        await pairWithCandidates(hosts: [host], port: port, code: code)
    }

    private func pairWithCandidates(hosts: [String], port: UInt16, code: String) async {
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

        var lastError: Error = AgentTransportError("Unable to reach host", kind: .closed)
        for address in candidates {
            statusText = "Pairing with \(address):\(port)…"
            do {
                let response = try await SanttyMobilePairingClient.pair(
                    host: address,
                    port: port,
                    pairingCode: code,
                    deviceName: deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                try store.addPairedHost(
                    response: response,
                    primaryAddress: address,
                    alternateAddresses: candidates,
                    port: port
                )
                dismiss()
                return
            } catch {
                lastError = error
            }
        }
        errorMessage = lastError.localizedDescription
    }
}
