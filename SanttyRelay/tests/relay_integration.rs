use std::net::SocketAddr;
use std::time::Duration;

use ed25519_dalek::{Signer, SigningKey};
use futures_util::{SinkExt, StreamExt};
use santty_relay::config::RelayConfig;
use santty_relay::protocol::{
    FrameKind, HealthResponse, HostAuth, HostChallenge, HostReady, PROTOCOL_VERSION, TunnelFrame,
    close_code, decode_base64url, derive_relay_host_id, encode_base64url,
    host_auth_signing_message,
};
use santty_relay::server::build_router;
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message as WsMsg;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

fn test_config(host_tokens: Vec<&str>, require_client_token: bool) -> RelayConfig {
    RelayConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        host_tokens: host_tokens.into_iter().map(String::from).collect(),
        client_tokens: vec![],
        require_client_token,
        host_allowlist: vec![],
        tls_cert: None,
        tls_key: None,
        max_hosts: 16,
        max_clients_per_host: 8,
        max_frame_bytes: 1024 * 1024,
        stream_window_bytes: 256 * 1024,
        heartbeat_secs: 20,
        rate_limit_per_min: 0,
        trust_proxy: false,
    }
}

async fn spawn_relay(config: RelayConfig) -> SocketAddr {
    let (router, _hub) = build_router(config);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        axum::serve(
            listener,
            router.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .await
        .unwrap();
    });
    addr
}

type WsStream =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn connect_authenticated_host(
    addr: SocketAddr,
    signing_key: &SigningKey,
    bearer_token: Option<&str>,
) -> (WsStream, HostReady) {
    let mut req = format!("ws://{addr}/v1/host/connect")
        .into_client_request()
        .unwrap();
    if let Some(token) = bearer_token {
        req.headers_mut().insert(
            "Authorization",
            format!("Bearer {token}").parse().unwrap(),
        );
    }
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();

    // Receive HostChallenge
    let challenge_txt = match ws.next().await.unwrap().unwrap() {
        WsMsg::Text(t) => t,
        other => panic!("expected challenge text, got {other:?}"),
    };
    let challenge: HostChallenge = serde_json::from_str(&challenge_txt).unwrap();
    assert_eq!(challenge.kind, "challenge");
    assert_eq!(challenge.protocol_version, PROTOCOL_VERSION);

    let nonce_vec = decode_base64url(&challenge.nonce).unwrap();
    let nonce: [u8; 32] = nonce_vec.try_into().unwrap();
    let pub_bytes = signing_key.verifying_key().to_bytes();
    let signing_msg = host_auth_signing_message(&nonce, &pub_bytes, challenge.server_time_ms);
    let sig = signing_key.sign(&signing_msg);

    let auth = HostAuth {
        kind: "auth".to_string(),
        protocol_version: PROTOCOL_VERSION,
        host_pub_key: encode_base64url(&pub_bytes),
        signature: encode_base64url(&sig.to_bytes()),
        host_name: Some("Test Mac".to_string()),
        max_concurrent_streams: Some(8),
    };
    ws.send(WsMsg::Text(serde_json::to_string(&auth).unwrap().into()))
        .await
        .unwrap();

    // Receive HostReady
    let ready_txt = match ws.next().await.unwrap().unwrap() {
        WsMsg::Text(t) => t,
        other => panic!("expected ready text, got {other:?}"),
    };
    let ready: HostReady = serde_json::from_str(&ready_txt).unwrap();
    assert_eq!(ready.kind, "ready");
    assert_eq!(ready.relay_host_id, derive_relay_host_id(&pub_bytes));
    (ws, ready)
}

#[test]
fn tunnel_frame_roundtrip_and_validation() {
    let original = TunnelFrame::data(42, b"opaque-e2e-ciphertext".to_vec());
    let encoded = original.encode();
    assert_eq!(encoded.len(), 10 + 21);
    let decoded = TunnelFrame::decode(&encoded, 1024).unwrap();
    assert_eq!(decoded, original);

    let close = TunnelFrame::close(7, close_code::TOO_MANY_STREAMS, "busy");
    let decoded_close = TunnelFrame::decode(&close.encode(), 1024).unwrap();
    assert_eq!(decoded_close.parse_close(), (close_code::TOO_MANY_STREAMS, "busy".to_string()));

    // Reject oversized frame
    assert!(TunnelFrame::decode(&encoded, 4).is_err());
    // Reject truncated frame
    assert!(TunnelFrame::decode(&encoded[..9], 1024).is_err());
}

#[tokio::test]
async fn host_auth_rejects_missing_token_and_bad_signature() {
    let addr = spawn_relay(test_config(vec!["secret-token"], false)).await;

    // 1. Missing bearer token should return HTTP 401
    let req = format!("ws://{addr}/v1/host/connect")
        .into_client_request()
        .unwrap();
    let err = tokio_tungstenite::connect_async(req).await.unwrap_err();
    match err {
        tokio_tungstenite::tungstenite::Error::Http(resp) => {
            assert_eq!(resp.status(), 401);
        }
        other => panic!("expected HTTP 401, got {other:?}"),
    }

    // 2. Valid bearer token but tampered signature should return JSON error and close
    let mut req = format!("ws://{addr}/v1/host/connect")
        .into_client_request()
        .unwrap();
    req.headers_mut()
        .insert("Authorization", "Bearer secret-token".parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let _challenge = ws.next().await.unwrap().unwrap();

    let key = SigningKey::from_bytes(&[7u8; 32]);
    let bad_auth = HostAuth {
        kind: "auth".to_string(),
        protocol_version: PROTOCOL_VERSION,
        host_pub_key: encode_base64url(&key.verifying_key().to_bytes()),
        signature: encode_base64url(&[0u8; 64]),
        host_name: None,
        max_concurrent_streams: None,
    };
    ws.send(WsMsg::Text(serde_json::to_string(&bad_auth).unwrap().into()))
        .await
        .unwrap();

    let reply = ws.next().await.unwrap().unwrap();
    match reply {
        WsMsg::Text(t) => {
            assert!(t.contains("signature_verification_failed"), "got: {t}");
        }
        other => panic!("expected error text frame, got {other:?}"),
    }
}

#[tokio::test]
async fn end_to_end_multiplexing_and_credit_flow() {
    let addr = spawn_relay(test_config(vec!["relay-secret"], true)).await;
    let host_key = SigningKey::from_bytes(&[11u8; 32]);
    let (mut host_ws, ready) =
        connect_authenticated_host(addr, &host_key, Some("relay-secret")).await;
    let host_id = ready.relay_host_id.clone();

    // Health endpoint reflects 1 online host without exposing host IDs
    let health: HealthResponse = reqwest::get(format!("http://{addr}/health"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(health.ok);
    assert_eq!(health.online_hosts, 1);

    // Spawn a mock host loop that echoes DATA frames back with a prefix and acks OPEN
    let host_task = tokio::spawn(async move {
        while let Some(Ok(msg)) = host_ws.next().await {
            if let WsMsg::Binary(bytes) = msg {
                let frame = TunnelFrame::decode(&bytes, 1024 * 1024).unwrap();
                match frame.kind {
                    FrameKind::Open => {
                        let ack = TunnelFrame::open_ack(frame.stream_id, 256 * 1024);
                        host_ws.send(WsMsg::Binary(ack.encode().into())).await.unwrap();
                    }
                    FrameKind::Data => {
                        let mut reply = b"echo:".to_vec();
                        reply.extend_from_slice(&frame.payload);
                        let out = TunnelFrame::data(frame.stream_id, reply);
                        host_ws.send(WsMsg::Binary(out.encode().into())).await.unwrap();
                    }
                    FrameKind::Ping => {
                        let pong = TunnelFrame::pong(frame.payload);
                        host_ws.send(WsMsg::Binary(pong.encode().into())).await.unwrap();
                    }
                    FrameKind::Close | FrameKind::Credit | FrameKind::Pong => {}
                    other => panic!("unexpected frame {other:?}"),
                }
            }
        }
    });

    // Client without token must be rejected with 401 when require_client_token=true
    let unauth_req = format!("ws://{addr}/v1/hosts/{host_id}/ws?mode=ws")
        .into_client_request()
        .unwrap();
    let err = tokio_tungstenite::connect_async(unauth_req).await.unwrap_err();
    match err {
        tokio_tungstenite::tungstenite::Error::Http(resp) => assert_eq!(resp.status(), 401),
        other => panic!("expected 401, got {other:?}"),
    }

    // Connect two concurrent clients over the same host tunnel
    let mut clients = Vec::new();
    for idx in 0..2 {
        let mode = if idx == 0 { "ws" } else { "pair" };
        let mut req = format!("ws://{addr}/v1/hosts/{host_id}/ws?mode={mode}")
            .into_client_request()
            .unwrap();
        req.headers_mut()
            .insert("X-Santty-Relay-Token", "relay-secret".parse().unwrap());
        let (ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
        clients.push(ws);
    }

    // Send distinct opaque E2E payloads from both clients and verify isolated routing
    clients[0]
        .send(WsMsg::Binary(b"client-zero-payload".to_vec().into()))
        .await
        .unwrap();
    clients[1]
        .send(WsMsg::Binary(b"client-one-payload".to_vec().into()))
        .await
        .unwrap();

    let r0 = tokio::time::timeout(Duration::from_secs(3), clients[0].next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let r1 = tokio::time::timeout(Duration::from_secs(3), clients[1].next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();

    assert_eq!(r0, WsMsg::Binary(b"echo:client-zero-payload".to_vec().into()));
    assert_eq!(r1, WsMsg::Binary(b"echo:client-one-payload".to_vec().into()));

    drop(clients);
    host_task.abort();
}

#[tokio::test]
async fn host_supersede_replaces_stale_connection_cleanly() {
    let addr = spawn_relay(test_config(vec![], false)).await;
    let host_key = SigningKey::from_bytes(&[22u8; 32]);

    let (mut old_ws, ready1) = connect_authenticated_host(addr, &host_key, None).await;
    let (mut new_ws, ready2) = connect_authenticated_host(addr, &host_key, None).await;
    assert_eq!(ready1.relay_host_id, ready2.relay_host_id);

    // Old host socket should receive a Close frame (superseded)
    let close_msg = tokio::time::timeout(Duration::from_secs(3), old_ws.next())
        .await
        .unwrap();
    match close_msg {
        Some(Ok(WsMsg::Close(Some(frame)))) => {
            assert_eq!(u16::from(frame.code), close_code::SUPERSEDED);
        }
        other => panic!("expected superseded close frame on old host, got {other:?}"),
    }

    // Even after old_ws is dropped, new_ws must remain registered and online
    drop(old_ws);
    tokio::time::sleep(Duration::from_millis(100)).await;

    let health: HealthResponse = reqwest::get(format!("http://{addr}/health"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(health.online_hosts, 1);

    // Verify new_ws can answer PING
    new_ws
        .send(WsMsg::Binary(TunnelFrame::ping(b"12345678".to_vec()).encode().into()))
        .await
        .unwrap();
    let pong = tokio::time::timeout(Duration::from_secs(3), new_ws.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    match pong {
        WsMsg::Binary(bytes) => {
            let f = TunnelFrame::decode(&bytes, 1024).unwrap();
            assert_eq!(f.kind, FrameKind::Pong);
            assert_eq!(f.payload, b"12345678");
        }
        other => panic!("expected Pong frame, got {other:?}"),
    }
}

#[tokio::test]
async fn offline_host_returns_503() {
    let addr = spawn_relay(test_config(vec![], false)).await;
    let fake_id = "0123456789abcdef0123456789abcdef";
    let req = format!("ws://{addr}/v1/hosts/{fake_id}/ws")
        .into_client_request()
        .unwrap();
    let err = tokio_tungstenite::connect_async(req).await.unwrap_err();
    match err {
        tokio_tungstenite::tungstenite::Error::Http(resp) => {
            assert_eq!(resp.status(), 503);
        }
        other => panic!("expected HTTP 503, got {other:?}"),
    }
}
