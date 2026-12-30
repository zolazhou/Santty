mod app;
mod herdr;
mod mobile;
mod probe;
use super::*;
use std::{
    fs::{self, OpenOptions},
    io::Write,
    os::unix::fs::{DirBuilderExt, FileTypeExt, OpenOptionsExt},
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::{
    net::UnixListener,
    signal::unix::{SignalKind, signal},
    sync::{Mutex, watch},
};
use tokio_util::codec::{Framed, LinesCodec};

const MAX_REQUEST: usize = 40 * 1024 * 1024;
pub const MAX_RESPONSE: usize = 128 * 1024 * 1024;
pub fn framed(socket: UnixStream, limit: usize) -> Framed<UnixStream, LinesCodec> {
    Framed::new(socket, LinesCodec::new_with_max_length(limit))
}
struct Server {
    apps: app::Routes,
    probes: probe::Probes,
    herdr: herdr::Bridge,
    mobile: Mutex<mobile::Gateway>,
    info: AgentDaemonInfo,
    stop: watch::Sender<bool>,
    store: Arc<Mutex<storage::Store>>,
    git: Arc<git::Workflow>,
    runtime: Arc<runtime::Manager>,
}
struct Socket(PathBuf);
impl Drop for Socket {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}
pub async fn run(p: Paths) -> Result<()> {
    let parent = p.socket.parent().context("socket directory")?;
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(parent)?;
    let lock_path = p.socket.with_extension("lock");
    ensure!(lock_path != p.socket, "invalid socket name");
    let mut lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(lock_path)?;
    lock.try_lock().context("daemon already running")?;
    lock.set_len(0)?;
    writeln!(lock, "{}", std::process::id())?;
    if let Ok(m) = fs::symlink_metadata(&p.socket) {
        ensure!(
            m.file_type().is_socket() && UnixStream::connect(&p.socket).await.is_err(),
            "socket path in use"
        );
        fs::remove_file(&p.socket)?;
    }
    let mut term = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let _hup = signal(SignalKind::hangup())?;
    // SSH and GUI launchers can pass a blocked signal mask through exec.
    // Tokio's child.wait() needs SIGCHLD even after both output pipes close.
    unsafe {
        let mut mask = std::mem::zeroed();
        libc::sigemptyset(&mut mask);
        for sig in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP, libc::SIGCHLD] {
            libc::sigaddset(&mut mask, sig);
        }
        let rc = libc::pthread_sigmask(libc::SIG_UNBLOCK, &mask, std::ptr::null_mut());
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc).into());
        }
    }
    let store = storage::Store::open(&p.data, &p.home)?;
    let listener = UnixListener::bind(&p.socket)?;
    let _cleanup = Socket(p.socket.clone());
    fs::set_permissions(&p.socket, fs::Permissions::from_mode(0o600))?;
    let (stop, mut shutdown) = watch::channel(false);
    let gateway = mobile::Gateway::open(&p.home)?;
    let info = AgentDaemonInfo {
        daemonID: SwiftUuid::random().to_string(),
        hostID: Some(gateway.host_id()),
        protocolVersion: 2,
        binaryVersion: VERSION.into(),
        pid: std::process::id() as i32,
        socketPath: Some(p.socket.display().to_string()),
        isInProcess: false,
        activeSessionCount: 0,
        runningTurnCount: 0,
        isDraining: false,
    };
    let store = Arc::new(Mutex::new(store));
    let server = Arc::new(Server {
        apps: Default::default(),
        probes: Default::default(),
        info,
        stop,
        git: Default::default(),
        runtime: runtime::Manager::new(store.clone(), p.socket.clone(), p.idle),
        store,
        mobile: Mutex::new(gateway),
        herdr: Default::default(),
    });
    server.mobile.lock().await.resume(&server).await;
    // Watch the directory to see atomic replacements. Poll as well when the
    // directory does not exist yet, or the OS drops filesystem events.
    use notify::Watcher;
    let (tx, mut events) = tokio::sync::mpsc::channel(1);
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        if event.is_ok_and(|e| e.paths.iter().any(|path| path.ends_with("workspace.json"))) {
            let _ = tx.try_send(());
        }
    })
    .ok();
    if let Some(w) = watcher.as_mut() {
        let _ = w.watch(
            &p.home.join("workspace"),
            notify::RecursiveMode::NonRecursive,
        );
    }
    let mut poll = tokio::time::interval(Duration::from_secs(2));
    let mut draining = tokio::time::interval(Duration::from_millis(250));
    let mut refreshing = false;
    let mut work = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            _ = draining.tick()=>if server.runtime.drained() && server.git.idle().await {break},
            _ = term.recv() => break,
            _ = interrupt.recv() => break,
            _ = shutdown.changed() => break,
            Some(_) = work.join_next() => refreshing=false,
            Some(_) = events.recv(), if !refreshing => {
                refreshing=true;
                let s=server.clone();
                work.spawn_blocking(move || s.store.blocking_lock().workspace.refresh());
            }
            _ = poll.tick(), if !refreshing => {
                refreshing=true;
                let s=server.clone();
                work.spawn_blocking(move || s.store.blocking_lock().workspace.refresh());
            }
            incoming = listener.accept() => {
                let (socket,_)=incoming?;
                let Ok(peer) = socket.peer_cred() else { continue };
                if peer.uid() != unsafe { libc::geteuid() } { continue }
                let s=server.clone();
                tokio::spawn(async move{let _=s.serve(socket).await;});
            }
        }
    }
    server.mobile.lock().await.stop();
    server.runtime.shutdown().await;
    Ok(())
}
#[derive(Default)]
struct Subscriptions {
    app: app::Peer,
    git: git::Peer,
    runtime: runtime::Peer,
    herdr: herdr::Peer,
    models: Option<watch::Receiver<AgentModelCatalogSnapshot>>,
    workspace: Option<watch::Receiver<MobileWorkspaceSnapshot>>,
}
async fn changed<T: Clone>(receiver: &mut Option<watch::Receiver<T>>) -> Option<T> {
    let Some(rx) = receiver else {
        return std::future::pending().await;
    };
    rx.changed().await.ok()?;
    let next = rx.borrow_and_update().clone();
    Some(next)
}
impl Server {
    async fn serve(self: Arc<Self>, socket: UnixStream) -> Result<()> {
        let mut stream = framed(socket, MAX_REQUEST);
        let mut heartbeat = tokio::time::interval(Duration::from_secs(20));
        heartbeat.tick().await;
        let mut subs = Subscriptions {
            app: Default::default(),
            models: None,
            workspace: None,
            git: Default::default(),
            runtime: Default::default(),
            herdr: Default::default(),
        };
        loop {
            let mut drain = false;
            let response = tokio::select! {
                Some(v)=subs.app.next()=>v,
                Some(v)=subs.git.next()=>v,
                result=subs.runtime.next()=>result?,
                push=subs.herdr.next()=>match push?{herdr::Push::Event(v)=>v,herdr::Push::Binary(_)=>continue},
                line=stream.next()=>{
                    let Some(line)=line else{return Ok(())};
                    let Some(v)=self.request(&line?,&mut subs,&mut drain,true).await? else{continue};v
                }
                _=heartbeat.tick()=>json!({"jsonrpc":"2.0","method":"daemon.heartbeat","params":{"ts":SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs()}}),
                Some(next)=changed(&mut subs.models)=>json!({"jsonrpc":"2.0","method":"models.updated","params":next}),
                Some(next)=changed(&mut subs.workspace)=>json!({"jsonrpc":"2.0","method":"workspaces.updated","params":next}),
            };
            let mut encoded = response.to_string();
            if encoded.len() > MAX_RESPONSE {
                encoded = json!({"jsonrpc":"2.0","id":response["id"],"error":{"code":-32000,"message":"Response exceeds 128 MiB"}}).to_string();
            }
            let sent = timeout(Duration::from_secs(10), stream.send(encoded)).await;
            if drain {
                self.stop.send_replace(true);
                return Ok(());
            }
            sent??;
        }
    }
    async fn request(
        self: &Arc<Self>,
        line: &str,
        subs: &mut Subscriptions,
        drain: &mut bool,
        local: bool,
    ) -> Result<Option<Value>> {
        let req = match serde_json::from_str::<SanttyDaemonRPCRequest>(line) {
            Ok(req) if req.jsonrpc == "2.0" => req,
            _ => {
                return Ok(Some(
                    json!({"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid request"}}),
                ));
            }
        };
        let id = req.id;
        let is_runtime = matches!(
            req.method.split('.').next(),
            Some("session" | "sessions" | "turn" | "approval" | "question")
        );
        if !local
            && !(subs.app.relay && matches!(req.method.as_str(), "app.list" | "app.invoke"))
            && !is_runtime
            && !req.method.starts_with("git.")
            && !req.method.starts_with("herdr.")
            && !matches!(
                req.method.as_str(),
                "daemon.hello"
                    | "mobile.endpoints"
                    | "workspace.snapshot"
                    | "workspace.subscribe"
                    | "thread.list"
                    | "thread.get"
                    | "thread.read"
                    | "models.probe"
                    | "models.setFavorite"
                    | "attachment.upload"
                    | "thread.fork"
                    | "thread.togglePin"
                    | "models.catalog"
                    | "models.subscribe"
                    | "attachment.get"
                    | "providers.list"
            )
        {
            return Ok(Some(
                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"kind":"unauthorized","message":"Local access required"}}),
            ));
        }
        let result = match req.method.as_str() {
            "app.list" | "app.register" | "app.respond" | "app.invoke" => {
                subs.app
                    .request(&self.apps, &req.method, req.params.unwrap_or_default())
                    .await
            }
            "git.cancelAction" => self.git.cancel(req.params.unwrap_or_default()).await,
            "git.status" | "git.generateCommitMessage" | "git.runStackedAction" => {
                match self
                    .git
                    .start(&subs.git, self.store.clone(), req, local)
                    .await
                {
                    Ok(()) => return Ok(None),
                    Err(e) => Err(e),
                }
            }
            "thread.delete" => {
                let v = req.params.unwrap_or(Value::Null);
                match self
                    .runtime
                    .dispatch(&mut subs.runtime, "session.stop", v.clone(), local)
                    .await
                {
                    Ok(_) => self.store.lock().await.dispatch("thread.delete", v),
                    Err(e) => Err(e),
                }
            }
            "models.probe" => {
                self.probes
                    .get(self, req.params.unwrap_or(Value::Null))
                    .await
            }
            m if m.starts_with("herdr.") => {
                subs.herdr
                    .request(&self.herdr, m, req.params.unwrap_or(Value::Null), !local)
                    .await
            }
            m if m.starts_with("mobile.") => {
                self.mobile
                    .lock()
                    .await
                    .manage(self, m, req.params.unwrap_or(Value::Null))
                    .await
            }
            m if is_runtime => {
                self.runtime
                    .dispatch(
                        &mut subs.runtime,
                        m,
                        req.params.unwrap_or(Value::Null),
                        local,
                    )
                    .await
            }
            "daemon.hello" => Ok(json!(self.runtime.info(self.info.clone()))),
            "daemon.drain" => {
                let git_idle = self.git.drain().await;
                *drain = self.runtime.drain() && git_idle;
                Ok(json!(DaemonDrainResult {
                    drainedImmediately: *drain
                }))
            }
            "models.subscribe" => {
                let store = self.store.lock().await;
                subs.models = Some(store.catalog_tx.subscribe());
                Ok(json!(*store.catalog_tx.borrow()))
            }
            "workspace.subscribe" => {
                let server = self.clone();
                let (rx, snapshot) = tokio::task::spawn_blocking(move || {
                    let mut store = server.store.blocking_lock();
                    store.workspace.refresh();
                    let rx = store.workspace.tx.subscribe();
                    let value = json!(*rx.borrow());
                    (rx, value)
                })
                .await?;
                subs.workspace = Some(rx);
                Ok(snapshot)
            }
            _ => {
                let server = self.clone();
                tokio::task::spawn_blocking(move || {
                    server
                        .store
                        .blocking_lock()
                        .dispatch(&req.method, req.params.unwrap_or(Value::Null))
                })
                .await?
            }
        };
        Ok(Some(match result {
            Ok(result) => json!({"jsonrpc":"2.0","id":id,"result":result}),
            Err(e) if e.is::<runtime::InactiveSession>() => {
                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"kind":"closed","message":e.to_string()}})
            }
            Err(e) => {
                let code = match e.to_string().as_str() {
                    "Method not found" => -32601,
                    "Agent thread not found." => -32004,
                    _ if e.is::<serde_json::Error>() || e.to_string().starts_with("Invalid ") => {
                        -32602
                    }
                    _ => -32000,
                };
                json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":e.to_string()}})
            }
        }))
    }
}
