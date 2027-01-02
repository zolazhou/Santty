mod git;
mod runtime;
mod server;
mod storage;
use anyhow::{Context, Result, bail, ensure};
use clap::{CommandFactory, FromArgMatches, Parser, Subcommand};
use futures_util::{SinkExt, StreamExt};
use santty_daemon_proto::{SwiftUuid, dto::*};
use serde_json::{Value, json};
use std::{
    env,
    os::unix::{fs::PermissionsExt, process::CommandExt},
    path::{Path, PathBuf},
    process::{Command, ExitCode, Stdio},
    time::Duration,
};
use tokio::{
    net::UnixStream,
    time::{Instant, sleep, timeout},
};

const VERSION: &str = "1.5.21";
#[derive(Parser)]
#[command(name="santtyd",version=VERSION,disable_version_flag=true)]
struct Cli {
    #[arg(long, global = true, env = "SANTTY_DAEMON_SOCKET")]
    socket: Option<PathBuf>,
    #[arg(long, global = true, env = "SANTTY_DAEMON_DATA_DIR")]
    data_dir: Option<PathBuf>,
    #[arg(long, global = true, default_value_t = 1800)]
    idle_timeout: u64,
    #[arg(long, global = true)]
    json: bool,
    #[arg(long,short='v',action=clap::ArgAction::Version)]
    version: (),
    #[arg(long)]
    connect: bool,
    #[command(subcommand)]
    cmd: Option<Action>,
}
#[derive(Subcommand)]
enum Action {
    Run,
    Start,
    Stop(Stop),
    Restart(Stop),
    Status {
        #[arg(long)]
        providers: bool,
    },
    Connect,
    Version,
    Update {
        #[arg(long)]
        from: Option<String>,
        #[arg(long, env = "SANTTY_UPDATE_REPO", default_value = "zolazhou/Santty")]
        repo: String,
        #[arg(long)]
        tag: Option<String>,
        #[arg(long)]
        no_restart: bool,
        #[command(flatten)]
        stop: Stop,
    },
    Mobile {
        #[command(subcommand)]
        command: Mobile,
    },
    Thread {
        #[command(subcommand)]
        command: Thread,
    },
}
#[derive(Subcommand)]
enum Mobile {
    Relay {
        #[arg(long)]
        url: Option<String>,
        #[arg(long)]
        token: Option<String>,
        #[arg(long)]
        client_token: Option<String>,
        #[arg(long)]
        disable: bool,
    },
    Status,
    Devices,
    Pair,
    /// Show or replace one paired device's permitted Relay loopback ports.
    Ports {
        device_id: String,
        #[arg(value_parser = clap::value_parser!(u16).range(1..))]
        ports: Vec<u16>,
        #[arg(long, conflicts_with = "ports")]
        clear: bool,
        /// Let this device add individual loopback ports over Relay. Off by default.
        #[arg(long, value_parser = ["on", "off"], conflicts_with_all = ["ports", "clear"])]
        self_service: Option<String>,
    },
    Revoke {
        device_id: String,
    },
    Disable,
    Enable {
        #[arg(long)]
        host: Option<String>,
        #[arg(long)]
        port: Option<u16>,
    },
}
#[derive(Subcommand)]
enum Thread {
    Read {
        id: SwiftUuid,
        #[arg(long)]
        start_turn: Option<i64>,
        #[arg(long)]
        end_turn: Option<i64>,
        #[arg(long)]
        include_tools: bool,
    },
}
#[derive(clap::Args)]
struct Stop {
    #[arg(long)]
    drain: bool,
    #[arg(long, short)]
    force: bool,
    #[arg(long)]
    timeout: Option<u64>,
    #[arg(long, requires = "drain")]
    no_wait: bool,
}
struct Paths {
    socket: PathBuf,
    data: PathBuf,
    home: PathBuf,
    idle: u64,
}
async fn rpc(
    stream: &mut tokio_util::codec::Framed<UnixStream, tokio_util::codec::LinesCodec>,
    id: u64,
    method: &str,
    params: Option<Value>,
) -> Result<Value> {
    let req = SanttyDaemonRPCRequest {
        jsonrpc: "2.0".into(),
        id,
        method: method.into(),
        params,
    };
    stream.send(serde_json::to_string(&req)?).await?;
    while let Some(line) = stream.next().await {
        let v: Value = serde_json::from_str(&line?)?;
        if v["id"] != id {
            continue;
        }
        if let Some(error) = v.get("error") {
            let error: SanttyDaemonRPCError = serde_json::from_value(error.clone())?;
            if method == "thread.read"
                && (error.code == -32601 || error.kind.as_deref() == Some("unsupported"))
            {
                bail!(
                    "The running santtyd does not support thread reads. Update and restart it when idle."
                )
            }
            return Err(anyhow::Error::msg(error.code).context(error.message));
        }
        return Ok(v["result"].clone());
    }
    bail!("socket closed")
}

impl Paths {
    async fn call(&self, method: &str, params: Option<Value>) -> Result<Value> {
        timeout(Duration::from_secs(5), async {
            let mut stream = server::framed(
                UnixStream::connect(&self.socket).await?,
                server::MAX_RESPONSE,
            );
            if method == "thread.read" {
                let hello = rpc(&mut stream, 0, "daemon.hello", None).await?;
                ensure!(
                    hello["protocolVersion"] == 2,
                    "Incompatible santtyd protocol"
                );
            }
            rpc(&mut stream, 1, method, params).await
        })
        .await?
    }
    async fn info(&self) -> Result<AgentDaemonInfo> {
        Ok(serde_json::from_value(
            self.call("daemon.hello", None).await?,
        )?)
    }
    async fn start(&self) -> Result<()> {
        self.start_binary(&env::current_exe()?).await
    }
    async fn start_binary(&self, binary: &Path) -> Result<()> {
        if self.info().await.is_ok() {
            return Ok(());
        }
        let mut child = Command::new(binary)
            .arg("run")
            .arg("--socket")
            .arg(&self.socket)
            .arg("--data-dir")
            .arg(&self.data)
            .arg("--idle-timeout")
            .arg(self.idle.to_string())
            .process_group(0)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        let deadline = Instant::now() + Duration::from_secs(20);
        while Instant::now() < deadline {
            if self.info().await.is_ok() {
                return Ok(());
            }
            if let Some(status) = child.try_wait()? {
                bail!("daemon exited during startup ({status})")
            }
            sleep(Duration::from_millis(50)).await;
        }
        let _ = child.kill();
        let _ = child.wait();
        bail!("daemon startup timed out")
    }
    async fn stop(&self, opts: Stop) -> Result<()> {
        let Ok(info) = self.info().await else {
            ensure!(!self.socket.exists(), "daemon is unresponsive");
            return Ok(());
        };
        if opts.drain {
            self.call("daemon.drain", None).await?;
            if opts.no_wait {
                return Ok(());
            }
        } else {
            self.signal(&info, libc::SIGTERM).await?
        }
        let seconds = opts.timeout.unwrap_or(if opts.drain { 30 } else { 10 });
        for wait in [seconds, 3] {
            let start = Instant::now();
            loop {
                if !self.socket.exists()
                    || self.info().await.is_ok_and(|v| v.daemonID != info.daemonID)
                {
                    return Ok(());
                }
                if start.elapsed() >= Duration::from_secs(wait) {
                    break;
                }
                sleep(Duration::from_millis(30)).await;
            }
            if !opts.force {
                break;
            }
            self.signal(&info, libc::SIGKILL).await?;
            if self.info().await.is_err() {
                return Ok(());
            }
        }
        bail!("shutdown timed out")
    }
    async fn signal(&self, info: &AgentDaemonInfo, sig: i32) -> Result<()> {
        let peer = UnixStream::connect(&self.socket).await?.peer_cred()?;
        ensure!(
            info.pid > 1
                && peer.pid() == Some(info.pid)
                && peer.uid() == unsafe { libc::geteuid() },
            "daemon identity changed"
        );
        if unsafe { libc::kill(info.pid, sig) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        Ok(())
    }
}
// A blocking stdin read on Tokio's blocking pool prevents runtime shutdown
// after the daemon exits. This thread belongs only to the CLI bridge process.
fn bridge(socket: &Path) -> Result<()> {
    use std::io::{Read, Write};
    let mut rx = std::os::unix::net::UnixStream::connect(socket)?;
    let mut tx = rx.try_clone()?;
    std::thread::spawn(move || {
        let _ = std::io::copy(&mut std::io::stdin().lock(), &mut tx);
        let _ = tx.shutdown(std::net::Shutdown::Write);
    });
    let mut output = std::io::stdout().lock();
    let mut buf = [0; 16384];
    loop {
        let count = rx.read(&mut buf)?;
        if count == 0 {
            return Ok(());
        }
        output.write_all(&buf[..count])?;
        output.flush()?;
    }
}

fn release_url(repo: &str, tag: Option<&str>) -> Option<String> {
    if !cfg!(target_os = "linux") {
        return None;
    }
    let release = match tag {
        Some(tag) => format!("download/{tag}"),
        None => "latest/download".to_owned(),
    };
    Some(format!(
        "https://github.com/{repo}/releases/{release}/santtyd-linux-{}",
        env::consts::ARCH
    ))
}

// Only use trusted update sources. The version probe executes the staged file.
fn update(target: &Path, source: &str) -> Result<()> {
    let mut file =
        tempfile::NamedTempFile::new_in(target.parent().context("invalid executable path")?)?;
    if source.starts_with("https://") || source.starts_with("http://") {
        let url = url::Url::parse(source)?;
        let local = matches!(url.host(), Some(url::Host::Ipv4(ip)) if ip.is_loopback())
            || matches!(url.host(), Some(url::Host::Ipv6(ip)) if ip.is_loopback());
        ensure!(
            url.scheme() == "https" || local,
            "remote updates require HTTPS"
        );
        let status = Command::new("curl")
            .args([
                "-q",
                "-fsSL",
                "--max-time",
                "120",
                "--proto-redir",
                "=https",
                "--",
                source,
            ])
            .stdout(file.reopen()?)
            .status()
            .context("download update with curl")?;
        ensure!(status.success(), "update download failed");
    } else {
        let path = match source.strip_prefix("~/") {
            Some(rest) => PathBuf::from(env::var_os("HOME").context("HOME missing")?).join(rest),
            None => PathBuf::from(source),
        };
        std::io::copy(&mut std::fs::File::open(path)?, &mut file)?;
    }
    file.as_file()
        .set_permissions(std::fs::Permissions::from_mode(0o755))?;
    file.as_file().sync_all()?;
    let path = file.into_temp_path();
    let probe = Command::new(&path).arg("--version").output()?;
    ensure!(
        probe.status.success() && probe.stdout.starts_with(b"santtyd "),
        "invalid santtyd executable"
    );
    path.persist(target)?;
    Ok(())
}
#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<ExitCode> {
    let proxy = env::var("SANTTYD_CLI_NAME").as_deref() == Ok("santty server");
    let mut command = Cli::command();
    if proxy {
        command = command
            .bin_name("santty server")
            .override_usage("santty server [COMMAND] [OPTIONS]");
    }
    let cli = match command
        .try_get_matches()
        .and_then(|m| Cli::from_arg_matches(&m))
    {
        Ok(cli) => cli,
        Err(err) => {
            if err.use_stderr() {
                let args: Vec<_> = env::args_os().skip(1).collect();
                if args.first().is_some_and(|a| a == "thread") && args.iter().any(|a| a == "--json")
                {
                    println!(
                        "{}",
                        json!({"version":2,"errorCode":"invalid_request","error":err.to_string()})
                    );
                    return Ok(ExitCode::FAILURE);
                }
                if proxy {
                    eprintln!("See 'santty server help' for usage.");
                }
            }
            err.exit()
        }
    };
    let home = env::var_os("SANTTY_HOME")
        .map(PathBuf::from)
        .unwrap_or(PathBuf::from(env::var_os("HOME").context("HOME missing")?).join(".santty"));
    let p = Paths {
        socket: cli.socket.unwrap_or_else(|| home.join("run/santtyd.sock")),
        data: cli.data_dir.unwrap_or_else(|| home.join("threads")),
        home,
        idle: cli.idle_timeout,
    };
    match cli.cmd.unwrap_or(if cli.connect {
        Action::Connect
    } else {
        Action::Run
    }) {
        Action::Version => println!("santtyd {VERSION}"),
        Action::Run => server::run(p).await?,
        Action::Start => p.start().await?,
        Action::Stop(opts) => p.stop(opts).await?,
        Action::Restart(opts) => {
            ensure!(!opts.no_wait, "restart requires waiting");
            p.stop(opts).await?;
            p.start().await?
        }
        Action::Update {
            from,
            repo,
            tag,
            no_restart,
            stop,
        } => {
            ensure!(!stop.no_wait, "restart requires waiting");
            let running = p.info().await.ok();
            let binary = env::current_exe()?;
            if let Some(source) = from.or_else(|| release_url(&repo, tag.as_deref())) {
                update(&binary, &source)?;
                println!("Installed santtyd at {}", binary.display());
            } else if running.as_ref().is_none_or(|i| i.binaryVersion == VERSION) {
                println!("santtyd {VERSION} is bundled with Santty.app");
                return Ok(ExitCode::SUCCESS);
            }
            if running.is_some() && !no_restart {
                p.stop(stop).await?;
                p.start_binary(&binary).await?
            }
        }
        Action::Status { providers } => {
            let info = p.info().await.ok();
            let mut v = json!({"running":info.is_some(),"socketPath":p.socket});
            if let Some(i) = &info {
                v["info"] = json!(i);
                if providers {
                    v["providers"] = p.call("providers.list", None).await?;
                }
            }
            if cli.json {
                println!("{v}")
            } else if let Some(i) = &info {
                println!("santtyd {} running (pid {})", i.binaryVersion, i.pid);
                if providers {
                    println!("{}", v["providers"])
                }
            } else {
                println!("santtyd stopped")
            }
            if info.is_none() {
                return Ok(ExitCode::FAILURE);
            }
        }
        Action::Connect => {
            p.start().await?;
            bridge(&p.socket)?;
        }
        Action::Mobile { command } => {
            let (method, params) = match &command {
                Mobile::Relay {
                    url,
                    token,
                    client_token,
                    disable,
                } => {
                    let status = p.call("mobile.status", None).await?;
                    (
                        "mobile.configure",
                        Some(
                            json!({"enabled":status["enabled"],"relayEnabled":!disable,"relayURL":url,"relayHostToken":token,"relayClientToken":client_token}),
                        ),
                    )
                }
                Mobile::Status | Mobile::Devices => ("mobile.status", None),
                Mobile::Pair => ("mobile.pair.create", None),
                Mobile::Ports {
                    device_id,
                    ports,
                    clear,
                    self_service,
                } => (
                    "mobile.ports",
                    Some(
                        json!({"deviceID":device_id,"ports":(*clear || !ports.is_empty()).then_some(ports),
                            "selfService":self_service.as_deref().map(|value| value == "on")}),
                    ),
                ),
                Mobile::Revoke { device_id } => {
                    ("mobile.device.revoke", Some(json!({"deviceID":device_id})))
                }
                Mobile::Disable => ("mobile.configure", Some(json!({"enabled":false}))),
                Mobile::Enable { host, port } => (
                    "mobile.configure",
                    Some(json!({"enabled":true,"bindHost":host,"port":port})),
                ),
            };
            let value = p.call(method, params).await?;
            if matches!(command, Mobile::Pair) && !cli.json {
                let qr = qrcode::QrCode::new(value["payload"].to_string().as_bytes())?;
                println!(
                    "{}",
                    qr.render::<char>()
                        .dark_color('█')
                        .light_color(' ')
                        .module_dimensions(2, 1)
                        .build()
                );
                println!("{}", value["payload"]["pairingCode"]);
            } else if matches!(command, Mobile::Devices) {
                println!("{}", value["devices"])
            } else {
                println!("{value}")
            }
        }
        Action::Thread {
            command:
                Thread::Read {
                    id,
                    start_turn,
                    end_turn,
                    include_tools,
                },
        } => {
            let req = AgentThreadReadRequest {
                threadID: id,
                startTurn: start_turn,
                endTurn: end_turn,
                includeTools: Some(include_tools),
            };
            let result = if p.socket.exists() {
                p.call("thread.read", Some(json!(req))).await
            } else if proxy {
                Err(anyhow::anyhow!(
                    "santtyd is not running at {}",
                    p.socket.display()
                ))
            } else {
                storage::read_saved(&p.data, req)
            };
            let result = match result {
                Ok(value) => value,
                Err(error) if cli.json => {
                    let code = match error.downcast_ref::<i64>() {
                        Some(-32602) => "invalid_request",
                        Some(-32004) => "thread_not_found",
                        _ => "operation_failed",
                    };
                    println!(
                        "{}",
                        json!({"version":2,"errorCode":code,"error":error.to_string()})
                    );
                    return Ok(ExitCode::FAILURE);
                }
                Err(error) => return Err(error),
            };
            if cli.json {
                println!("{result}")
            } else {
                let text = result["text"].as_str().unwrap_or_default();
                if !text.is_empty() {
                    println!("{}", text.strip_suffix('\n').unwrap_or(text))
                }
                if result["truncated"] == true {
                    eprintln!("Output truncated at 256 KiB. Use --json for turn metadata.");
                }
            }
        }
    }
    Ok(ExitCode::SUCCESS)
}
