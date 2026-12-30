//! Commands for a thread share one mailbox. Each subscription is a lease
//! held only by the peer. Dropping the transport releases all its leases.
use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::sync::broadcast;
pub(super) struct Lease {
    pub tx: mpsc::Sender<(SwiftUuid, Value)>,
    pub key: SwiftUuid,
    pub overflow: watch::Sender<bool>,
}
pub struct Peer {
    tx: mpsc::Sender<(SwiftUuid, Value)>,
    rx: mpsc::Receiver<(SwiftUuid, Value)>,
    overflow: watch::Receiver<bool>,
    alarm: watch::Sender<bool>,
    leases: HashMap<SwiftUuid, Arc<Lease>>,
    mobile_stops: Option<broadcast::Receiver<SwiftUuid>>,
    list: Option<watch::Receiver<Vec<AgentRuntimeSessionSummary>>>,
}
impl Default for Peer {
    fn default() -> Self {
        let (tx, rx) = mpsc::channel(256);
        let (alarm, overflow) = watch::channel(false);
        Self {
            tx,
            rx,
            alarm,
            overflow,
            leases: HashMap::new(),
            list: None,
            mobile_stops: None,
        }
    }
}
impl Peer {
    pub async fn next(&mut self) -> Result<Value> {
        loop {
            tokio::select! {
                _=self.overflow.changed()=>bail!("Session consumer fell behind"),
                Some((key,params))=self.rx.recv()=>{
                    if self.leases.values().any(|l|l.key==key){
                        return Ok(json!({"jsonrpc":"2.0","method":"session.event","params":params}))
                    }
                }
                stopped=async {
                    let Some(rx)=&mut self.mobile_stops else{return std::future::pending().await};
                    rx.recv().await
                }=>return Ok(json!({"jsonrpc":"2.0","method":"session.mobileStopped","params":{"threadID":stopped?}})),
                list=async {
                    let Some(rx)=&mut self.list else{return std::future::pending().await};
                    rx.changed().await.ok()?;
                    let value=json!(*rx.borrow_and_update());Some(value)
                }=>return Ok(json!({"jsonrpc":"2.0","method":"sessions.updated","params":list.context("Manager closed")?}))
            }
        }
    }
}
pub(super) struct Call {
    pub method: String,
    pub value: Value,
    pub lease: Option<Weak<Lease>>,
    pub reply: oneshot::Sender<Result<Value>>,
}
pub struct Manager {
    sessions: Mutex<HashMap<SwiftUuid, mpsc::Sender<Call>>>,
    pub(super) summaries: watch::Sender<Vec<AgentRuntimeSessionSummary>>,
    pub(super) store: Store,
    pub(super) idle: Duration,
    pub(super) socket: PathBuf,
    mobile_stops: broadcast::Sender<SwiftUuid>,
    draining: AtomicBool,
}
impl Manager {
    pub fn new(store: Store, socket: PathBuf, idle: u64) -> Arc<Self> {
        Arc::new(Self {
            store,
            socket,
            idle: Duration::from_secs(idle),
            sessions: Default::default(),
            summaries: watch::channel(vec![]).0,
            mobile_stops: broadcast::channel(256).0,
            draining: AtomicBool::new(false),
        })
    }
    pub fn info(&self, mut info: AgentDaemonInfo) -> AgentDaemonInfo {
        let list = self.summaries.borrow();
        info.activeSessionCount = list.len() as i64;
        info.runningTurnCount = list.iter().filter(|s| s.isBusy).count() as i64;
        info.isDraining = self.draining.load(Ordering::Acquire);
        info
    }
    pub fn drained(&self) -> bool {
        self.draining.load(Ordering::Acquire)
            && self.summaries.borrow().iter().all(|v| {
                !v.isBusy
                    && v.subscriberCount == 0
                    && !matches!(v.connectionState, AgentConnectionState::Connecting {})
            })
    }
    pub fn drain(&self) -> bool {
        self.draining.store(true, Ordering::Release);
        self.drained()
    }
    pub async fn shutdown(&self) {
        let actors = std::mem::take(&mut *self.sessions.lock().await);
        let _ = timeout(
            Duration::from_secs(5),
            futures_util::future::join_all(actors.into_values().map(|tx| async move {
                let (reply, rx) = oneshot::channel();
                let _ = tx
                    .send(Call {
                        method: "session.stop".into(),
                        value: Value::Null,
                        lease: None,
                        reply,
                    })
                    .await;
                let _ = rx.await;
            })),
        )
        .await;
    }
    pub(super) async fn retired(&self, id: SwiftUuid) {
        let mut sessions = self.sessions.lock().await;
        if sessions.get(&id).is_some_and(|t| t.is_closed()) {
            sessions.remove(&id);
            self.summaries
                .send_modify(|list| list.retain(|s| s.threadID != id))
        }
    }
    pub async fn dispatch(
        self: &Arc<Self>,
        peer: &mut Peer,
        method: &str,
        value: Value,
        local: bool,
    ) -> Result<Value> {
        match method {
            "session.list" => return Ok(json!(*self.summaries.borrow())),
            "sessions.subscribe" => {
                peer.mobile_stops = local.then(|| self.mobile_stops.subscribe());
                peer.list = Some(self.summaries.subscribe());
                return Ok(json!(*self.summaries.borrow()));
            }
            "sessions.unsubscribe" => {
                peer.mobile_stops = None;
                peer.list = None;
                return Ok(json!({"ok":true}));
            }
            _ => {}
        }
        let id: SwiftUuid = parse(value["threadID"].clone())?;
        if method == "session.unsubscribe" {
            peer.leases.remove(&id);
            return Ok(json!({"ok":true}));
        }
        if self.draining.load(Ordering::Acquire)
            && matches!(
                method,
                "turn.send" | "session.ensure" | "session.switchProvider"
            )
        {
            bail!("Daemon draining")
        }
        let mut value = value;
        // A paired client selects a host provider. Never accept a client-supplied
        // executable, command arguments or environment over the mobile transports.
        if !local && matches!(method, "session.ensure" | "session.switchProvider") {
            let providers: Vec<AgentProviderAvailability> = parse(
                self.store
                    .lock()
                    .await
                    .dispatch("providers.list", Value::Null)?,
            )?;
            let spec = &mut value["launchSpec"];
            let p = providers
                .into_iter()
                .find(|p| p.installed && p.providerID == spec["providerID"])
                .context("Provider unavailable")?;
            *spec = json!(AgentProviderLaunchSpec {
                providerID: p.providerID,
                displayName: p.displayName,
                protocolKind: p.protocolKind,
                executableName: p.executableName,
                defaultArguments: p.defaultArguments,
                executableOverridePath: None,
                extraArguments: vec![],
                extraEnvironment: Default::default()
            });
        }
        let mut map = self.sessions.lock().await;
        if method == "session.ensure" && !map.get(&id).is_some_and(|s| !s.is_closed()) {
            let mut req: AgentSessionEnsureRequest = parse(value.clone())?;
            if local {
                req.mobilePaneTarget = None;
            }
            let (tx, rx) = mpsc::channel(64);
            let actor = session::Session::new(self.clone(), req).await?;
            map.insert(id, tx);
            tokio::spawn(actor.run(rx));
        }
        let Some(tx) = map.get(&id).cloned() else {
            if matches!(method, "session.stop" | "session.refreshSubscriptionUsage") {
                return Ok(json!({"ok":true}));
            }
            bail!(InactiveSession(id))
        };
        drop(map);
        let lease = (method == "session.subscribe").then(|| {
            Arc::new(Lease {
                key: SwiftUuid::random(),
                tx: peer.tx.clone(),
                overflow: peer.alarm.clone(),
            })
        });
        let (reply, rx) = oneshot::channel();
        tx.send(Call {
            method: method.into(),
            value,
            lease: lease.as_ref().map(Arc::downgrade),
            reply,
        })
        .await
        .map_err(|_| InactiveSession(id))?;
        // After enqueue, a missing reply cannot prove that the turn was never delivered.
        let result = rx.await.context("Session closed")??;
        if let Some(lease) = lease {
            peer.leases.insert(id, lease);
        }
        if method == "session.stop" {
            peer.leases.remove(&id);
            if !local {
                let _ = self.mobile_stops.send(id);
            }
        }
        Ok(result)
    }
}
