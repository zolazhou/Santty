//! One host connection per configured relay. Each stream owns its handshake,
//! counters and subscriptions and is dropped with the transport on reconnect.
use super::*;
use ed25519_dalek::Signer;
use santty_relay_proto::{
    FrameKind, HostAuth, HostChallenge, HostReady, TunnelFrame, e2e, host_auth_signing_message,
};
use std::collections::HashMap;
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc};
use tokio_tungstenite::{
    connect_async,
    tungstenite::{Message as Wire, client::IntoClientRequest},
};
use url::Url;

pub(super) fn base(raw: &str) -> Result<Url> {
    let raw = raw.trim().trim_end_matches('/');
    let url = if raw.contains("://") {
        Url::parse(raw)?
    } else {
        Url::parse(&format!("https://{raw}"))?
    };
    ensure!(
        matches!(url.scheme(), "http" | "https" | "ws" | "wss")
            && url.host().is_some()
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none(),
        "Invalid relay URL"
    );
    Ok(url)
}
#[derive(Default)]
pub(super) struct Connection {
    task: Option<tokio::task::JoinHandle<()>>,
    state: Option<watch::Receiver<usize>>,
}
impl Connection {
    pub fn stop(&mut self) {
        if let Some(t) = self.task.take() {
            t.abort()
        }
        self.state = None
    }
    pub fn start(&mut self, s: Arc<Server>, relay: Relay, key: SigningKey) {
        self.stop();
        let (tx, rx) = watch::channel(0);
        self.state = Some(rx);
        self.task = Some(tokio::spawn(async move {
            let mut delay = 1;
            loop {
                let _ = connect(&s, &relay, &key, &tx).await;
                if tx.send_replace(0) != 0 {
                    delay = 1
                }
                sleep(Duration::from_secs(delay)).await;
                delay = (delay * 2).min(30);
            }
        }));
    }
    pub fn status(&self, g: &Gateway) -> MobileRelayStatus {
        let c = &g.config.relay;
        let (pk, id) = g.identity();
        let count = self.state.as_ref().map(|r| *r.borrow()).unwrap_or(0);
        MobileRelayStatus {
            enabled: c.enabled,
            state: if self.task.is_none() {
                "disabled"
            } else if count > 0 {
                "connected"
            } else {
                "connecting"
            }
            .into(),
            relayURL: (!c.url.is_empty()).then(|| c.url.clone()),
            hostPubKey: Some(pk),
            relayHostID: Some(id),
            latencyMs: None,
            activeStreams: count.saturating_sub(1) as i64,
            lastError: None,
            hasHostToken: !c.host_token.is_empty(),
            hasClientToken: !c.client_token.is_empty(),
        }
    }
}
type Socket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;
async fn handshake(c: &Relay, key: &SigningKey) -> Result<(Socket, HostReady)> {
    let mut url = base(&c.url)?;
    let scheme = if matches!(url.scheme(), "https" | "wss") {
        "wss"
    } else {
        "ws"
    };
    url.set_scheme(scheme)
        .map_err(|_| anyhow::anyhow!("Invalid scheme"))?;
    let mut req =
        format!("{}/v1/host/connect", url.as_str().trim_end_matches('/')).into_client_request()?;
    if !c.host_token.is_empty() {
        req.headers_mut()
            .insert("Authorization", format!("Bearer {}", c.host_token).parse()?);
    }
    let (mut socket, _) = connect_async(req).await?;
    let challenge: HostChallenge =
        serde_json::from_slice(&socket.next().await.context("closed")??.into_data())?;
    ensure!(
        challenge.kind == "challenge" && challenge.protocol_version == 1,
        "Invalid host challenge"
    );
    let nonce = decode_base64url(&challenge.nonce)?
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid nonce"))?;
    let public = key.verifying_key().to_bytes();
    let sig = key.sign(&host_auth_signing_message(
        &nonce,
        &public,
        challenge.server_time_ms,
    ));
    let auth = HostAuth {
        kind: "auth".into(),
        protocol_version: 1,
        host_pub_key: encode_base64url(&public),
        signature: encode_base64url(&sig.to_bytes()),
        host_name: None,
        max_concurrent_streams: Some(32),
    };
    socket
        .send(Wire::text(serde_json::to_string(&auth)?))
        .await?;
    let ready: HostReady =
        serde_json::from_slice(&socket.next().await.context("closed")??.into_data())?;
    ensure!(
        ready.kind == "ready" && ready.relay_host_id == derive_relay_host_id(&public),
        "Invalid relay identity"
    );
    Ok((socket, ready))
}
async fn connect(
    s: &Arc<Server>,
    config: &Relay,
    key: &SigningKey,
    state: &watch::Sender<usize>,
) -> Result<()> {
    let (mut socket, ready) = timeout(Duration::from_secs(15), handshake(config, key)).await??;
    let max = ready.max_frame_bytes.min(4 * 1024 * 1024);
    let window = ready
        .initial_stream_window_bytes
        .clamp(64 * 1024, 16 * 1024 * 1024);
    let mut streams = HashMap::<u32, ActiveStream>::new();
    let mut tasks = tokio::task::JoinSet::new();
    let (tx, mut rx) = mpsc::channel::<TunnelFrame>(32);
    let period = Duration::from_millis(ready.heartbeat_interval_ms.clamp(5000, 60000));
    let mut heartbeat = tokio::time::interval(period);
    let mut last = Instant::now();
    state.send_replace(1);
    loop {
        let outgoing = tokio::select! {
            _ = heartbeat.tick() => {
                ensure!(last.elapsed() < period * 3, "relay heartbeat expired");
                TunnelFrame::ping(vec![])
            }
            Some(done) = tasks.join_next() => {
                let Ok(id) = done else { continue };
                if streams.remove(&id).is_none() { continue }
                state.send_replace(streams.len() + 1);
                TunnelFrame::close(id, 1000, "closed")
            }
            Some(frame) = rx.recv() => {
                if !streams.contains_key(&frame.stream_id) { continue }
                frame
            }
            raw = socket.next() => {
                let msg = raw.context("closed")??;
                last = Instant::now();
                let Wire::Binary(data) = msg else {
                    if msg.is_close() { return Ok(()) }
                    continue
                };
                let frame = TunnelFrame::decode(&data, max)?;
                let id = frame.stream_id;
                match frame.kind {
                    FrameKind::Ping => TunnelFrame::pong(frame.payload),
                    FrameKind::Open if id != 0 && !streams.contains_key(&id) => {
                        if streams.len() >= 32 {
                            TunnelFrame::close(id, 4030, "too many streams")
                        } else {
                            // Parallel TCP channels can fill 16 slots well below the advertised byte window.
                            let (sender, inbound) = mpsc::channel(1024);
                            let budget = Arc::new(Semaphore::new(window as usize));
                            let credit = Arc::new(Semaphore::new(window as usize));
                            let stream = Stream { id, inbound, tx: tx.clone(), max, credit: credit.clone(), window };
                            let server = s.clone();
                            let key = key.clone();
                            let task = tasks.spawn(async move {
                                let _ = stream.run(server, key).await;
                                id
                            });
                            streams.insert(id, ActiveStream { sender, task, credit, budget });
                            state.send_replace(streams.len() + 1);
                            TunnelFrame::open_ack(id, window)
                        }
                    }
                    FrameKind::Data => {
                        let Some(stream) = streams.get(&id) else { continue };
                        if let Ok(permit) = stream.budget.clone().try_acquire_many_owned(frame.payload.len() as u32)
                            && stream.sender.try_send((frame.payload, permit)).is_ok() { continue }
                        if let Some(stream) = streams.remove(&id) { stream.task.abort() }
                        state.send_replace(streams.len() + 1);
                        TunnelFrame::close(id, 4030, "backpressure")
                    }
                    FrameKind::Close => {
                        if let Some(stream) = streams.remove(&id) { stream.task.abort() }
                        state.send_replace(streams.len() + 1);
                        continue
                    }
                    FrameKind::Credit => {
                        if let Some(stream) = streams.get(&id) {
                            let grant = frame.parse_u32_le().context("invalid credit")? as usize;
                            let used = (window as usize).saturating_sub(stream.credit.available_permits());
                            stream.credit.add_permits(grant.min(used));
                        }
                        continue
                    }
                    FrameKind::Pong => continue,
                    _ => bail!("Invalid tunnel frame"),
                }
            }
        };
        timeout(
            Duration::from_secs(10),
            socket.send(Wire::binary(outgoing.encode())),
        )
        .await??;
    }
}
struct ActiveStream {
    sender: mpsc::Sender<(Vec<u8>, OwnedSemaphorePermit)>,
    budget: Arc<Semaphore>,
    task: tokio::task::AbortHandle,
    credit: Arc<Semaphore>,
}
struct Stream {
    credit: Arc<Semaphore>,
    window: u32,
    id: u32,
    inbound: mpsc::Receiver<(Vec<u8>, OwnedSemaphorePermit)>,
    tx: mpsc::Sender<TunnelFrame>,
    max: u32,
}
impl Stream {
    async fn send(&self, data: Vec<u8>) -> Result<()> {
        ensure!(data.len() <= self.max as usize, "oversized frame");
        // The relay batches acknowledgements. A frame larger than the remaining
        // window may finish, but a stalled stream cannot block another stream.
        let first = timeout(Duration::from_secs(15), self.credit.acquire()).await??;
        first.forget();
        let extra = data.len().saturating_sub(1).min(self.window as usize);
        let _ = self.credit.forget_permits(extra);
        self.tx.send(TunnelFrame::data(self.id, data)).await?;
        Ok(())
    }
    async fn receive(&mut self) -> Result<Vec<u8>> {
        let data = self.inbound.recv().await.context("closed")?.0;
        self.tx
            .send(TunnelFrame::credit(self.id, data.len() as u32))
            .await?;
        Ok(data)
    }
    async fn run(mut self, s: Arc<Server>, key: SigningKey) -> Result<()> {
        let hello = timeout(Duration::from_secs(15), self.receive()).await??;
        let (server_hello, mut cipher) = e2e::accept(&hello, &key).map_err(anyhow::Error::msg)?;
        self.send(server_hello).await?;
        let frame = timeout(Duration::from_secs(15), self.receive()).await??;
        let (kind, payload) = cipher.open(&frame).map_err(anyhow::Error::msg)?;
        let mut g = s.mobile.lock().await;
        if kind == 4 && hello[2] & 2 != 0 {
            let pair = g.exchange(serde_json::from_slice(&payload)?, &s.info.daemonID);
            drop(g);
            let (k, v) = match pair {
                Ok(v) => (5, v),
                Err(_) => (6, json!({"status":401,"message":"Invalid pairing code"})),
            };
            self.send(
                cipher
                    .seal(k, &serde_json::to_vec(&v)?)
                    .map_err(anyhow::Error::msg)?,
            )
            .await?;
            // Wait until the peer has read the response before closing the stream.
            let _ = timeout(Duration::from_secs(5), self.receive()).await;
            return Ok(());
        }
        ensure!(kind == 1 && hello[2] & 2 == 0, "expected authentication");
        let auth: Value = serde_json::from_slice(&payload)?;
        let id = g.authenticate(auth["token"].as_str().context("missing token")?);
        let mut sessions = g.sessions.subscribe();
        drop(g);
        let Some(id) = id else {
            self.send(
                cipher
                    .seal(3, br#"{"status":401,"message":"Invalid Bearer token"}"#)
                    .map_err(anyhow::Error::msg)?,
            )
            .await?;
            let _ = timeout(Duration::from_secs(2), self.receive()).await;
            return Ok(());
        };
        // Negotiate before routing binary frames. Older hosts omit the acknowledgement.
        let ports = auth
            .get("forwardPorts")
            .map(|v| serde_json::from_value::<Vec<u16>>(v.clone()))
            .transpose()?;
        let mut ok = json!({"deviceID":id,"hostID":s.info.hostID,"protocolVersion":2});
        if let Some(ports) = &ports {
            let approve = auth["allowDevice"].as_str() == Some(id.as_str());
            let denial = s.mobile.lock().await.request_forward(&id, ports, approve)?;
            if let Some(denial) = denial {
                self.send(
                    cipher
                        .seal(3, &serde_json::to_vec(&denial)?)
                        .map_err(anyhow::Error::msg)?,
                )
                .await?;
                let _ = timeout(Duration::from_secs(2), self.receive()).await;
                return Ok(());
            }
            ok["forwardPorts"] = json!(ports);
        }
        self.send(
            cipher
                .seal(2, &serde_json::to_vec(&ok)?)
                .map_err(anyhow::Error::msg)?,
        )
        .await?;
        if let Some(ports) = ports {
            let mut mux = santty_relay_proto::ports::Ports::default();
            loop {
                let outgoing = tokio::select! {
                    changed = sessions.changed() => {
                        if changed.is_err() || !s.mobile.lock().await.permits(&id, &ports) {
                            return Ok(());
                        }
                        continue
                    }
                    frame = self.inbound.recv() => {
                        let raw = frame.context("closed")?.0;
                        self.tx.send(TunnelFrame::credit(self.id, raw.len() as u32)).await?;
                        let (kind, data) = cipher.open(&raw).map_err(anyhow::Error::msg)?;
                        ensure!(kind == 17, "Invalid forwarding payload");
                        let Some(reply) = mux.receive(&data, &ports)? else { continue };
                        reply
                    }
                    frame = mux.next_frame() => frame?,
                };
                self.send(
                    cipher
                        .seal(17, &outgoing.encode())
                        .map_err(anyhow::Error::msg)?,
                )
                .await?;
            }
        }
        let mut subs = Subscriptions {
            app: Default::default(),
            models: None,
            workspace: None,
            git: Default::default(),
            runtime: Default::default(),
            herdr: Default::default(),
        };
        subs.app.relay = true;
        while sessions.borrow_and_update().contains(&id) {
            let reply = tokio::select! {
                biased;
                status = sessions.changed() => {
                    if status.is_err() { break }
                    continue
                }
                Some(v)=subs.git.next()=>v,
                result=subs.runtime.next()=>result?,
                push = subs.herdr.next() => match push? {
                    herdr::Push::Event(event) => event,
                    herdr::Push::Binary(bytes) => {
                        self.send(cipher.seal(17, &bytes).map_err(anyhow::Error::msg)?).await?;
                        continue
                    }
                },
                raw = self.receive() => {
                    let (kind, data) = cipher.open(&raw?).map_err(anyhow::Error::msg)?;
                    match kind {
                        16 => match s.request(std::str::from_utf8(&data)?, &mut subs, &mut false, false).await?{Some(v)=>v,None=>continue},
                        17 => { subs.herdr.forward(&data).await?; continue }
                        18 => {
                            self.send(cipher.seal(19, &data).map_err(anyhow::Error::msg)?).await?;
                            continue
                        }
                        19 => continue,
                        _ => bail!("Invalid app frame"),
                    }
                }
                Some(next) = changed(&mut subs.models) => json!({"jsonrpc":"2.0","method":"models.updated","params":next}),
                Some(next) = changed(&mut subs.workspace) => json!({"jsonrpc":"2.0","method":"workspaces.updated","params":next})
            };
            self.send(
                cipher
                    .seal(16, &serde_json::to_vec(&reply)?)
                    .map_err(anyhow::Error::msg)?,
            )
            .await?;
        }
        Ok(())
    }
}
