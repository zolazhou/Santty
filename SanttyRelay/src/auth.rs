use std::collections::VecDeque;
use std::net::IpAddr;
use std::time::{Duration, Instant};

use dashmap::DashMap;
use ed25519_dalek::{Signature, Verifier, VerifyingKey};
use subtle::ConstantTimeEq;

use crate::config::RelayConfig;
use crate::protocol::{
    HostAuth, PROTOCOL_VERSION, decode_base64url, derive_relay_host_id, encode_base64url,
    host_auth_signing_message,
};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedHostIdentity {
    pub relay_host_id: String,
    pub host_pub_key_b64: String,
    pub host_name: String,
    pub max_concurrent_streams: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AuthError {
    UnsupportedProtocol(u8),
    InvalidMessageType(String),
    InvalidPublicKey,
    InvalidSignatureEncoding,
    SignatureVerificationFailed,
    HostNotAllowed,
}

impl AuthError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::UnsupportedProtocol(_) => "unsupported_protocol",
            Self::InvalidMessageType(_) => "invalid_message_type",
            Self::InvalidPublicKey => "invalid_public_key",
            Self::InvalidSignatureEncoding => "invalid_signature",
            Self::SignatureVerificationFailed => "signature_verification_failed",
            Self::HostNotAllowed => "host_not_allowed",
        }
    }
}

impl std::fmt::Display for AuthError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::UnsupportedProtocol(v) => write!(f, "unsupported protocol version {v}"),
            Self::InvalidMessageType(t) => write!(f, "expected 'auth' message, got '{t}'"),
            Self::InvalidPublicKey => write!(f, "invalid Ed25519 host public key"),
            Self::InvalidSignatureEncoding => write!(f, "invalid Ed25519 signature encoding"),
            Self::SignatureVerificationFailed => write!(f, "Ed25519 challenge signature verification failed"),
            Self::HostNotAllowed => write!(f, "host is not in relay allowlist"),
        }
    }
}

impl std::error::Error for AuthError {}

pub fn constant_time_token_matches(candidate: &str, allowed_tokens: &[String]) -> bool {
    let candidate_bytes = candidate.trim().as_bytes();
    if candidate_bytes.is_empty() {
        return false;
    }
    let mut matched = false;
    for token in allowed_tokens {
        let token_bytes = token.as_bytes();
        if candidate_bytes.len() == token_bytes.len() && bool::from(candidate_bytes.ct_eq(token_bytes)) {
            matched = true;
        }
    }
    matched
}

pub fn verify_host_token(config: &RelayConfig, bearer: Option<&str>) -> bool {
    if config.host_tokens.is_empty() {
        return true;
    }
    let Some(token) = bearer else {
        return false;
    };
    constant_time_token_matches(token, &config.host_tokens)
}

pub fn verify_client_token(config: &RelayConfig, presented: Option<&str>) -> bool {
    let required = config.require_client_token || !config.client_tokens.is_empty();
    if !required {
        return true;
    }
    let Some(token) = presented else {
        return false;
    };
    if !config.client_tokens.is_empty() && constant_time_token_matches(token, &config.client_tokens) {
        return true;
    }
    // Single-token convenience: when require_client_token=true and no dedicated client_tokens are configured,
    // allow the shared host token as well.
    if config.client_tokens.is_empty() && !config.host_tokens.is_empty() {
        return constant_time_token_matches(token, &config.host_tokens);
    }
    false
}

pub fn verify_host_auth(
    config: &RelayConfig,
    nonce: &[u8; 32],
    server_time_ms: u64,
    auth: &HostAuth,
) -> Result<VerifiedHostIdentity, AuthError> {
    if auth.kind != "auth" {
        return Err(AuthError::InvalidMessageType(auth.kind.clone()));
    }
    if auth.protocol_version != PROTOCOL_VERSION {
        return Err(AuthError::UnsupportedProtocol(auth.protocol_version));
    }
    let pub_bytes = decode_base64url(&auth.host_pub_key).map_err(|_| AuthError::InvalidPublicKey)?;
    let pub_array: [u8; 32] = pub_bytes.try_into().map_err(|_| AuthError::InvalidPublicKey)?;
    let verifying_key = VerifyingKey::from_bytes(&pub_array).map_err(|_| AuthError::InvalidPublicKey)?;

    let sig_bytes = decode_base64url(&auth.signature).map_err(|_| AuthError::InvalidSignatureEncoding)?;
    let sig_array: [u8; 64] = sig_bytes
        .try_into()
        .map_err(|_| AuthError::InvalidSignatureEncoding)?;
    let signature = Signature::from_bytes(&sig_array);

    let message = host_auth_signing_message(nonce, &pub_array, server_time_ms);
    verifying_key
        .verify(&message, &signature)
        .map_err(|_| AuthError::SignatureVerificationFailed)?;

    let relay_host_id = derive_relay_host_id(&pub_array);
    let normalized_pub_b64 = encode_base64url(&pub_array);

    if !config.host_allowlist.is_empty() {
        let allowed = config.host_allowlist.iter().any(|entry| {
            entry.eq_ignore_ascii_case(&relay_host_id) || entry == &normalized_pub_b64
        });
        if !allowed {
            return Err(AuthError::HostNotAllowed);
        }
    }

    let host_name = auth
        .host_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.chars().take(80).collect())
        .unwrap_or_else(|| "Santty Host".to_string());

    Ok(VerifiedHostIdentity {
        relay_host_id,
        host_pub_key_b64: normalized_pub_b64,
        host_name,
        max_concurrent_streams: auth.max_concurrent_streams,
    })
}

/// Lightweight sliding-window per-IP connection rate limiter.
pub struct IpRateLimiter {
    limit_per_window: u32,
    window: Duration,
    buckets: DashMap<IpAddr, VecDeque<Instant>>,
}

impl IpRateLimiter {
    pub fn new(limit_per_min: u32) -> Self {
        Self {
            limit_per_window: limit_per_min,
            window: Duration::from_secs(60),
            buckets: DashMap::new(),
        }
    }

    pub fn allow(&self, ip: IpAddr) -> bool {
        if self.limit_per_window == 0 {
            return true;
        }
        let now = Instant::now();
        let cutoff = now.checked_sub(self.window).unwrap_or(now);

        // Opportunistic sweep if the table grows large.
        if self.buckets.len() > 8_192 {
            self.buckets.retain(|_, q| q.back().is_some_and(|&t| t >= cutoff));
        }

        let mut entry = self.buckets.entry(ip).or_default();
        while let Some(&oldest) = entry.front() {
            if oldest < cutoff {
                entry.pop_front();
            } else {
                break;
            }
        }
        if entry.len() >= self.limit_per_window as usize {
            return false;
        }
        entry.push_back(now);
        true
    }
}
