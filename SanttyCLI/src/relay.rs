use super::*;
use ed25519_dalek::VerifyingKey;
use futures_util::{SinkExt, StreamExt};
use santty_relay_proto::{decode_base64url, derive_relay_host_id, e2e::ClientHandshake};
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
pub async fn exchange(config: &Value, pair: bool, request: Value) -> Result<Value> {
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
    let auth = if pair {
        request.clone()
    } else {
        json!({"token":config["token"]})
    };
    socket
        .send(Message::binary(
            cipher
                .seal(if pair { 4 } else { 1 }, &serde_json::to_vec(&auth)?)
                .map_err(anyhow::Error::msg)?,
        ))
        .await?;
    let (kind, data) = cipher
        .open(&receive(&mut socket).await?)
        .map_err(anyhow::Error::msg)?;
    ensure!(
        kind == if pair { 5 } else { 2 },
        "Relay authentication or pairing rejected"
    );
    if pair {
        return Ok(serde_json::from_slice(&data)?);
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
        let response: Value = serde_json::from_slice(&data)?;
        if response["id"] == request["id"] {
            return Ok(response);
        }
    }
}
