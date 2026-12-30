use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const PROTOCOL_VERSION: u8 = 1;
pub const FRAME_HEADER_LEN: usize = 10;
pub const DEFAULT_MAX_FRAME_BYTES: u32 = 4 * 1024 * 1024;
pub const DEFAULT_STREAM_WINDOW_BYTES: u32 = 2 * 1024 * 1024;
pub const DEFAULT_HEARTBEAT_INTERVAL_SECS: u64 = 20;
pub const CREDIT_BATCH_THRESHOLD_BYTES: u32 = 256 * 1024;

pub const HOST_ID_DOMAIN: &[u8] = b"santty-relay-host-id-v1:";
pub const HOST_AUTH_DOMAIN: &[u8] = b"santty-relay-host-auth-v1\n";

/// Close codes used inside TunnelFrame::Close and WebSocket close frames.
pub mod close_code {
    pub const NORMAL: u16 = 1000;
    pub const GOING_AWAY: u16 = 1001;
    pub const PROTOCOL_ERROR: u16 = 1002;
    pub const HOST_OFFLINE: u16 = 4004;
    pub const OPEN_TIMEOUT: u16 = 4008;
    pub const SUPERSEDED: u16 = 4009;
    pub const TOO_MANY_STREAMS: u16 = 4029;
    pub const BACKPRESSURE_EXCEEDED: u16 = 4030;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameKind {
    Open = 0x01,
    OpenAck = 0x02,
    Data = 0x03,
    Credit = 0x04,
    Close = 0x05,
    Ping = 0x06,
    Pong = 0x07,
    Error = 0x08,
}

impl FrameKind {
    pub fn from_u8(value: u8) -> Option<Self> {
        match value {
            0x01 => Some(Self::Open),
            0x02 => Some(Self::OpenAck),
            0x03 => Some(Self::Data),
            0x04 => Some(Self::Credit),
            0x05 => Some(Self::Close),
            0x06 => Some(Self::Ping),
            0x07 => Some(Self::Pong),
            0x08 => Some(Self::Error),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TunnelFrame {
    pub kind: FrameKind,
    pub stream_id: u32,
    pub payload: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameDecodeError {
    TooShort(usize),
    UnsupportedVersion(u8),
    UnknownKind(u8),
    LengthMismatch { declared: usize, actual: usize },
    PayloadTooLarge { length: u32, max: u32 },
}

impl std::fmt::Display for FrameDecodeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::TooShort(n) => write!(f, "tunnel frame too short ({n} bytes)"),
            Self::UnsupportedVersion(v) => write!(f, "unsupported tunnel frame version {v}"),
            Self::UnknownKind(k) => write!(f, "unknown tunnel frame kind 0x{k:02x}"),
            Self::LengthMismatch { declared, actual } => {
                write!(
                    f,
                    "tunnel frame length mismatch: declared {declared}, actual {actual}"
                )
            }
            Self::PayloadTooLarge { length, max } => {
                write!(f, "tunnel frame payload too large ({length} > {max})")
            }
        }
    }
}

impl std::error::Error for FrameDecodeError {}

impl TunnelFrame {
    pub fn open(stream_id: u32, mode: &str) -> Self {
        let payload = serde_json::to_vec(&OpenPayload {
            mode: mode.to_string(),
        })
        .unwrap_or_default();
        Self {
            kind: FrameKind::Open,
            stream_id,
            payload,
        }
    }

    pub fn open_ack(stream_id: u32, initial_credit: u32) -> Self {
        Self {
            kind: FrameKind::OpenAck,
            stream_id,
            payload: initial_credit.to_le_bytes().to_vec(),
        }
    }

    pub fn data(stream_id: u32, payload: Vec<u8>) -> Self {
        Self {
            kind: FrameKind::Data,
            stream_id,
            payload,
        }
    }

    pub fn credit(stream_id: u32, bytes: u32) -> Self {
        Self {
            kind: FrameKind::Credit,
            stream_id,
            payload: bytes.to_le_bytes().to_vec(),
        }
    }

    pub fn close(stream_id: u32, code: u16, reason: &str) -> Self {
        let mut payload = Vec::with_capacity(2 + reason.len());
        payload.extend_from_slice(&code.to_le_bytes());
        payload.extend_from_slice(reason.as_bytes());
        Self {
            kind: FrameKind::Close,
            stream_id,
            payload,
        }
    }

    pub fn ping(payload: Vec<u8>) -> Self {
        Self {
            kind: FrameKind::Ping,
            stream_id: 0,
            payload,
        }
    }

    pub fn pong(payload: Vec<u8>) -> Self {
        Self {
            kind: FrameKind::Pong,
            stream_id: 0,
            payload,
        }
    }

    pub fn error(code: u16, message: &str) -> Self {
        let mut payload = Vec::with_capacity(2 + message.len());
        payload.extend_from_slice(&code.to_le_bytes());
        payload.extend_from_slice(message.as_bytes());
        Self {
            kind: FrameKind::Error,
            stream_id: 0,
            payload,
        }
    }

    pub fn encode(&self) -> Vec<u8> {
        let len = self.payload.len() as u32;
        let mut out = Vec::with_capacity(FRAME_HEADER_LEN + self.payload.len());
        out.push(PROTOCOL_VERSION);
        out.push(self.kind as u8);
        out.extend_from_slice(&self.stream_id.to_le_bytes());
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&self.payload);
        out
    }

    pub fn decode(bytes: &[u8], max_payload_bytes: u32) -> Result<Self, FrameDecodeError> {
        if bytes.len() < FRAME_HEADER_LEN {
            return Err(FrameDecodeError::TooShort(bytes.len()));
        }
        let version = bytes[0];
        if version != PROTOCOL_VERSION {
            return Err(FrameDecodeError::UnsupportedVersion(version));
        }
        let kind = FrameKind::from_u8(bytes[1]).ok_or(FrameDecodeError::UnknownKind(bytes[1]))?;
        let stream_id = u32::from_le_bytes([bytes[2], bytes[3], bytes[4], bytes[5]]);
        let declared = u32::from_le_bytes([bytes[6], bytes[7], bytes[8], bytes[9]]);
        if declared > max_payload_bytes {
            return Err(FrameDecodeError::PayloadTooLarge {
                length: declared,
                max: max_payload_bytes,
            });
        }
        let actual = bytes.len() - FRAME_HEADER_LEN;
        if actual != declared as usize {
            return Err(FrameDecodeError::LengthMismatch {
                declared: declared as usize,
                actual,
            });
        }
        Ok(Self {
            kind,
            stream_id,
            payload: bytes[FRAME_HEADER_LEN..].to_vec(),
        })
    }

    pub fn parse_u32_le(&self) -> Option<u32> {
        if self.payload.len() < 4 {
            return None;
        }
        Some(u32::from_le_bytes([
            self.payload[0],
            self.payload[1],
            self.payload[2],
            self.payload[3],
        ]))
    }

    pub fn parse_close(&self) -> (u16, String) {
        if self.payload.len() < 2 {
            return (close_code::NORMAL, String::new());
        }
        let code = u16::from_le_bytes([self.payload[0], self.payload[1]]);
        let reason = String::from_utf8_lossy(&self.payload[2..]).into_owned();
        (code, reason)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostChallenge {
    #[serde(rename = "type")]
    pub kind: String,
    pub protocol_version: u8,
    pub nonce: String,
    pub server_time_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostAuth {
    #[serde(rename = "type")]
    pub kind: String,
    pub protocol_version: u8,
    pub host_pub_key: String,
    pub signature: String,
    #[serde(default)]
    pub host_name: Option<String>,
    #[serde(default)]
    pub max_concurrent_streams: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostReady {
    #[serde(rename = "type")]
    pub kind: String,
    pub relay_host_id: String,
    pub heartbeat_interval_ms: u64,
    pub max_frame_bytes: u32,
    pub initial_stream_window_bytes: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostAuthError {
    #[serde(rename = "type")]
    pub kind: String,
    pub code: String,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenPayload {
    pub mode: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HealthResponse {
    pub ok: bool,
    pub protocol_version: u8,
    pub version: String,
    pub online_hosts: usize,
}

/// Derives the self-certifying 32-char lowercase hex `relayHostID` from a 32-byte Ed25519 public key.
pub fn derive_relay_host_id(host_pub_key: &[u8; 32]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(HOST_ID_DOMAIN);
    hasher.update(host_pub_key);
    let digest = hasher.finalize();
    hex::encode(&digest[..16])
}

/// Builds the exact byte transcript signed by a host during `/v1/host/connect` authentication.
pub fn host_auth_signing_message(
    nonce: &[u8; 32],
    host_pub_key: &[u8; 32],
    server_time_ms: u64,
) -> Vec<u8> {
    let mut msg = Vec::with_capacity(HOST_AUTH_DOMAIN.len() + 32 + 32 + 8);
    msg.extend_from_slice(HOST_AUTH_DOMAIN);
    msg.extend_from_slice(nonce);
    msg.extend_from_slice(host_pub_key);
    msg.extend_from_slice(&server_time_ms.to_be_bytes());
    msg
}

pub fn encode_base64url(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

pub fn decode_base64url(input: &str) -> Result<Vec<u8>, base64::DecodeError> {
    URL_SAFE_NO_PAD.decode(input.trim())
}
pub mod e2e;
#[cfg(feature = "ports")]
pub mod ports;
