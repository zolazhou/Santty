//! A single lazy hc transport. Only the attaching peer can send frames to
//! its hc channel. Never reuse a channel on a replacement connection.
use super::*;
use santty_daemon_proto::HerdrBridgeFrame as Frame;
use std::collections::{HashMap, VecDeque};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    sync::{mpsc, oneshot},
};

type Sender = mpsc::Sender<Frame>;
struct Call {
    method: &'static str,
    params: Value,
    owner: Option<Sender>,
    answer: oneshot::Sender<Value>,
}
enum Outbound {
    Request(Call),
    Frame(Frame, Sender),
}
#[derive(Default)]
pub(super) struct Bridge {
    connection: Mutex<Option<Arc<Connection>>>,
}
struct Connection {
    tx: mpsc::Sender<Outbound>,
    core: String,
    name: String,
    version: String,
}
impl Bridge {
    async fn get(&self) -> Result<Arc<Connection>> {
        let mut slot = self.connection.lock().await;
        if let Some(c) = slot.as_ref().filter(|c| !c.tx.is_closed()) {
            return Ok(c.clone());
        }
        let conn = Arc::new(timeout(Duration::from_secs(15), Connection::start()).await??);
        *slot = Some(conn.clone());
        Ok(conn)
    }
}
impl Connection {
    async fn start() -> Result<Self> {
        let mut child = tokio::process::Command::new("hc")
            .arg("connect")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .context("hc unavailable")?;
        let mut input = child.stdin.take().unwrap();
        let mut output = BufReader::new(child.stdout.take().unwrap());
        input.write_all(b"{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"hello\",\"params\":{\"generation\":1,\"framed\":true}}\n").await?;
        let mut line = vec![];
        (&mut output)
            .take(1024 * 1024)
            .read_until(b'\n', &mut line)
            .await?;
        let reply: Value = serde_json::from_slice(&line)?;
        let hello = &reply["result"];
        ensure!(
            hello["generation"] == 1 && hello["framed"] == true,
            "Incompatible hc"
        );
        for name in [
            "terminal.run",
            "terminal.attach",
            "terminal.get",
            "terminal.kill",
            "events.subscribe",
        ] {
            ensure!(
                hello["methods"]
                    .as_array()
                    .is_some_and(|v| v.contains(&json!(name))),
                "Unsupported hc"
            );
        }
        let core = hello["core"]["id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .context("Missing core identity")?
            .into();
        let name = hello["core"]["name"].as_str().unwrap_or_default().into();
        let version = hello["version"].as_str().unwrap_or_default().into();
        let (tx, rx) = mpsc::channel(64);
        tokio::spawn(async move {
            let _ = pump(input, output, rx).await;
            let _ = child.kill().await;
        });
        Ok(Self {
            tx,
            core,
            name,
            version,
        })
    }
    async fn call(
        &self,
        method: &'static str,
        params: Value,
        owner: Option<Sender>,
    ) -> Result<Value> {
        let (answer, rx) = oneshot::channel();
        let request = Outbound::Request(Call {
            method,
            params,
            owner,
            answer,
        });
        let result = timeout(Duration::from_secs(30), async {
            self.tx
                .send(request)
                .await
                .map_err(|_| anyhow::anyhow!("hc closed"))?;
            rx.await.context("hc closed")
        })
        .await??;
        if method == "terminal.kill"
            && matches!(
                result["error"]["data"]["kind"].as_str(),
                Some("not_found" | "finished")
            )
        {
            return Ok(json!({}));
        }
        ensure!(result.get("error").is_none(), "hc rejected {method}");
        Ok(result["result"].clone())
    }
    fn route(&self, core: &str, address: &str, remote: bool) -> Result<String> {
        ensure!(
            !address.is_empty()
                && !address.contains('/')
                && !core.is_empty()
                && !core.contains('/')
                && remote == (core != self.core),
            "Invalid terminal identity"
        );
        Ok(if remote {
            format!("{core}/{address}")
        } else {
            address.into()
        })
    }
}
fn detach(channel: u32) -> Frame {
    Frame {
        channel,
        kind: 2,
        payload: vec![],
    }
}
async fn write(input: &mut tokio::process::ChildStdin, f: Frame) -> Result<()> {
    let bytes = f.encode().map_err(anyhow::Error::msg)?;
    timeout(Duration::from_secs(10), input.write_all(&bytes)).await??;
    Ok(())
}
async fn pump(
    mut input: tokio::process::ChildStdin,
    mut output: BufReader<tokio::process::ChildStdout>,
    mut rx: mpsc::Receiver<Outbound>,
) -> Result<()> {
    let (tx, mut incoming) = mpsc::channel(8);
    // read_exact is not cancellation safe inside select.
    let reader = tokio::spawn(async move {
        loop {
            let mut header = [0; 9];
            if output.read_exact(&mut header).await.is_err() {
                break;
            }
            let n = u32::from_le_bytes(header[5..].try_into().unwrap()) as usize;
            if n > Frame::MAX {
                break;
            }
            let mut bytes = header.to_vec();
            bytes.resize(9 + n, 0);
            if output.read_exact(&mut bytes[9..]).await.is_err() {
                break;
            }
            let Ok(frame) = Frame::decode(&bytes) else {
                break;
            };
            if tx.send(frame).await.is_err() {
                break;
            }
        }
    });
    let mut pending = HashMap::<u64, Call>::new();
    let mut routes = HashMap::<u32, Sender>::new();
    let mut seq = 0u64;
    let mut sweep = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            _ = sweep.tick() => {
                pending.retain(|_, call| !call.answer.is_closed());
                let retired: Vec<_> = routes.iter()
                    .filter_map(|(id, tx)| tx.is_closed().then_some(*id)).collect();
                for id in retired {
                    routes.remove(&id);
                    write(&mut input, detach(id)).await?;
                }
            }
            msg = rx.recv() => match msg {
                None => break,
                Some(Outbound::Frame(f, owner)) => {
                    if routes.get(&f.channel).is_some_and(|tx| tx.same_channel(&owner)) {
                        if f.kind == 2 { routes.remove(&f.channel); }
                        write(&mut input, f).await?;
                    }
                }
                Some(Outbound::Request(call)) => {
                    seq += 1;
                    let payload = serde_json::to_vec(&json!({
                        "jsonrpc":"2.0", "id":seq, "method":call.method, "params":call.params
                    }))?;
                    write(&mut input, Frame { channel: 0, kind: 0, payload }).await?;
                    pending.insert(seq, call);
                }
            },
            msg = incoming.recv() => {
                let Some(frame) = msg else { break };
                if frame.channel == 0 {
                    let reply: Value = serde_json::from_slice(&frame.payload)?;
                    let id = reply["id"].as_u64().context("Invalid hc id")?;
                    let channel = reply["result"]["channel"].as_u64()
                        .and_then(|n| u32::try_from(n).ok()).filter(|n| *n != 0);
                    if let Some(ch) = channel {
                        ensure!(!routes.contains_key(&ch), "hc reused an active channel");
                    }
                    let Some(call) = pending.remove(&id) else {
                        if let Some(ch) = channel { write(&mut input, detach(ch)).await? }
                        continue
                    };
                    if let (Some(ch), Some(owner)) = (channel, call.owner) {
                        routes.insert(ch, owner);
                    }
                    if call.answer.send(reply).is_err() && let Some(ch) = channel {
                        routes.remove(&ch);
                        write(&mut input, detach(ch)).await?;
                    }
                } else if let Some(owner) = routes.get(&frame.channel) {
                    let channel = frame.channel;
                    let eof = frame.kind == 2;
                    if owner.try_send(frame).is_err() {
                        if let Some(owner) = routes.remove(&channel) {
                            // Report detachment without blocking unrelated hc channels.
                            tokio::spawn(async move { let _ = owner.send(detach(channel)).await; });
                        }
                        write(&mut input, detach(channel)).await?;
                    } else if eof {
                        routes.remove(&channel);
                    }
                }
            }
        }
    }
    reader.abort();
    for (ch, tx) in routes {
        let _ = tx.try_send(detach(ch));
    }
    Ok(())
}

pub(super) enum Push {
    Binary(Vec<u8>),
    Event(Value),
}
pub(super) struct Peer {
    conn: Option<Arc<Connection>>,
    tx: Sender,
    rx: mpsc::Receiver<Frame>,
    channels: HashMap<u32, u32>,
    next: u32,
    events: Option<u32>,
    buffer: Vec<u8>,
    queued: VecDeque<Value>,
    machines: Vec<HerdrBridgeMachine>,
    terminals: HashMap<String, HerdrBridgeTerminal>,
    seq: u64,
}
impl Default for Peer {
    fn default() -> Self {
        let (tx, rx) = mpsc::channel(32);
        Self {
            conn: None,
            tx,
            rx,
            channels: HashMap::new(),
            next: 0,
            events: None,
            buffer: vec![],
            queued: VecDeque::new(),
            machines: vec![],
            terminals: HashMap::new(),
            seq: 0,
        }
    }
}
impl Peer {
    fn terminal(&self, mut raw: Value) -> Result<HerdrBridgeTerminal> {
        let c = self.conn.as_ref().context("hc closed")?;
        let route = raw["address"]
            .as_str()
            .context("Invalid terminal")?
            .to_owned();
        let (core, address) = route.split_once('/').unwrap_or((&c.core, &route));
        let core = self
            .machines
            .iter()
            .find(|m| m.name == core || m.id == core)
            .map(|m| m.id.as_str())
            .unwrap_or(core);
        raw["coreID"] = json!(core);
        raw["remote"] = json!(core != c.core);
        raw["address"] = json!(address);
        raw["exitCode"] = raw["exit_code"].take();
        raw["statusMs"] = raw["status_ms"].take();
        Ok(serde_json::from_value(raw)?)
    }
    fn list(&self, raw: &Value) -> Result<Vec<HerdrBridgeTerminal>> {
        raw["terminals"]
            .as_array()
            .context("Missing terminals")?
            .iter()
            .cloned()
            .map(|t| self.terminal(t))
            .collect()
    }
    async fn send(&self, f: Frame) -> Result<()> {
        let c = self.conn.as_ref().context("hc closed")?;
        c.tx.send(Outbound::Frame(f, self.tx.clone()))
            .await
            .map_err(|_| anyhow::anyhow!("hc closed"))
    }
    pub async fn forward(&mut self, bytes: &[u8]) -> Result<()> {
        let mut frame = Frame::decode(bytes).map_err(anyhow::Error::msg)?;
        let id = frame.channel;
        let Some(&channel) = self.channels.get(&id) else {
            // A final parse credit can cross EOF or detach. Retired IDs are never reused.
            ensure!(id > 0 && id <= self.next, "Invalid channel");
            return Ok(());
        };
        frame.channel = channel;
        if frame.kind == 2 {
            self.channels.remove(&id);
        }
        self.send(frame).await
    }
    pub async fn request(&mut self, b: &Bridge, m: &str, v: Value, binary: bool) -> Result<Value> {
        use serde_json::from_value as parse;
        let c = match b.get().await {
            Ok(c) => c,
            Err(_) if m == "herdr.status" => {
                return Ok(json!({"available":false,"machines":[],"error":"hc unavailable"}));
            }
            Err(_) if m == "herdr.events.subscribe" => {
                return Ok(json!({"kind":"disconnected","error":"hc unavailable"}));
            }
            Err(e) => return Err(e),
        };
        if !self.conn.as_ref().is_some_and(|old| Arc::ptr_eq(old, &c)) {
            let next = self.next;
            *self = Self {
                conn: Some(c.clone()),
                next,
                ..Default::default()
            };
            self.machines = parse(
                c.call("machine.list", json!({}), None)
                    .await
                    .unwrap_or_default()["machines"]
                    .clone(),
            )
            .unwrap_or_default();
        }
        match m {
            "herdr.status" => Ok(
                json!({"available":true,"coreID":c.core,"coreName":c.name,"version":c.version,"machines":self.machines}),
            ),
            "herdr.terminal.list" => {
                let p: HerdrBridgeTerminalListParams = if v.is_null() {
                    HerdrBridgeTerminalListParams {
                        includeFinished: false,
                        paneID: None,
                        coreID: None,
                    }
                } else {
                    parse(v)?
                };
                let mut q = json!({"all":p.includeFinished});
                if let Some(id) = p.paneID {
                    ensure!(p.coreID.as_ref() == Some(&c.core), "Core identity changed");
                    q["labels"] = json!({"santty-pane":id});
                }
                if let Some(id) = &p.coreID
                    && id != &c.core
                {
                    q["on"] = json!(id)
                }
                let mut list = self.list(&c.call("terminal.list", q, None).await?)?;
                list.retain(|t| p.coreID.as_ref().is_none_or(|id| id == &t.coreID));
                Ok(json!(HerdrBridgeTerminalListResult {
                    coreID: Some(c.core.clone()),
                    paneID: p.paneID,
                    terminals: list,
                }))
            }
            "herdr.terminal.run" => {
                let p: HerdrBridgeTerminalRunParams =
                    parse(if v.is_null() { json!({}) } else { v })?;
                if let Some(expected) = p.expectedCoreID {
                    ensure!(
                        expected == c.core && p.remoteCoreID.is_none(),
                        "Core identity changed"
                    );
                }
                let mut q = json!({"keep":true,"no_parent":true,"env":{"TERM":"xterm-256color","COLORTERM":"truecolor","TERM_PROGRAM":"Santty"}});
                if let Some(id) = p.paneID {
                    q["env"]["SANTTY_PANE_ID"] = json!(id);
                    q["labels"] = json!({"santty-pane":id})
                }
                if let Some(id) = p.remoteCoreID.filter(|id| *id != c.core) {
                    q["on"] = json!(id)
                } else {
                    q["cwd"] = json!(env::var("HOME")?)
                }
                if let Some(cwd) = p.workingDirectory.filter(|s| !s.is_empty()) {
                    q["cwd"] = json!(cwd)
                }
                let t = self.terminal(c.call("terminal.run", q, None).await?)?;
                Ok(json!({"terminal":t}))
            }
            "herdr.terminal.kill" => {
                let p: HerdrBridgeTerminalKillParams = parse(v)?;
                let target = c.route(&p.coreID, &p.address, p.remote)?;
                c.call("terminal.kill", json!({"terminal":target}), None)
                    .await?;
                Ok(json!({"ok":true}))
            }
            "herdr.terminal.attach" => {
                ensure!(binary, "Binary connection required");
                let p: HerdrBridgeTerminalAttachParams = parse(v)?;
                let target = c.route(&p.coreID, &p.address, p.remote)?;
                let mut q = json!({"terminal":target,"cols":p.cols.max(20),"rows":p.rows.max(5),"history":p.historyLines.clamp(0,10000),"observe":p.observe,"resumed":true});
                if !p.observe
                    && let Some(display) = p.display
                {
                    q["display"] = json!(display)
                }
                let r = c.call("terminal.attach", q, Some(self.tx.clone())).await?;
                let ch: u32 = parse(r["channel"].clone())?;
                let t = self.terminal(r["terminal"].clone())?;
                if t.coreID != p.coreID || t.address != p.address {
                    self.send(detach(ch)).await?;
                    bail!("Terminal identity changed")
                }
                self.next = self.next.checked_add(1).context("Channel limit")?;
                self.channels.insert(self.next, ch);
                Ok(json!({"terminal":t,"channel":self.next}))
            }
            "herdr.terminal.detach" => {
                let p: HerdrBridgeTerminalDetachParams = parse(v)?;
                if let Some(ch) = self.channels.remove(&p.channel) {
                    self.send(detach(ch)).await?
                }
                Ok(json!({"ok":true}))
            }
            "herdr.events.subscribe" => {
                if let Some(old) = self.events.take() {
                    self.send(detach(old)).await?
                }
                self.buffer.clear();
                self.queued.clear();
                let r = c
                    .call("events.subscribe", json!({}), Some(self.tx.clone()))
                    .await?;
                self.events = Some(parse(r["channel"].clone())?);
                self.seq = parse(r["seq"].clone())?;
                self.snapshot(&r)
            }
            _ => bail!("Method not found"),
        }
    }
    fn snapshot(&mut self, v: &Value) -> Result<Value> {
        let c = self.conn.as_ref().context("hc closed")?;
        let list = self.list(v)?;
        self.terminals = list.iter().map(|t| (routed(t), t.clone())).collect();
        Ok(
            json!({"kind":"snapshot","coreID":c.core,"coreName":c.name,"terminals":list,"machines":self.machines}),
        )
    }
    fn event(&mut self, v: Value) -> Result<()> {
        let p = &v["params"];
        if v["method"] == "heartbeat" {
            return Ok(());
        }
        let seq = p["seq"].as_u64().context("Missing seq")?;
        if v["method"] == "missed" {
            self.seq = seq;
            let snap = self.snapshot(p)?;
            self.queued.push_back(snap);
            return Ok(());
        }
        if seq <= self.seq {
            return Ok(());
        }
        self.seq = seq;
        let c = self.conn.as_ref().context("hc closed")?;
        let raw = p["terminal"].as_str().unwrap_or_default();
        let addr = if let Some((prefix, leaf)) = raw.split_once('/') {
            let core = self
                .machines
                .iter()
                .find(|m| m.name == prefix)
                .map(|m| m.id.as_str())
                .unwrap_or(prefix);
            if core == c.core {
                leaf.into()
            } else {
                format!("{core}/{leaf}")
            }
        } else {
            raw.to_owned()
        };
        let data = &p["data"];
        let t = match p["type"].as_str().unwrap_or_default() {
            "removed" => {
                self.terminals.remove(&addr);
                self.queued.push_back(json!({"kind":"terminalRemoved","coreID":c.core,"coreName":c.name,"removedRoutedAddress":addr}));
                return Ok(());
            }
            "created" | "restarted" => self.terminal(data.clone())?,
            kind => {
                let Some(old) = self.terminals.get(&addr) else {
                    return Ok(());
                };
                let mut item = json!(old);
                match kind {
                    "foreground" => {
                        item["foreground"] = data.clone();
                        if data["cwd"].is_string() {
                            item["cwd"] = data["cwd"].clone()
                        }
                    }
                    "title" | "turn" | "size" | "status" | "finished" | "lost" => {
                        if kind == "status" {
                            item["status"] = data["status"].clone()
                        }
                        if kind == "finished" || kind == "lost" {
                            item["state"] = json!(if kind == "lost" { "live" } else { "finished" });
                            item["foreground"] = Value::Null;
                            item["reason"] = data["reason"].clone();
                            item["exitCode"] = data["exit_code"].clone();
                        }
                        for key in [
                            "title",
                            "turn",
                            "cols",
                            "rows",
                            "records",
                            "reported",
                            "status_ms",
                        ] {
                            if let Some(val) = data.get(key) {
                                item[match key {
                                    "status_ms" => "statusMs",
                                    k => k,
                                }] = val.clone()
                            }
                        }
                    }
                    _ => return Ok(()),
                }
                serde_json::from_value(item)?
            }
        };
        self.terminals.insert(routed(&t), t.clone());
        self.queued.push_back(
            json!({"kind":"terminalUpdated","coreID":c.core,"coreName":c.name,"terminal":t}),
        );
        Ok(())
    }
    pub async fn next(&mut self) -> Result<Push> {
        loop {
            if let Some(p) = self.queued.pop_front() {
                return Ok(Push::Event(
                    json!({"jsonrpc":"2.0","method":"herdr.event","params":p}),
                ));
            }
            let mut f = self.rx.recv().await.context("hc closed")?;
            if self.events == Some(f.channel) {
                if f.kind == 2 {
                    self.events = None;
                    self.queued.push_back(json!({"kind":"disconnected"}));
                    continue;
                }
                if f.kind != 0 {
                    continue;
                }
                self.buffer.extend_from_slice(&f.payload);
                ensure!(self.buffer.len() <= Frame::MAX, "Oversized event");
                let mut offset = 0;
                while let Some(i) = self.buffer[offset..].iter().position(|&b| b == 10) {
                    let event = serde_json::from_slice(&self.buffer[offset..offset + i]);
                    offset += i + 1;
                    if let Ok(v) = event {
                        self.event(v)?
                    }
                }
                self.buffer.drain(..offset);
                self.send(Frame {
                    channel: f.channel,
                    kind: 1,
                    payload: (f.payload.len() as u32).to_le_bytes().to_vec(),
                })
                .await?;
            } else if let Some(id) = self
                .channels
                .iter()
                .find_map(|(&id, &ch)| (ch == f.channel).then_some(id))
            {
                if f.kind == 2 {
                    self.channels.remove(&id);
                }
                f.channel = id;
                return Ok(Push::Binary(f.encode().map_err(anyhow::Error::msg)?));
            }
        }
    }
}
fn routed(t: &HerdrBridgeTerminal) -> String {
    if t.remote {
        format!("{}/{}", t.coreID, t.address)
    } else {
        t.address.clone()
    }
}
