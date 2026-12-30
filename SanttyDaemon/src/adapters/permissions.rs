//! Santty owns the selected policy. ACP modes only decide who reviews an action.
use super::*;
use NativeAgentPermissionMode::*;
use std::path::{Component, Path};

fn acp_mode(session: &Value, mode: &NativeAgentPermissionMode) -> Option<(&'static str, Value)> {
    let names: &[&str] = match mode {
        Ask => &["default", "ask"],
        AutoEdit => &[
            "acceptEdits",
            "autoEdit",
            "accept-edits",
            "accept_edits",
            "auto_edit",
        ],
        Auto => &["auto"],
        FullAccess => &["bypassPermissions", "fullAccess", "full_access", "yolo"],
    };
    let sid = &session["sessionId"];
    if let Some(id) = session["modes"]["availableModes"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|m| m["id"].as_str())
        .find(|id| names.contains(id))
    {
        return Some(("session/set_mode", json!({"sessionId":sid,"modeId":id})));
    }
    for config in session["configOptions"].as_array().into_iter().flatten() {
        if (config["category"] == "mode" || config["id"] == "mode")
            && let Some(key) = config["id"].as_str()
            && let Some(value) = config["options"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|o| o["value"].as_str())
                .find(|id| names.contains(id))
        {
            return Some((
                "session/set_config_option",
                json!({"sessionId":sid,"configId":key,"value":value}),
            ));
        }
    }
    None
}

impl Adapter {
    pub async fn set_mode(&mut self, mode: NativeAgentPermissionMode) -> Result<()> {
        if matches!(self.kind, Kind::Acp) {
            // Only enter a native mode if we can also switch back to asking.
            if let Some(default) = acp_mode(&self.session, &Ask) {
                let (target, (method, params)) = match acp_mode(&self.session, &mode) {
                    Some(selection) => (mode.clone(), selection),
                    None => (Ask, default),
                };
                if self.native_mode.as_ref() != Some(&target) {
                    self.request(method, params).await?;
                    self.native_mode = Some(target);
                }
            }
        }
        self.mode = mode;
        Ok(())
    }

    pub fn automatic_decision(
        &self,
        request: &AgentApprovalRequest,
    ) -> Option<AgentApprovalDecision> {
        use AgentToolCallKind::*;
        let full = self.mode == FullAccess;
        if !full {
            // Antigravity forwards routine commands even after accepting native Auto.
            let agy_auto = self.antigravity && self.mode == Auto;
            if (self.native_mode.as_ref() == Some(&self.mode) && !agy_auto)
                || self.mode == Ask
                || !matches!(self.kind, Kind::Acp)
                || events::is_mcp(&request.title)
            {
                return None;
            }
            let call = &self.pending.get(&request.id)?["params"]["toolCall"];
            if agy_auto
                && call["rawInput"]
                    .get("BypassSandbox")
                    .is_some_and(|v| v != false)
            {
                return None;
            }
            match request.kind {
                Execute if agy_auto && read_only_query(&self.workspace, &call["rawInput"]) => {}
                Edit if workspace_paths(&self.workspace, call) => {}
                Read | Search if self.mode == Auto && workspace_paths(&self.workspace, call) => {}
                Think if self.mode == Auto => {}
                _ => return None,
            }
        }
        use AgentApprovalOptionKind::*;
        let options = &request.options;
        let option = options
            .iter()
            .find(|o| matches!(o.kind, AllowOnce))
            .or_else(|| {
                options
                    .iter()
                    .find(|o| full && matches!(o.kind, AllowAlways))
            })?;
        Some(AgentApprovalDecision::Selected {
            optionID: option.id.clone(),
        })
    }
}

// Parse only literal words and the connectors used by workspace queries.
// Never authorize a command from the tool title or a normalized display string.
fn read_only_query(workspace: &Path, raw: &Value) -> bool {
    let (Some(fields), Some(mut line)) = (raw.as_object(), raw["CommandLine"].as_str()) else {
        return false;
    };
    if line.len() > 8192
        || line.chars().any(char::is_control)
        || fields.keys().any(|key| {
            !matches!(
                key.as_str(),
                "CommandLine" | "WaitMsBeforeAsync" | "toolSummary" | "BypassSandbox" | "Cwd"
            )
        })
    {
        return false;
    }
    let Ok(root) = workspace.canonicalize() else {
        return false;
    };
    if let Some(cwd) = raw.get("Cwd")
        && !cwd
            .as_str()
            .is_some_and(|s| root.join(s).canonicalize().is_ok_and(|dir| dir == root))
    {
        return false;
    }
    let mut words = Vec::new();
    let mut piped = false;
    loop {
        line = line.trim_start_matches(' ');
        if line.is_empty() || line.starts_with([';', '|']) || line.starts_with("&&") {
            if !query_segment(&root, &words, piped) {
                return false;
            }
            if line.is_empty() {
                return true;
            }
            piped = line.starts_with('|');
            line = &line[if line.starts_with("&&") { 2 } else { 1 }..];
            words.clear();
            continue;
        }
        let word;
        if line.starts_with(['\'', '"']) {
            let quote = line.as_bytes()[0] as char;
            let Some((value, rest)) = line[1..].split_once(quote) else {
                return false;
            };
            if value.contains(['$', '`']) || value.ends_with('\\') {
                return false;
            }
            word = value;
            line = rest;
        } else {
            let end = line.find([' ', ';', '|', '&']).unwrap_or(line.len());
            word = &line[..end];
            line = &line[end..];
            if word == "2>/dev/null" && !words.is_empty() {
                continue;
            }
            if word.is_empty()
                || !word
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"_./-".contains(&c))
            {
                return false;
            }
        }
        if !line.is_empty() && !line.starts_with([' ', ';', '|', '&']) {
            return false;
        }
        words.push(word);
    }
}

fn query_segment(root: &Path, words: &[&str], piped: bool) -> bool {
    let path = |s: &&str| !s.starts_with('-') && within(root, s);
    match words {
        ["pwd"] => true,
        ["ls", args @ ..] => args
            .iter()
            .all(|s| matches!(*s, "-a" | "-l" | "-la" | "-al" | "-1") || path(s)),
        ["cat", paths @ ..] => !paths.is_empty() && paths.iter().all(path),
        ["head" | "tail"] => piped,
        ["head" | "tail", "-n", n] => piped && n.parse::<u32>().is_ok(),
        ["rg", "--files", paths @ ..] => paths.iter().all(path),
        ["rg" | "grep", args @ ..] => {
            let mut args = args
                .iter()
                .skip_while(|s| matches!(**s, "-n" | "-i" | "-E" | "-F" | "-l"));
            args.next().is_some_and(|pattern| !pattern.starts_with('-')) && args.all(path)
        }
        ["find", args @ ..] => {
            let mut args = args.iter().peekable();
            while let Some(p) = args.next_if(|p| !p.starts_with('-')) {
                if !path(p) {
                    return false;
                }
            }
            while let Some(flag) = args.next() {
                match *flag {
                    "-not" | "-print" => {}
                    "-type" if matches!(args.next(), Some(&"d" | &"f")) => {}
                    "-maxdepth" | "-mindepth"
                        if args.next().is_some_and(|n| n.parse::<u32>().is_ok()) => {}
                    "-name" | "-iname" | "-path"
                        if args.next().is_some_and(|v| !v.starts_with('-')) => {}
                    _ => return false,
                }
            }
            true
        }
        _ => false,
    }
}

// Check every reported target, including new files under existing symlinks.
fn workspace_paths(workspace: &Path, call: &Value) -> bool {
    let Ok(root) = workspace.canonicalize() else {
        return false;
    };
    let mut count = 0;
    let mut check = |path: &Value| {
        count += 1;
        count <= 256 && path.as_str().is_some_and(|raw| within(&root, raw))
    };
    let raw = &call["rawInput"];
    if ["command", "CommandLine", "commandLine", "cmd", "argv"]
        .iter()
        .any(|key| raw.get(key).is_some())
    {
        return false;
    }
    for key in [
        "path",
        "Path",
        "file",
        "file_path",
        "filePath",
        "TargetFile",
        "AbsolutePath",
        "oldPath",
        "old_path",
        "newPath",
        "new_path",
        "destination",
        "source",
    ] {
        if let Some(path) = raw.get(key)
            && !check(path)
        {
            return false;
        }
    }
    if let Some(locations) = call.get("locations")
        && !locations
            .as_array()
            .is_some_and(|items| items.iter().all(|v| check(v.get("path").unwrap_or(v))))
    {
        return false;
    }
    if let Some(edits) = raw.get("Edits")
        && !(raw["Path"].is_string()
            && edits.as_array().is_some_and(|edits| {
                edits.iter().all(|e| {
                    e["Target"].is_string()
                        && e["Replacement"].is_string()
                        && e.get("path").is_none()
                        && e.get("Path").is_none()
                })
            }))
    {
        return false;
    }
    if let Some(content) = call.get("content") {
        let Some(items) = content.as_array() else {
            return false;
        };
        for item in items {
            match item["type"].as_str() {
                Some("diff") if item.get("changes").is_none() && check(&item["path"]) => {}
                Some("content" | "text") => {}
                _ => return false,
            }
        }
    }
    count > 0 && call.get("changes").is_none()
}

fn within(root: &Path, raw: &str) -> bool {
    if raw.trim().is_empty()
        || raw.starts_with('~')
        || raw.contains([':', '\\', '\0'])
        || Path::new(raw)
            .components()
            .any(|c| c == Component::ParentDir)
    {
        return false;
    }
    let mut path = root.join(raw);
    loop {
        match path.symlink_metadata() {
            Ok(_) => {
                return path
                    .canonicalize()
                    .is_ok_and(|target| target.starts_with(root));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && path.pop() => {}
            Err(_) => return false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_every_target_before_approving_an_edit() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        std::os::unix::fs::symlink("..", dir.join("outside")).unwrap();
        std::os::unix::fs::symlink("missing", dir.join("dangling")).unwrap();
        assert!(workspace_paths(
            dir,
            &json!({"content":[{"type":"diff","path":"src/new.rs"}]})
        ));
        assert!(workspace_paths(
            dir,
            &json!({"rawInput":{"Path":"file","Edits":[{"Target":"a","Replacement":"b"}]}})
        ));
        assert!(!workspace_paths(dir, &json!({})));
        for path in [
            "../other",
            "outside/new",
            "dangling/new",
            "file:///tmp/file",
            "~/file",
            "",
        ] {
            assert!(
                !workspace_paths(
                    dir,
                    &json!({"locations":[{"path":"safe"}],"rawInput":{"file_path":path}})
                ),
                "{path}"
            );
        }
    }

    #[test]
    fn antigravity_auto_checks_the_whole_query() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        std::os::unix::fs::symlink("..", dir.join("outside")).unwrap();
        let allowed = |line| read_only_query(dir, &json!({"CommandLine":line}));
        assert!(allowed("pwd && rg --files src | head -n 5"));
        assert!(allowed(
            "find src -not -path '*/target/*' -name '*.rs' | grep -E '(one|two)'"
        ));
        for line in [
            "ls &",
            "ls || rm x",
            "ls; rm x",
            "ls\nrm x",
            "cat ../key",
            "cat outside/file",
            "ls -la /etc",
            "ls > file",
            "find . -exec tool {} +",
            "find src -delete",
            "rg --pre=tool query",
            "rg '--pre' tool",
            "rg x | sh",
            "rg 'unfinished",
            "rg \"$(id)\" .",
            "rg \"`id`\" .",
            "rg x <(id)",
            "ls | head -n 2; ssh host",
        ] {
            assert!(!allowed(line), "{line}");
        }
        assert!(!read_only_query(
            dir,
            &json!({"CommandLine":"ls","Cwd":".."})
        ));
        assert!(!read_only_query(
            dir,
            &json!({"CommandLine":"pwd","args":["extra"]})
        ));
    }

    #[test]
    fn acp_permission_ids_are_explicit() {
        let session = json!({"sessionId":"s","configOptions":[{"category":"mode","id":"policy",
            "options":[{"value":"dont_ask"},{"value":"yolo"}]}]});
        let (method, params) = acp_mode(&session, &FullAccess).unwrap();
        assert_eq!(method, "session/set_config_option");
        assert_eq!(
            params,
            json!({"sessionId":"s","configId":"policy","value":"yolo"})
        );
        assert!(acp_mode(&session, &Auto).is_none());
    }
}
