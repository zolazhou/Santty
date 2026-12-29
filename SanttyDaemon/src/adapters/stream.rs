use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};

impl Adapter {
    pub async fn begin(
        &mut self,
        turn: &str,
        text: &str,
        paths: &[String],
        delivery: AgentPromptDelivery,
    ) -> Result<()> {
        let steering = self.turn.is_some();
        let mut images = vec![];
        if !matches!(self.kind, Kind::CodexAppServer) {
            for path in paths {
                let meta = tokio::fs::metadata(path).await?;
                ensure!(
                    meta.is_file() && meta.len() <= 25 * 1024 * 1024,
                    "Invalid attachment"
                );
                let mime = match path.rsplit('.').next() {
                    Some("jpeg" | "jpg") => "image/jpeg",
                    Some("gif") => "image/gif",
                    Some("webp") => "image/webp",
                    _ => "image/png",
                };
                images.push(json!({"type":"image","mimeType":mime,"data":STANDARD.encode(tokio::fs::read(path).await?)}));
            }
        }
        let (method, params) = match self.kind {
            Kind::Acp => {
                ensure!(!steering, "ACP does not support steering");
                let mut prompt = vec![json!({"type":"text","text":text})];
                prompt.extend(images);
                (
                    "session/prompt",
                    json!({"sessionId":self.session["sessionId"],"prompt":prompt}),
                )
            }
            Kind::CodexAppServer => {
                let mut input = vec![json!({"type":"text","text":text})];
                input.extend(
                    paths
                        .iter()
                        .map(|path| json!({"type":"localImage","path":path})),
                );
                let mut p = json!({"threadId":self.session["thread"]["id"],"input":input});
                if steering {
                    p["expectedTurnId"] = json!(self.remote.as_ref().context("Turn not started")?);
                    ("turn/steer", p)
                } else {
                    let (approval, _, sandbox) = self.policy();
                    p["approvalPolicy"] = json!(approval);
                    p["sandboxPolicy"] = json!({"type":sandbox});
                    if let Some(m) = &self.selected {
                        p["model"] = json!(m)
                    }
                    if let Some(e) = &self.effort {
                        p["effort"] = json!(e)
                    }
                    ("turn/start", p)
                }
            }
            Kind::PiRPC => {
                let method = if steering {
                    if matches!(delivery, AgentPromptDelivery::FollowUp) {
                        "follow_up"
                    } else {
                        "steer"
                    }
                } else {
                    "prompt"
                };
                (method, json!({"message":text,"images":images}))
            }
        };
        let id = self.send(method, params).await?;
        if !steering {
            self.turn = Some(turn.to_owned());
            self.latest_usage = None;
            self.request_id = id;
            self.remote = None
        }
        Ok(())
    }
    pub async fn cancel(&mut self) -> Result<()> {
        match self.kind {
        Kind::Acp=>self.write(json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":self.session["sessionId"]}})).await?,
        Kind::CodexAppServer=>{self.send("turn/interrupt",json!({"threadId":self.session["thread"]["id"],"turnId":self.remote})).await?;}
        Kind::PiRPC=>{self.send("abort",json!({})).await?;}
    }
        Ok(())
    }
    pub async fn set_model(
        &mut self,
        model: &str,
        effort: Option<String>,
    ) -> Result<Option<Event>> {
        ensure!(
            self.turn.is_none() && !model.is_empty(),
            "Cannot change model"
        );
        let choice = models::resolve(&self.models, model, effort.as_deref());
        ensure!(
            !self.antigravity || self.models.is_empty() || choice.is_some(),
            "Model is no longer available"
        );
        let model_id = choice.as_ref().map_or(model, |m| m.id).to_owned();
        let wire = choice.as_ref().map_or(model, |m| m.wire).to_owned();
        let switching = self.selected.as_ref() != Some(&model_id);
        let mut level = match choice {
            Some(choice) => choice.effort.map(str::to_owned),
            None => effort.clone(),
        };
        let mut updated = None;
        match self.kind {
            Kind::Acp => {
                if switching || self.antigravity && self.effort != level {
                    let reply = if let Some(config) = &self.model_config {
                        self.request(
                            "session/set_config_option",
                            json!({"sessionId":self.session["sessionId"],"configId":config,"value":wire}),
                        ).await?
                    } else {
                        self.request(
                            "session/set_model",
                            json!({"sessionId":self.session["sessionId"],"modelId":wire}),
                        )
                        .await?
                    };
                    if !self.antigravity
                        && reply["configOptions"].is_array()
                        && let Some(info) = self.models.iter_mut().find(|m| m.id == model_id)
                    {
                        info.reasoningOptions.clear();
                        info.defaultReasoningID = None;
                        self.effort_config = models::thought_level(&reply["configOptions"], info);
                        level = info.defaultReasoningID.clone();
                        updated = Some(info.clone());
                    }
                }
                if !switching && !self.antigravity {
                    level = self.effort.clone();
                }
                if let Some(config) = self.effort_config.clone()
                    && let Some(requested) = effort.as_deref()
                    && level != effort
                    && let Some(info) = self.models.iter().find(|m| m.id == model_id)
                    && info.reasoningOptions.iter().any(|o| o.id == requested)
                {
                    let result = self.request("session/set_config_option",
                        json!({"sessionId":self.session["sessionId"],"configId":config,"value":requested})).await;
                    match result {
                        Ok(reply) => {
                            level = reply["configOptions"]
                                .as_array()
                                .into_iter()
                                .flatten()
                                .find(|o| o["id"] == config)
                                .and_then(|o| string(&o["currentValue"]))
                                .or(effort);
                        }
                        Err(e) if switching && e.is::<ProviderRejected>() => {}
                        Err(e) => return Err(e),
                    }
                }
            }
            Kind::PiRPC => {
                if switching {
                    let (provider, id) = model.split_once('/').context("Invalid pi model")?;
                    self.request("set_model", json!({"provider":provider,"modelId":id}))
                        .await?;
                }
                if let Some(requested) = &level
                    && let Err(error) = self
                        .request("set_thinking_level", json!({"level":requested}))
                        .await
                {
                    if !switching || !error.is::<ProviderRejected>() {
                        return Err(error);
                    }
                    // The model switch already succeeded. Report Pi's actual level.
                    level = string(&self.request("get_state", json!({})).await?["thinkingLevel"]);
                }
            }
            Kind::CodexAppServer => {}
        }
        if self.model_pending() {
            return Ok(None);
        }
        self.selected = Some(model_id.clone());
        self.effort = level.clone();
        Ok(Some(Event::ModelChanged {
            modelID: model_id,
            reasoningEffort: level,
            model: updated,
        }))
    }
    pub async fn set_mode(&mut self, mode: NativeAgentPermissionMode) -> Result<()> {
        if matches!(self.kind, Kind::Acp)
            && let Some(modes) = self.session["modes"]["availableModes"].as_array()
        {
            let id = acp_mode_id(modes, &mode).context("Unsupported mode")?;
            self.request(
                "session/set_mode",
                json!({"sessionId":self.session["sessionId"],"modeId":id}),
            )
            .await?;
        }
        self.mode = mode;
        Ok(())
    }
    // Read exactly one line per poll. FramedRead preserves incomplete input
    // across concurrent calls, cancellation, and subscription changes.
    pub async fn next_event(&mut self) -> Result<Option<Event>> {
        let msg: Value = match self.deferred.pop_front() {
            Some(msg) => msg,
            None => {
                let line = if let Some(pick) = &self.pending_model {
                    tokio::time::timeout_at(pick.deadline, self.output.next())
                        .await
                        .context("Hermes model confirmation timed out")?
                } else {
                    self.output.next().await
                };
                serde_json::from_str(&line.context("Provider closed")??)?
            }
        };
        let p = &msg["params"];
        let method = msg["method"].as_str().unwrap_or_default();
        if p["threadId"].is_string() && p["threadId"] != self.session["thread"]["id"]
            || p["sessionId"].is_string() && p["sessionId"] != self.session["sessionId"]
        {
            return Ok(None);
        }
        if !method.is_empty() && msg.get("id").is_some() || msg["type"] == "extension_ui_request" {
            return self.interaction(msg).await;
        }
        if method.is_empty()
            && self
                .pending_model
                .as_ref()
                .is_some_and(|pick| msg["id"] == pick.id)
        {
            let pick = self.pending_model.take().unwrap();
            if msg.get("error").is_some() || msg.get("result").is_none() {
                return Ok(Some(Event::Notice {
                    _0: "Hermes model change declined or failed".into(),
                }));
            }
            self.selected = Some(pick.model.clone());
            self.effort = None;
            return Ok(Some(Event::ModelChanged {
                modelID: pick.model,
                reasoningEffort: None,
                model: None,
            }));
        }
        if matches!(method, "account/updated" | "auth/status_update") {
            self.refresh_usage().await?;
            return Ok(Some(Event::SubscriptionUsageUpdated { _0: None }));
        }
        if self.usage_id.as_ref() == Some(&msg["id"]) {
            self.usage_id = None;
            if matches!(self.kind, Kind::PiRPC) {
                let data = &msg["data"];
                let context = &data["contextUsage"];
                return Ok(events::context(
                    context["tokens"].as_i64(),
                    context["contextWindow"].as_i64(),
                    data["cost"].as_f64(),
                ));
            }
            return Ok(subscription_monitor::usage(&msg["result"]));
        }
        if matches!(
            method,
            "account/rateLimits/updated" | "quota/updated" | "quota/status" | "quota/status_update"
        ) {
            return Ok(subscription_monitor::usage(p));
        }
        let update = &p["update"];
        if self.hermes
            && method == "session/update"
            && update["sessionUpdate"] == "config_option_update"
            && !self.model_pending()
            && let Some(model) = update["configOptions"]
                .as_array()
                .and_then(|options| options.iter().find(|opt| opt["id"] == "model"))
                .and_then(|opt| string(&opt["currentValue"]))
            && !model.is_empty()
            && self.selected.as_ref() != Some(&model)
        {
            self.selected = Some(model.clone());
            self.effort = None;
            return Ok(Some(Event::ModelChanged {
                modelID: model,
                reasoningEffort: None,
                model: None,
            }));
        }
        if update["sessionUpdate"] == "usage_update" {
            return Ok(events::acp_context(update));
        }
        if update["sessionUpdate"] == "available_commands_update" {
            let commands = update["availableCommands"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|v| {
                    let name = string(&v["name"])?;
                    let skill = self
                        .skills
                        .contains(&name.trim_start_matches('/').to_lowercase());
                    Some(AgentSlashCommand {
                        name,
                        description: string(&v["description"]),
                        inputHint: string(&v["input"]["hint"]),
                        kind: if skill {
                            AgentSlashCommandKind::Skill
                        } else {
                            AgentSlashCommandKind::Command
                        },
                        insertionText: None,
                    })
                })
                .collect();
            return Ok(Some(Event::CommandsUpdated { _0: commands }));
        }
        let Some(turn) = self.turn.clone() else {
            return Ok(None);
        };
        let id_matches = msg["id"] == self.request_id;
        let mut e = if id_matches && (msg.get("error").is_some() || msg["success"] == false) {
            Some(Event::Error {
                message: string(&msg["error"]["message"])
                    .or_else(|| string(&msg["error"]))
                    .unwrap_or_else(|| "Provider rejected turn".into()),
                recoverable: true,
            })
        } else {
            match self.kind {
                Kind::Acp if id_matches => Some(events::completed(
                    &turn,
                    msg["result"]["stopReason"].as_str(),
                )),
                Kind::Acp if method == "session/update" && update["sessionUpdate"] == "plan" => {
                    Some(events::plan(&turn, &update["entries"]))
                }
                Kind::Acp if method == "session/update" => events::acp(&turn, update)?,
                Kind::CodexAppServer if id_matches => {
                    self.remote = string(&msg["result"]["turn"]["id"]);
                    None
                }
                Kind::CodexAppServer => {
                    let remote = p["turnId"].as_str().or_else(|| p["turn"]["id"].as_str());
                    if method == "turn/started" {
                        self.remote = remote.map(str::to_owned);
                        return Ok(None);
                    }
                    if remote.is_some() && remote != self.remote.as_deref() {
                        return Ok(None);
                    }
                    if method == "thread/tokenUsage/updated" {
                        let usage = &p["tokenUsage"];
                        let last = usage.get("last").unwrap_or(&p["usage"]);
                        self.latest_usage =
                            events::tokens(last).or_else(|| events::tokens(&usage["total"]));
                        let window = usage["modelContextWindow"]
                            .as_i64()
                            .or_else(|| p["modelContextWindow"].as_i64());
                        let used = last["totalTokens"].as_i64().unwrap_or_else(|| {
                            last["inputTokens"]
                                .as_i64()
                                .unwrap_or_default()
                                .saturating_add(last["outputTokens"].as_i64().unwrap_or_default())
                        });
                        return Ok(events::context(Some(used), window, None));
                    }
                    if self.remote.is_none() || remote != self.remote.as_deref() {
                        return Ok(None);
                    }
                    match method {
                        "turn/plan/updated" => {
                            Some(events::plan(&turn, p.get("plan").unwrap_or(&p["steps"])))
                        }
                        "error" => string(&p["error"]["message"])
                            .or_else(|| string(&p["message"]))
                            .map(|message| {
                                if p["willRetry"] == true {
                                    Event::Notice {
                                        _0: format!("Retrying: {message}"),
                                    }
                                } else {
                                    Event::Error {
                                        message,
                                        recoverable: true,
                                    }
                                }
                            }),
                        "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
                            events::delta(&turn, true, p)
                        }
                        "item/agentMessage/delta" => events::delta(&turn, false, p),
                        "turn/completed" if p["turn"]["status"] == "failed" => Some(Event::Error {
                            message: string(&p["turn"]["error"]["message"])
                                .unwrap_or_else(|| "Turn failed".into()),
                            recoverable: true,
                        }),
                        "turn/completed" => {
                            Some(events::completed(&turn, p["turn"]["status"].as_str()))
                        }
                        "item/started" | "item/completed" => {
                            tool(&turn, &p["item"], method == "item/started", false)
                        }
                        _ => None,
                    }
                }
                Kind::PiRPC => match msg["type"].as_str() {
                    Some("message_update") => {
                        let v = &msg["assistantMessageEvent"];
                        match v["type"].as_str() {
                            Some("thinking_delta") => events::delta(&turn, true, v),
                            Some("text_delta") => events::delta(&turn, false, v),
                            _ => None,
                        }
                    }
                    Some("tool_execution_start") => tool(&turn, &msg, true, true),
                    Some("tool_execution_end") => tool(&turn, &msg, false, true),
                    Some("agent_end") => Some(events::completed(&turn, Some("end_turn"))),
                    _ => None,
                },
                _ => None,
            }
        };
        if let Some(Event::TurnCompleted { usage, .. }) = &mut e {
            *usage = match self.kind {
                Kind::Acp => events::tokens(&msg["result"]["usage"]),
                Kind::CodexAppServer => self.latest_usage.take(),
                Kind::PiRPC => msg["messages"]
                    .as_array()
                    .and_then(|items| items.iter().rev().find(|v| v["role"] == "assistant"))
                    .and_then(|item| events::tokens(&item["usage"])),
            }
        }
        if matches!(e, Some(Event::TurnCompleted { .. } | Event::Error { .. })) {
            self.turn = None;
            self.pending.clear()
        }
        Ok(e)
    }
}
fn tool(turn: &str, v: &Value, start: bool, pi: bool) -> Option<Event> {
    let name = v[if pi { "toolName" } else { "type" }].as_str()?;
    let kind = match name {
        "commandExecution" | "bash" => AgentToolCallKind::Execute,
        "read" => AgentToolCallKind::Read,
        "fileChange" | "edit" | "write" => AgentToolCallKind::Edit,
        "mcpToolCall" => AgentToolCallKind::Mcp,
        _ if pi && events::is_mcp(name) => AgentToolCallKind::Mcp,
        _ if pi => AgentToolCallKind::Other,
        _ => return None,
    };
    let id = string(&v[if pi { "toolCallId" } else { "id" }])?;
    let diffs = if pi {
        pi_diffs(name, &v["args"], &v["result"], &[])
    } else {
        events::tool_diffs(v)
    };
    if start {
        Some(Event::ToolCallStarted {
            turnID: Some(turn.into()),
            call: AgentToolCallSnapshot {
                id,
                title: match (name, v["server"].as_str(), v["tool"].as_str()) {
                    ("mcpToolCall", Some(server), Some(tool)) => format!("{server}/{tool}"),
                    _ => string(&v["command"]).unwrap_or_else(|| name.into()),
                },
                kind,
                status: AgentToolCallStatus::InProgress,
                locations: string(&v["args"]["path"]).into_iter().collect(),
                rawInput: v.get("args").or_else(|| v.get("arguments")).cloned(),
                outputText: None,
                diffs,
            },
        })
    } else {
        Some(Event::ToolCallUpdated {
            turnID: Some(turn.into()),
            callID: id,
            title: None,
            kind: None,
            status: Some(if v["isError"] == true || v["status"] == "failed" {
                AgentToolCallStatus::Failed
            } else {
                AgentToolCallStatus::Completed
            }),
            locations: None,
            rawInput: None,
            outputText: string(&v["aggregatedOutput"])
                .or_else(|| string(&v["result"]["content"][0]["text"])),
            diffs: (!diffs.is_empty()).then_some(diffs),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserve_tool_metadata_for_the_timeline() {
        let acp = |update| {
            let Event::ToolCallStarted { call, .. } =
                events::acp("turn", &update).unwrap().unwrap()
            else {
                panic!()
            };
            call
        };
        for (input, expected) in [
            (
                json!({"Path":"a.ts","StartLine":1,"EndLine":60}),
                "a.ts:1-60",
            ),
            (
                json!({"file_path":"b.tsx","offset":300,"limit":36}),
                "b.tsx:300-335",
            ),
        ] {
            let call =
                acp(json!({"sessionUpdate":"tool_call","toolCallId":"read","rawInput":input}));
            assert_eq!(call.locations, [expected]);
        }
        let edits = acp(
            json!({"sessionUpdate":"tool_call","toolCallId":"edit","rawInput":{
            "Path":"a.ts", "Edits":[{"Target":"before","Replacement":"after"},{"Target":"remove","Replacement":""}]}}),
        );
        assert_eq!(edits.diffs.len(), 2);
        assert_eq!(edits.diffs[0].oldText.as_deref(), Some("before"));
        assert_eq!(edits.diffs[1].newText, "");
        let acp_patch = events::tool_diffs(
            &json!({"content":[{"type":"diff","changes":[{"path":"a","git_patch":"@@ patch"}]}]}),
        );
        let codex_patch = events::tool_diffs(&json!({"changes":[{"path":"a","diff":"@@ patch"}]}));
        assert_eq!(acp_patch[0].unifiedPatch.as_deref(), Some("@@ patch"));
        assert_eq!(json!(acp_patch), json!(codex_patch));

        let mcp = acp(
            json!({"sessionUpdate":"tool_call","toolCallId":"acp","title":"mcp__github__create_issue","kind":"other"}),
        );
        assert!(matches!(mcp.kind, AgentToolCallKind::Mcp));
        for (event, pi, title) in [
            (
                json!({"type":"mcpToolCall","id":"id","server":"docs","tool":"query"}),
                false,
                "docs/query",
            ),
            (
                json!({"toolName":"mcp:docs/query","toolCallId":"id"}),
                true,
                "mcp:docs/query",
            ),
        ] {
            let Event::ToolCallStarted { call, .. } = tool("turn", &event, true, pi).unwrap()
            else {
                panic!()
            };
            assert!(matches!(call.kind, AgentToolCallKind::Mcp));
            assert_eq!(call.title, title);
        }
    }
}
