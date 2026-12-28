use super::*;
use AgentSessionEvent as Event;

pub(super) fn completed(turn: &str, status: Option<&str>) -> Event {
    use AgentStopReason::*;
    Event::TurnCompleted {
        turnID: Some(turn.into()),
        stopReason: match status {
            Some("end_turn" | "completed") => EndTurn,
            Some("cancelled" | "interrupted") => Cancelled,
            Some("max_tokens") => MaxTokens,
            Some("max_turn_requests") => MaxTurnRequests,
            Some("refusal") => Refusal,
            _ => Unknown,
        },
        usage: None,
    }
}
pub(super) fn delta(turn: &str, thinking: bool, v: &Value) -> Option<Event> {
    let delta = string(&v["delta"]).or_else(|| string(&v["content"]["text"]))?;
    let item = string(&v["itemId"]);
    Some(if thinking {
        Event::ThinkingDelta {
            turnID: Some(turn.into()),
            itemID: item,
            delta,
        }
    } else {
        Event::TextDelta {
            turnID: Some(turn.into()),
            itemID: item,
            delta,
        }
    })
}

pub(super) fn acp(turn: &str, update: &Value) -> Result<Option<Event>> {
    let turn_id = Some(turn.into());
    let status = match update["status"].as_str() {
        Some("in_progress") => Some(AgentToolCallStatus::InProgress),
        _ => serde_json::from_value(update["status"].clone()).ok(),
    };
    let kind = serde_json::from_value(update["kind"].clone()).ok();
    let locations = update["locations"]
        .as_array()
        .map(|entries| entries.iter().filter_map(|e| string(&e["path"])).collect());
    let raw = update.get("rawInput").cloned();
    let output = update["content"]
        .as_array()
        .map(|entries| {
            entries
                .iter()
                .filter_map(|e| e["content"]["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n")
        })
        .filter(|v| !v.is_empty());
    let call_id = || string(&update["toolCallId"]).context("Missing tool call ID");
    Ok(match update["sessionUpdate"].as_str() {
        Some("agent_thought_chunk") => delta(turn, true, update),
        Some("agent_message_chunk") => delta(turn, false, update),
        Some("tool_call") => Some(Event::ToolCallStarted {
            turnID: turn_id,
            call: AgentToolCallSnapshot {
                id: call_id()?,
                title: string(&update["title"]).unwrap_or_default(),
                kind: kind.unwrap_or(AgentToolCallKind::Other),
                status: status.unwrap_or(AgentToolCallStatus::Pending),
                locations: locations.unwrap_or_default(),
                rawInput: raw,
                outputText: output,
                diffs: vec![],
            },
        }),
        Some("tool_call_update") => Some(Event::ToolCallUpdated {
            turnID: turn_id,
            callID: call_id()?,
            title: string(&update["title"]),
            kind,
            status,
            locations,
            rawInput: raw,
            outputText: output,
            diffs: None,
        }),
        _ => None,
    })
}

pub fn pi_diffs(
    name: &str,
    args: &Value,
    result: &Value,
    locations: &[String],
) -> Vec<AgentFileDiff> {
    let Some(path) = string(&args["path"]).or_else(|| locations.first().cloned()) else {
        return vec![];
    };
    let edit = |v: &Value, line: Option<i64>| {
        Some(AgentFileDiff {
            path: path.clone(),
            oldText: string(&v["oldText"]),
            newText: string(&v["newText"])?,
            unifiedPatch: None,
            startLine: line,
        })
    };
    match name {
        "edit" => {
            if let Some(edits) = args["edits"].as_array() {
                edits.iter().filter_map(|v| edit(v, None)).collect()
            } else {
                edit(args, result["details"]["firstChangedLine"].as_i64())
                    .into_iter()
                    .collect()
            }
        }
        "write" => string(&args["content"])
            .map(|new_text| AgentFileDiff {
                path,
                oldText: None,
                newText: new_text,
                unifiedPatch: None,
                startLine: Some(1),
            })
            .into_iter()
            .collect(),
        _ => vec![],
    }
}

pub(super) fn plan(turn: &str, rows: &Value) -> Event {
    let entries = rows
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|row| {
            let content = string(&row["content"])
                .or_else(|| string(&row["step"]))
                .filter(|s| !s.is_empty())?;
            let status = match row["status"]
                .as_str()
                .unwrap_or_default()
                .to_ascii_lowercase()
                .as_str()
            {
                "completed" | "done" => AgentPlanStatus::Completed,
                "in_progress" | "inprogress" => AgentPlanStatus::InProgress,
                _ => AgentPlanStatus::Pending,
            };
            Some(AgentPlanEntry {
                content,
                status,
                priority: string(&row["priority"]),
            })
        })
        .collect();
    Event::PlanUpdated {
        turnID: Some(turn.into()),
        entries,
    }
}
pub(super) fn tokens(usage: &Value) -> Option<AgentTokenUsage> {
    let number = |keys: &[&str]| keys.iter().find_map(|key| usage[*key].as_i64());
    let input = number(&["inputTokens", "input_tokens", "input"]);
    let output = number(&["outputTokens", "output_tokens", "output"]);
    let cache = number(&[
        "cachedInputTokens",
        "cachedReadTokens",
        "cached_read_tokens",
        "cached_tokens",
        "cacheRead",
        "cachedTokens",
    ]);
    let cost = ["costUSD", "costUsd", "cost_usd"]
        .iter()
        .find_map(|k| usage[*k].as_f64())
        .or_else(|| usage["cost"]["total"].as_f64());
    if input.is_none() && output.is_none() && cache.is_none() && cost.is_none() {
        return None;
    }
    Some(AgentTokenUsage {
        inputTokens: input,
        outputTokens: output,
        cachedTokens: cache,
        costUSD: cost,
    })
}
pub(super) fn context(used: Option<i64>, size: Option<i64>, cost: Option<f64>) -> Option<Event> {
    let used = used.unwrap_or_default();
    let size = size.unwrap_or_default();
    (used > 0 || size > 0 || cost.is_some()).then_some(Event::ContextUsageUpdated {
        _0: AgentContextUsage {
            usedTokens: used,
            contextWindow: size,
            costUSD: cost,
        },
    })
}
pub(super) fn acp_context(update: &Value) -> Option<Event> {
    let used = ["used", "usedTokens", "used_tokens"]
        .iter()
        .find_map(|k| update[*k].as_i64());
    let size = ["size", "contextWindow", "context_window", "limit"]
        .iter()
        .find_map(|k| update[*k].as_i64());
    let cost = if update["cost"].is_object() {
        let obj = &update["cost"];
        if obj["currency"]
            .as_str()
            .is_none_or(|c| c.trim().eq_ignore_ascii_case("USD"))
        {
            obj["amount"].as_f64()
        } else {
            None
        }
    } else {
        update["costUsd"]
            .as_f64()
            .or_else(|| update["cost_usd"].as_f64())
    };
    context(used, size, cost)
}
