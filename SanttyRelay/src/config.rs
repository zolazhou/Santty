use std::net::SocketAddr;
use std::path::PathBuf;
use std::time::Duration;

use clap::Parser;

use crate::protocol::{DEFAULT_HEARTBEAT_INTERVAL_SECS, DEFAULT_MAX_FRAME_BYTES, DEFAULT_STREAM_WINDOW_BYTES};

#[derive(Debug, Clone, Parser)]
#[command(name = "santty-relay", version, about = "Zero-knowledge WebSocket relay for Santty")]
pub struct RelayConfig {
    /// Socket address to listen on (e.g. 0.0.0.0:8080 or 127.0.0.1:8080 behind Caddy/Nginx)
    #[arg(long, env = "SANTTY_RELAY_LISTEN", default_value = "0.0.0.0:8080")]
    pub listen: SocketAddr,

    /// Comma-separated host registration tokens (Authorization: Bearer <token>).
    /// Strongly recommended on public servers to prevent unauthorized bandwidth usage.
    #[arg(long, env = "SANTTY_RELAY_TOKEN", value_delimiter = ',')]
    pub host_tokens: Vec<String>,

    /// Optional comma-separated client access tokens (X-Santty-Relay-Token).
    /// When empty and `require_client_token` is true, `host_tokens` are accepted for clients too.
    #[arg(long, env = "SANTTY_RELAY_CLIENT_TOKENS", value_delimiter = ',')]
    pub client_tokens: Vec<String>,

    /// Require clients connecting to /v1/hosts/{id}/ws to present a valid relay token.
    #[arg(long, env = "SANTTY_RELAY_REQUIRE_CLIENT_TOKEN", default_value_t = false)]
    pub require_client_token: bool,

    /// Optional comma-separated allowlist of relayHostID (32-char hex) or hostPubKey (base64url).
    #[arg(long, env = "SANTTY_RELAY_HOST_ALLOWLIST", value_delimiter = ',')]
    pub host_allowlist: Vec<String>,

    /// Optional TLS certificate PEM path for built-in rustls termination (e.g. custom port 8443).
    #[arg(long, env = "SANTTY_RELAY_TLS_CERT")]
    pub tls_cert: Option<PathBuf>,

    /// Optional TLS private key PEM path (required when --tls-cert is set).
    #[arg(long, env = "SANTTY_RELAY_TLS_KEY")]
    pub tls_key: Option<PathBuf>,

    /// Maximum concurrently online hosts.
    #[arg(long, env = "SANTTY_RELAY_MAX_HOSTS", default_value_t = 256)]
    pub max_hosts: usize,

    /// Maximum concurrent client streams per host.
    #[arg(long, env = "SANTTY_RELAY_MAX_CLIENTS_PER_HOST", default_value_t = 32)]
    pub max_clients_per_host: usize,

    /// Maximum single tunnel frame payload in bytes (default 4 MiB).
    #[arg(long, env = "SANTTY_RELAY_MAX_FRAME_BYTES", default_value_t = DEFAULT_MAX_FRAME_BYTES)]
    pub max_frame_bytes: u32,

    /// Per-stream flow control window in bytes (default 2 MiB).
    #[arg(long, env = "SANTTY_RELAY_STREAM_WINDOW_BYTES", default_value_t = DEFAULT_STREAM_WINDOW_BYTES)]
    pub stream_window_bytes: u32,

    /// Host tunnel heartbeat interval in seconds.
    #[arg(long, env = "SANTTY_RELAY_HEARTBEAT_SECS", default_value_t = DEFAULT_HEARTBEAT_INTERVAL_SECS)]
    pub heartbeat_secs: u64,

    /// Maximum new connections per IP per minute (0 disables rate limiting).
    #[arg(long, env = "SANTTY_RELAY_RATE_LIMIT_PER_MIN", default_value_t = 120)]
    pub rate_limit_per_min: u32,

    /// Trust X-Forwarded-For / X-Real-IP headers from a reverse proxy for rate limiting.
    #[arg(long, env = "SANTTY_RELAY_TRUST_PROXY", default_value_t = false)]
    pub trust_proxy: bool,
}

impl RelayConfig {
    pub fn normalized(mut self) -> Self {
        self.host_tokens = clean_list(self.host_tokens);
        self.client_tokens = clean_list(self.client_tokens);
        self.host_allowlist = clean_list(self.host_allowlist);
        self.max_frame_bytes = self.max_frame_bytes.clamp(64 * 1024, 16 * 1024 * 1024);
        self.stream_window_bytes = self.stream_window_bytes.clamp(64 * 1024, 16 * 1024 * 1024);
        self.heartbeat_secs = self.heartbeat_secs.clamp(5, 120);
        self
    }

    pub fn heartbeat_interval(&self) -> Duration {
        Duration::from_secs(self.heartbeat_secs)
    }

    pub fn host_auth_timeout(&self) -> Duration {
        Duration::from_secs(10)
    }

    pub fn open_stream_timeout(&self) -> Duration {
        Duration::from_secs(10)
    }
}

fn clean_list(values: Vec<String>) -> Vec<String> {
    values
        .into_iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect()
}
