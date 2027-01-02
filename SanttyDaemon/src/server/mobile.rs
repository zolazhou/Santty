mod relay;
use super::*;
use axum::{
    Json, Router,
    extract::{
        DefaultBodyLimit, State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use ed25519_dalek::SigningKey;
use mdns_sd::{IfKind, ServiceDaemon, ServiceInfo};
use rand::{Rng, rngs::OsRng};
use santty_daemon_proto::UnixMsI64;
use santty_relay_proto::{decode_base64url, derive_relay_host_id, encode_base64url};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use tokio::net::TcpListener;

fn now() -> UnixMsI64 {
    UnixMsI64(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as i64,
    )
}
fn secret() -> String {
    encode_base64url(&OsRng.r#gen::<[u8; 32]>())
}
fn digest(token: &str) -> String {
    hex::encode(Sha256::digest(token.as_bytes()))
}
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields, rename_all = "camelCase")]
struct Relay {
    enabled: bool,
    #[serde(rename = "relayURL")]
    url: String,
    host_token: String,
    client_token: String,
}
#[derive(Clone, Serialize, Deserialize)]
struct Device {
    #[serde(flatten)]
    summary: MobileDeviceSummary,
    #[serde(rename = "tokenHashHex")]
    hash: String,
    #[serde(
        default,
        rename = "forwardPorts",
        skip_serializing_if = "Vec::is_empty"
    )]
    ports: Vec<u16>,
    #[serde(
        default,
        rename = "selfService",
        skip_serializing_if = "std::ops::Not::not"
    )]
    self_service: bool,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Config {
    #[serde(default, rename = "hostID")]
    id: String,
    #[serde(default)]
    host_identity_seed: String,
    enabled: bool,
    bind_host: String,
    port: u16,
    devices: Vec<Device>,
    #[serde(default)]
    relay: Relay,
}
// Match MobileAuthStore's route order. Fake-IP proxy interfaces cannot reach the host.
fn address_priority(ip: std::net::Ipv4Addr, name: &str) -> Option<u8> {
    let [a, b, ..] = ip.octets();
    if matches!(a, 0 | 127 | 224..) || ip.is_link_local() || (a == 198 && matches!(b, 18 | 19)) {
        return None;
    }
    let has_prefix = |prefixes: &[&str]| prefixes.iter().any(|p| name.starts_with(p));
    Some(
        if a == 100 && (64..128).contains(&b) || name.starts_with("tailscale") {
            1
        } else if has_prefix(&["zt", "wg", "utun", "tun", "tap", "ppp", "ipsec"]) {
            2
        } else if has_prefix(&[
            "bridge", "vmnet", "virbr", "br-", "docker", "podman", "veth", "cni", "flannel",
        ]) {
            3
        } else if ip.is_private() {
            0
        } else {
            4
        },
    )
}
// A gateway bound to the Wi-Fi address must be discoverable there without
// advertising other addresses (especially a simultaneous VPN or tailnet).
fn mdns_interface(
    host: &str,
    mut interfaces: impl Iterator<Item = (std::net::IpAddr, String)>,
) -> Option<IfKind> {
    match host {
        "0.0.0.0" => Some(IfKind::All),
        "127.0.0.1" => Some(IfKind::LoopbackV4),
        _ => {
            let ip = host.parse::<std::net::Ipv4Addr>().ok()?;
            let (addr, name) = interfaces.find(|(addr, _)| *addr == ip)?;
            (address_priority(ip, &name) == Some(0)).then_some(IfKind::Addr(addr))
        }
    }
}

struct Pairing {
    code: String,
    expires: UnixMsI64,
    attempts: u8,
}
pub(super) struct Gateway {
    last_error: Option<String>,
    connection: relay::Connection,
    path: PathBuf,
    config: Config,
    key: SigningKey,
    name: String,
    pairing: Option<Pairing>,
    task: Option<tokio::task::JoinHandle<()>>,
    mdns: Option<ServiceDaemon>,
    sessions: watch::Sender<Vec<String>>,
}
impl Gateway {
    pub fn open(home: &Path) -> Result<Self> {
        let run = home.join("run");
        storage::private_dir(&run)?;
        let path = run.join("mobile-server.json");
        let mut config: Config = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Config {
                id: String::new(),
                host_identity_seed: String::new(),
                enabled: false,
                bind_host: "0.0.0.0".into(),
                port: 47821,
                devices: vec![],
                relay: Relay::default(),
            },
            Err(e) => return Err(e.into()),
        };
        let upgrade = config.id.trim().is_empty() || config.host_identity_seed.trim().is_empty();
        if config.id.trim().is_empty() {
            config.id = SwiftUuid::random().to_string()
        }
        if config.host_identity_seed.trim().is_empty() {
            config.host_identity_seed = secret()
        }
        let key = SigningKey::from_bytes(
            &decode_base64url(&config.host_identity_seed)?
                .try_into()
                .map_err(|_| anyhow::anyhow!("Invalid mobile seed"))?,
        );
        if upgrade {
            storage::atomic(&path, &serde_json::to_vec(&config)?)?;
        }
        let name = std::env::var("HOSTNAME")
            .ok()
            .or_else(|| fs::read_to_string("/etc/hostname").ok())
            .unwrap_or_else(|| "Santty".into())
            .trim()
            .to_owned();
        let (sessions, _) = watch::channel(
            config
                .devices
                .iter()
                .map(|d| d.summary.id.clone())
                .collect(),
        );
        Ok(Self {
            last_error: None,
            connection: Default::default(),
            config,
            key,
            name,
            path,
            pairing: None,
            task: None,
            mdns: None,
            sessions,
        })
    }
    pub fn host_id(&self) -> String {
        self.config.id.clone()
    }
    fn persist(&mut self, next: Config) -> Result<()> {
        storage::atomic(&self.path, &serde_json::to_vec(&next)?)?;
        self.config = next;
        self.sessions.send_replace(
            self.config
                .devices
                .iter()
                .map(|d| d.summary.id.clone())
                .collect(),
        );
        Ok(())
    }
    fn identity(&self) -> (String, String) {
        let pk = self.key.verifying_key().to_bytes();
        (encode_base64url(&pk), derive_relay_host_id(&pk))
    }
    fn endpoints(&self) -> MobileHostEndpointsResult {
        let (public, relay) = self.identity();
        let c = &self.config;
        let mut endpoints = vec![];
        let ips = if c.bind_host == "0.0.0.0" {
            let mut seen = std::collections::HashSet::new();
            let mut ips = vec![];
            for iface in if_addrs::get_if_addrs().unwrap_or_default() {
                if let std::net::IpAddr::V4(ip) = iface.ip()
                    && iface.is_oper_up()
                    && let Some(priority) = address_priority(ip, &iface.name)
                    && seen.insert(ip)
                {
                    ips.push((priority, ip.to_string(), Some(iface.name)));
                }
            }
            ips.sort_by_key(|v| v.0);
            ips
        } else {
            vec![(0, c.bind_host.clone(), None)]
        };
        for (priority, host, interface) in ips {
            let kind = match host.parse::<std::net::Ipv4Addr>() {
                Ok(ip)
                    if priority == 1
                        || ip.octets()[0] == 100 && (64..128).contains(&ip.octets()[1]) =>
                {
                    MobileEndpointKind::Tailscale
                }
                Ok(ip) if ip.is_private() || ip.is_loopback() => MobileEndpointKind::Lan,
                _ => MobileEndpointKind::Custom,
            };
            endpoints.push(MobileEndpointHint {
                kind,
                host,
                port: c.port,
                useTLS: false,
                path: "/ws".into(),
                label: None,
                interfaceName: interface,
                relayURL: None,
                relayHostID: None,
                hostPubKey: None,
                relayToken: None,
            });
        }
        if c.relay.enabled
            && let Ok(url) = relay::base(&c.relay.url)
        {
            endpoints.push(MobileEndpointHint {
                kind: MobileEndpointKind::Relay,
                host: url.host_str().unwrap_or_default().into(),
                port: url.port_or_known_default().unwrap_or(443),
                useTLS: matches!(url.scheme(), "https" | "wss"),
                path: format!("{}/v1/hosts/{relay}/ws", url.path().trim_end_matches('/')),
                label: Some("Relay".into()),
                interfaceName: None,
                relayURL: Some(c.relay.url.clone()),
                relayHostID: Some(relay.clone()),
                hostPubKey: Some(public.clone()),
                relayToken: (!c.relay.client_token.is_empty())
                    .then(|| c.relay.client_token.clone()),
            });
        }
        MobileHostEndpointsResult {
            hostID: c.id.clone(),
            hostName: self.name.clone(),
            port: c.port,
            hostPubKey: Some(public),
            relayHostID: Some(relay),
            endpoints,
        }
    }
    fn advertise(&self) -> Result<ServiceDaemon> {
        let interfaces = if_addrs::get_if_addrs()
            .unwrap_or_default()
            .into_iter()
            .filter(|iface| iface.is_oper_up())
            .map(|iface| (iface.ip(), iface.name));
        let scope = mdns_interface(&self.config.bind_host, interfaces)
            .context("Not a local discovery interface")?;
        let service = ServiceDaemon::new()?;
        if !matches!(scope, IfKind::All) {
            service.disable_interface(IfKind::All)?;
            service.enable_interface(scope)?;
        }
        let host = format!("santty-{}.local.", self.config.id);
        let properties = [("hid", self.config.id.as_str()), ("v", "2")];
        let info = ServiceInfo::new(
            "_santty._tcp.local.",
            &self.name,
            &host,
            "",
            self.config.port,
            &properties[..],
        )?
        .enable_addr_auto();
        service.register(info)?;
        Ok(service)
    }
    pub(super) fn stop(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort()
        }
        if let Some(mdns) = self.mdns.take() {
            let _ = mdns.shutdown();
        }
        self.connection.stop();
        // Close the old watch channel. A rapid disable/enable must invalidate
        // its sockets even when both updates precede the next receive.
        self.sessions = watch::channel(Vec::new()).0;
        self.pairing = None;
    }
    pub async fn resume(&mut self, server: &Arc<Server>) {
        // Keep local management available if the configured port is busy.
        if let Err(error) = self.apply(server, None).await {
            self.last_error = Some(error.to_string());
        }
    }
    async fn apply(
        &mut self,
        server: &Arc<Server>,
        params: Option<MobileServerConfigureParams>,
    ) -> Result<()> {
        let mut c = self.config.clone();
        let change = params.is_some();
        if let Some(p) = params {
            c.enabled = p.enabled;
            if let Some(host) = p.bindHost {
                c.bind_host = host
            }
            if let Some(port) = p.port {
                c.port = port
            }
            if let Some(enable) = p.relayEnabled {
                c.relay.enabled = enable;
            }
            if let Some(url) = p.relayURL {
                c.relay.url = url.trim().trim_end_matches('/').to_owned()
            }
            if let Some(token) = p.relayHostToken {
                c.relay.host_token = token
            }
            if let Some(token) = p.relayClientToken {
                c.relay.client_token = token
            }
            if c.relay.enabled {
                relay::base(&c.relay.url)?;
            }
        }
        let same = self.task.is_some()
            && c.enabled
            && c.port == self.config.port
            && c.bind_host == self.config.bind_host;
        let listener = if c.enabled && !same {
            let listener = TcpListener::bind((c.bind_host.as_str(), c.port)).await?;
            c.port = listener.local_addr()?.port();
            Some(listener)
        } else {
            None
        };
        if change {
            self.persist(c)?
        }
        self.last_error = None;
        if !same {
            self.stop();
        }
        self.connection.stop();
        if self.config.enabled && self.config.relay.enabled {
            self.connection
                .start(server.clone(), self.config.relay.clone(), self.key.clone());
        }
        if same {
            return Ok(());
        }
        if let Some(listener) = listener {
            self.sessions.send_replace(
                self.config
                    .devices
                    .iter()
                    .map(|d| d.summary.id.clone())
                    .collect(),
            );
            self.mdns = self.advertise().ok();
            let app = routes(server);
            self.task = Some(tokio::spawn(async move {
                let _ = axum::serve(listener, app).await;
            }));
        }
        Ok(())
    }
    pub async fn manage(&mut self, s: &Arc<Server>, method: &str, v: Value) -> Result<Value> {
        match method {
            "mobile.configure" => self.apply(s, Some(serde_json::from_value(v)?)).await?,
            "mobile.endpoints" => return Ok(json!(self.endpoints())),
            "mobile.pair.create" => {
                ensure!(self.task.is_some(), "Gateway disabled");
                let code = format!("{:06}", OsRng.gen_range(0..1_000_000));
                let expires = UnixMsI64(now().0 + 300000);
                let ep = self.endpoints();
                let payload = MobilePairingQRPayload {
                    version: 1,
                    hostName: ep.hostName,
                    daemonID: s.info.daemonID.clone(),
                    hostID: Some(ep.hostID),
                    hostPubKey: ep.hostPubKey,
                    relayHostID: ep.relayHostID,
                    hosts: ep
                        .endpoints
                        .iter()
                        .filter(|e| e.relayURL.is_none())
                        .map(|e| e.host.clone())
                        .collect(),
                    port: ep.port,
                    pairingCode: format!("{}-{}", &code[..3], &code[3..]),
                    endpoints: Some(ep.endpoints),
                };
                self.pairing = Some(Pairing {
                    code,
                    expires,
                    attempts: 0,
                });
                return Ok(json!(MobilePairCreateResult {
                    payload,
                    expiresAtMs: expires
                }));
            }
            "mobile.ports" => {
                let p: MobileDevicePorts = serde_json::from_value(v)?;
                let id = p.deviceID.as_str();
                let mut next = self.config.clone();
                let device = next
                    .devices
                    .iter_mut()
                    .find(|d| d.summary.id == id)
                    .context("Unknown paired device")?;
                let update = p.ports.is_some() || p.selfService.is_some();
                if let Some(mut ports) = p.ports {
                    ports.sort_unstable();
                    ports.dedup();
                    ensure!(
                        ports.len() <= 64 && !ports.contains(&0) && !ports.contains(&next.port),
                        "Choose up to 64 nonzero ports excluding the gateway port"
                    );
                    device.ports = ports;
                    // An explicit host allowlist must also prevent re-grant after revocation.
                    device.self_service = false;
                } else if let Some(enabled) = p.selfService {
                    device.self_service = enabled;
                }
                let result =
                    json!({"deviceID":id, "ports":device.ports, "selfService":device.self_service});
                if update {
                    self.persist(next)?;
                }
                return Ok(result);
            }
            "mobile.device.revoke" => {
                let p: MobileRevokeDeviceParams = serde_json::from_value(v)?;
                let mut next = self.config.clone();
                next.devices.retain(|d| d.summary.id != p.deviceID);
                self.persist(next)?;
            }
            "mobile.status" => {}
            _ => bail!("Method not found"),
        }
        let ep = self.endpoints();
        Ok(json!(MobileServerStatus {
            enabled: self.config.enabled,
            listening: self.task.is_some(),
            bindHost: self.config.bind_host.clone(),
            port: ep.port,
            hostName: ep.hostName,
            daemonID: s.info.daemonID.clone(),
            hostID: Some(ep.hostID),
            hostPubKey: ep.hostPubKey,
            relayHostID: ep.relayHostID,
            addresses: ep
                .endpoints
                .iter()
                .filter(|e| e.relayURL.is_none())
                .map(|e| e.host.clone())
                .collect(),
            endpoints: Some(ep.endpoints),
            devices: self
                .config
                .devices
                .iter()
                .map(|d| d.summary.clone())
                .collect(),
            lastError: self.last_error.clone(),
            relay: Some(self.connection.status(self))
        }))
    }
    fn exchange(&mut self, p: PairRequest, daemon_id: &str) -> Result<Value> {
        let mut pairing = self.pairing.take().context("No pairing")?;
        let at = now();
        ensure!(at.0 <= pairing.expires.0, "Expired");
        let digits = p
            .pairing_code
            .bytes()
            .filter(u8::is_ascii_digit)
            .collect::<Vec<_>>();
        if !bool::from(pairing.code.as_bytes().ct_eq(&digits)) {
            pairing.attempts += 1;
            if pairing.attempts < 5 {
                self.pairing = Some(pairing)
            }
            bail!("Invalid code")
        }
        let token = secret();
        let id = SwiftUuid::random().to_string();
        let name = p.device_name.trim().chars().take(80).collect::<String>();
        let mut next = self.config.clone();
        next.devices.push(Device {
            summary: MobileDeviceSummary {
                id: id.clone(),
                name: if name.is_empty() {
                    "iOS Device".into()
                } else {
                    name
                },
                createdAtMs: at,
                lastSeenAtMs: at,
            },
            hash: digest(&token),
            ports: vec![],
            self_service: false,
        });
        self.persist(next)?;
        let ep = self.endpoints();
        Ok(
            json!({"token":token,"deviceID":id,"daemonID":daemon_id,"hostID":ep.hostID,"hostPubKey":ep.hostPubKey,"relayHostID":ep.relayHostID,"hostName":ep.hostName,"protocolVersion":2,"endpoints":ep.endpoints}),
        )
    }
    fn request_forward(&mut self, id: &str, ports: &[u16], approve: bool) -> Result<Option<Value>> {
        if self.permits(id, ports) {
            return Ok(None);
        }
        let mut next = self.config.clone();
        let device = next
            .devices
            .iter_mut()
            .find(|d| d.summary.id == id)
            .context("Unknown device")?;
        let valid =
            matches!(ports, [port] if *port != 0 && *port != next.port && device.ports.len() < 64);
        if !approve || !device.self_service || !valid {
            return Ok(Some(
                json!({"status":403,"message":"Port forwarding denied",
                "selfService":device.self_service,"portUnavailable":!valid}),
            ));
        }
        device.ports.push(ports[0]);
        device.ports.sort_unstable();
        self.persist(next)?;
        Ok(None)
    }
    fn allowed_ports(&self, id: &str) -> &[u16] {
        self.config
            .devices
            .iter()
            .find(|d| d.summary.id == id)
            .map_or(&[], |d| d.ports.as_slice())
    }
    fn permits(&self, id: &str, ports: &[u16]) -> bool {
        let allowed = self.allowed_ports(id);
        (1..=64).contains(&ports.len())
            && ports
                .iter()
                .all(|&port| port != 0 && port != self.config.port && allowed.contains(&port))
    }
    fn authenticate(&mut self, token: &str) -> Option<String> {
        let hash = digest(token.trim());
        let index = self
            .config
            .devices
            .iter()
            .position(|d| bool::from(d.hash.as_bytes().ct_eq(hash.as_bytes())))?;
        let mut next = self.config.clone();
        let device = &mut next.devices[index].summary;
        let id = device.id.clone();
        device.lastSeenAtMs = now();
        self.persist(next).ok()?;
        Some(id)
    }
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PairRequest {
    pairing_code: String,
    device_name: String,
}
async fn pair(State(s): State<Arc<Server>>, Json(p): Json<PairRequest>) -> Response {
    let mut g = s.mobile.lock().await;
    match g.exchange(p, &s.info.daemonID) {
        Ok(v) => Json(v).into_response(),
        Err(_) => StatusCode::UNAUTHORIZED.into_response(),
    }
}
async fn upgrade(
    State(s): State<Arc<Server>>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    let Some(token) = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
    else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let mut g = s.mobile.lock().await;
    let Some(id) = g.authenticate(token) else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let sessions = g.sessions.subscribe();
    drop(g);
    ws.max_message_size(MAX_REQUEST)
        .on_upgrade(move |socket| serve(s, socket, id, sessions))
}
async fn serve(
    s: Arc<Server>,
    mut socket: WebSocket,
    id: String,
    mut sessions: watch::Receiver<Vec<String>>,
) {
    let mut subs = Subscriptions {
        app: Default::default(),
        models: None,
        workspace: None,
        git: Default::default(),
        runtime: Default::default(),
        herdr: Default::default(),
    };
    while sessions.borrow_and_update().contains(&id) {
        let message = tokio::select! {
            biased;
            status = sessions.changed() => {
                if status.is_err() { break }
                continue
            }
            Some(v)=subs.git.next()=>Message::Text(v.to_string().into()),
            v=subs.runtime.next()=>match v{Ok(v)=>Message::Text(v.to_string().into()),Err(_)=>break},
            push = subs.herdr.next() => match push {
                Ok(herdr::Push::Event(event)) => Message::Text(event.to_string().into()),
                Ok(herdr::Push::Binary(bytes)) => Message::Binary(bytes.into()),
                Err(_) => break,
            },
            incoming = socket.recv() => {
                let text = match incoming {
                    Some(Ok(Message::Binary(bytes))) => {
                        if subs.herdr.forward(&bytes).await.is_err() { break }
                        continue
                    }
                    Some(Ok(Message::Text(t))) => t,
                    Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                    _ => break,
                };
                let Ok(v) = s.request(&text, &mut subs, &mut false, false).await else { break };
                let Some(v)=v else{continue};
                Message::Text(v.to_string().into())
            }
            Some(next) = changed(&mut subs.models) => Message::Text(
                json!({"jsonrpc":"2.0","method":"models.updated","params":next}).to_string().into()
            ),
            Some(next) = changed(&mut subs.workspace) => Message::Text(
                json!({"jsonrpc":"2.0","method":"workspaces.updated","params":next}).to_string().into()
            ),
        };
        if !matches!(
            timeout(Duration::from_secs(10), socket.send(message)).await,
            Ok(Ok(()))
        ) {
            break;
        }
    }
}

fn routes(server: &Arc<Server>) -> Router {
    Router::new()
        .route(
            "/health",
            get(|| async { Json(json!({"ok":true,"protocolVersion":2})) }),
        )
        .route("/pair", post(pair))
        .route("/ws", get(upgrade))
        .layer(DefaultBodyLimit::max(16384))
        .with_state(server.clone())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pairing_addresses() {
        let priority = |ip: &str, name| address_priority(ip.parse().unwrap(), name);
        for ip in [
            "198.18.0.1",
            "198.19.255.10",
            "169.254.12.3",
            "127.0.0.1",
            "0.0.0.0",
            "224.0.0.251",
        ] {
            assert_eq!(priority(ip, "utun1"), None);
        }
        for (rank, (ip, name)) in [
            ("10.3.0.19", "en0"),
            ("100.98.75.80", "utun4"),
            ("10.8.0.2", "utun5"),
            ("172.17.0.1", "docker0"),
            ("203.0.113.5", "en5"),
        ]
        .into_iter()
        .enumerate()
        {
            assert_eq!(priority(ip, name), Some(rank as u8));
        }
    }
    #[test]
    fn discover_bound_lan_only() {
        let wifi = "10.3.0.19".parse::<std::net::IpAddr>().unwrap();
        let scope = |host: &str| {
            mdns_interface(
                host,
                [
                    (wifi, "en0".to_owned()),
                    ("100.98.75.80".parse().unwrap(), "tailscale0".to_owned()),
                    ("10.0.0.2".parse().unwrap(), "utun2".to_owned()),
                    ("172.17.0.1".parse().unwrap(), "docker0".to_owned()),
                ]
                .into_iter(),
            )
        };
        assert!(matches!(scope("10.3.0.19"), Some(IfKind::Addr(ip)) if ip == wifi));
        for host in ["100.98.75.80", "10.0.0.2", "172.17.0.1", "10.3.0.21"] {
            assert!(scope(host).is_none(), "{host}");
        }
        assert!(matches!(scope("0.0.0.0"), Some(IfKind::All)));
        assert!(matches!(scope("127.0.0.1"), Some(IfKind::LoopbackV4)));
    }

    #[test]
    fn discover_loopback() -> Result<()> {
        use mdns_sd::{IfKind, ServiceEvent};
        let home = tempfile::tempdir()?;
        let mut g = Gateway::open(home.path())?;
        g.name = format!("Santty-{}", g.config.id);
        g.config.bind_host = "127.0.0.1".into();
        let local = g.advertise()?;
        let browser = ServiceDaemon::new()?;
        browser.disable_interface(IfKind::All)?;
        browser.enable_interface(IfKind::LoopbackV4)?;
        let events = browser.browse("_santty._tcp.local.")?;
        let until = Instant::now() + Duration::from_secs(7);
        let mut found = false;
        while let Ok(event) = events.recv_timeout(until.saturating_duration_since(Instant::now())) {
            if let ServiceEvent::ServiceResolved(info) = event
                && info.get_property_val_str("hid") == Some(g.config.id.as_str())
            {
                assert_eq!(info.get_property_val_str("v"), Some("2"));
                assert_eq!(info.port, g.config.port);
                found = true;
                break;
            }
        }
        browser.shutdown()?;
        local.shutdown()?;
        ensure!(found, "missing loopback service");
        Ok(())
    }
    #[test]
    fn approval_requires_delegation_and_one_valid_port() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut g = Gateway::open(dir.path())?;
        let mut device: Device = serde_json::from_value(
            serde_json::from_str::<Value>(include_str!(
                "../../../contracts/corpus/files/mobile-server.json"
            ))?["devices"][0]
                .clone(),
        )?;
        let id = device.summary.id.clone();
        device.ports = vec![3000];
        g.config.devices.push(device);
        assert!(g.request_forward(&id, &[4173], true)?.is_some());
        g.config.devices[0].self_service = true;
        assert!(g.request_forward(&id, &[4173], false)?.is_some());
        for ports in [vec![], vec![0], vec![g.config.port], vec![4173, 5173]] {
            assert!(g.request_forward(&id, &ports, true)?.is_some());
        }
        assert_eq!(g.allowed_ports(&id), [3000]);
        assert!(g.request_forward(&id, &[4173], true)?.is_none());
        let mut g = Gateway::open(dir.path())?;
        assert_eq!(g.allowed_ports(&id), [3000, 4173]);
        g.config.devices[0].ports = (1..=64).collect();
        assert!(g.request_forward(&id, &[4173], true)?.is_some());
        Ok(())
    }

    #[test]
    fn swift_config_and_legacy_upgrade() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        fs::create_dir(home.join("run")).unwrap();
        let config = home.join("run/mobile-server.json");
        let bytes = include_bytes!("../../../contracts/corpus/files/mobile-server.json");
        let expected: Value = serde_json::from_str(include_str!(
            "../../../contracts/corpus/files/mobile-server-expected.json"
        ))
        .unwrap();
        fs::write(&config, bytes).unwrap();
        let mut g = Gateway::open(home).unwrap();
        assert_eq!(
            json!(g.config),
            serde_json::from_slice::<Value>(bytes).unwrap()
        );
        assert_eq!(
            g.authenticate(expected["knownBearerToken"].as_str().unwrap())
                .unwrap(),
            expected["expectedDeviceID"]
        );
        let (public, id) = g.identity();
        assert_eq!(public, expected["expectedHostPubKey"]);
        assert_eq!(id, expected["expectedRelayHostID"]);
        fs::write(
            &config,
            include_bytes!("../../../contracts/corpus/files/mobile-server-legacy.json"),
        )
        .unwrap();
        let g = Gateway::open(home).unwrap();
        let again = Gateway::open(home).unwrap();
        assert_eq!(g.host_id(), again.host_id());
        assert_eq!(g.identity(), again.identity());
        assert_eq!(
            fs::metadata(config).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
}
