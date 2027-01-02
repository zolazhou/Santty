use super::*;
use clap::{Parser, Subcommand};
use std::ffi::OsString;

pub fn parse(mut args: Vec<OsString>) -> Result<Args, clap::Error> {
    // Legacy positional search strings and pane names may literally equal a flag.
    let mut start = 0;
    while let Some(option) = args.get(start).and_then(|a| a.to_str()) {
        match option {
            "--target" | "--socket" => start += 2,
            "--json" => start += 1,
            _ => break,
        }
    }
    let index = match args.get(start).and_then(|s| s.to_str()) {
        Some("search") => Some(start + 2),
        Some("pane") if args.get(start + 1).is_some_and(|s| s == "rename") => Some(start + 3),
        _ => None,
    };
    if let Some(i) = index
        && args
            .get(i)
            .is_some_and(|a| a.as_encoded_bytes().starts_with(b"-"))
    {
        let value = args.remove(i);
        args.push("--".into());
        args.push(value);
    }
    Args::try_parse_from(std::iter::once(OsString::from("santty")).chain(args))
}

#[derive(Parser)]
#[command(
    disable_help_subcommand = true,
    after_help = "Pane IDs accept 'self' inside Santty. Use --target app:<id>, ssh:<host> or a saved target.\nDaemon commands: santty server [COMMAND] [OPTIONS], santty thread read <thread-id> [OPTIONS]."
)]
pub struct Args {
    #[arg(long, global = true)]
    pub target: Option<String>,
    #[arg(long, global = true, conflicts_with = "target")]
    pub socket: Option<PathBuf>,
    #[arg(long, global = true)]
    pub json: bool,
    #[command(subcommand)]
    pub cmd: Action,
}
#[derive(Subcommand)]
pub enum Action {
    /// Forward paired Relay host ports to 127.0.0.1 until interrupted.
    Forward {
        /// App-managed forwarding verifies the workspace core and follows stdin lifetime.
        #[arg(long, hide = true)]
        workspace_core: Option<String>,
        #[arg(long, hide = true, requires = "workspace_core")]
        workspace_host: Option<String>,
        #[arg(long, hide = true, requires = "workspace_host")]
        allow_device: Option<String>,
        #[arg(required = true, value_name = "[LOCAL:]REMOTE")]
        ports: Vec<String>,
    },
    List,
    Capabilities,
    Read {
        pane: String,
        #[arg(long,value_parser=clap::value_parser!(u32).range(1..=10000))]
        tail: Option<u32>,
        #[arg(long, requires = "end_line")]
        start_line: Option<u64>,
        #[arg(long, requires = "start_line")]
        end_line: Option<u64>,
    },
    Search {
        pane: String,
        #[arg(allow_hyphen_values = true)]
        query: String,
        #[arg(long)]
        ignore_case: bool,
        #[arg(long,value_parser=clap::value_parser!(u32).range(1..=1000))]
        limit: Option<u32>,
    },
    Thread {
        #[command(subcommand)]
        cmd: Thread,
    },
    Pane {
        #[arg(long, global = true)]
        request_id: Option<String>,
        #[command(subcommand)]
        cmd: Pane,
    },
    Target {
        #[command(subcommand)]
        cmd: Target,
    },
}
#[derive(Subcommand)]
pub enum Target {
    List,
    Add {
        name: String,
        #[arg(long, required_unless_present = "relay", conflicts_with = "relay")]
        ssh: Option<String>,
        /// Read a trusted 'santty server mobile pair --json' payload from stdin.
        #[arg(long)]
        relay: bool,
        #[arg(long, requires = "relay")]
        app: Option<Uuid>,
    },
    Remove {
        name: String,
    },
}
#[derive(Subcommand)]
pub enum Thread {
    Read {
        id: Uuid,
        #[arg(long)]
        app: bool,
        #[arg(long)]
        start_turn: Option<u64>,
        #[arg(long)]
        end_turn: Option<u64>,
        #[arg(long)]
        include_tools: bool,
    },
}
#[derive(clap::Args)]
pub struct Create {
    #[arg(long="type",value_parser=["terminal","browser","agent","agents","workspaces"])]
    kind: Option<String>,
    #[arg(long)]
    url: Option<String>,
    #[arg(long)]
    focus: bool,
}
#[derive(Subcommand)]
pub enum Pane {
    New {
        #[arg(long)]
        workspace: Uuid,
        #[command(flatten)]
        options: Create,
    },
    Split {
        pane: String,
        #[arg(long)]
        direction: String,
        #[command(flatten)]
        options: Create,
    },
    Close {
        pane: String,
        #[arg(long)]
        force: bool,
    },
    Focus {
        pane: String,
        #[arg(long)]
        activate: bool,
    },
    Rename {
        pane: String,
        #[arg(allow_hyphen_values = true)]
        name: String,
    },
    Move {
        pane: String,
        #[arg(long)]
        direction: String,
    },
    Resize {
        pane: String,
        #[arg(long)]
        direction: String,
        #[arg(long,value_parser=clap::value_parser!(u32).range(1..=10000))]
        amount: Option<u32>,
    },
    Equalize {
        pane: String,
    },
    SendText {
        pane: String,
        #[arg(
            long,
            allow_hyphen_values = true,
            required_unless_present = "stdin",
            conflicts_with = "stdin"
        )]
        text: Option<String>,
        #[arg(long)]
        stdin: bool,
    },
    SendKey {
        pane: String,
        key: String,
    },
}

fn create(v: &mut Value, options: Create) -> Result<()> {
    if let Some(url) = options.url {
        let parsed = url::Url::parse(&url)?;
        ensure!(
            options.kind.as_deref() == Some("browser")
                && url.len() <= 8192
                && !url.contains(|c: char| c.is_whitespace() || c.is_control())
                && matches!(parsed.scheme(), "http" | "https")
                && parsed.has_host()
                && url.contains("://"),
            "Use a full HTTP(S) URL with --type browser"
        );
        v["url"] = json!(url);
    }
    v["paneType"] = json!(options.kind);
    v["focus"] = json!(options.focus);
    Ok(())
}
fn range(start: Option<u64>, end: Option<u64>, limit: u64) -> Result<()> {
    ensure!(
        start != Some(0)
            && end != Some(0)
            && [start, end]
                .into_iter()
                .flatten()
                .all(|n| n <= i64::MAX as u64),
        "Invalid range"
    );
    if let (Some(a), Some(b)) = (start, end) {
        ensure!(b >= a && b - a < limit, "Invalid range (maximum {limit})")
    }
    Ok(())
}
fn valid_key(s: &str) -> bool {
    let lower = s.to_ascii_lowercase();
    let mut parts = lower.rsplit('+');
    let base = parts.next().unwrap();
    let mut mods = std::collections::HashSet::new();
    parts.all(|m| matches!(m, "ctrl" | "shift") && mods.insert(m))
        && (matches!(
            base,
            "enter"
                | "tab"
                | "escape"
                | "backspace"
                | "delete"
                | "home"
                | "end"
                | "pageup"
                | "pagedown"
                | "left"
                | "right"
                | "up"
                | "down"
        ) || (mods.contains("ctrl")
            && base.len() == 1
            && base.as_bytes()[0].is_ascii_lowercase()))
}

pub fn request(cmd: Action) -> Result<Value> {
    use Pane::*;
    let mut v = json!({});
    let (name, pane) = match cmd {
        Action::List => ("list", None),
        Action::Capabilities => ("capabilities", None),
        Action::Read {
            pane,
            tail,
            start_line,
            end_line,
        } => {
            ensure!(
                tail.is_none() || start_line.is_none(),
                "Line ranges and --tail cannot be combined."
            );
            range(start_line, end_line, 10000)?;
            v = json!({"tail":tail,"startLine":start_line,"endLine":end_line});
            ("read", Some(pane))
        }
        Action::Search {
            pane,
            query,
            ignore_case,
            limit,
        } => {
            ensure!(
                !query.is_empty()
                    && query.len() <= 1024
                    && !query.contains([
                        '\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}'
                    ]),
                "Invalid search text"
            );
            v = json!({"query":query,"ignoreCase":ignore_case,"limit":limit});
            ("search", Some(pane))
        }
        Action::Thread {
            cmd:
                Thread::Read {
                    id,
                    app,
                    start_turn,
                    end_turn,
                    include_tools,
                },
        } => {
            range(start_turn, end_turn, 1000)?;
            v = json!({"threadID":upper(id),"openThreadOnly":app,"startTurn":start_turn,"endTurn":end_turn,"includeTools":include_tools});
            ("thread.read", None)
        }
        Action::Pane { cmd, request_id } => {
            if let Some(id) = request_id {
                let parts: Vec<_> = id.split(':').collect();
                ensure!(
                    parts.len() == 3
                        && parts[0].parse::<Uuid>().is_ok()
                        && parts[1].parse::<u64>().is_ok()
                        && parts[2].parse::<Uuid>().is_ok(),
                    "Invalid request ID"
                );
                v["requestID"] = json!(id);
            }
            match cmd {
                New { workspace, options } => {
                    create(&mut v, options)?;
                    v["workspaceID"] = json!(upper(workspace));
                    ("pane.new", None)
                }
                Split {
                    pane,
                    direction,
                    options,
                } => {
                    create(&mut v, options)?;
                    v["direction"] = json!(direction);
                    ("pane.split", Some(pane))
                }
                Close { pane, force } => {
                    v["force"] = json!(force);
                    ("pane.close", Some(pane))
                }
                Focus { pane, activate } => {
                    v["activate"] = json!(activate);
                    ("pane.focus", Some(pane))
                }
                Rename { pane, name } => {
                    ensure!(
                        name.len() <= 1024
                            && !name
                                .contains(|c: char| c.is_control()
                                    || matches!(c, '\u{2028}' | '\u{2029}')),
                        "Invalid name"
                    );
                    v["name"] = json!(name);
                    ("pane.rename", Some(pane))
                }
                Move { pane, direction } => {
                    v["direction"] = json!(direction);
                    ("pane.move", Some(pane))
                }
                Resize {
                    pane,
                    direction,
                    amount,
                } => {
                    v["direction"] = json!(direction);
                    v["amount"] = json!(amount);
                    ("pane.resize", Some(pane))
                }
                Equalize { pane } => ("pane.equalize", Some(pane)),
                SendText { pane, text, stdin } => {
                    let text = if stdin {
                        read_input(65536)?
                    } else {
                        text.context("Missing text")?
                    };
                    ensure!(
                        !text.is_empty() && text.len() <= 65536 && !text.contains('\0'),
                        "Text must be nonempty UTF-8 without NUL, at most 64 KiB"
                    );
                    v["text"] = json!(text);
                    ("pane.send-text", Some(pane))
                }
                SendKey { pane, key } => {
                    ensure!(valid_key(&key), "Unsupported key");
                    v["key"] = json!(key);
                    ("pane.send-key", Some(pane))
                }
            }
        }
        Action::Target { .. } | Action::Forward { .. } => unreachable!(),
    };
    if let Some(direction) = v["direction"].as_str() {
        ensure!(
            matches!(direction, "up" | "down" | "left" | "right"),
            "Invalid direction"
        )
    }
    v["command"] = json!(name);
    if let Some(id) = pane {
        v["paneID"] = if id == "self" {
            json!("self")
        } else {
            json!(upper(id.parse()?))
        };
    }
    v.as_object_mut()
        .unwrap()
        .retain(|_, x| !x.is_null() && x != false);
    Ok(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(args: &[&str]) -> Result<Value> {
        request(super::parse(args.iter().map(OsString::from).collect())?.cmd)
    }

    #[test]
    fn wire_compatibility() {
        let id = "11111111-2222-4333-8444-555555555555";
        assert_eq!(
            parse(&["pane", "split", "self", "--direction", "right"]).unwrap(),
            json!({"command":"pane.split","paneID":"self","direction":"right"})
        );
        assert_eq!(
            parse(&["read", id, "--start-line", "1", "--end-line", "23"]).unwrap(),
            json!({"command":"read","paneID":id,"startLine":1,"endLine":23})
        );
        assert_eq!(
            parse(&["search", id, "--json", "--limit", "5"]).unwrap()["query"],
            "--json"
        );
        assert_eq!(
            parse(&["pane", "send-text", id, "--text", "--force"]).unwrap()["text"],
            "--force"
        );
        for bad in [
            &["pane", "send-key", id, "Ctrl+Ctrl+A"][..],
            &["pane", "send-text", id, "--text", "x", "--stdin"],
            &["pane", "split", id, "--direction", "over"],
            &["pane", "focus", id, "--request-id", "bad"],
            &["read", id, "--start-line", "2", "--end-line", "1"],
            &[
                "read",
                id,
                "--tail",
                "1",
                "--start-line",
                "1",
                "--end-line",
                "2",
            ],
            &[
                "pane",
                "new",
                "--workspace",
                id,
                "--type",
                "browser",
                "--url",
                "file:///tmp/x",
            ],
            &["list", "--target", "daemon", "--socket", "a"],
        ] {
            assert!(parse(bad).is_err(), "{bad:?}");
        }
    }
}
