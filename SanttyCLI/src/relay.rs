use super::*;
use ed25519_dalek::VerifyingKey;
use futures_util::{SinkExt, StreamExt};
use santty_relay_proto::{
    TunnelFrame, decode_base64url, derive_relay_host_id,
    e2e::{Cipher, ClientHandshake},
    ports::Ports,
};
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Message, client::IntoClientRequest},
};

type Socket = WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>;

async fn receive(socket: &mut Socket) -> Result<Vec<u8>> {
    while let Some(frame) = socket.next().await {
        match frame? {
            Message::Binary(bytes) => return Ok(bytes.to_vec()),
            Message::Ping(_) | Message::Pong(_) => continue,
            _ => break,
        }
    }
    bail!("Relay connection closed")
}

pub async fn pair(app: Option<Uuid>) -> Result<Value> {
    let data: Value = serde_json::from_str(&read_input(65536)?)?;
    let payload = data.get("payload").unwrap_or(&data);
    let ep = payload["endpoints"]
        .as_array()
        .context("Missing endpoints")?
        .iter()
        .find(|e| e["relayURL"].is_string())
        .context("Relay is not configured")?;
    let mut config = json!({"url":ep["relayURL"],"key":ep["hostPubKey"],"relayToken":ep["relayToken"],"target":app.map(upper)});
    let result = exchange(
        &config,
        true,
        json!({"pairingCode":payload["pairingCode"],"deviceName":"Santty CLI"}),
    )
    .await?;
    config["token"] = json!(result["token"].as_str().context("Missing device token")?);
    Ok(config)
}
async fn connect(config: &Value, pair: bool, auth: &Value) -> Result<(Socket, Cipher, u8, Value)> {
    let bytes: [u8; 32] = decode_base64url(config["key"].as_str().context("Missing host key")?)?
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid key"))?;
    let key = VerifyingKey::from_bytes(&bytes)?;
    let raw = config["url"]
        .as_str()
        .context("Missing Relay URL")?
        .trim_end_matches('/');
    let mut url = url::Url::parse(&if raw.contains("://") {
        raw.to_owned()
    } else {
        format!("https://{raw}")
    })?;
    ensure!(
        url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none(),
        "Invalid Relay URL"
    );
    let scheme = match url.scheme() {
        "https" | "wss" => "wss",
        "http" | "ws" if matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]")) => {
            "ws"
        }
        _ => bail!("Relay requires WSS"),
    };
    url.set_scheme(scheme)
        .map_err(|_| anyhow::anyhow!("Invalid scheme"))?;
    let mut req = format!(
        "{}/v1/hosts/{}/ws?mode={}",
        url.as_str().trim_end_matches('/'),
        derive_relay_host_id(&bytes),
        if pair { "pair" } else { "ws" }
    )
    .into_client_request()?;
    if let Some(t) = config["relayToken"].as_str() {
        req.headers_mut().insert("x-santty-relay-token", t.parse()?);
    }
    let (mut socket, _) = connect_async(req).await?;
    let hello = ClientHandshake::begin(pair);
    socket.send(Message::binary(hello.bytes().to_vec())).await?;
    let mut cipher = hello
        .finish(&receive(&mut socket).await?, &key)
        .map_err(anyhow::Error::msg)?;
    socket
        .send(Message::binary(
            cipher
                .seal(if pair { 4 } else { 1 }, &serde_json::to_vec(auth)?)
                .map_err(anyhow::Error::msg)?,
        ))
        .await?;
    let (kind, data) = cipher
        .open(&receive(&mut socket).await?)
        .map_err(anyhow::Error::msg)?;
    Ok((socket, cipher, kind, serde_json::from_slice(&data)?))
}

pub async fn exchange(config: &Value, pair: bool, request: Value) -> Result<Value> {
    Ok(exchange_with_auth(config, pair, request).await?.0)
}

async fn exchange_with_auth(config: &Value, pair: bool, request: Value) -> Result<(Value, Value)> {
    let auth = if pair {
        request.clone()
    } else {
        json!({"token":config["token"]})
    };
    let (mut socket, mut cipher, kind, response) = connect(config, pair, &auth).await?;
    ensure!(
        kind == if pair { 5 } else { 2 },
        "Relay authentication or pairing rejected"
    );
    if pair {
        return Ok((response, Value::Null));
    }
    socket
        .send(Message::binary(
            cipher
                .seal(16, &serde_json::to_vec(&request)?)
                .map_err(anyhow::Error::msg)?,
        ))
        .await?;
    loop {
        let (kind, data) = cipher
            .open(&receive(&mut socket).await?)
            .map_err(anyhow::Error::msg)?;
        ensure!(kind == 16, "Unexpected Relay payload");
        let reply: Value = serde_json::from_slice(&data)?;
        if reply["id"] == request["id"] {
            return Ok((reply, response));
        }
    }
}

struct Listener {
    socket: TcpListener,
    remote: u16,
}

async fn listen(spec: &str) -> Result<Listener> {
    let (local, remote) = spec.split_once(':').unwrap_or((spec, spec));
    let remote = remote
        .parse::<std::num::NonZeroU16>()
        .context("Invalid remote port")?
        .get();
    let local = local
        .parse::<std::num::NonZeroU16>()
        .context("Invalid local port")?
        .get();
    let socket = match TcpListener::bind(("127.0.0.1", local)).await {
        Ok(socket) => socket,
        Err(e)
            if !spec.contains(':')
                && matches!(
                    e.kind(),
                    std::io::ErrorKind::AddrInUse | std::io::ErrorKind::PermissionDenied
                ) =>
        {
            TcpListener::bind(("127.0.0.1", 0)).await?
        }
        Err(e) => return Err(e).context(format!("Cannot listen on 127.0.0.1:{local}")),
    };
    Ok(Listener { socket, remote })
}

async fn accept(listeners: &[Listener]) -> Result<(TcpStream, u16)> {
    std::future::poll_fn(|cx| {
        for l in listeners {
            if let std::task::Poll::Ready(result) = l.socket.poll_accept(cx) {
                return std::task::Poll::Ready(Ok((result?.0, l.remote)));
            }
        }
        std::task::Poll::Pending
    })
    .await
}

async fn serve(listeners: &[Listener], mut socket: Socket, mut cipher: Cipher) -> Result<()> {
    let mut mux = Ports::default();
    let mut heartbeat = tokio::time::interval(Duration::from_secs(20));
    let mut last = tokio::time::Instant::now();
    loop {
        let outgoing = tokio::select! {
            _ = heartbeat.tick() => {
                ensure!(last.elapsed() < Duration::from_secs(60), "Port session timed out");
                Some(TunnelFrame::ping(Vec::new()))
            }
            local = accept(listeners) => {
                let (tcp, port) = local?;
                mux.accept(tcp, port)?
            },
            frame = mux.next_frame() => Some(frame?),
            raw = receive(&mut socket) => {
                let (kind, data) = cipher.open(&raw?).map_err(anyhow::Error::msg)?;
                ensure!(kind == 17, "Unexpected forwarding payload");
                last = tokio::time::Instant::now();
                mux.receive(&data, &[])?
            }
        };
        if let Some(frame) = outgoing {
            let sealed = cipher
                .seal(17, &frame.encode())
                .map_err(anyhow::Error::msg)?;
            timeout(
                Duration::from_secs(15),
                socket.send(Message::binary(sealed)),
            )
            .await??;
        }
    }
}

pub async fn forward(
    config: &Value,
    specs: &[String],
    json: bool,
    core: Option<&str>,
    host: Option<&str>,
    allow_device: Option<&str>,
) -> Result<()> {
    if let Some(host) = host {
        let key: [u8; 32] = decode_base64url(config["key"].as_str().context("Missing host key")?)?
            .try_into()
            .map_err(|_| anyhow::anyhow!("Invalid key"))?;
        ensure!(
            derive_relay_host_id(&key) == host,
            "Relay target does not match the workspace core"
        );
    }
    let run = run_forward(config, specs, json, core, allow_device);
    if core.is_none() {
        return run.await;
    }
    // A closed app pipe (including a crash) must release the listener even during reconnect.
    let (closed, mut eof) = tokio::sync::oneshot::channel();
    std::thread::spawn(move || {
        let _ = std::io::stdin().read(&mut [0]);
        let _ = closed.send(());
    });
    tokio::select! {
        _ = &mut eof => Ok(()),
        result = run => result,
    }
}

// Never queue requests for a later session while authenticating or checking its identity.
async fn rejecting_connections<T>(
    listeners: &[Listener],
    future: impl std::future::Future<Output = T>,
) -> Result<T> {
    tokio::pin!(future);
    loop {
        tokio::select! {
            result = &mut future => return Ok(result),
            local = accept(listeners) => drop(local?),
        }
    }
}

async fn run_forward(
    config: &Value,
    specs: &[String],
    json: bool,
    core: Option<&str>,
    mut allow_device: Option<&str>,
) -> Result<()> {
    ensure!((1..=64).contains(&specs.len()), "Choose 1 to 64 ports");
    let mut listeners = Vec::new();
    let mut ports = Vec::new();
    for spec in specs {
        let l = listen(spec).await?;
        ensure!(!ports.contains(&l.remote), "Duplicate remote port");
        ports.push(l.remote);
        listeners.push(l);
    }
    let mut auth = json!({"token":config["token"],"forwardPorts":ports});
    let mut first = true;
    let mut delay = 1;
    loop {
        let result = rejecting_connections(&listeners, async {
            if !first {
                tokio::time::sleep(Duration::from_secs(delay)).await;
            }
            timeout(Duration::from_secs(15), connect(config, false, &auth)).await?
        })
        .await?;
        let (socket, cipher, kind, response) = match result {
            Ok(v) => v,
            Err(e) if first => return Err(e),
            Err(_) => {
                delay = (delay * 2).min(30);
                continue;
            }
        };
        // Never repeat an approval on reconnect, including after a host revocation.
        auth["allowDevice"] = Value::Null;
        let denied = kind == 3 && response["status"] == 403;
        if let Some(core) = core.filter(|_| kind == 2 || (denied && json)) {
            // The control RPC and the data stream use the same in-memory pinned host key.
            let request = json!({"jsonrpc":"2.0","id":1,"method":"herdr.status"});
            let (status, session) = rejecting_connections(&listeners, async {
                timeout(
                    Duration::from_secs(20),
                    exchange_with_auth(config, false, request),
                )
                .await?
            })
            .await??;
            ensure!(
                status["result"]["available"] == true && status["result"]["coreID"] == core,
                "Relay target does not match the workspace core"
            );
            if denied {
                // Only the authenticated control session identifies this device, never its display name.
                let device = session["deviceID"]
                    .as_str()
                    .context("Missing paired device")?;
                Uuid::parse_str(device)?;
                ensure!(
                    response["portUnavailable"] != true,
                    "Port excluded or grant limit reached"
                );
                if first
                    && response["selfService"] == true
                    && let Some(expected) = allow_device.take()
                {
                    ensure!(
                        ports.len() == 1 && device == expected,
                        "Paired device changed"
                    );
                    auth["allowDevice"] = json!(device);
                    continue;
                }
                println!(
                    "{}",
                    json!({"status":"needsGrant","deviceID":device,"hostPubKey":config["key"],
                        "selfService":response["selfService"]})
                );
                return Ok(());
            }
        }
        ensure!(
            kind == 2,
            "Relay device or port denied. Check 'santty server mobile ports' on the host"
        );
        ensure!(
            response["forwardPorts"] == auth["forwardPorts"],
            "Host does not support port forwarding"
        );
        for l in &listeners {
            let port = l.socket.local_addr()?.port();
            if json {
                println!(
                    "{}",
                    json!({"localPort":port,"remotePort":l.remote,"status":"forwarding"})
                );
            } else {
                println!("127.0.0.1:{port} -> remote localhost:{}", l.remote);
            }
        }
        let _ = serve(&listeners, socket, cipher).await;
        if json && core.is_some() {
            println!("{}", json!({"status":"reconnecting"}));
        } else {
            eprintln!("Relay disconnected. Reconnecting…");
        }
        first = false;
        delay = 1;
    }
}
