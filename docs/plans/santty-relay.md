# Santty Self-Hosted Relay (`santty-relay`) Design Plan

## 1. Background & Goals

`SanttyiOS` connects to `santtyd` (macOS / Linux) over a single HTTP + WebSocket gateway (`MobileWebSocketServer`). While LAN (Bonjour) is fast locally, Tailscale frequently degrades on cellular, campus, or corporate networks in Mainland China due to symmetric NAT fallback to overseas DERP servers, carrier UDP QoS throttling, and iOS VPN slot conflicts with daily proxy apps.

**Goals:**
1. Provide a **built-in, low-latency self-hosted Relay** (`santty-relay`) optimized for domestic China cloud servers (standard HTTPS/WSS on port `443` or custom TLS ports, reverse-proxy friendly, low memory, optional frame compression for small 3–5 Mbps bandwidth VPS plans).
2. Keep `santty-relay` **100% Zero-Knowledge**: all pairing codes, Bearer device tokens, JSON-RPC payloads, and `HerdrBridgeFrame` terminal/agent streams are **end-to-end encrypted (Ed25519 + X25519 + ChaCha20-Poly1305)** between `SanttyiOS` and `santtyd`.
3. Keep self-hosting effortless for any Santty user: **single static Rust binary**, **zero database**, Docker / Compose / Caddy ready, token-protected against unauthorized bandwidth abuse.
4. Keep `SanttyiOS` and `santtyd` free of heavy third-party FFI stacks (e.g., Iroh/UniFFI) and preserve Santty's existing `SanttyDaemonBinaryStream` and `HostEndpointRouter` abstractions.

---

## 2. Why Custom Rust `santty-relay` (vs. T3 Connect / Iroh)

- **vs. T3 Connect (`cloudflared` + Cloudflare Workers):** T3 Connect outsources the data plane to `cloudflared` (outbound TCP/UDP 7844, QUIC stalls requiring HTTP/2 fallback watchdogs, and Cloudflare Anycast routing issues in Mainland China). Replacing the data plane with a self-hosted domestic WSS relay directly solves latency and firewall traversal.
- **vs. `n0-computer/iroh`:** Iroh uses QUIC-over-WebSocket when UDP is blocked (double transport overhead), lacks prebuilt Swift Static Linux bindings for musl `santtyd`, and adds ~10–15 MB of Rust FFI bloat to iOS/macOS bundles. Because Santty already speaks WebSocket over a single endpoint, direct `WSS → santty-relay → WSS` with an in-band E2E layer is simpler, faster on relay paths, and keeps clients pure Swift.

---

## 3. Architecture Overview

```text
[santtyd (macOS / Linux)]                     [santty-relay (Rust · Self-Hosted VPS)]                  [SanttyiOS]
  │                                                      │                                                 │
  │ 1. Outbound WSS /v1/host/connect                     │                                                 │
  │    (Bearer relay_token + Ed25519 challenge-response) │                                                 │
  │─────────────────────────────────────────────────────▶│ In-memory DashMap<relayHostID, HostSession>     │
  │                                                      │                                                 │
  │                                                      │ 2. Client WSS /v1/hosts/{relayHostID}/ws        │
  │                                                      │    (?mode=ws | ?mode=pair)                      │
  │                                                      │◀────────────────────────────────────────────────│
  │                                                      │                                                 │
  │ 3. Multiplexed 10-byte Binary Tunnel Frames          │                                                 │
  │    (OPEN / OPEN_ACK / DATA / CREDIT / CLOSE)         │                                                 │
  │◀═════════════════════════════════════════════════════│════════════════════════════════════════════════▶│
  │                                                      │                                                 │
  │ 4. In-band E2E Handshake (1-RTT X25519 + Ed25519)    │  Relay forwards opaque ciphertext frames only   │
  │◀━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━▶│
  │ 5. Encrypted App Frames (Pair / Bearer Auth / JSON-RPC Text / HerdrBridgeFrame Binary)                 │
```

---

## 4. Host Identity & Relay Authentication (Stateless, Zero-DB)

1. **Persistent Ed25519 Identity (`santtyd`)**:
   - Stored in `~/.santty/run/mobile-server.json` (`0600`) as `hostIdentitySeed` (32 bytes, base64url no-pad).
   - `hostPubKey`: 32-byte raw Ed25519 public key (base64url no-pad, 43 chars).
   - `relayHostID`: lowercase hex of the first 16 bytes (32 hex chars) of:
     ```text
     SHA-256("santty-relay-host-id-v1:" || hostPubKey_bytes)
     ```
   - Because `relayHostID` is cryptographically bound to `hostPubKey`, `santty-relay` needs **no database** and no third party can hijack a host's ID.

2. **Relay Access Control (Anti-Abuse for Paid Cloud Bandwidth)**:
   - `host_tokens` (`SANTTY_RELAY_TOKEN`, comma-separated): required on `GET /v1/host/connect` via `Authorization: Bearer <token>` (constant-time match). Prevents strangers from using your server as a free relay.
   - `client_tokens` (`SANTTY_RELAY_CLIENT_TOKENS`, optional): if set, clients must pass `X-Santty-Relay-Token: <token>` (or `Authorization: Bearer <token>`); any valid `host_token` is also accepted if `client_tokens` is unset and `require_client_token=true`.
   - `host_allowlist` (`SANTTY_RELAY_HOST_ALLOWLIST`, optional): restricts registration to specific `relayHostID` or base64url `hostPubKey` values.
   - Per-IP connection rate limit, `max_hosts`, `max_clients_per_host`, `max_frame_bytes` (default 4 MiB), and per-stream `CREDIT` backpressure.

3. **Host WebSocket Handshake (`GET /v1/host/connect`)**:
   - Step 1 (Relay → Host, JSON Text):
     ```json
     {"type":"challenge","protocolVersion":1,"nonce":"<32B base64url>","serverTimeMs":1766310000000}
     ```
   - Step 2 (Host → Relay, JSON Text):
     ```json
     {"type":"auth","protocolVersion":1,"hostPubKey":"<32B base64url>","signature":"<64B base64url>","hostName":"MacBook Pro","maxConcurrentStreams":64}
     ```
     Signature input:
     ```text
     "santty-relay-host-auth-v1\n" || nonce_bytes (32B) || hostPubKey_bytes (32B) || serverTimeMs (8B big-endian u64)
     ```
   - Step 3 (Relay → Host, JSON Text):
     Relay verifies signature, derives `relayHostID`, replaces any stale session for the same `relayHostID` (closing the old socket with reason `"superseded"`), and replies:
     ```json
     {"type":"ready","relayHostId":"<32 hex>","heartbeatIntervalMs":20000,"maxFrameBytes":4194304,"initialStreamWindowBytes":2097152}
     ```
   - After `ready`, the connection switches exclusively to **Binary Tunnel Frames**.

---

## 5. Multiplexed Tunnel Wire Protocol (v1)

### 5.1 Host ↔ Relay Leg (Binary WebSocket Frames)

Every binary WebSocket message carries a **10-byte little-endian header**:

```text
Offset  Size  Field
0       1     version    = 0x01
1       1     kind       (u8)
2       4     stream_id  (u32 LE; 0 = tunnel control, >= 1 = client stream)
6       4     length     (u32 LE; exact payload byte count, <= maxFrameBytes)
10      N     payload    (length bytes)
```

| `kind` | Name | Direction | `stream_id` | Payload |
| :--- | :--- | :--- | :--- | :--- |
| `0x01` | `OPEN` | Relay → Host | `>= 1` | UTF-8 JSON `{"mode":"ws"\|"pair"}` |
| `0x02` | `OPEN_ACK` | Host → Relay | `>= 1` | Optional 4B `u32 LE` initial stream receive window (defaults to `initialStreamWindowBytes`) |
| `0x03` | `DATA` | Bidirectional | `>= 1` | Opaque client binary frame payload |
| `0x04` | `CREDIT` | Bidirectional | `>= 1` | 4B `u32 LE` additional bytes granted to peer for this stream |
| `0x05` | `CLOSE` | Bidirectional | `>= 1` | 2B `u16 LE` close code + optional UTF-8 reason |
| `0x06` | `PING` | Bidirectional | `0` | Optional 8B opaque payload |
| `0x07` | `PONG` | Bidirectional | `0` | Echo of `PING` payload |
| `0x08` | `ERROR` | Relay → Host | `0` | 2B `u16 LE` error code + UTF-8 message |

**Flow Control (`CREDIT`) Rules:**
- Each direction starts with `initialStreamWindowBytes` (default **2 MiB**).
- Sending a `DATA` frame consumes `payload.len()` bytes of send credit.
- Relay buffers per-stream outbound frames in a bounded queue (default 2 MiB); as frames are flushed to the client socket, Relay sends `CREDIT` back to the Host (batched when consumed >= 256 KiB).
- A slow or stalled mobile client only exhausts its own `stream_id` window and never blocks other streams or grows Relay memory unboundedly.

### 5.2 Client ↔ Relay Leg (`GET /v1/hosts/{relayHostID}/ws`)

- Query param: `?mode=ws` (default) or `?mode=pair`.
- If the host is offline, Relay responds `503 Service Unavailable` (`{"error":"host_offline"}`) before upgrading.
- After HTTP 101 upgrade:
  1. Relay allocates a unique non-zero `stream_id` and sends `OPEN` to the Host.
  2. Relay awaits `OPEN_ACK` (timeout: 10s). If the Host responds with `CLOSE` or times out, Relay closes the client WebSocket with an appropriate close code (`4004` host offline / `4008` open timeout / `4029` too many streams).
  3. Once open, every client WebSocket **Binary** frame is forwarded to the Host as `DATA(stream_id, bytes)`, and every Host `DATA(stream_id, bytes)` is forwarded to the client as a WebSocket **Binary** frame.

---

## 6. End-to-End Encryption Protocol (Client ↔ Host, Inside `DATA`)

All bytes inside `DATA` frames are opaque to `santty-relay` and follow a 1-byte outer discriminator:

### 6.1 `0x01` `CLIENT_HELLO` (Client → Host, 67 bytes)
```text
[0]      0x01
[1]      protocol_version = 0x01
[2]      flags (bit 0: supports_deflate, bit 1: mode_pair)
[3..35]  client_eph_pub (32B X25519 public key)
[35..67] client_nonce   (32B CSPRNG)
```

### 6.2 `0x02` `SERVER_HELLO` (Host → Client, 131 bytes)
```text
[0]       0x02
[1]       protocol_version = 0x01
[2]       flags (bit 0: enable_deflate)
[3..35]   server_eph_pub (32B X25519 public key)
[35..67]  server_nonce   (32B CSPRNG)
[67..131] signature      (64B Ed25519 signature by hostIdentityKey)
```
Transcript hash:
```text
transcript = SHA-256("santty-e2e-v1" || client_hello[0..67] || server_hello[0..67] || hostPubKey[0..32])
signature  = Ed25519.Sign(host_sk, transcript)
```
Client MUST verify `signature` against the pinned `hostPubKey` obtained during pairing (QR code / manual entry). Any mismatch aborts the connection immediately.

### 6.3 Session Key Derivation
```text
shared_secret = X25519(my_eph_sk, peer_eph_pub)
prk           = HKDF-SHA256-Extract(salt = transcript, ikm = shared_secret)
c2s_key       = HKDF-SHA256-Expand(prk, info = "santty-e2e-v1-c2s-key", len = 32)
s2c_key       = HKDF-SHA256-Expand(prk, info = "santty-e2e-v1-s2c-key", len = 32)
```
Cipher: **ChaCha20-Poly1305** (`CryptoKit.ChaChaPoly` on Apple, `swift-crypto` on Linux).
Nonce (12 bytes): `[0x00, 0x00, 0x00, 0x00] || counter_u64_le` (strictly monotonic `0, 1, 2, ...`, independent per direction).

### 6.4 `0x03` `ENCRYPTED_FRAME` (Bidirectional)
```text
[0]     0x03
[1..9]  counter (u64 LE; MUST equal expected receive counter)
[9..]   ChaCha20-Poly1305.Seal(key, nonce, aad = frame[0..9], plaintext = inner_frame)
```
`inner_frame` layout:
```text
[0]   inner_kind
[1]   inner_flags (bit 0 = raw RFC 1951 deflate compressed)
[2..] payload
```
| `inner_kind` | Meaning |
| :--- | :--- |
| `0x01` | `AUTH_REQUEST`: JSON `{"token":"<bearer>"}` |
| `0x02` | `AUTH_OK`: JSON `{"deviceId":"...","hostId":"...","protocolVersion":...}` |
| `0x03` | `AUTH_ERROR`: JSON `{"message":"..."}` |
| `0x04` | `PAIR_REQUEST`: JSON `MobilePairRequest` |
| `0x05` | `PAIR_RESPONSE`: JSON `MobilePairResponse` |
| `0x06` | `PAIR_ERROR`: JSON `{"status":401,"message":"..."}` |
| `0x10` | `APP_TEXT`: UTF-8 Santty JSON-RPC line |
| `0x11` | `APP_BINARY`: Raw `HerdrBridgeFrame` bytes |
| `0x12` | `APP_PING` |
| `0x13` | `APP_PONG` |

---

## 7. Integration Plan Across Santty Components

### Milestone 1: Rust `SanttyRelay/` Server (In-Repo Crate)
- Crate path: `SanttyRelay/` (independent of Tuist/Swift manifests).
- Stack: `tokio`, `axum` (WS), `dashmap`, `ed25519-dalek`, `sha2`, `base64`, `clap`, `serde`, `tracing`, optional `axum-server` + `rustls` for direct TLS termination.
- Deployment artifacts: multi-stage static musl `Dockerfile`, `docker-compose.yml`, sample `Caddyfile`, `systemd` unit, and `docs/relay-self-hosting.md`.
- Unit tests (wire codec, challenge-signature verification, token auth) + full async WebSocket integration tests (host register, supersede, multi-client concurrent multiplexing, credit backpressure, offline errors, auth rejection).

### Milestone 2: macOS `santtyd` + `SanttyiOS` E2E Integration
- **Shared E2E + Tunnel Codec (`SanttyAgentClient`)**:
  - `RelayTunnelFrame` (10-byte wire codec)
  - `RelayE2ECrypto` (Ed25519 / X25519 / HKDF-SHA256 / ChaCha20-Poly1305 using `CryptoKit` on Apple platforms)
  - `RelayWebSocketDaemonConnection: SanttyDaemonBinaryStream` (implements E2E handshake + encrypted auth/app framing)
- **`santtyd` (`SanttyAgentRuntime`)**:
  - Extend `MobileServerConfiguration` in `MobileAuthStore.swift` with `hostIdentitySeed`, `relay` config (`enabled`, `url`, `token`, `clientToken`), and expose `hostPubKey` / `relayHostID` in `MobileServerStatus`, `MobilePairingQRPayload`, and `MobilePairResponse`.
  - Add `MobileRelayClient` actor maintaining the outbound WSS tunnel with exponential backoff + network-change reconnect, dispatching authenticated streams into `SanttyDaemonServer.installClientSession(...)` via `SanttyDaemonBinaryStream`.
- **macOS UI (`MobileSettingsPane.swift`)**:
  - Add **Self-Hosted Relay** section (toggle, Relay URL, Access Token, live connection status/RTT, copyable Relay Host ID).
- **iOS (`SanttyiOS`)**:
  - Persist `hostPubKey` & `relayHostID` in `SavedMobileHost` and `.relay` endpoint hints.
  - Implement `LiveMobileEndpointDialer` `.relay` case + remote pairing over `.relay`.
  - Update `HostEndpointRouter` so `.relay` races alongside Tier 1 (Tailscale/Direct) when off-LAN or when previously fastest, rather than waiting 900ms behind slow DERP.

### Milestone 3: Static Linux `santtyd` + Compression + Routing Polish
- Add Linux-conditional `swift-crypto` + lightweight TLS/WSS client to `Packages/SanttyAgentRuntime/Package.swift` and verify `Scripts/build-santtyd-linux.sh` (`x86_64` & `aarch64` musl).
- Enable RFC 1951 deflate compression (`inner_flags` bit 0) for payloads `> 256B`.
- Add CLI subcommands: `santtyd mobile relay configure|status|disable`.

### Milestone 4: Release Automation
- GitHub Actions workflow building `santty-relay` static Linux binaries (`x86_64-unknown-linux-musl`, `aarch64-unknown-linux-musl`) and publishing `ghcr.io` container images.
