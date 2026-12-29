use super::*;
use PersistedTimelineItem as Item;
fn answer(q: &AgentQuestionItem, res: &AgentQuestionResolution) -> Option<String> {
    let AgentQuestionResolution::Answered { _0: answers } = res else {
        return None;
    };
    let a = answers.iter().find(|a| a.questionID == q.id)?;
    if q.isSecret {
        return Some("••••••••".into());
    }
    if !a.displayValues.is_empty() {
        return Some(a.displayValues.join(", "));
    }
    if let Some(s) = a
        .customText
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Some(s.into());
    }
    (!a.selectedOptionIDs.is_empty()).then(|| a.selectedOptionIDs.join(", "))
}
pub fn searchable(t: &PersistedAgentTurn) -> String {
    let mut parts = vec![t.userText.trim().to_owned()];
    for item in &t.items {
        match item {
            Item::AssistantText { text, .. } => parts.push(text.trim().to_owned()),
            Item::ToolCall { _0: c } => {
                parts.push(c.title.clone());
                parts.push(c.locations.join(" "));
            }
            Item::ResolvedQuestion {
                request,
                resolution,
            } => {
                for q in &request.questions {
                    parts.push(q.prompt.trim().to_owned())
                }
                for q in &request.questions {
                    if !q.isSecret
                        && let Some(a) = answer(q, resolution)
                    {
                        parts.push(a)
                    }
                }
            }
            _ => {}
        }
    }
    parts.retain(|x| !x.is_empty());
    parts.join("\n")
}
fn clip(text: &str) -> String {
    let mut chars = text.chars();
    let mut s: String = chars.by_ref().take(8192).collect();
    if chars.next().is_some() {
        s.push_str("\n…[truncated]")
    }
    s
}
fn tool(c: &PersistedToolCall, details: bool) -> String {
    let status = json!(c.status);
    let mut s = format!("- {} [{}]", c.title, status.as_str().unwrap());
    if !c.diffs.is_empty() {
        s += &format!(
            " (edited: {})",
            c.diffs
                .iter()
                .map(|d| d.path.as_str())
                .collect::<Vec<_>>()
                .join(", ")
        )
    } else if !c.locations.is_empty() {
        s += &format!(" ({})", c.locations[..c.locations.len().min(5)].join(", "))
    }
    if details {
        if let Some(out) = c
            .outputText
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            s += &format!("\n  Output:\n{}", clip(out))
        }
        for d in &c.diffs {
            if let Some(diff) = d
                .unifiedPatch
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                s += &format!("\n  Diff ({}):\n{}", d.path, clip(diff))
            } else if !d.newText.is_empty() {
                s += &format!("\n  New content ({}):\n{}", d.path, clip(&d.newText))
            }
        }
    }
    s
}
fn render(t: &PersistedAgentTurn, num: i64, details: bool) -> String {
    let mut heading = format!("### Turn {num}");
    if let Some(id) = &t.providerID {
        let name = match id.as_str() {
            "codex" => "Codex",
            "claude-acp" => "Claude Code",
            "pi" => "Pi",
            "hermes" => "Hermes Agent",
            s => s,
        };
        heading += &format!(" ({name})")
    }
    match &t.status {
        PersistedTurnStatus::Completed {
            _0: AgentStopReason::Cancelled,
        } => heading += " [interrupted]",
        PersistedTurnStatus::Failed { _0: s } => {
            if s.trim().is_empty() {
                heading += " [failed]"
            } else {
                heading += &format!(" [failed: {}]", s.trim())
            }
        }
        _ => {}
    }
    let mut lines = vec![heading];
    if !t.userText.trim().is_empty() {
        lines.push(format!("User:\n{}", t.userText.trim()))
    }
    if let Some(images) = &t.userImages
        && !images.is_empty()
    {
        let names = images
            .iter()
            .map(|s| s.rsplit('/').next().unwrap())
            .collect::<Vec<_>>();
        lines.push(format!(
            "Attachments: [{} image(s): {}]",
            names.len(),
            names.join(", ")
        ));
    }
    let (mut tools, mut questions, mut assistant) = (vec![], vec![], vec![]);
    for item in &t.items {
        match item {
            Item::AssistantText { text, .. } if !text.trim().is_empty() => {
                assistant.push(text.trim())
            }
            Item::ToolCall { _0: c } => tools.push(tool(c, details)),
            Item::ResolvedQuestion {
                request,
                resolution,
            } => {
                for q in &request.questions {
                    questions.push(format!(
                        "- Q: {}\n  A: {}",
                        q.prompt,
                        answer(q, resolution).unwrap_or_else(|| "Skipped".into())
                    ))
                }
            }
            _ => {}
        }
    }
    if !tools.is_empty() {
        lines.push(format!("Tools:\n{}", tools.join("\n")))
    }
    if !questions.is_empty() {
        lines.push(format!("Questions:\n{}", questions.join("\n")))
    }
    if !assistant.is_empty() {
        lines.push(format!("Assistant:\n{}", assistant.join("\n\n")))
    }
    lines.join("\n")
}
pub fn read(
    thread: &PersistedAgentThread,
    p: AgentThreadReadRequest,
) -> Result<AgentThreadReadResult> {
    let total = thread.turns.len() as i64;
    let start = p.startTurn.unwrap_or(1);
    let end = p.endTurn.unwrap_or(total);
    ensure!(
        start >= 1
            && p.startTurn.is_none_or(|n| n <= total)
            && p.endTurn.is_none_or(|n| n >= start)
            && (p.startTurn.is_none() || p.endTurn.is_none() || end - start < 1000),
        "Invalid turn range"
    );
    let mut out = AgentThreadReadResult {
        version: 2,
        text: String::new(),
        truncated: false,
        threadID: thread.summary.id,
        title: thread.summary.title.clone(),
        startTurn: (total > 0).then_some(start),
        endTurn: None,
        totalTurns: total,
    };
    for i in start..=end.min(total) {
        if i != start {
            out.text += "\n\n---\n\n"
        }
        out.text += &render(
            &thread.turns[(i - 1) as usize],
            i,
            p.includeTools == Some(true),
        );
        out.endTurn = Some(i);
        if out.text.len() > 256 * 1024 {
            out.text.truncate(out.text.floor_char_boundary(256 * 1024));
            out.truncated = true;
            break;
        }
    }
    Ok(out)
}
