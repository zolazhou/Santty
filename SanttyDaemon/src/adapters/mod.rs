//! NDJSON codecs for one provider process. The caller owns its lifetime.
//! Only one request may be in flight on this pipe.
mod events;
mod models;
use NativeAgentProtocolKind as Kind;
use anyhow::{Context, Result, bail, ensure};
pub use events::pi_diffs;
use futures_util::{SinkExt, StreamExt};
use santty_daemon_proto::dto::*;
use serde_json::{Value, json};
use tokio::process::{Child, ChildStdin, ChildStdout};
use tokio_util::codec::{FramedRead, FramedWrite, LinesCodec};

pub struct Adapter {
    kind: Kind,
    input: FramedWrite<ChildStdin, LinesCodec>,
    output: FramedRead<ChildStdout, LinesCodec>,
    seq: u64,
    init: Value,
    session: Value,
    selected: Option<String>,
}

fn string(v: &Value) -> Option<String> {
    v.as_str().map(str::to_owned)
}

impl Adapter {
    pub fn new(child: &mut Child, kind: Kind) -> Result<Self> {
        Ok(Self {
            kind,
            input: FramedWrite::new(
                child.stdin.take().context("missing provider stdin")?,
                LinesCodec::new(),
            ),
            output: FramedRead::new(
                child.stdout.take().context("missing provider stdout")?,
                LinesCodec::new_with_max_length(8 * 1024 * 1024),
            ),
            seq: 0,
            init: Value::Null,
            session: Value::Null,
            selected: None,
        })
    }

    async fn send(&mut self, method: &str, mut params: Value) -> Result<Value> {
        self.seq += 1;
        let msg = if matches!(self.kind, Kind::PiRPC) {
            params["type"] = json!(method);
            params["id"] = json!(self.seq.to_string());
            params
        } else {
            json!({"jsonrpc":"2.0","id":self.seq,"method":method,"params":params})
        };
        self.input.send(msg.to_string()).await?;
        Ok(msg["id"].clone())
    }

    async fn receive(&mut self) -> Result<Value> {
        let line = self.output.next().await.context("Provider closed")??;
        let msg: Value = serde_json::from_str(&line)?;
        ensure!(
            msg.get("error").is_none() && msg["success"] != false,
            "Provider rejected request"
        );
        // Never implicitly approve requests during discovery or replay.
        ensure!(
            msg.get("method").is_none() || msg.get("id").is_none(),
            "Provider requires client interaction"
        );
        Ok(msg)
    }

    async fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.send(method, params).await?;
        loop {
            let mut msg = self.receive().await?;
            if msg["id"] == id {
                return Ok(msg[if matches!(self.kind, Kind::PiRPC) {
                    "data"
                } else {
                    "result"
                }]
                .take());
            }
        }
    }

    pub async fn discover(
        &mut self,
        cwd: &str,
        version: &str,
    ) -> Result<Vec<NativeAgentModelInfo>> {
        let client = json!({"name":"Santty","version":version});
        let raw = match self.kind {
            Kind::Acp => {
                self.init=self.request("initialize",json!({"protocolVersion":1,"clientCapabilities":{"elicitation":{"form":{}}},"clientInfo":client})).await?;
                self.session = self
                    .request("session/new", json!({"cwd":cwd,"mcpServers":[]}))
                    .await?;
                self.selected = string(&self.session["models"]["currentModelId"]);
                self.session["models"]["availableModels"].take()
            }
            Kind::CodexAppServer => {
                self.init = self
                    .request(
                        "initialize",
                        json!({"clientInfo":client,"capabilities":{"experimentalApi":true}}),
                    )
                    .await?;
                self.input
                    .send(json!({"jsonrpc":"2.0","method":"initialized","params":{}}).to_string())
                    .await?;
                let raw = self.request("model/list", json!({})).await?["data"].take();
                self.selected = raw
                    .as_array()
                    .into_iter()
                    .flatten()
                    .find(|v| v["isDefault"] == true)
                    .and_then(|v| string(&v["id"]));
                raw
            }
            Kind::PiRPC => self.request("get_available_models", json!({})).await?["models"].take(),
        };
        Ok(raw
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|v| models::model(&self.kind, v))
            .collect())
    }

    /// Start a fresh session. Discovery alone must not create a Codex thread.
    pub async fn start(&mut self, cwd: &str, version: &str) -> Result<AgentSessionEvent> {
        use NativeAgentPermissionMode::*;
        let models = self.discover(cwd, version).await?;
        let acp = matches!(self.kind, Kind::Acp);
        let codex = matches!(self.kind, Kind::CodexAppServer);
        let (session, name, server_version, modes) = match self.kind {
            Kind::Acp => {
                let info = &self.init["agentInfo"];
                (
                    string(&self.session["sessionId"]),
                    string(&info["name"]),
                    string(&info["version"]),
                    vec![Ask, AutoEdit, FullAccess],
                )
            }
            Kind::CodexAppServer => {
                self.session = self.request("thread/start", json!({"cwd":cwd})).await?;
                (
                    string(&self.session["thread"]["id"]),
                    Some("Codex App Server".into()),
                    string(&self.init["userAgent"]),
                    vec![Ask, AutoEdit, Auto, FullAccess],
                )
            }
            Kind::PiRPC => {
                self.session = self.request("get_state", json!({})).await?;
                let model = &self.session["model"];
                self.selected = string(&model["provider"])
                    .zip(string(&model["id"]))
                    .map(|(p, id)| format!("{p}/{id}"));
                (
                    string(&self.session["sessionFile"])
                        .or_else(|| string(&self.session["sessionId"])),
                    Some("pi RPC".into()),
                    None,
                    vec![],
                )
            }
        };
        let caps = &self.init["agentCapabilities"];
        Ok(AgentSessionEvent::SessionReady {
            sessionID: session.context("Missing session identity")?,
            serverName: name,
            serverVersion: server_version,
            capabilities: NativeAgentCapabilities {
                supportsResume: !acp || caps["loadSession"] == true,
                supportsSessionList: codex,
                supportsImageInput: codex || caps["promptCapabilities"]["image"] == true,
                supportsModelSelection: !models.is_empty(),
                supportsPermissionModes: !modes.is_empty(),
                supportedPermissionModes: modes,
                supportsSteering: !acp,
                supportsSlashCommands: acp,
            },
            models,
            selectedModelID: self.selected.clone(),
            selectedReasoningEffort: None,
        })
    }

    /// Replay a text turn, keeping local and upstream turn IDs distinct.
    pub async fn prompt(
        &mut self,
        turn: &str,
        text: &str,
        mut emit: impl FnMut(AgentSessionEvent),
    ) -> Result<()> {
        use AgentSessionEvent as Event;
        let (method, params) = match self.kind {
            Kind::Acp => (
                "session/prompt",
                json!({"sessionId":self.session["sessionId"],"prompt":[{"type":"text","text":text}]}),
            ),
            Kind::CodexAppServer => (
                "turn/start",
                json!({"threadId":self.session["thread"]["id"],"input":[{"type":"text","text":text}]}),
            ),
            Kind::PiRPC => ("prompt", json!({"message":text})),
        };
        let id = self.send(method, params).await?;
        emit(Event::TurnStarted {
            turnID: turn.into(),
        });
        let mut remote_turn = None;
        loop {
            let msg = self.receive().await?;
            let params = &msg["params"];
            let event = match self.kind {
                Kind::Acp if msg["id"] == id => Some(events::completed(
                    turn,
                    msg["result"]["stopReason"].as_str(),
                )),
                Kind::Acp
                    if msg["method"] == "session/update"
                        && params["sessionId"] == self.session["sessionId"] =>
                {
                    events::acp(turn, &params["update"])?
                }
                Kind::CodexAppServer if msg["id"] == id => {
                    remote_turn = Some(
                        msg["result"]["turn"]["id"]
                            .as_str()
                            .context("Missing provider turn ID")?
                            .to_owned(),
                    );
                    None
                }
                Kind::CodexAppServer if params["threadId"] == self.session["thread"]["id"] => {
                    let remote = params["turnId"]
                        .as_str()
                        .or_else(|| params["turn"]["id"].as_str());
                    if remote_turn.is_none() || remote != remote_turn.as_deref() {
                        continue;
                    }
                    match msg["method"].as_str() {
                        Some("item/reasoning/summaryTextDelta" | "item/reasoning/textDelta") => {
                            events::delta(turn, true, params)
                        }
                        Some("item/agentMessage/delta") => events::delta(turn, false, params),
                        Some("turn/completed") => {
                            Some(events::completed(turn, params["turn"]["status"].as_str()))
                        }
                        _ => None,
                    }
                }
                Kind::PiRPC => match msg["type"].as_str() {
                    Some("message_update") => {
                        let e = &msg["assistantMessageEvent"];
                        match e["type"].as_str() {
                            Some("thinking_delta") => events::delta(turn, true, e),
                            Some("text_delta") => events::delta(turn, false, e),
                            _ => None,
                        }
                    }
                    Some("agent_end") => Some(events::completed(turn, Some("end_turn"))),
                    Some("extension_ui_request") => bail!("Provider requires client interaction"),
                    _ => None,
                },
                _ => None,
            };
            if let Some(event) = event {
                let done = matches!(event, Event::TurnCompleted { .. });
                emit(event);
                if done {
                    return Ok(());
                }
            }
        }
    }
}
