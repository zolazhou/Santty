use super::*;
use std::{
    fs,
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    process::Stdio,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader},
    net::UnixStream,
    process::Command,
};

fn home() -> Result<PathBuf> {
    if let Some(path) = env::var_os("SANTTY_HOME") {
        return Ok(path.into());
    }
    Ok(PathBuf::from(env::var_os("HOME").context("HOME missing")?).join(".santty"))
}
fn uid() -> u32 {
    unsafe { libc::getuid() }
}
fn directory() -> PathBuf {
    PathBuf::from(format!("/tmp/santty-{}", uid()))
}
fn private_dir(dir: &Path) -> Result<()> {
    let m = fs::symlink_metadata(dir)?;
    ensure!(
        m.is_dir() && m.uid() == uid() && m.mode() & 0o777 == 0o700,
        "Unsafe Santty directory"
    );
    Ok(())
}
async fn receive(input: impl AsyncRead + Unpin, max: u64) -> Result<Value> {
    let mut line = Vec::new();
    BufReader::new(input.take(max + 1))
        .read_until(b'\n', &mut line)
        .await?;
    ensure!(
        line.len() <= max as usize && line.last() == Some(&b'\n'),
        "Oversized or incomplete response"
    );
    Ok(serde_json::from_slice(&line)?)
}
async fn socket(path: &Path, v: &Value) -> Result<Value> {
    let mut stream = UnixStream::connect(path).await?;
    ensure!(stream.peer_cred()?.uid() == uid(), "Unexpected socket peer");
    stream.write_all(format!("{v}\n").as_bytes()).await?;
    receive(stream, 3 * 1024 * 1024).await
}
async fn discover() -> Result<PathBuf> {
    let inherited = env::var_os("SANTTY_CONTROL_SOCKET").map(PathBuf::from);
    let dir = directory();
    let mut paths = Vec::new();
    if dir.try_exists()? {
        private_dir(&dir)?;
        for entry in fs::read_dir(&dir)? {
            let p = entry?.path();
            if is_gui_socket(&p) && inherited.as_ref() != Some(&p) {
                paths.push(p)
            }
            ensure!(paths.len() <= 64, "Too many instances, choose --socket");
        }
    }
    let mut live = Vec::new();
    let probe = json!({"command":"list","includeProcesses":false});
    for p in inherited.iter().chain(paths.iter()) {
        if let Ok(Ok(v)) = timeout(Duration::from_secs(1), socket(p, &probe)).await
            && v["version"] == 2
            && v["error"].is_null()
        {
            if inherited.as_ref() == Some(p) {
                return Ok(p.clone());
            }
            live.push(p.clone())
        }
    }
    ensure!(
        !live.is_empty(),
        "No Santty instance available. Enable CLI access or select --target"
    );
    ensure!(
        live.len() == 1,
        "Multiple Santty instances, choose --socket: {live:?}"
    );
    Ok(live.remove(0))
}
pub fn is_gui_socket(p: &Path) -> bool {
    p.extension().is_some_and(|v| v == "sock")
        && p.file_stem()
            .and_then(|v| v.to_str())
            .is_some_and(|s| s.parse::<i32>().is_ok())
        && p.parent().is_some_and(|d| {
            d == directory()
                || d.canonicalize()
                    .is_ok_and(|s| Some(s) == directory().canonicalize().ok())
        })
}
pub enum Endpoint {
    Local(PathBuf),
    Daemon(PathBuf, Option<Uuid>),
    Ssh(String),
    Relay(Value),
}
fn ssh_host(s: &str) -> Result<String> {
    ensure!(
        !s.is_empty()
            && !s.starts_with('-')
            && s.bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"._-@:%[]".contains(&c)),
        "Invalid SSH destination"
    );
    Ok(s.into())
}
fn targets() -> Result<PathBuf> {
    let d = home()?.join("targets");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&d)?;
    private_dir(&d)?;
    Ok(d)
}
fn profile(name: &str) -> Result<PathBuf> {
    ensure!(
        !name.is_empty()
            && !matches!(name, "local" | "daemon")
            && name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c)),
        "Invalid target name"
    );
    Ok(targets()?.join(format!("{name}.json")))
}
fn daemon(app: Option<Uuid>) -> Result<Endpoint> {
    let path = match env::var_os("SANTTY_DAEMON_SOCKET") {
        Some(p) => p.into(),
        None => home()?.join("run/santtyd.sock"),
    };
    Ok(Endpoint::Daemon(path, app))
}
pub async fn resolve(target: Option<String>, path: Option<PathBuf>) -> Result<Endpoint> {
    if let Some(path) = path {
        return Ok(Endpoint::Local(path));
    }
    let target = target.or_else(|| env::var("SANTTY_TARGET").ok());
    match target.as_deref() {
        None if cfg!(target_os = "linux") => daemon(None),
        None | Some("local") => Ok(Endpoint::Local(
            timeout(Duration::from_secs(3), discover()).await??,
        )),
        Some("daemon") => daemon(None),
        Some(s) if s.starts_with("app:") => daemon(Some(s[4..].parse()?)),
        Some(s) if s.starts_with("ssh:") => Ok(Endpoint::Ssh(ssh_host(&s[4..])?)),
        Some(name) => {
            let file = profile(name)?;
            let info = fs::symlink_metadata(&file).context("Unknown target")?;
            ensure!(
                info.is_file() && info.uid() == uid() && info.mode() & 0o077 == 0,
                "Unsafe target file"
            );
            let data: Value = serde_json::from_slice(&fs::read(file)?)?;
            if let Some(s) = data["ssh"].as_str() {
                Ok(Endpoint::Ssh(ssh_host(s)?))
            } else {
                Ok(Endpoint::Relay(data))
            }
        }
    }
}
pub async fn manage(cmd: args::Target) -> Result<Value> {
    match cmd {
        args::Target::Add { name, ssh, app, .. } => {
            let path = profile(&name)?;
            ensure!(!path.try_exists()?, "Target already exists");
            let config = if let Some(s) = ssh {
                json!({"ssh":ssh_host(&s)?})
            } else {
                relay::pair(app).await?
            };
            use std::io::Write;
            let mut file = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(path)?;
            file.write_all(&serde_json::to_vec(&config)?)?;
            Ok(json!({"status":"added"}))
        }
        args::Target::Remove { name } => {
            fs::remove_file(profile(&name)?)?;
            Ok(json!({"status":"removed"}))
        }
        args::Target::List => {
            let mut names = vec![];
            for entry in fs::read_dir(targets()?)? {
                let path = entry?.path();
                if path.extension().is_some_and(|s| s == "json") {
                    names.push(path.file_stem().unwrap().to_string_lossy().into_owned())
                }
            }
            names.sort();
            let apps = daemon(None)?.rpc("app.list", Value::Null).await;
            Ok(json!({"targets":names,"apps":apps.unwrap_or(Value::Null)}))
        }
    }
}

impl Endpoint {
    async fn rpc(&self, method: &str, params: Value) -> Result<Value> {
        let req = json!({"jsonrpc":"2.0","method":method,"params":params,"id":1});
        let v = match self {
            Self::Daemon(path, _) => socket(path, &req).await?,
            Self::Relay(config) => relay::exchange(config, false, req).await?,
            _ => unreachable!(),
        };
        ensure!(
            v["id"] == 1 && v["result"] != Value::Null,
            "Daemon request failed: {}",
            v["error"]["message"]
        );
        Ok(v["result"].clone())
    }

    pub async fn exchange(&self, request: &Value) -> Result<Value> {
        let mutation = request["requestID"].is_string();
        let seconds = match (self, mutation) {
            (Self::Local(_), true) => 30,
            (Self::Local(_), false) => 5,
            (_, true) => 40,
            (_, false) => 15,
        };
        timeout(Duration::from_secs(seconds), self.send(request)).await?
    }

    async fn send(&self, request: &Value) -> Result<Value> {
        ensure!(
            request.to_string().len() <= 512 * 1024,
            "Request exceeds 512 KiB"
        );
        let v = match self {
            Self::Local(p) => socket(p, request).await?,
            Self::Ssh(host) => {
                // Pass untrusted arguments only as framed JSON on stdin.
                let mut child = Command::new("ssh")
                    .args([
                        "-T",
                        "-oBatchMode=yes",
                        "-oConnectTimeout=8",
                        "--",
                        host,
                        r#"exec "$HOME/.local/bin/santty" _bridge"#,
                    ])
                    .kill_on_drop(true)
                    .stdin(Stdio::piped())
                    .stdout(Stdio::piped())
                    .spawn()?;
                child
                    .stdin
                    .take()
                    .unwrap()
                    .write_all(format!("{request}\n").as_bytes())
                    .await?;
                let v = receive(child.stdout.take().unwrap(), 2 * 1024 * 1024).await?;
                ensure!(child.wait().await?.success(), "SSH bridge failed");
                v
            }
            Self::Daemon(_, id) => {
                self.rpc(
                    "app.invoke",
                    json!({"target":id.map(upper),"request":request}),
                )
                .await?
            }
            Self::Relay(config) => {
                self.rpc(
                    "app.invoke",
                    json!({"target":config["target"],"request":request}),
                )
                .await?
            }
        };
        ensure!(v["version"] == 2, "CLI protocol mismatch");
        Ok(v)
    }
}
