import SanttyAgentClient
import SwiftUI
import UIKit

struct HostDetailView: View {
    @Environment(SanttyMobileAppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let hostID: UUID

    @State private var hostNameDraft = ""
    @State private var showAddEndpoint = false
    @State private var editingEndpoint: HostEndpoint?
    @State private var showRepairSheet = false
    @State private var testingEndpointID: UUID?
    @State private var endpointTestResults: [UUID: EndpointTestOutcome] = [:]

    private enum EndpointTestOutcome: Equatable {
        case reachable(latencyMs: Int)
        case failed(String)
    }

    private var host: SavedMobileHost? {
        store.host(for: hostID)
    }

    private var controller: HostConnectionController? {
        store.controllers[hostID]
    }

    var body: some View {
        Group {
            if let host {
                detailForm(for: host)
            } else {
                ContentUnavailableView(
                    "Host Removed",
                    systemImage: "desktopcomputer.trianglebadge.exclamationmark"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .mobileUnifiedCanvasBackground()
            }
        }
        .navigationTitle(host?.name ?? "Host")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let host {
                hostNameDraft = host.name
            }
        }
    }

    @ViewBuilder
    private func detailForm(for host: SavedMobileHost) -> some View {
        let bonjourMatch = store.bonjourBrowser.discoveredHost(forHostID: host.hostID)
        let enabledEndpoints = host.endpoints.filter(\.isEnabled)

        List {
            Group {
            // MARK: - Device Overview
            Section("Device") {
                LabeledContent("Name") {
                    TextField("Device Name", text: $hostNameDraft)
                        .multilineTextAlignment(.trailing)
                        .submitLabel(.done)
                        .onSubmit {
                            store.renameHost(host.id, name: hostNameDraft)
                        }
                        .onChange(of: hostNameDraft) { _, newValue in
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty, trimmed != host.name {
                                store.renameHost(host.id, name: trimmed)
                            }
                        }
                }

                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor(for: controller?.state))
                            .frame(width: 8, height: 8)
                        Text(controller?.state.label ?? "Disconnected")
                            .font(.subheadline)
                            .foregroundStyle(isError(controller?.state) ? .red : .secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }

                if let activeRoute = controller?.activeRoute {
                    LabeledContent("Active Route") {
                        Text(activeRoute.summaryText)
                            .font(.caption.monospaced())
                            .foregroundStyle(.green)
                            .multilineTextAlignment(.trailing)
                    }
                }

                LabeledContent("Host ID") {
                    if let hid = host.hostID, !hid.isEmpty {
                        Button {
                            UIPasteboard.general.string = hid
                        } label: {
                            HStack(spacing: 4) {
                                Text(String(hid.prefix(12)) + "…")
                                    .font(.caption.monospaced())
                                Image(systemName: "doc.on.doc")
                                    .font(.caption2)
                            }
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text("Binds on next connect")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        if controller?.state.isConnected == true {
                            controller?.reconnect()
                        } else {
                            controller?.connect()
                        }
                    } label: {
                        Label(
                            controller?.state.isConnected == true ? "Reconnect" : "Connect",
                            systemImage: "arrow.clockwise"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        showRepairSheet = true
                    } label: {
                        Label("Re-pair", systemImage: "qrcode")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(controller?.needsRepair == true ? .orange : .accentColor)
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }

            // MARK: - Routing Strategy
            Section {
                Picker("Selection", selection: Binding(
                    get: { host.routingPolicy.isAuto ? 0 : 1 },
                    set: { mode in
                        if mode == 0 {
                            store.setRoutingPolicy(.auto, forHostID: host.id)
                        } else if let first = enabledEndpoints.first {
                            store.setRoutingPolicy(.pinned(endpointID: first.id), forHostID: host.id)
                        }
                    }
                )) {
                    Text("Auto (LAN First)").tag(0)
                    Text("Pinned Route").tag(1)
                }
                .disabled(enabledEndpoints.isEmpty && host.routingPolicy.isAuto)

                if case let .pinned(pinnedID) = host.routingPolicy, !enabledEndpoints.isEmpty {
                    Picker("Pinned Route", selection: Binding(
                        get: { pinnedID },
                        set: { store.setRoutingPolicy(.pinned(endpointID: $0), forHostID: host.id) }
                    )) {
                        ForEach(enabledEndpoints) { ep in
                            Text("\(ep.label) · \(ep.displayAddress)").tag(ep.id)
                        }
                    }
                }

                Toggle(isOn: Binding(
                    get: { host.bonjourEnabled },
                    set: { store.setBonjourEnabled($0, forHostID: host.id) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("LAN Auto-Discovery (Bonjour)")
                        if let bonjourMatch {
                            Text("Detected on local network as \(bonjourMatch.name)")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else if store.networkMonitor.isCellularOnly {
                            Text("Paused on cellular; resumes automatically on Wi-Fi.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Automatically finds this host on LAN even if its IP changes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Toggle(isOn: Binding(
                    get: { host.autoSyncEndpoints },
                    set: { store.setAutoSyncEndpoints($0, forHostID: host.id) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Sync Host Addresses")
                        Text("Learns LAN and Tailscale addresses from this host whenever connected.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Routing")
            }

            // MARK: - Bound Connection Routes
            Section {
                if host.endpoints.isEmpty {
                    Text("No saved routes yet. Bonjour will be used on LAN, or add a route below.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(host.endpoints) { endpoint in
                        endpointRow(endpoint, host: host)
                    }
                }

                Button {
                    showAddEndpoint = true
                } label: {
                    Label("Add Connection Route", systemImage: "plus.circle.fill")
                }
            } header: {
                Text("Connection Routes")
            } footer: {
                Text("All routes share this device's paired token. Auto mode races LAN/Bonjour first, then Tailscale and custom routes after 350 ms.")
            }

            // MARK: - Danger Zone
            Section {
                Button(role: .destructive) {
                    store.removeHost(host.id)
                    dismiss()
                } label: {
                    HStack {
                        Spacer()
                        Text("Remove Paired Host")
                        Spacer()
                    }
                }
            }
            }
            .listRowBackground(MobileSurfaceStyle.cardBackground)
        }
        .mobileUnifiedListSurface()
        .sheet(isPresented: $showAddEndpoint) {
            EndpointEditorSheet(host: host, controller: controller, existingEndpoint: nil) { saved in
                store.upsertEndpoint(saved, inHostID: host.id)
            }
        }
        .sheet(item: $editingEndpoint) { endpoint in
            EndpointEditorSheet(host: host, controller: controller, existingEndpoint: endpoint) { saved in
                store.upsertEndpoint(saved, inHostID: host.id)
            }
        }
        .sheet(isPresented: $showRepairSheet) {
            AddHostSheet(repairingHost: host)
        }
    }

    @ViewBuilder
    private func endpointRow(_ endpoint: HostEndpoint, host: SavedMobileHost) -> some View {
        let isActive = controller?.activeRoute?.endpointID == endpoint.id && controller?.state.isConnected == true
        let isPinned = host.routingPolicy.pinnedEndpointID == endpoint.id
        let testOutcome = endpointTestResults[endpoint.id]

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: Self.symbol(for: endpoint.kind))
                    .foregroundStyle(isActive ? .green : (endpoint.isEnabled ? .primary : .secondary))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(endpoint.label)
                            .font(.body.weight(.medium))
                            .foregroundStyle(endpoint.isEnabled ? .primary : .secondary)

                        Text(endpoint.source == .discovered ? "Auto" : "Manual")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.18), in: Capsule())
                            .foregroundStyle(.secondary)

                        if isActive {
                            Text("Active")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.2), in: Capsule())
                                .foregroundStyle(.green)
                        } else if isPinned {
                            Text("Pinned")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.2), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    Text(endpoint.displayAddress)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let testOutcome {
                        switch testOutcome {
                        case let .reachable(ms):
                            Text("Reachable · \(ms) ms")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        case let .failed(msg):
                            Text(msg)
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        }
                    } else if !endpoint.transport.isSupportedNow {
                        Text("Reserved for future transport support")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if testingEndpointID == endpoint.id {
                    ProgressView()
                        .controlSize(.small)
                }

                Toggle("", isOn: Binding(
                    get: { endpoint.isEnabled },
                    set: { store.setEndpointEnabled(endpoint.id, enabled: $0, inHostID: host.id) }
                ))
                .labelsHidden()
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            editingEndpoint = endpoint
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                store.removeEndpoint(endpoint.id, fromHostID: host.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }

            if endpoint.transport.isSupportedNow {
                Button {
                    Task { await runEndpointTest(endpoint) }
                } label: {
                    Label("Test", systemImage: "bolt.horizontal")
                }
                .tint(.blue)
            }
        }
        .contextMenu {
            Button {
                editingEndpoint = endpoint
            } label: {
                Label("Edit Route", systemImage: "pencil")
            }

            if endpoint.transport.isSupportedNow {
                Button {
                    Task { await runEndpointTest(endpoint) }
                } label: {
                    Label("Test Connection", systemImage: "bolt.horizontal")
                }
            }

            if endpoint.isEnabled {
                if isPinned {
                    Button {
                        store.setRoutingPolicy(.auto, forHostID: host.id)
                    } label: {
                        Label("Use Auto Routing", systemImage: "sparkles")
                    }
                } else {
                    Button {
                        store.setRoutingPolicy(.pinned(endpointID: endpoint.id), forHostID: host.id)
                    } label: {
                        Label("Pin This Route", systemImage: "pin")
                    }
                }
            }

            Button(role: .destructive) {
                store.removeEndpoint(endpoint.id, fromHostID: host.id)
            } label: {
                Label("Delete Route", systemImage: "trash")
            }
        }
    }

    private func runEndpointTest(_ endpoint: HostEndpoint) async {
        guard let controller else { return }
        testingEndpointID = endpoint.id
        defer { testingEndpointID = nil }
        let result = await controller.testEndpoint(endpoint)
        switch result {
        case let .success(route):
            endpointTestResults[endpoint.id] = .reachable(latencyMs: route.latencyMs ?? 1)
        case let .failure(error):
            endpointTestResults[endpoint.id] = .failed(error.localizedDescription)
        }
    }

    private func statusColor(for state: HostConnectionController.ConnectionState?) -> Color {
        switch state {
        case .connected: .green
        case .connecting: .orange
        case .error: .red
        case .disconnected, nil: .secondary
        }
    }

    private func isError(_ state: HostConnectionController.ConnectionState?) -> Bool {
        if case .error = state { return true }
        return false
    }

    static func symbol(for kind: MobileEndpointKind) -> String {
        switch kind {
        case .lan: "wifi"
        case .tailscale: "network"
        case .custom: "globe"
        case .tunnel: "arrow.triangle.branch"
        case .relay: "cloud"
        }
    }
}

// MARK: - Add / Edit Connection Route Sheet

private struct EndpointEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let host: SavedMobileHost
    let controller: HostConnectionController?
    let existingEndpoint: HostEndpoint?
    let onSave: (HostEndpoint) -> Void

    @State private var kind: MobileEndpointKind = .lan
    @State private var label: String = ""
    @State private var hostText: String = ""
    @State private var portText: String = "47821"
    @State private var useTLS: Bool = false
    @State private var pathText: String = "/ws"
    @State private var tunnelURL: String = ""
    @State private var tunnelProvider: String = ""
    @State private var relayURL: String = ""
    @State private var relayHostID: String = ""
    @State private var relayClientToken: String = ""

    @State private var isTesting = false
    @State private var testStatus: (ok: Bool, message: String)?

    private var canSave: Bool {
        switch kind {
        case .lan, .tailscale, .custom:
            let trimmedHost = hostText.trimmingCharacters(in: .whitespacesAndNewlines)
            let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            return !trimmedHost.isEmpty && port >= 1
        case .tunnel:
            let trimmed = tunnelURL.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && HostEndpointTransport.tunnel(url: trimmed).webSocketURL != nil
        case .relay:
            let url = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let rid = effectiveRelayHostID
            return RelayURLBuilder.clientConnectURL(baseURL: url, relayHostID: rid) != nil
        }
    }

    private var effectiveRelayHostID: String {
        let draft = relayHostID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !draft.isEmpty { return draft }
        return (host.relayHostID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var relayValidationMessage: String? {
        guard kind == .relay else { return nil }
        let url = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty {
            return "Enter your santty-relay server URL (e.g. https://relay.example.com)."
        }
        if RelayURLBuilder.normalizeBaseURL(url) == nil {
            return "Relay URL is invalid."
        }
        let rid = effectiveRelayHostID
        if rid.isEmpty {
            return "Enter the 32-character hex Relay Host ID shown in Santty → Settings → Mobile on your host."
        }
        if rid.count != 32 || !rid.unicodeScalars.allSatisfy({
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }) {
            return "Relay Host ID must be exactly 32 hex characters (currently \(rid.count)). Do not paste the Host Token here."
        }
        if (host.hostPubKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            return "This host has not synced its E2E public key yet. Reconnect once over LAN/Tailscale or re-pair with a fresh QR code."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Route Type") {
                    Picker("Type", selection: $kind) {
                        Text("LAN (Local IP / .local)").tag(MobileEndpointKind.lan)
                        Text("Tailscale (IP / MagicDNS)").tag(MobileEndpointKind.tailscale)
                        Text("Custom Direct (Domain / Proxy)").tag(MobileEndpointKind.custom)
                        Text("Tunnel (WSS URL)").tag(MobileEndpointKind.tunnel)
                        Text("Self-Hosted Relay (E2E)").tag(MobileEndpointKind.relay)
                    }
                    .onChange(of: kind) { _, newKind in
                        testStatus = nil
                        if newKind == .custom && !useTLS && portText == "47821" {
                            // Keep default port unless user changes it.
                        }
                    }

                    LabeledContent("Label") {
                        TextField(HostEndpoint.defaultLabel(for: kind), text: $label)
                            .multilineTextAlignment(.trailing)
                    }
                }

                switch kind {
                case .lan, .tailscale, .custom:
                    Section("WebSocket Address") {
                        LabeledContent("Host") {
                            TextField(hostPlaceholder, text: $hostText)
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
                        Toggle("Use TLS (wss://)", isOn: $useTLS)
                            .onChange(of: useTLS) { _, enabled in
                                if enabled && portText == "47821" {
                                    portText = "443"
                                } else if !enabled && portText == "443" {
                                    portText = "47821"
                                }
                            }
                        LabeledContent("Path") {
                            TextField("/ws", text: $pathText)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.body.monospaced())
                        }
                    }

                case .tunnel:
                    Section {
                        LabeledContent("Tunnel URL") {
                            TextField("wss://mac.example.com/ws", text: $tunnelURL)
                                .multilineTextAlignment(.trailing)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        LabeledContent("Provider") {
                            TextField("Cloudflare / Tailscale Serve", text: $tunnelProvider)
                                .multilineTextAlignment(.trailing)
                        }
                    } header: {
                        Text("Tunnel Endpoint")
                    } footer: {
                        Text("Supports any HTTPS/WSS tunnel (such as Cloudflare Tunnel, Tailscale Serve, or FRP) forwarding to santtyd's WebSocket gateway.")
                    }

                case .relay:
                    Section {
                        LabeledContent("Relay URL") {
                            TextField("https://relay.example.com", text: $relayURL)
                                .multilineTextAlignment(.trailing)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        LabeledContent("Relay Host ID") {
                            TextField(host.relayHostID ?? "32-char hex ID", text: $relayHostID)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.caption.monospaced())
                        }
                        LabeledContent("Client Token") {
                            SecureField("Optional", text: $relayClientToken)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    } header: {
                        Text("Self-Hosted Relay (E2E Encrypted)")
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            if let validationMessage = relayValidationMessage {
                                Text(validationMessage)
                                    .foregroundStyle(.orange)
                            }
                            Text("Routes over standard HTTPS/WSS through your santty-relay server with end-to-end encryption verified against this host's pinned Ed25519 key.")
                        }
                    }
                }

                if let controller {
                    Section {
                        Button {
                            Task { await testDraft(controller: controller) }
                        } label: {
                            HStack {
                                if isTesting {
                                    ProgressView()
                                        .controlSize(.small)
                                        .padding(.trailing, 4)
                                }
                                Text(isTesting ? "Testing…" : "Test Connection")
                            }
                        }
                        .disabled(!canSave || isTesting)

                        if let testStatus {
                            Text(testStatus.message)
                                .font(.footnote)
                                .foregroundStyle(testStatus.ok ? .green : .red)
                        }
                    }
                }
            }
            .navigationTitle(existingEndpoint == nil ? "Add Route" : "Edit Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let built = buildEndpoint() {
                            onSave(built)
                            dismiss()
                        }
                    }
                    .disabled(!canSave)
                }
            }
            .onAppear {
                populateFromExisting()
            }
        }
    }

    private var hostPlaceholder: String {
        switch kind {
        case .lan: "192.168.1.10 or mac.local"
        case .tailscale: "100.x.y.z or mac.tailnet.ts.net"
        case .custom: "santty.example.com"
        case .tunnel, .relay: ""
        }
    }

    private func populateFromExisting() {
        guard let ep = existingEndpoint else { return }
        kind = ep.kind
        label = ep.label
        switch ep.transport {
        case let .webSocket(h, p, tls, path):
            hostText = h
            portText = "\(p)"
            useTLS = tls
            pathText = path
        case let .tunnel(url, provider, _):
            tunnelURL = url
            tunnelProvider = provider ?? ""
        case let .relay(url, rid, tokenRef):
            relayURL = url
            relayHostID = rid
            relayClientToken = tokenRef ?? ""
        }
    }

    private func buildEndpoint() -> HostEndpoint? {
        let endpointID = existingEndpoint?.id ?? UUID()
        let isEnabled = existingEndpoint?.isEnabled ?? true
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)

        switch kind {
        case .lan, .tailscale, .custom:
            let trimmedHost = hostText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty,
                  let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  port >= 1 else { return nil }
            let normalizedPath = SanttyMobilePairingClient.normalizedWebSocketPath(pathText)
            return HostEndpoint(
                id: endpointID,
                label: trimmedLabel.isEmpty ? HostEndpoint.defaultLabel(for: kind) : trimmedLabel,
                kind: kind,
                transport: .webSocket(host: trimmedHost, port: port, useTLS: useTLS, path: normalizedPath),
                source: .manual,
                isEnabled: isEnabled,
                lastSucceededAt: existingEndpoint?.lastSucceededAt
            )

        case .tunnel:
            let trimmedURL = tunnelURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedURL.isEmpty else { return nil }
            let provider = tunnelProvider.trimmingCharacters(in: .whitespacesAndNewlines)
            return HostEndpoint(
                id: endpointID,
                label: trimmedLabel.isEmpty ? (provider.isEmpty ? "Tunnel" : provider) : trimmedLabel,
                kind: .tunnel,
                transport: .tunnel(url: trimmedURL, provider: provider.isEmpty ? nil : provider),
                source: .manual,
                isEnabled: isEnabled,
                lastSucceededAt: existingEndpoint?.lastSucceededAt
            )

        case .relay:
            guard let normalizedURL = RelayURLBuilder.normalizeBaseURL(relayURL) else { return nil }
            let rid = effectiveRelayHostID
            guard rid.count == 32 else { return nil }
            let cleanToken = relayClientToken.trimmingCharacters(in: .whitespacesAndNewlines)
            return HostEndpoint(
                id: endpointID,
                label: trimmedLabel.isEmpty ? "Relay" : trimmedLabel,
                kind: .relay,
                transport: .relay(
                    relayURL: normalizedURL,
                    hostID: rid,
                    relayTokenRef: cleanToken.isEmpty ? nil : cleanToken
                ),
                source: .manual,
                isEnabled: isEnabled,
                lastSucceededAt: existingEndpoint?.lastSucceededAt
            )
        }
    }

    private func testDraft(controller: HostConnectionController) async {
        guard let draft = buildEndpoint() else { return }
        isTesting = true
        testStatus = nil
        defer { isTesting = false }
        let result = await controller.testEndpoint(draft)
        switch result {
        case let .success(route):
            let latency = route.latencyMs.map { "\($0) ms" } ?? "ok"
            testStatus = (true, "Reachable (\(latency)) — Host identity verified.")
        case let .failure(error):
            testStatus = (false, error.localizedDescription)
        }
    }
}
