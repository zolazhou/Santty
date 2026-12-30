//! Provider request IDs belong to one process. Use independent public IDs so a
//! delayed answer can never resolve a different request after a reconnect.
use super::*;
use santty_daemon_proto::{SwiftRefDate, SwiftUuid, UnixSecsF64};
fn companion(properties: &Value, key: &str) -> Option<String> {
    let other = format!("{key}_other");
    let base = &properties[key];
    ((base["enum"].is_array() || base["oneOf"].is_array())
        && properties[&other]["type"] == "string")
        .then_some(other)
}

impl Adapter {
    pub(super) async fn interaction(&mut self, msg: Value) -> Result<Option<Event>> {
        let pi = matches!(self.kind, Kind::PiRPC);
        let p = if pi { &msg } else { &msg["params"] };
        let method = msg["method"].as_str().unwrap_or_default();
        let id = SwiftUuid::random().to_string();
        let expires = p["timeout"].as_f64().filter(|n| *n > 0.).map(|ms| {
            SwiftRefDate::from(UnixSecsF64(
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_secs_f64()
                    + ms / 1000.,
            ))
        });
        let call = string(&p["toolCall"]["toolCallId"]).or_else(|| string(&p["itemId"]));
        let title = string(&p["title"])
            .or_else(|| string(&p["toolCall"]["title"]))
            .or_else(|| string(&p["command"]))
            .or_else(|| string(&p["message"]));
        let event = match method {
            "session/request_permission"
            | "request_permission"
            | "item/commandExecution/requestApproval"
            | "item/fileChange/requestApproval"
            | "item/permissions/requestApproval"
            | "execCommandApproval"
            | "applyPatchApproval"
            | "confirm" => {
                use AgentApprovalOptionKind::*;
                let mut options: Vec<_> = p["options"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|o| {
                        let kind = match o["kind"].as_str() {
                            Some("allow_once") => AllowOnce,
                            Some("allow_always") => AllowAlways,
                            Some("reject_once") => RejectOnce,
                            Some("reject_always") => RejectAlways,
                            _ => Other,
                        };
                        Some(AgentApprovalOption {
                            id: string(&o["optionId"])?,
                            label: string(&o["name"])?,
                            kind,
                        })
                    })
                    .collect();
                if options.is_empty() && !matches!(self.kind, Kind::Acp) {
                    options = vec![
                        AgentApprovalOption {
                            id: if pi { "confirm" } else { "accept" }.into(),
                            label: "Allow".into(),
                            kind: AllowOnce,
                        },
                        AgentApprovalOption {
                            id: "decline".into(),
                            label: "Deny".into(),
                            kind: RejectOnce,
                        },
                    ]
                }
                Event::ApprovalRequested {
                    _0: AgentApprovalRequest {
                        id: id.clone(),
                        toolCallID: call,
                        title: title.unwrap_or_else(|| "Permission requested".into()),
                        subtitle: string(&p["reason"])
                            .or_else(|| string(&p["toolCall"]["rawInput"]["description"])),
                        detail: string(&p["command"])
                            .or_else(|| string(&p["toolCall"]["rawInput"]["CommandLine"]))
                            .or_else(|| string(&p["toolCall"]["rawInput"]["command"]))
                            .or_else(|| {
                                p["toolCall"]["content"]
                                    .as_array()?
                                    .iter()
                                    .find_map(|v| string(&v["content"]["text"]))
                            })
                            .or_else(|| string(&p["message"])),
                        kind: serde_json::from_value(p["toolCall"]["kind"].clone())
                            .unwrap_or(AgentToolCallKind::Other),
                        options,
                        expiresAt: expires,
                        diffs: events::tool_diffs(p.get("toolCall").unwrap_or(p)),
                    },
                }
            }
            "item/tool/requestUserInput"
            | "session/request_user_input"
            | "ask_question"
            | "mcpServer/elicitation/request"
            | "elicitation/create"
            | "session/elicitation"
            | "input"
            | "select"
            | "editor" => {
                let mut fields = p["questions"].as_array().cloned().unwrap_or_default();
                let schema = &p["requestedSchema"];
                let properties = &schema["properties"];
                let mut title = title;
                if let Some(props) = properties.as_object() {
                    for (key, v) in props {
                        if key
                            .strip_suffix("_other")
                            .is_some_and(|base| companion(properties, base).is_some())
                        {
                            continue;
                        }
                        let other = companion(properties, key);
                        let placeholder = other
                            .as_ref()
                            .and_then(|k| string(&properties[k]["description"]));
                        let multiple = v["type"] == "array" && v["items"]["enum"].is_array();
                        let options = if multiple {
                            &v["items"]["enum"]
                        } else {
                            v.get("oneOf").unwrap_or(&v["enum"])
                        };
                        fields.push(
                            json!({"id":key,"question":v["title"].as_str().unwrap_or(key),
                            "options":options,"multiSelect":multiple,"default":v["default"],"isOther":other.is_some(),
                            "placeholder":placeholder}),
                        )
                    }
                    if fields.len() == 1 {
                        fields[0]["header"] = json!(title.take());
                    }
                }
                if fields.is_empty() && pi {
                    fields.push(p.clone())
                }
                ensure!(!fields.is_empty(), "Malformed question");
                let questions = fields
                    .iter()
                    .enumerate()
                    .map(|(i, q)| {
                        let options: Vec<_> = q["options"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter_map(|v| {
                                let label = string(v)
                                    .or_else(|| string(&v["label"]))
                                    .or_else(|| string(&v["title"]))?;
                                Some(AgentQuestionOption {
                                    id: string(&v["id"])
                                        .or_else(|| string(&v["const"]))
                                        .unwrap_or_else(|| label.clone()),
                                    label,
                                    description: string(&v["description"]),
                                })
                            })
                            .collect();
                        AgentQuestionItem {
                            id: string(&q["id"]).unwrap_or_else(|| i.to_string()),
                            header: string(&q["header"]),
                            prompt: string(&q["question"])
                                .or_else(|| string(&q["title"]))
                                .unwrap_or_default(),
                            inputKind: if options.is_empty() {
                                AgentQuestionInputKind::Text
                            } else if q["multiSelect"] == true {
                                AgentQuestionInputKind::MultiSelect
                            } else {
                                AgentQuestionInputKind::SingleSelect
                            },
                            options,
                            allowsOther: q["isOther"] == true,
                            isSecret: q["isSecret"] == true,
                            isRequired: q["required"] != false,
                            placeholder: string(&q["placeholder"]),
                            defaultValue: string(&q["default"]),
                        }
                    })
                    .collect();
                Event::QuestionRequested {
                    _0: AgentQuestionRequest {
                        id: id.clone(),
                        toolCallID: call,
                        title,
                        questions,
                        expiresAt: expires,
                    },
                }
            }
            "notify" if pi => {
                return Ok(Some(Event::Notice {
                    _0: title.unwrap_or_default(),
                }));
            }
            _ => {
                if !pi {
                    self.write(json!({"jsonrpc":"2.0","id":msg["id"],"error":{"code":-32601,"message":"Unsupported provider request"}})).await?
                }
                return Ok(None);
            }
        };
        self.pending.insert(id, msg);
        match event {
            Event::ApprovalRequested { _0: request }
                if let Some(decision) = self.automatic_decision(&request) =>
            {
                self.approve(&request.id, &decision).await?;
                Ok(Some(Event::ApprovalAutoApproved {
                    _0: request,
                    decision,
                }))
            }
            _ => Ok(Some(event)),
        }
    }
    pub async fn approve(&mut self, id: &str, choice: &AgentApprovalDecision) -> Result<()> {
        let msg = self.pending.get(id).context("Missing approval")?;
        let option = match choice {
            AgentApprovalDecision::Selected { optionID } => Some(optionID.as_str()),
            _ => None,
        };
        let allowed = matches!(option, Some("accept" | "confirm"));
        let result = match self.kind {
            Kind::Acp => {
                if let Some(id) = option {
                    json!({"outcome":{"outcome":"selected","optionId":id}})
                } else {
                    json!({"outcome":{"outcome":"cancelled"}})
                }
            }
            Kind::PiRPC => json!({"confirmed":allowed}),
            Kind::CodexAppServer => match msg["method"].as_str() {
                Some("item/permissions/requestApproval") => {
                    json!({"permissions":if allowed{msg["params"]["permissions"].clone()}else{json!({})},"scope":"turn"})
                }
                Some("execCommandApproval" | "applyPatchApproval") => {
                    json!({"decision":if allowed{"approved"}else{"denied"}})
                }
                _ => json!({"decision":option.unwrap_or("cancel")}),
            },
        };
        self.answer(id, result).await
    }
    pub async fn resolve(&mut self, id: &str, resolution: &AgentQuestionResolution) -> Result<()> {
        let msg = self.pending.get(id).context("Missing question")?;
        let pi = matches!(self.kind, Kind::PiRPC);
        let form = msg["method"]
            .as_str()
            .unwrap_or_default()
            .contains("elicitation");
        let mut result = if pi {
            json!({"cancelled":true})
        } else if form {
            json!({"action":"cancel"})
        } else {
            json!({"answers":{}})
        };
        if let AgentQuestionResolution::Answered { _0: answers } = resolution {
            let mut content = json!({});
            for a in answers {
                let mut values = if a.displayValues.is_empty() {
                    a.selectedOptionIDs.clone()
                } else {
                    a.displayValues.clone()
                };
                if let Some(text) = &a.customText
                    && !values.contains(text)
                {
                    values.push(text.clone())
                }
                if pi {
                    result = json!({"value":values.first()})
                } else if form {
                    let properties = &msg["params"]["requestedSchema"]["properties"];
                    let key = &a.questionID;
                    if properties[key]["type"] == "array"
                        && properties[key]["items"]["enum"].is_array()
                    {
                        content[key] = json!(a.selectedOptionIDs);
                    } else if let Some(other) = companion(properties, key) {
                        if let Some(text) = &a.customText {
                            content[other] = json!(text);
                        }
                        if let Some(value) = a.selectedOptionIDs.first() {
                            content[key] = json!(value);
                        }
                    } else if let Some(value) = a
                        .customText
                        .as_ref()
                        .or(a.selectedOptionIDs.first())
                        .or(values.first())
                    {
                        content[key] = json!(value);
                    }
                } else {
                    result["answers"][&a.questionID] = json!({"answers":values})
                }
            }
            if form && content != json!({}) {
                result = json!({"action":"accept","content":content})
            }
        }
        self.answer(id, result).await
    }
    async fn answer(&mut self, id: &str, mut result: Value) -> Result<()> {
        let wire = &self.pending[id]["id"];
        if matches!(self.kind, Kind::PiRPC) {
            result["type"] = json!("extension_ui_response");
            result["id"] = wire.clone()
        } else {
            result = json!({"jsonrpc":"2.0","id":wire,"result":result})
        }
        self.write(result).await?;
        self.pending.remove(id);
        Ok(())
    }
}
