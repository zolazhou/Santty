# Self-Hosting `santty-relay`

`santty-relay` is a lightweight, zero-knowledge, stateless Rust WebSocket relay for connecting **[Santty macOS](herdr.md#relay-workspaces-without-ssh)** and **Santty iOS** to **`santtyd`** (macOS / Linux) through your own server—ideal for domestic China cloud servers (Aliyun, Tencent Cloud, Huawei Cloud) or low-latency APAC VPS nodes when Tailscale falls back to slow overseas DERP relays.

- **Single static binary** (~5 MB, `< 10 MB` idle RAM, zero database).
- **Zero-Knowledge E2E**: all pairing codes, device Bearer tokens, JSON-RPC messages, and terminal streams are end-to-end encrypted (`Ed25519 + X25519 + ChaCha20-Poly1305`) between the Santty client and `santtyd`. The relay only multiplexes opaque binary frames.
- **Firewall-friendly**: standard HTTPS/WSS (works behind Caddy, Nginx, cloud LBs, or custom TLS ports like `:8443`).

---

## Quick Start (Docker Compose + Caddy)

### 1. Generate a Relay Token

```bash
openssl rand -hex 24
```

### 2. Start `santty-relay`

```bash
cd SanttyRelay
echo "SANTTY_RELAY_TOKEN=sr_<paste-your-token-here>" > .env
docker compose up -d --build
```

Verify liveness:

```bash
curl http://127.0.0.1:8080/health
# {"ok":true,"protocolVersion":1,"version":"0.1.0","onlineHosts":0}
```

### 3. Put HTTPS in Front

#### Option A: Caddy (Recommended — Automatic TLS)

```caddyfile
relay.example.com {
    reverse_proxy 127.0.0.1:8080 {
        flush_interval -1
    }
}
```

#### Option B: Nginx

```nginx
server {
    listen 443 ssl http2;
    server_name relay.example.com;

    ssl_certificate     /path/to/fullchain.pem;
    ssl_certificate_key /path/to/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}
```

#### Option C: Built-in TLS (Custom Port, e.g., `:8443` Without Nginx/Caddy)

Useful when port 443 is occupied or unavailable:

```bash
SANTTY_RELAY_LISTEN=0.0.0.0:8443 \
SANTTY_RELAY_TOKEN=sr_your_secret \
SANTTY_RELAY_TLS_CERT=/etc/ssl/relay/fullchain.pem \
SANTTY_RELAY_TLS_KEY=/etc/ssl/relay/privkey.pem \
./santty-relay
```

---

## Configuration Reference

All options can be passed via CLI flags or environment variables:

| Env Variable | Default | Description |
| :--- | :--- | :--- |
| `SANTTY_RELAY_LISTEN` | `0.0.0.0:8080` | Bind address (`host:port`). |
| `SANTTY_RELAY_TOKEN` | *(empty)* | Comma-separated host registration tokens (`Authorization: Bearer`). **Always set on public servers.** |
| `SANTTY_RELAY_CLIENT_TOKENS` | *(empty)* | Optional comma-separated client tokens (`X-Santty-Relay-Token`). |
| `SANTTY_RELAY_REQUIRE_CLIENT_TOKEN` | `false` | Require clients to send a relay token (falls back to `SANTTY_RELAY_TOKEN` when `SANTTY_RELAY_CLIENT_TOKENS` is empty). |
| `SANTTY_RELAY_HOST_ALLOWLIST` | *(empty)* | Optional comma-separated allowlist of `relayHostID` (32-char hex) or `hostPubKey` (base64url). |
| `SANTTY_RELAY_TLS_CERT` / `_KEY` | *(unset)* | Optional PEM cert + key for direct rustls TLS termination. |
| `SANTTY_RELAY_MAX_HOSTS` | `256` | Maximum concurrently online hosts. |
| `SANTTY_RELAY_MAX_CLIENTS_PER_HOST` | `32` | Maximum concurrent client streams per host. |
| `SANTTY_RELAY_MAX_FRAME_BYTES` | `4194304` | Max payload bytes per tunnel frame (4 MiB). |
| `SANTTY_RELAY_STREAM_WINDOW_BYTES` | `2097152` | Per-stream backpressure credit window (2 MiB). |
| `SANTTY_RELAY_HEARTBEAT_SECS` | `20` | Host tunnel heartbeat interval (disconnects after 3x missed). |
| `SANTTY_RELAY_RATE_LIMIT_PER_MIN` | `120` | Per-IP new connection limit per minute (`0` to disable). |
| `SANTTY_RELAY_TRUST_PROXY` | `false` | Set `true` behind Caddy/Nginx to read `X-Forwarded-For` / `X-Real-IP`. |

---

## Security Notes

- Always set `SANTTY_RELAY_TOKEN` so strangers cannot register hosts on your VPS and consume paid bandwidth.
- Always run over TLS (`wss://`) in production so transport metadata and relay tokens are encrypted in transit.
- See [docs/plans/santty-relay.md](plans/santty-relay.md) for the complete wire protocol and E2E cryptography specification.
