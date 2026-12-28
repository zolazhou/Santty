import Foundation
import SanttyAgentClient
import SanttyAgentRuntime
import XCTest

final class RelayTunnelTests: XCTestCase {
    func testTunnelFrameRoundTripAndValidation() throws {
        let original = RelayTunnelFrame.data(streamID: 42, payload: Data("opaque-e2e-ciphertext".utf8))
        let encoded = original.encoded()
        XCTAssertEqual(encoded.count, 10 + 21)
        let decoded = try RelayTunnelFrame.decode(encoded, maxPayloadBytes: 1024)
        XCTAssertEqual(decoded, original)

        let closeFrame = RelayTunnelFrame.close(streamID: 7, code: RelayCloseCode.tooManyStreams, reason: "busy")
        let decodedClose = try RelayTunnelFrame.decode(closeFrame.encoded(), maxPayloadBytes: 1024)
        XCTAssertEqual(decodedClose.parseClose().code, RelayCloseCode.tooManyStreams)
        XCTAssertEqual(decodedClose.parseClose().reason, "busy")

        XCTAssertThrowsError(try RelayTunnelFrame.decode(encoded, maxPayloadBytes: 4))
        XCTAssertThrowsError(try RelayTunnelFrame.decode(encoded.prefix(9), maxPayloadBytes: 1024))
    }

    func testRelayURLNormalization() {
        XCTAssertEqual(
            RelayURLBuilder.hostConnectURL(baseURL: "https://relay.example.com/")?.absoluteString,
            "wss://relay.example.com/v1/host/connect"
        )
        XCTAssertEqual(
            RelayURLBuilder.hostConnectURL(baseURL: "http://127.0.0.1:8080")?.absoluteString,
            "ws://127.0.0.1:8080/v1/host/connect"
        )
        let fakeID = "0123456789abcdef0123456789abcdef"
        XCTAssertEqual(
            RelayURLBuilder.clientConnectURL(baseURL: "relay.example.com:8443", relayHostID: fakeID, mode: "pair")?.absoluteString,
            "wss://relay.example.com:8443/v1/hosts/\(fakeID)/ws?mode=pair"
        )
    }

    #if canImport(CryptoKit) && !os(Linux)
    func testE2EHandshakeCompressionMITMAndReplayProtection() throws {
        let hostIdentity = RelayHostIdentity()
        let wrongIdentity = RelayHostIdentity()

        let clientHS = RelayE2EClientHandshake(modePair: false, supportsDeflate: true)
        let serverRes = try RelayE2EServerHandshake.respond(
            clientHelloBytes: clientHS.clientHelloBytes,
            identity: hostIdentity,
            allowDeflate: true
        )

        // Wrong pinned public key must fail verification (MITM protection)
        XCTAssertThrowsError(
            try clientHS.complete(
                serverHelloBytes: serverRes.serverHelloBytes,
                expectedHostPubKeyBase64URL: wrongIdentity.publicKeyBase64URL
            )
        )

        let clientCipher = try clientHS.complete(
            serverHelloBytes: serverRes.serverHelloBytes,
            expectedHostPubKeyBase64URL: hostIdentity.publicKeyBase64URL
        )
        let serverCipher = serverRes.cipher
        XCTAssertTrue(clientCipher.deflateEnabled)
        XCTAssertTrue(serverCipher.deflateEnabled)

        // Small frame roundtrip C2S
        let smallPayload = Data("{\"jsonrpc\":\"2.0\",\"method\":\"daemon.info\"}".utf8)
        let sealedSmall = try clientCipher.seal(RelayE2EInnerFrame(kind: .appText, payload: smallPayload))
        let openedSmall = try serverCipher.open(sealedSmall)
        XCTAssertEqual(openedSmall.kind, .appText)
        XCTAssertEqual(openedSmall.payload, smallPayload)

        // Replaying the same frame must be rejected (strict monotonic counter)
        XCTAssertThrowsError(try serverCipher.open(sealedSmall))

        // Large repetitive terminal output S2C (exercises RFC 1951 deflate compression inside AEAD)
        let largeOutput = Data(String(repeating: "Swift 6 build log line with ANSI \u{1b}[32mok\u{1b}[0m\r\n", count: 400).utf8)
        let sealedLarge = try serverCipher.seal(RelayE2EInnerFrame(kind: .appBinary, payload: largeOutput))
        XCTAssertLessThan(sealedLarge.count, largeOutput.count / 4, "Expected deflate compression to shrink repetitive terminal output")
        let openedLarge = try clientCipher.open(sealedLarge)
        XCTAssertEqual(openedLarge.kind, .appBinary)
        XCTAssertEqual(openedLarge.payload, largeOutput)
    }

    func testLiveCrossLanguageSwiftAndRustSanttyRelayEndToEnd() async throws {
        guard let relayBinaryURL = Self.locateSanttyRelayBinary() else {
            throw XCTSkip("SanttyRelay/target/debug/santty-relay binary not built; run `cargo build` in SanttyRelay/ first.")
        }

        let relayPort = try Self.pickUnusedLocalPort()
        let relayToken = "sr_test_host_secret_12345"
        let relayClientToken = "sr_test_client_secret_67890"

        // 1. Launch real Rust santty-relay process
        let relayProc = Process()
        relayProc.executableURL = relayBinaryURL
        relayProc.arguments = [
            "--listen", "127.0.0.1:\(relayPort)",
            "--host-tokens", relayToken,
            "--client-tokens", relayClientToken,
            "--require-client-token",
            "--rate-limit-per-min", "0",
        ]
        let stderrPipe = Pipe()
        relayProc.standardError = stderrPipe
        try relayProc.run()
        defer {
            if relayProc.isRunning {
                relayProc.terminate()
                relayProc.waitUntilExit()
            }
        }

        let relayBaseURL = "http://127.0.0.1:\(relayPort)"
        try await Self.waitForRelayHealth(baseURL: relayBaseURL)

        // 2. Start isolated SanttyDaemonServer with Mobile Gateway + Self-Hosted Relay enabled
        let tempDir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("santty-rly-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let socketPath = tempDir.appendingPathComponent("d.sock").path
        let server = SanttyDaemonServer(
            socketPath: socketPath,
            manager: AgentRuntimeManager(),
            mobileConfigURL: tempDir.appendingPathComponent("mobile-server.json")
        )
        try await server.start()
        defer { Task { await server.stop() } }

        let mobilePort = try Self.pickUnusedLocalPort()
        _ = try await server.configureMobileServer(
            MobileServerConfigureParams(
                enabled: true,
                bindHost: "127.0.0.1",
                port: mobilePort,
                relayEnabled: true,
                relayURL: relayBaseURL,
                relayHostToken: relayToken,
                relayClientToken: relayClientToken
            )
        )

        // 3. Wait for santtyd's MobileRelayClient to authenticate Ed25519 challenge against Rust santty-relay
        var connectedStatus: MobileServerStatus?
        for _ in 0..<50 {
            let st = await server.mobileStatus()
            if st.relay?.state == "connected" {
                connectedStatus = st
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let status = try XCTUnwrap(connectedStatus, "santtyd did not connect to Rust santty-relay in time")
        let hostPubKey = try XCTUnwrap(status.hostPubKey)
        let relayHostID = try XCTUnwrap(status.relayHostID)
        XCTAssertEqual(relayHostID.count, 32)

        // 4. Create pairing code and verify QR payload advertises the .relay endpoint
        let pairResult = try await server.createMobilePairing()
        XCTAssertEqual(pairResult.payload.hostPubKey, hostPubKey)
        XCTAssertEqual(pairResult.payload.relayHostID, relayHostID)
        let relayHint = try XCTUnwrap(pairResult.payload.endpoints?.first(where: { $0.kind == .relay }))
        XCTAssertEqual(relayHint.relayURL, relayBaseURL)
        XCTAssertEqual(relayHint.relayHostID, relayHostID)
        XCTAssertEqual(relayHint.relayToken, relayClientToken)

        // 5. Perform E2E-encrypted pairing OVER Rust santty-relay
        let pairResp = try await RelayWebSocketDaemonConnection.pairOverRelay(
            relayURL: relayBaseURL,
            relayHostID: relayHostID,
            hostPubKey: hostPubKey,
            relayToken: relayClientToken,
            pairingCode: pairResult.payload.pairingCode,
            deviceName: "Relay Test iPhone"
        )
        XCTAssertFalse(pairResp.token.isEmpty)
        XCTAssertEqual(pairResp.hostID, status.hostID)
        XCTAssertEqual(pairResp.hostPubKey, hostPubKey)
        XCTAssertEqual(pairResp.relayHostID, relayHostID)

        // 6. Connect full SanttyDaemonClient over Rust santty-relay and execute JSON-RPC calls
        let client = SanttyDaemonClient(
            relayURL: relayBaseURL,
            relayHostID: relayHostID,
            hostPubKey: hostPubKey,
            bearerToken: pairResp.token,
            relayToken: relayClientToken,
            displayName: "Relay E2E Test"
        )
        defer { Task { await client.disconnect() } }

        let daemonInfo = try await client.daemonInfo()
        XCTAssertEqual(daemonInfo.hostID, status.hostID)

        let endpoints = try await client.mobileEndpoints()
        XCTAssertEqual(endpoints.hostID, status.hostID)
        XCTAssertEqual(endpoints.hostPubKey, hostPubKey)
        XCTAssertEqual(endpoints.relayHostID, relayHostID)
        XCTAssertTrue(endpoints.endpoints.contains(where: { $0.kind == .relay && $0.relayHostID == relayHostID }))

        // 7. Verify MITM protection: connecting with a different pinned hostPubKey must fail
        let wrongKeyClient = SanttyDaemonClient(
            relayURL: relayBaseURL,
            relayHostID: relayHostID,
            hostPubKey: RelayHostIdentity().publicKeyBase64URL,
            bearerToken: pairResp.token,
            relayToken: relayClientToken,
            helloTimeout: .seconds(4)
        )
        defer { Task { await wrongKeyClient.disconnect() } }
        do {
            _ = try await wrongKeyClient.daemonInfo()
            XCTFail("Expected MITM key mismatch to fail")
        } catch {
            // Expected
        }

        // 8. Verify invalid device Bearer token inside E2E channel fails cleanly
        let badTokenClient = SanttyDaemonClient(
            relayURL: relayBaseURL,
            relayHostID: relayHostID,
            hostPubKey: hostPubKey,
            bearerToken: "invalid-device-token",
            relayToken: relayClientToken,
            helloTimeout: .seconds(4)
        )
        defer { Task { await badTokenClient.disconnect() } }
        do {
            _ = try await badTokenClient.daemonInfo()
            XCTFail("Expected invalid bearer token to fail")
        } catch {
            // Expected
        }
    }

    private static func locateSanttyRelayBinary() -> URL? {
        // Packages/SanttyAgentRuntime/Tests/SanttyAgentRuntimeTests/RelayTunnelTests.swift -> repo root
        let fileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = fileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            repoRoot.appendingPathComponent("target/debug/santty-relay"),
            repoRoot.appendingPathComponent("target/release/santty-relay"),
            repoRoot.appendingPathComponent("SanttyRelay/target/debug/santty-relay"),
            repoRoot.appendingPathComponent("SanttyRelay/target/release/santty-relay"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func pickUnusedLocalPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return UInt16(bigEndian: bound.sin_port)
    }

    private static func waitForRelayHealth(baseURL: String) async throws {
        let url = URL(string: "\(baseURL)/health")!
        for _ in 0..<40 {
            if let (_, resp) = try? await URLSession.shared.data(from: url),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Timed out waiting for santty-relay /health")
    }
    #endif
}
