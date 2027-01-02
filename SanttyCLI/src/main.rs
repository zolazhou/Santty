mod args;
mod relay;
mod transport;

use anyhow::{Context, Result, bail, ensure};
use args::{Action, Args};
use serde_json::{Value, json};
use std::{
    env,
    io::Read,
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, ExitCode},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::time::timeout;
use uuid::Uuid;

fn upper(id: Uuid) -> String {
    format!("{:X}", id.hyphenated())
}
fn read_input(limit: u64) -> Result<String> {
    let mut s = String::new();
    std::io::stdin().take(limit + 1).read_to_string(&mut s)?;
    ensure!(s.len() <= limit as usize, "Input too long");
    Ok(s)
}
fn error(code: &str, msg: impl ToString) -> Value {
    json!({"version":2,"errorCode":code,"error":msg.to_string()})
}

async fn invoke(endpoint: transport::Endpoint, mut request: Value) -> Result<Value> {
    if request["paneID"] == "self" {
        if let Ok(id) = env::var("SANTTY_PANE_ID") {
            request["paneID"] = json!(upper(id.parse()?));
        } else {
            let id = upper(
                env::var("SANTTY_THREAD_ID")
                    .context("self requires a Santty pane or thread")?
                    .parse()?,
            );
            let list = endpoint
                .exchange(&json!({"command":"list","includeProcesses":false}))
                .await?;
            if !list["error"].is_null() {
                return Ok(list);
            }
            let panes: Vec<_> = list["tabs"]
                .as_array()
                .context("Missing tabs")?
                .iter()
                .flat_map(|tab| tab["panes"].as_array().into_iter().flatten())
                .filter(|pane| pane["threadID"] == id)
                .collect();
            if panes.len() != 1 {
                return Ok(error(
                    if panes.is_empty() {
                        "target_unavailable"
                    } else {
                        "ambiguous_target"
                    },
                    "self requires one open pane for the current thread",
                ));
            }
            request["paneID"] = panes[0]["id"].clone();
        }
    }
    if !request["command"].as_str().unwrap().starts_with("pane.") {
        return endpoint.exchange(&request).await;
    }
    let response = endpoint
        .exchange(&json!({"command":"capabilities"}))
        .await?;
    if !response["error"].is_null() {
        return Ok(response);
    }
    let caps = &response["capabilities"];
    if !caps["commands"]
        .as_array()
        .is_some_and(|v| v.contains(&request["command"]))
        || (!request["url"].is_null() && caps["supportsBrowserURL"] != true)
    {
        return Ok(error(
            "unsupported_command",
            "Update Santty to support this command",
        ));
    }
    if request["requestID"].is_null() {
        let instance = caps["instanceID"]
            .as_str()
            .context("Missing app instance")?
            .parse()?;
        let stamp = caps["serverTime"]
            .as_u64()
            .unwrap_or(SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs());
        request["requestID"] = json!(format!(
            "{}:{stamp}:{}",
            upper(instance),
            upper(Uuid::new_v4())
        ));
    }
    let mut result = match endpoint.exchange(&request).await {
        Ok(v) => v,
        _ => error(
            "result_unknown",
            "Delivery/result unknown. Inspect state or recover with the SAME --request-id. Never automatically resend.",
        ),
    };
    result["requestID"] = request["requestID"].clone();
    Ok(result)
}

fn display(v: &Value, json: bool) {
    if json {
        println!("{v:#}");
        return;
    }
    let s = |x: &Value| x.as_str().unwrap_or_default().to_string();
    if let Some(msg) = v["error"].as_str() {
        eprintln!("santty: {msg}");
        if let Some(id) = v["requestID"].as_str() {
            eprintln!("request-id={id}")
        }
    } else if let Some(tabs) = v["tabs"].as_array() {
        for tab in tabs {
            println!(
                "{} Tab {}: {} [{} {}]",
                if tab["isSelected"] == true { "*" } else { " " },
                s(&tab["id"]),
                s(&tab["title"]),
                s(&tab["workspaceName"]),
                tab["workspaceID"].as_str().unwrap_or("sidebar")
            );
            for p in tab["panes"].as_array().into_iter().flatten() {
                let name = p["name"]
                    .as_str()
                    .map(|v| format!("  name={v}"))
                    .unwrap_or_default();
                println!(
                    "  {}  {}  {}{name}  {}",
                    s(&p["id"]),
                    s(&p["kind"]),
                    s(&p["title"]),
                    s(&p["cwd"])
                );
                for proc in p["processes"].as_array().into_iter().flatten() {
                    println!("    {} {}", proc["pid"], s(&proc["command"]))
                }
            }
        }
    } else if let Some(matches) = v["matches"].as_array() {
        for m in matches {
            println!("{}:{}", m["line"], s(&m["text"]))
        }
    } else if let Some(caps) = v["capabilities"].as_object() {
        for cmd in caps
            .get("commands")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            println!("{}", s(cmd))
        }
        println!(
            "control={} input={}",
            v["capabilities"]["controlEnabled"], v["capabilities"]["inputEnabled"]
        );
    } else if let Some(status) = v["status"].as_str() {
        println!(
            "{status}{}",
            v["paneID"]
                .as_str()
                .map(|id| format!(" {id}"))
                .unwrap_or_default()
        );
        if let Some(id) = v["requestID"].as_str() {
            println!("request-id={id}")
        }
    } else if let Some(names) = v["targets"].as_array() {
        for n in names {
            println!("{}", s(n))
        }
        for app in v["apps"].as_array().into_iter().flatten() {
            println!(
                "app:{}  instance={}",
                s(&app["appID"]),
                s(&app["instanceID"])
            )
        }
    } else if let Some(text) = v["text"].as_str() {
        print!("{text}");
        if !text.is_empty() && !text.ends_with('\n') {
            println!()
        }
    }
    if v["truncated"] == true {
        eprintln!(
            "santty: output limited by the requested limit or 256 KiB cap; use --json for line metadata."
        )
    }
}

async fn run(args: Args) -> Value {
    if let Action::Target { cmd } = args.cmd {
        return timeout(Duration::from_secs(30), transport::manage(cmd))
            .await
            .unwrap_or_else(|_| Err(anyhow::anyhow!("Target operation timed out")))
            .unwrap_or_else(|e| error("operation_failed", e));
    }
    if let Action::Forward {
        ports,
        workspace_core,
        workspace_host,
        allow_device,
    } = args.cmd
    {
        let result = async {
            if workspace_core.is_some() && args.target.is_none() {
                bail!("Workspace forwarding requires an explicit Relay target")
            }
            let transport::Endpoint::Relay(config) =
                transport::resolve(args.target, args.socket).await?
            else {
                bail!("Forwarding requires a paired Relay target")
            };
            relay::forward(
                &config,
                &ports,
                args.json,
                workspace_core.as_deref(),
                workspace_host.as_deref(),
                allow_device.as_deref(),
            )
            .await
        }
        .await;
        return result
            .map(|_| Value::Null)
            .unwrap_or_else(|e| error("forward_failed", e));
    }
    let req = match args::request(args.cmd) {
        Ok(v) => v,
        Err(e) => return error("invalid_request", e),
    };
    if req["command"] == "thread.read" && req["openThreadOnly"] != true && args.target.is_some() {
        return error(
            "invalid_request",
            "Use thread read --app with an app target",
        );
    }
    let endpoint = match transport::resolve(args.target, args.socket).await {
        Ok(v) => v,
        Err(e) => return error("target_unavailable", e),
    };
    invoke(endpoint, req)
        .await
        .unwrap_or_else(|e| error("target_unavailable", e))
}
fn main() -> ExitCode {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let server = args.first().is_some_and(|a| a == "server");
    let app = args.iter().any(|a| a == "--app" || a == "--target")
        || args
            .windows(2)
            .any(|w| w[0] == "--socket" && transport::is_gui_socket(Path::new(&w[1])));
    if server || (args.first().is_some_and(|a| a == "thread") && !app) {
        let Ok(exe) = env::current_exe().and_then(|p| p.canonicalize()) else {
            return ExitCode::from(126);
        };
        let path = exe.with_file_name("santtyd");
        let err = Command::new(&path)
            .args(&args[usize::from(server)..])
            .env("SANTTYD_CLI_NAME", "santty server")
            .exec();
        eprintln!("Cannot execute {}: {err}", path.display());
        return ExitCode::from(if err.kind() == std::io::ErrorKind::NotFound {
            127
        } else {
            126
        });
    }
    if args.is_empty() || args == ["help"] {
        use clap::CommandFactory;
        Args::command().print_help().unwrap();
        println!();
        return ExitCode::SUCCESS;
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    if args == ["_bridge"] {
        let reply = rt
            .block_on(async {
                let req: Value = serde_json::from_str(&read_input(512 * 1024 + 1)?)?;
                let endpoint = transport::resolve(Some("local".into()), None).await?;
                endpoint.exchange(&req).await
            })
            .unwrap_or_else(|e| error("target_unavailable", e));
        println!("{reply}");
        return ExitCode::SUCCESS;
    }
    let cli = match args::parse(args.clone()) {
        Ok(v) => v,
        Err(e) if !e.use_stderr() => e.exit(),
        Err(e) => {
            display(
                &error("invalid_request", e),
                args.iter().any(|a| a == "--json"),
            );
            return ExitCode::FAILURE;
        }
    };
    let json = cli.json;
    let managed = matches!(
        cli.cmd,
        Action::Forward {
            workspace_core: Some(_),
            ..
        }
    );
    let result = rt.block_on(run(cli));
    if managed && json {
        if !result.is_null() {
            println!("{result}");
        }
    } else {
        display(&result, json);
    }
    if result["error"].is_null() {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
