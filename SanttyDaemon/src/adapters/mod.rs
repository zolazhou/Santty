//! NDJSON codecs for one provider process. The caller owns its lifetime.
//! One reader per process. Correlate responses independently from provider requests.
mod interaction;
pub mod platform;
mod stream;
pub mod subscription_monitor;
use AgentSessionEvent as Event;
use std::collections::{HashMap, HashSet};
mod events;
mod models;
use NativeAgentProtocolKind as Kind;
use anyhow::{Context, Result, ensure};
pub use events::pi_diffs;
use futures_util::{SinkExt, StreamExt};
use santty_daemon_proto::dto::*;
use serde_json::{Value, json};
use tokio::process::{Child, ChildStdin, ChildStdout};
use tokio_util::codec::{FramedRead, FramedWrite, LinesCodec};

struct PendingModel {
    id: Value,
    model: String,
    deadline: tokio::time::Instant,
}

pub struct Adapter {
    hermes: bool,
    pending_model: Option<PendingModel>,
    kind: Kind,
    input: FramedWrite<ChildStdin, LinesCodec>,
    output: FramedRead<ChildStdout, LinesCodec>,
    seq: u64,
    init: Value,
    session: Value,
    selected: Option<String>,
    effort: Option<String>,
    mode: NativeAgentPermissionMode,
    resume: Option<String>,
    pub resumed: bool,
    pending: HashMap<String, Value>,
    deferred: std::collections::VecDeque<Value>,
    turn: Option<String>,
    request_id: Value,
    remote: Option<String>,
    usage_id: Option<Value>,
    latest_usage: Option<AgentTokenUsage>,
    skills: HashSet<String>,
}

fn string(v: &Value) -> Option<String> {
    v.as_str().map(str::to_owned)
}

fn acp_mode_id<'a>(modes: &'a [Value], mode: &NativeAgentPermissionMode) -> Option<&'a str> {
    use NativeAgentPermissionMode::*;
    let names: &[&str] = match mode {
        Ask => &["default", "ask"],
        AutoEdit => &["acceptEdits", "autoEdit", "accept-edits", "accept_edits"],
        Auto => &["auto"],
        FullAccess => &["bypassPermissions", "fullAccess", "yolo"],
    };
    modes
        .iter()
        .filter_map(|m| m["id"].as_str())
        .find(|id| names.contains(id))
}

pub fn supported_mode(
    choices: &[NativeAgentPermissionMode],
    requested: NativeAgentPermissionMode,
) -> NativeAgentPermissionMode {
    if choices.is_empty() || choices.contains(&requested) {
        requested
    } else {
        NativeAgentPermissionMode::Ask
    }
}

impl Adapter {
    pub fn new(child: &mut Child, kind: Kind) -> Result<Self> {
        Ok(Self {
            hermes: false,
            pending_model: None,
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
            effort: None,
            mode: NativeAgentPermissionMode::Ask,
            resume: None,
            resumed: false,
            pending: HashMap::new(),
            deferred: Default::default(),
            turn: None,
            request_id: Value::Null,
            remote: None,
            usage_id: None,
            latest_usage: None,
            skills: HashSet::new(),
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
        self.write(msg.clone()).await?;
        Ok(msg["id"].clone())
    }

    async fn write(&mut self, v: Value) -> Result<()> {
        tokio::time::timeout(
            std::time::Duration::from_secs(5),
            self.input.send(v.to_string()),
        )
        .await??;
        Ok(())
    }
    pub fn configure(
        &mut self,
        provider: &str,
        resume: Option<String>,
        model: Option<String>,
        effort: Option<String>,
        mode: NativeAgentPermissionMode,
        skills: HashSet<String>,
    ) {
        self.hermes = matches!(self.kind, Kind::Acp) && provider == "hermes";
        self.resume = resume;
        self.selected = model;
        self.effort = effort;
        self.mode = mode;
        self.skills = skills;
    }
    pub fn permission_mode(&self) -> NativeAgentPermissionMode {
        self.mode.clone()
    }

    pub fn model_pending(&self) -> bool {
        self.pending_model.is_some()
    }

    // Hermes owns the gateway. Release only this ACP viewer, including after discovery.
    pub async fn close_session(&mut self) {
        if self.hermes
            && self.init["agentCapabilities"]["sessionCapabilities"]["close"].is_object()
            && let Some(sid) = string(&self.session["sessionId"])
        {
            let _ = tokio::time::timeout(
                std::time::Duration::from_secs(2),
                self.request("session/close", json!({"sessionId":sid})),
            )
            .await;
        }
    }

    fn policy(&self) -> (&'static str, &'static str, &'static str) {
        use NativeAgentPermissionMode::*;
        match self.mode {
            Ask => ("untrusted", "read-only", "readOnly"),
            AutoEdit | Auto => ("on-request", "workspace-write", "workspaceWrite"),
            FullAccess => ("never", "danger-full-access", "dangerFullAccess"),
        }
    }
    async fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        let guarded_model = if self.hermes && method == "session/set_model" {
            string(&params["modelId"])
        } else {
            None
        };
        let id = self.send(method, params).await?;
        loop {
            let line = self.output.next().await.context("Provider closed")??;
            let mut msg: Value = serde_json::from_str(&line)?;
            if msg["id"] == id
                && msg.get("method").is_none()
                && msg["type"] != "extension_ui_request"
            {
                if self.hermes && method == "session/new" && msg.get("error").is_some() {
                    // Gateway diagnostics can include commands, paths or credentials.
                    anyhow::bail!(
                        "Hermes could not create a session. Check the gateway and run hermes-acp --setup if needed"
                    );
                }
                ensure!(
                    msg.get("error").is_none() && msg["success"] != false,
                    "Provider rejected request"
                );
                return Ok(msg[if matches!(self.kind, Kind::PiRPC) {
                    "data"
                } else {
                    "result"
                }]
                .take());
            }
            // A control reply can be interleaved with provider-initiated RPCs and events.
            if !self.session.is_null()
                || matches!(
                    msg["params"]["update"]["sessionUpdate"].as_str(),
                    Some("available_commands_update" | "usage_update")
                )
            {
                ensure!(
                    self.deferred.len() < 256,
                    "Too many pending provider messages"
                );
                // A guarded Hermes model change waits for an approval on this same
                // connection. Hand the reader back to the session loop so the client
                // can answer it. Only the final provider reply commits the model.
                let approval = msg["method"] == "session/request_permission"
                    && msg.get("id").is_some()
                    && msg["params"]["sessionId"] == self.session["sessionId"];
                self.deferred.push_back(msg);
                if approval && let Some(model) = guarded_model {
                    self.pending_model = Some(PendingModel {
                        id,
                        model,
                        deadline: tokio::time::Instant::now() + std::time::Duration::from_secs(120),
                    });
                    return Ok(Value::Null);
                }
            } else {
                ensure!(
                    msg.get("method").is_none() || msg.get("id").is_none(),
                    "Provider requires client interaction"
                );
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
                self.init = self
                    .request(
                        "initialize",
                        json!({
                            "protocolVersion":1, "clientCapabilities":{"elicitation":{"form":{}}},
                            "clientInfo":client
                        }),
                    )
                    .await?;
                self.hermes |= self.init["agentInfo"]["name"] == "hermes-agent";
                if let Some(sid) = self.resume.clone() {
                    let caps = &self.init["agentCapabilities"];
                    let method = if caps["sessionCapabilities"]["resume"].is_object() {
                        "session/resume"
                    } else {
                        "session/load"
                    };
                    match self
                        .request(method, json!({"cwd":cwd,"sessionId":sid,"mcpServers":[]}))
                        .await
                    {
                        Ok(mut result) => {
                            if self.hermes {
                                ensure!(
                                    result.is_object()
                                        && result.get("sessionId").is_none_or(|id| id == &sid),
                                    "Hermes returned an invalid session identity"
                                );
                            }
                            ensure!(
                                result.is_object() || result.is_null(),
                                "Invalid session response"
                            );
                            result["sessionId"] = json!(sid);
                            self.session = result;
                            self.resumed = true;
                        }
                        Err(e) if self.hermes => {
                            return Err(e.context(
                                "Could not restore Hermes session. Check the gateway and retry",
                            ));
                        }
                        Err(_) => {}
                    }
                }
                if !self.resumed {
                    self.session = self
                        .request("session/new", json!({"cwd":cwd,"mcpServers":[]}))
                        .await?;
                }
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
        let requested = self.selected.clone();
        let models = self.discover(cwd, version).await?;
        if requested.is_some() && matches!(self.kind, Kind::CodexAppServer) {
            self.selected = requested.clone();
        }
        let acp = matches!(self.kind, Kind::Acp);
        let codex = matches!(self.kind, Kind::CodexAppServer);
        let (session, name, server_version, modes) = match self.kind {
            Kind::Acp => {
                let info = &self.init["agentInfo"];
                (
                    string(&self.session["sessionId"]),
                    string(&info["name"]),
                    string(&info["version"]),
                    match self.session["modes"]["availableModes"].as_array() {
                        Some(modes) => [Ask, AutoEdit, Auto, FullAccess]
                            .into_iter()
                            .filter(|mode| !self.hermes || matches!(mode, Ask | AutoEdit))
                            .filter(|mode| acp_mode_id(modes, mode).is_some())
                            .collect(),
                        // Hermes modes control edits only. "dont_ask" never means
                        // unrestricted shell access, even on older releases.
                        None if self.hermes => vec![Ask],
                        None => vec![Ask, AutoEdit, FullAccess],
                    },
                )
            }
            Kind::CodexAppServer => {
                let (approval, sandbox, _) = self.policy();
                let mut params = json!({"cwd":cwd,"approvalPolicy":approval,"sandbox":sandbox});
                if let Some(model) = &self.selected {
                    params["model"] = json!(model)
                }
                if let Some(sid) = self.resume.clone() {
                    let mut p = params.clone();
                    p["threadId"] = json!(sid);
                    if let Ok(result) = self.request("thread/resume", p).await {
                        self.session = result;
                        self.resumed = true
                    }
                }
                if !self.resumed {
                    self.session = self.request("thread/start", params).await?;
                }
                (
                    string(&self.session["thread"]["id"]),
                    Some("Codex App Server".into()),
                    string(&self.init["userAgent"]),
                    vec![Ask, AutoEdit, Auto, FullAccess],
                )
            }
            Kind::PiRPC => {
                if let Some(sid) = self.resume.clone() {
                    self.resumed = self
                        .request("switch_session", json!({"sessionPath":sid}))
                        .await
                        .is_ok_and(|v| v["cancelled"] != true);
                }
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
        // Set the policy before a model pick can enter interactive approval.
        self.set_mode(supported_mode(&modes, self.mode.clone()))
            .await?;
        if let Some(model) = requested
            && self.selected.as_ref() != Some(&model)
        {
            self.set_model(&model, self.effort.clone()).await?;
        }
        let caps = &self.init["agentCapabilities"];
        Ok(AgentSessionEvent::SessionReady {
            sessionID: session.context("Missing session identity")?,
            serverName: name,
            serverVersion: server_version,
            capabilities: NativeAgentCapabilities {
                supportsResume: !acp
                    || caps["loadSession"] == true
                    || caps["sessionCapabilities"]["resume"].is_object(),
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
            selectedReasoningEffort: self.effort.clone(),
        })
    }

    /// Replay a text turn, keeping local and upstream turn IDs distinct.
    pub async fn prompt(
        &mut self,
        turn: &str,
        text: &str,
        mut emit: impl FnMut(AgentSessionEvent),
    ) -> Result<()> {
        self.begin(turn, text, &[], AgentPromptDelivery::Standard)
            .await?;
        emit(Event::TurnStarted {
            turnID: turn.to_owned(),
        });
        while self.turn.is_some() {
            if let Some(e) = self.next_event().await? {
                ensure!(
                    !matches!(
                        e,
                        Event::QuestionRequested { .. } | Event::ApprovalRequested { .. }
                    ),
                    "Interaction requires a session"
                );
                emit(e)
            }
        }
        Ok(())
    }
}
