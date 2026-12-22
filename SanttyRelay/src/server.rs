use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{ConnectInfo, Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use futures_util::{SinkExt, StreamExt};
use rand::RngCore;
use serde::Deserialize;
use serde_json::json;
use tokio::time::{Instant, interval};
use tracing::{debug, info, warn};

use crate::auth::{IpRateLimiter, verify_client_token, verify_host_auth, verify_host_token};
use crate::config::RelayConfig;
use crate::hub::{HostOutbound, RelayHub};
use crate::protocol::{
    CREDIT_BATCH_THRESHOLD_BYTES, FrameKind, HealthResponse, HostAuth, HostAuthError, HostChallenge,
    HostReady, PROTOCOL_VERSION, TunnelFrame, close_code, encode_base64url,
};

#[derive(Clone)]
pub struct AppState {
    pub hub: Arc<RelayHub>,
    pub rate_limiter: Arc<IpRateLimiter>,
}

#[derive(Debug, Deserialize)]
pub struct ClientConnectQuery {
    #[serde(default = "default_mode")]
    pub mode: String,
}

fn default_mode() -> String {
    "ws".to_string()
}

pub fn build_router(config: RelayConfig) -> (Router, Arc<RelayHub>) {
    let normalized = config.normalized();
    let rate_limiter = Arc::new(IpRateLimiter::new(normalized.rate_limit_per_min));
    let hub = Arc::new(RelayHub::new(normalized));
    let state = AppState {
        hub: hub.clone(),
        rate_limiter,
    };

    let router = Router::new()
        .route("/health", get(health_handler))
        .route("/v1/host/connect", get(host_connect_handler))
        .route("/v1/hosts/{relay_host_id}/ws", get(client_connect_handler))
        .with_state(state);

    (router, hub)
}

async fn health_handler(State(state): State<AppState>) -> Json<HealthResponse> {
    Json(HealthResponse {
        ok: true,
        protocol_version: PROTOCOL_VERSION,
        version: env!("CARGO_PKG_VERSION").to_string(),
        online_hosts: state.hub.online_host_count(),
    })
}

async fn host_connect_handler(
    State(state): State<AppState>,
    ConnectInfo(peer_addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    let client_ip = extract_client_ip(&headers, peer_addr, state.hub.config().trust_proxy);
    if !state.rate_limiter.allow(client_ip) {
        return json_error(StatusCode::TOO_MANY_REQUESTS, "rate_limited", "Too many requests");
    }

    let bearer = extract_bearer_token(&headers);
    if !verify_host_token(state.hub.config(), bearer.as_deref()) {
        warn!(%client_ip, "rejected unauthorized host connection");
        return json_error(StatusCode::UNAUTHORIZED, "unauthorized", "Invalid relay host token");
    }

    let max_frame_bytes = state.hub.config().max_frame_bytes as usize;
    ws.max_message_size(max_frame_bytes + 1024)
        .max_frame_size(max_frame_bytes + 1024)
        .on_upgrade(move |socket| handle_host_socket(state, socket, client_ip))
}

async fn client_connect_handler(
    State(state): State<AppState>,
    ConnectInfo(peer_addr): ConnectInfo<SocketAddr>,
    Path(relay_host_id): Path<String>,
    Query(query): Query<ClientConnectQuery>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    let client_ip = extract_client_ip(&headers, peer_addr, state.hub.config().trust_proxy);
    if !state.rate_limiter.allow(client_ip) {
        return json_error(StatusCode::TOO_MANY_REQUESTS, "rate_limited", "Too many requests");
    }

    let presented = extract_client_token(&headers);
    if !verify_client_token(state.hub.config(), presented.as_deref()) {
        warn!(%client_ip, "rejected unauthorized client connection");
        return json_error(StatusCode::UNAUTHORIZED, "unauthorized", "Invalid relay client token");
    }

    let normalized_id = relay_host_id.trim().to_ascii_lowercase();
    if normalized_id.len() != 32 || !normalized_id.bytes().all(|b| b.is_ascii_hexdigit()) {
        return json_error(StatusCode::BAD_REQUEST, "invalid_host_id", "Invalid relayHostID format");
    }

    let mode = match query.mode.as_str() {
        "ws" | "pair" => query.mode,
        _ => return json_error(StatusCode::BAD_REQUEST, "invalid_mode", "Mode must be 'ws' or 'pair'"),
    };

    if !state.hub.is_host_online(&normalized_id) {
        return json_error(StatusCode::SERVICE_UNAVAILABLE, "host_offline", "Target host is offline");
    }

    let max_frame_bytes = state.hub.config().max_frame_bytes as usize;
    ws.max_message_size(max_frame_bytes)
        .max_frame_size(max_frame_bytes)
        .on_upgrade(move |socket| handle_client_socket(state, socket, normalized_id, mode, client_ip))
}

async fn handle_host_socket(state: AppState, mut socket: WebSocket, client_ip: IpAddr) {
    let mut nonce = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut nonce);
    let server_time_ms = now_ms();

    let challenge = HostChallenge {
        kind: "challenge".to_string(),
        protocol_version: PROTOCOL_VERSION,
        nonce: encode_base64url(&nonce),
        server_time_ms,
    };
    let Ok(challenge_json) = serde_json::to_string(&challenge) else {
        return;
    };
    if socket.send(Message::Text(challenge_json.into())).await.is_err() {
        return;
    }

    // Await HostAuth JSON text frame.
    let auth_timeout = state.hub.config().host_auth_timeout();
    let auth_msg = match tokio::time::timeout(auth_timeout, socket.recv()).await {
        Ok(Some(Ok(Message::Text(text)))) => text,
        Ok(Some(Ok(_))) => {
            send_host_auth_error(&mut socket, "invalid_frame", "Expected JSON text auth message").await;
            return;
        }
        _ => return,
    };

    let auth: HostAuth = match serde_json::from_str(&auth_msg) {
        Ok(parsed) => parsed,
        Err(err) => {
            send_host_auth_error(&mut socket, "invalid_json", &format!("Malformed auth payload: {err}")).await;
            return;
        }
    };

    let verified = match verify_host_auth(state.hub.config(), &nonce, server_time_ms, &auth) {
        Ok(v) => v,
        Err(err) => {
            warn!(%client_ip, error = %err, "host authentication failed");
            send_host_auth_error(&mut socket, err.code(), &err.to_string()).await;
            return;
        }
    };

    let (session, mut outbound_rx) = match state
        .hub
        .register_host(
            verified.relay_host_id.clone(),
            verified.host_name.clone(),
            verified.max_concurrent_streams,
        )
        .await
    {
        Ok(pair) => pair,
        Err(code) => {
            send_host_auth_error(&mut socket, code, "Relay reached maximum concurrent hosts").await;
            return;
        }
    };

    let ready = HostReady {
        kind: "ready".to_string(),
        relay_host_id: verified.relay_host_id.clone(),
        heartbeat_interval_ms: state.hub.config().heartbeat_interval().as_millis() as u64,
        max_frame_bytes: state.hub.config().max_frame_bytes,
        initial_stream_window_bytes: state.hub.config().stream_window_bytes,
    };
    let Ok(ready_json) = serde_json::to_string(&ready) else {
        state.hub.unregister_host(&session.relay_host_id, session.session_id).await;
        return;
    };
    if socket.send(Message::Text(ready_json.into())).await.is_err() {
        state.hub.unregister_host(&session.relay_host_id, session.session_id).await;
        return;
    }

    info!(
        relay_host_id = %session.relay_host_id,
        host_name = %session.host_name,
        %client_ip,
        "host tunnel registered"
    );

    let (mut ws_tx, mut ws_rx) = socket.split();
    let max_frame_bytes = state.hub.config().max_frame_bytes;
    let heartbeat = state.hub.config().heartbeat_interval();
    let liveness_timeout = heartbeat.saturating_mul(3);

    let last_activity = Arc::new(tokio::sync::Mutex::new(Instant::now()));
    let last_activity_writer = last_activity.clone();
    let session_writer = session.clone();

    let writer_task = tokio::spawn(async move {
        let mut ping_ticker = interval(heartbeat);
        ping_ticker.tick().await; // skip immediate tick
        let mut ping_seq: u64 = 0;

        loop {
            tokio::select! {
                outbound = outbound_rx.recv() => {
                    match outbound {
                        Some(HostOutbound::Frame(frame)) => {
                            if ws_tx.send(Message::Binary(frame.encode().into())).await.is_err() {
                                break;
                            }
                        }
                        Some(HostOutbound::Close { code, reason }) => {
                            let _ = ws_tx.send(Message::Close(Some(CloseFrame {
                                code,
                                reason: reason.into(),
                            }))).await;
                            break;
                        }
                        None => break,
                    }
                }
                _ = ping_ticker.tick() => {
                    let elapsed = last_activity_writer.lock().await.elapsed();
                    if elapsed > liveness_timeout {
                        warn!(relay_host_id = %session_writer.relay_host_id, "host tunnel heartbeat timeout");
                        let _ = ws_tx.send(Message::Close(Some(CloseFrame {
                            code: close_code::GOING_AWAY,
                            reason: "heartbeat timeout".into(),
                        }))).await;
                        break;
                    }
                    ping_seq = ping_seq.wrapping_add(1);
                    let ping = TunnelFrame::ping(ping_seq.to_le_bytes().to_vec());
                    if ws_tx.send(Message::Binary(ping.encode().into())).await.is_err() {
                        break;
                    }
                }
            }
        }
    });

    while let Some(item) = ws_rx.next().await {
        match item {
            Ok(Message::Binary(bytes)) => {
                *last_activity.lock().await = Instant::now();
                let frame = match TunnelFrame::decode(&bytes, max_frame_bytes) {
                    Ok(f) => f,
                    Err(err) => {
                        warn!(relay_host_id = %session.relay_host_id, error = %err, "invalid host tunnel frame");
                        let _ = session
                            .send_frame(TunnelFrame::error(close_code::PROTOCOL_ERROR, &err.to_string()))
                            .await;
                        break;
                    }
                };
                match frame.kind {
                    FrameKind::OpenAck => {
                        session.handle_open_ack(frame.stream_id, frame.parse_u32_le()).await;
                    }
                    FrameKind::Data => {
                        session.handle_host_data(frame.stream_id, frame.payload).await;
                    }
                    FrameKind::Credit => {
                        if let Some(bytes) = frame.parse_u32_le() {
                            session.handle_host_credit(frame.stream_id, bytes);
                        }
                    }
                    FrameKind::Close => {
                        let (code, reason) = frame.parse_close();
                        session.handle_host_close(frame.stream_id, code, reason).await;
                    }
                    FrameKind::Ping => {
                        let _ = session.send_frame(TunnelFrame::pong(frame.payload)).await;
                    }
                    FrameKind::Pong => {}
                    FrameKind::Open | FrameKind::Error => {
                        debug!(relay_host_id = %session.relay_host_id, kind = ?frame.kind, "ignoring unexpected host frame kind");
                    }
                }
            }
            Ok(Message::Ping(_)) | Ok(Message::Pong(_)) => {
                *last_activity.lock().await = Instant::now();
            }
            Ok(Message::Close(_)) => break,
            Ok(Message::Text(_)) => {
                // Unexpected text frame after handshake.
                let _ = session
                    .send_frame(TunnelFrame::error(
                        close_code::PROTOCOL_ERROR,
                        "unexpected text frame after auth",
                    ))
                    .await;
                break;
            }
            Err(err) => {
                debug!(relay_host_id = %session.relay_host_id, error = %err, "host socket error");
                break;
            }
        }
    }

    writer_task.abort();
    state.hub.unregister_host(&session.relay_host_id, session.session_id).await;
    info!(relay_host_id = %session.relay_host_id, "host tunnel disconnected");
}

async fn handle_client_socket(
    state: AppState,
    mut socket: WebSocket,
    relay_host_id: String,
    mode: String,
    client_ip: IpAddr,
) {
    let open_timeout = state.hub.config().open_stream_timeout();
    let mut active = match state
        .hub
        .open_client_stream(&relay_host_id, &mode, open_timeout)
        .await
    {
        Ok(stream) => stream,
        Err(err) => {
            debug!(%relay_host_id, %client_ip, error = %err.message(), "failed to open relayed client stream");
            let _ = socket
                .send(Message::Close(Some(CloseFrame {
                    code: err.close_code(),
                    reason: err.message().into(),
                })))
                .await;
            return;
        }
    };

    let stream_id = active.stream_id;
    let max_frame_bytes = state.hub.config().max_frame_bytes as usize;
    let credit_threshold = CREDIT_BATCH_THRESHOLD_BYTES
        .min((state.hub.config().stream_window_bytes / 4).max(16 * 1024));

    debug!(%relay_host_id, stream_id, %mode, %client_ip, "relayed client stream opened");

    let (mut ws_tx, mut ws_rx) = socket.split();
    let mut unacked_credit: u32 = 0;

    let close_reason: (u16, &'static str) = loop {
        tokio::select! {
            inbound = active.inbound_rx.recv() => {
                match inbound {
                    Some(crate::hub::ClientInbound::Data(payload)) => {
                        let len = payload.len();
                        active.release_queued_bytes(len);
                        if ws_tx.send(Message::Binary(payload.into())).await.is_err() {
                            break (close_code::GOING_AWAY, "client write failed");
                        }
                        unacked_credit = unacked_credit.saturating_add(len as u32);
                        if unacked_credit >= credit_threshold {
                            let to_grant = unacked_credit;
                            unacked_credit = 0;
                            if !active.grant_host_credit(to_grant).await {
                                break (close_code::HOST_OFFLINE, "host tunnel closed");
                            }
                        }
                    }
                    Some(crate::hub::ClientInbound::Close { code, reason }) => {
                        let _ = ws_tx.send(Message::Close(Some(CloseFrame {
                            code,
                            reason: reason.into(),
                        }))).await;
                        break (code, "host closed stream");
                    }
                    None => {
                        let _ = ws_tx.send(Message::Close(Some(CloseFrame {
                            code: close_code::HOST_OFFLINE,
                            reason: "host disconnected".into(),
                        }))).await;
                        break (close_code::HOST_OFFLINE, "host disconnected");
                    }
                }
            }
            client_msg = ws_rx.next() => {
                match client_msg {
                    Some(Ok(Message::Binary(bytes))) => {
                        if bytes.len() > max_frame_bytes {
                            let _ = ws_tx.send(Message::Close(Some(CloseFrame {
                                code: close_code::PROTOCOL_ERROR,
                                reason: "frame too large".into(),
                            }))).await;
                            break (close_code::PROTOCOL_ERROR, "frame too large");
                        }
                        if !active.send_to_host(bytes.to_vec()).await {
                            let _ = ws_tx.send(Message::Close(Some(CloseFrame {
                                code: close_code::HOST_OFFLINE,
                                reason: "host tunnel closed".into(),
                            }))).await;
                            break (close_code::HOST_OFFLINE, "host tunnel closed");
                        }
                    }
                    Some(Ok(Message::Ping(payload))) => {
                        if ws_tx.send(Message::Pong(payload)).await.is_err() {
                            break (close_code::GOING_AWAY, "client pong failed");
                        }
                    }
                    Some(Ok(Message::Pong(_))) => {}
                    Some(Ok(Message::Close(_))) | None => {
                        break (close_code::NORMAL, "client disconnected");
                    }
                    Some(Ok(Message::Text(_))) => {
                        let _ = ws_tx.send(Message::Close(Some(CloseFrame {
                            code: close_code::PROTOCOL_ERROR,
                            reason: "expected binary E2E frame".into(),
                        }))).await;
                        break (close_code::PROTOCOL_ERROR, "unexpected text frame");
                    }
                    Some(Err(_)) => {
                        break (close_code::GOING_AWAY, "client read error");
                    }
                }
            }
        }
    };

    active.close(close_reason.0, close_reason.1).await;
    debug!(%relay_host_id, stream_id, reason = close_reason.1, "relayed client stream closed");
}

async fn send_host_auth_error(socket: &mut WebSocket, code: &str, message: &str) {
    let err = HostAuthError {
        kind: "error".to_string(),
        code: code.to_string(),
        message: message.to_string(),
    };
    if let Ok(text) = serde_json::to_string(&err) {
        let _ = socket.send(Message::Text(text.into())).await;
    }
    let _ = socket
        .send(Message::Close(Some(CloseFrame {
            code: close_code::PROTOCOL_ERROR,
            reason: code.to_string().into(),
        })))
        .await;
}

fn json_error(status: StatusCode, error: &str, message: &str) -> Response {
    (status, Json(json!({ "error": error, "message": message }))).into_response()
}

fn extract_bearer_token(headers: &HeaderMap) -> Option<String> {
    let raw = headers.get(axum::http::header::AUTHORIZATION)?.to_str().ok()?;
    let mut parts = raw.trim().splitn(2, char::is_whitespace);
    let scheme = parts.next()?;
    let value = parts.next()?.trim();
    if scheme.eq_ignore_ascii_case("bearer") && !value.is_empty() {
        Some(value.to_string())
    } else {
        None
    }
}

fn extract_client_token(headers: &HeaderMap) -> Option<String> {
    if let Some(val) = headers
        .get("x-santty-relay-token")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Some(val.to_string());
    }
    extract_bearer_token(headers)
}

fn extract_client_ip(headers: &HeaderMap, peer: SocketAddr, trust_proxy: bool) -> IpAddr {
    if trust_proxy {
        if let Some(forwarded) = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok())
            && let Some(first) = forwarded.split(',').next().map(str::trim)
            && let Ok(ip) = first.parse::<IpAddr>()
        {
            return ip;
        }
        if let Some(real_ip) = headers.get("x-real-ip").and_then(|v| v.to_str().ok())
            && let Ok(ip) = real_ip.trim().parse::<IpAddr>()
        {
            return ip;
        }
    }
    peer.ip()
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}
