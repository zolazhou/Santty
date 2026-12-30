use super::*;
use AgentConnectionState as Connection;
use manager::{Call, Lease};
use tokio::process::{Child, Command};

struct Provider {
    agy_usage: Option<Command>,
    last_usage_attempt: Option<Instant>,
    child: Child,
    adapter: Adapter,
}
pub(super) struct Session {
    manager: Arc<Manager>,
    core: AgentThreadCoreState,
    mobile_target: Option<MobileAgentPaneTarget>,
    spec: AgentProviderLaunchSpec,
    provider: Option<Provider>,
    baseline: Option<git::turn_tracker::Baseline>,
    epoch: u64,
    seq: u64,
    ring: VecDeque<AgentSessionEventEnvelope>,
    leases: Vec<Weak<Lease>>,
    resolved: HashSet<String>,
    last_activity: Instant,
    cancel_deadline: Option<Instant>,
    usage: Option<tokio::task::JoinHandle<Option<Event>>>,
    notable: Option<AgentRuntimeSessionNotableEvent>,
}
impl Session {
    pub async fn new(manager: Arc<Manager>, req: AgentSessionEnsureRequest) -> Result<Self> {
        let (past, epoch) = {
            let db = manager.store.lock().await;
            let last: i64 = db.threads.0.query_row(
                "SELECT COALESCE(MAX(epoch),0) FROM session_events WHERE thread_id=?",
                [req.threadID.to_string()],
                |r| r.get(0),
            )?;
            (db.threads.load(req.threadID)?, last as u64 + 1)
        };
        let mobile_target = req
            .mobilePaneTarget
            .filter(|_| past.is_none() && req.initialThread.is_none());
        let mut core = state::new(&req, past)?;
        let path = &core.workingDirectory;
        if path.is_empty() || path == "~" {
            core.workingDirectory = env::var("HOME")?
        } else if let Some(rel) = path.strip_prefix("~/") {
            core.workingDirectory = PathBuf::from(env::var("HOME")?)
                .join(rel)
                .display()
                .to_string()
        }
        Ok(Self {
            manager,
            core,
            mobile_target,
            spec: req.launchSpec,
            provider: None,
            baseline: None,
            epoch,
            seq: 0,
            ring: VecDeque::new(),
            leases: vec![],
            resolved: HashSet::new(),
            last_activity: Instant::now(),
            cancel_deadline: None,
            usage: None,
            notable: None,
        })
    }
    pub async fn run(mut self, mut rx: mpsc::Receiver<Call>) {
        let mut sweep = tokio::time::interval(Duration::from_millis(250));
        sweep.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let stop = loop {
            tokio::select! {
                cmd=rx.recv()=>{
                    let Some(cmd)=cmd else{break None};
                    if cmd.method=="session.stop"{break Some(cmd.reply)}
                    let result=self.handle(&cmd).await;
                    // Startup and durable writes can take longer than the idle interval.
                    self.last_activity=Instant::now();
                    self.publish();
                    let _=cmd.reply.send(result);
                }
                event=async {
                    match &mut self.provider{
                        Some(p)=>p.adapter.next_event().await,
                        None=>std::future::pending().await,
                    }
                }=>{
                    let result=match event{Ok(Some(e))=>self.provider_event(e).await,Ok(None)=>continue,Err(e)=>Err(e)};
                    if let Err(e)=result{
                        self.close().await;
                        let _=self.record(Event::Disconnected{reason:Some(e.to_string())}).await;
                    }
                }
                update=async{
                    match &mut self.usage{Some(task)=>task.await.ok().flatten(),None=>std::future::pending().await}
                }=>{
                    self.usage=None;
                    if let Some(e)=update{let _=self.record(e).await;}
                }
                _=sweep.tick()=>{
                    let n=self.leases.len();
                    self.leases.retain(|l|l.strong_count()>0);
                    if self.leases.len()!=n{self.publish()}
                    if self.leases.is_empty()&&!state::busy(&self.core)&&!self.model_pending()&&!self.manager.idle.is_zero()&&self.last_activity.elapsed()>=self.manager.idle&&rx.is_empty(){break None}
                    if self.cancel_deadline.is_some_and(|v|v<=Instant::now()){
                        self.close().await;
                        let _=self.record(Event::TurnCompleted{turnID:self.core.turns.last().map(|t|t.id.clone()),stopReason:AgentStopReason::Cancelled,usage:None}).await;
                        let _=self.record(Event::Disconnected{reason:Some("Cancellation timed out".into())}).await;
                    }
                    self.expire().await;
                }
            }
        };
        rx.close();
        self.close().await;
        let result = self.record(Event::Disconnected { reason: None }).await;
        self.manager.retired(self.core.threadID).await;
        if let Some(reply) = stop {
            let _ = reply.send(result.map(|_| json!({"ok":true})));
        }
    }
    fn publish(&self) {
        let c = &self.core;
        let summary = AgentRuntimeSessionSummary {
            threadID: c.threadID,
            mobilePaneTarget: self.mobile_target,
            providerID: c.providerID.clone(),
            providerDisplayName: self.spec.displayName.clone(),
            title: if c.title.is_empty() {
                match Path::new(&c.workingDirectory).file_name() {
                    Some(folder) => {
                        format!("{} · {}", self.spec.displayName, folder.to_string_lossy())
                    }
                    None => self.spec.displayName.clone(),
                }
            } else {
                c.title.clone()
            },
            workingDirectory: c.workingDirectory.clone(),
            connectionState: c.connectionState.clone(),
            isBusy: state::busy(c) || self.model_pending(),
            hasPendingApproval: !c.pendingApprovals.is_empty(),
            hasPendingQuestion: !c.pendingQuestions.is_empty(),
            statusMessage: state::status(c),
            lastAssistantSummary: state::preview(c),
            lastNotableEvent: self.notable.clone(),
            subscriberCount: self.leases.iter().filter(|l| l.strong_count() > 0).count() as i64,
            epoch: self.epoch,
            latestSeq: self.seq,
            updatedAt: c.updatedAt,
        };
        self.manager.summaries.send_modify(|list| {
            list.retain(|s| s.threadID != summary.threadID);
            list.push(summary);
            list.sort_by(|a, b| {
                b.updatedAt
                    .0
                    .total_cmp(&a.updatedAt.0)
                    .then(a.threadID.cmp(&b.threadID))
            })
        })
    }
    async fn refresh_usage(&mut self) -> Result<()> {
        let provider = self.provider.as_mut().context("Disconnected")?;
        let Some(command) = &mut provider.agy_usage else {
            return provider.adapter.refresh_usage().await;
        };
        if self.usage.is_some() {
            return Ok(());
        }
        provider.last_usage_attempt = Some(Instant::now());
        let child = command.spawn()?;
        self.usage = Some(tokio::spawn(async move {
            let result = timeout(Duration::from_secs(15), child.wait_with_output())
                .await
                .ok()?
                .ok()?;
            if !result.status.success() || result.stdout.len() > 262144 {
                return None;
            }
            santtyd::adapters::subscription_monitor::usage(
                &serde_json::from_slice(&result.stdout).ok()?,
            )
        }));
        Ok(())
    }
    async fn provider_event(&mut self, event: Event) -> Result<()> {
        let finished = matches!(
            event,
            Event::TurnCompleted { .. } | Event::Error { .. } | Event::Disconnected { .. }
        );
        let refresh_agy = self.provider.as_ref().is_some_and(|p| {
            p.agy_usage.is_some()
                && match event {
                    Event::TurnCompleted { .. } => p
                        .last_usage_attempt
                        .is_some_and(|t| t.elapsed() >= Duration::from_secs(60)),
                    Event::SubscriptionUsageUpdated { _0: None } => {
                        // An auth change invalidates any pending read for the old account.
                        if let Some(task) = self.usage.take() {
                            task.abort();
                        }
                        true
                    }
                    _ => false,
                }
        });
        self.record(event).await?;
        if refresh_agy {
            let _ = self.refresh_usage().await;
        }
        if finished
            && matches!(self.spec.protocolKind, NativeAgentProtocolKind::PiRPC)
            && let Some(provider) = &mut self.provider
        {
            let _ = provider.adapter.refresh_usage().await;
        }
        if finished
            && let Some(baseline) = self.baseline.take()
            && let Some(turn) = self.core.turns.last()
        {
            let turn_id = turn.id.clone();
            if let Ok(Ok(Some(summary))) = timeout(Duration::from_secs(12), baseline.finish()).await
            {
                self.record(Event::TurnChangesSummaryUpdated {
                    turnID: turn_id,
                    summary: Some(summary),
                })
                .await?;
            }
        }
        Ok(())
    }
    async fn record(&mut self, mut event: Event) -> Result<()> {
        use AgentRuntimeNotableKind as Notable;
        if self.cancel_deadline.is_some()
            && let Event::TurnCompleted { stopReason, .. } = &mut event
        {
            *stopReason = AgentStopReason::Cancelled;
        }
        if !matches!(event, Event::SubscriptionUsageUpdated { .. }) {
            self.last_activity = Instant::now()
        }
        if matches!(
            event,
            Event::TurnCompleted { .. } | Event::Error { .. } | Event::Disconnected { .. }
        ) {
            self.cancel_deadline = None
        }
        if let Event::ApprovalResolved { requestID, .. }
        | Event::QuestionResolved { requestID, .. } = &event
        {
            self.resolved.insert(requestID.clone());
        }
        state::apply(&mut self.core, &event);
        self.seq += 1;
        let c = &self.core;
        let marked = match &event {
            Event::ApprovalRequested { _0: r } => Some((
                format!("approval:{}", r.id),
                Notable::WaitingApproval,
                "needs attention",
                state::status(c),
            )),
            Event::QuestionRequested { _0: r } => Some((
                format!("question:{}", r.id),
                Notable::WaitingQuestion,
                "asked a question",
                state::status(c),
            )),
            Event::TurnCompleted {
                turnID: Some(id),
                stopReason,
                ..
            } if !matches!(stopReason, AgentStopReason::Cancelled) => Some((
                format!("completed:{id}"),
                Notable::TurnCompleted,
                "finished",
                state::preview(c).or_else(|| Some("Response ready".into())),
            )),
            Event::Error { message, .. } => Some((
                format!(
                    "failed:{}:{message}",
                    c.turns.last().map_or("connection", |t| t.id.as_str())
                ),
                Notable::TurnFailed,
                "reported an error",
                Some(message.clone()),
            )),
            _ => None,
        };
        if let Some((key, kind, verb, body)) = marked {
            self.notable = Some(AgentRuntimeSessionNotableEvent {
                deduplicationKey: key,
                kind,
                verb: verb.into(),
                body,
            })
        }
        let save = !c.turns.is_empty()
            && matches!(
                event,
                Event::TurnCompleted { .. }
                    | Event::Error { .. }
                    | Event::Disconnected { .. }
                    | Event::ModelChanged { .. }
                    | Event::ProviderSwitched { .. }
                    | Event::UserTurnSubmitted { .. }
                    | Event::TurnChangesSummaryUpdated { .. }
                    | Event::SessionReady { .. }
            );
        let envelope = AgentSessionEventEnvelope {
            threadID: c.threadID,
            epoch: self.epoch,
            seq: self.seq,
            event,
        };
        let store = self.manager.store.clone();
        let history = save.then(|| state::history(c)).transpose()?;
        let provider = c.providerID.clone();
        let envelope = tokio::task::spawn_blocking(move || -> Result<_> {
            let mut db = store.blocking_lock();
            db.threads.append_event(&envelope)?;
            if let Some(mut saved) = history {
                if let Some(pinned) = db.threads.pin(saved.summary.id)? {
                    saved.summary.isPinned = pinned;
                }
                db.threads.save(&saved)?
            }
            if let Event::SessionReady { models, .. } = &envelope.event
                && !models.is_empty()
            {
                db.dispatch(
                    "models.updateCache",
                    json!({"providerID":provider,"models":models}),
                )?;
            }
            if envelope.seq.is_multiple_of(512)
                || matches!(envelope.event, Event::TurnCompleted { .. })
            {
                db.threads.prune(envelope.threadID, envelope.epoch, 2048)?
            }
            Ok(envelope)
        })
        .await??;
        self.leases.retain(|weak| {
            let Some(l) = weak.upgrade() else {
                return false;
            };
            if l.tx.try_send((l.key, json!(envelope))).is_err() {
                l.overflow.send_replace(true);
                return false;
            }
            true
        });
        self.ring.push_back(envelope);
        if self.ring.len() > 4096 {
            self.ring.pop_front();
        }
        self.publish();
        Ok(())
    }
    async fn subscribe(
        &mut self,
        p: DaemonSubscribeSessionParams,
        lease: Weak<Lease>,
    ) -> Result<Value> {
        let mut snapshot = true;
        let mut replayed = vec![];
        if let (Some(epoch), Some(after)) = (p.epoch, p.afterSeq)
            && epoch == self.epoch
            && after <= self.seq
            && self.seq - after <= 4096
        {
            replayed = self
                .ring
                .iter()
                .filter(|e| e.seq > after)
                .cloned()
                .collect();
            if replayed.len() as u64 != self.seq - after {
                replayed = self
                    .manager
                    .store
                    .lock()
                    .await
                    .threads
                    .replay(p.threadID, epoch, after, 4096)?;
            }
            snapshot = replayed.len() as u64 != self.seq - after
                || replayed
                    .iter()
                    .enumerate()
                    .any(|(i, e)| e.seq != after + i as u64 + 1);
            if snapshot {
                replayed.clear()
            }
        }
        if let Some(current) = lease.upgrade() {
            self.leases.retain(|l| {
                l.upgrade()
                    .is_some_and(|old| !old.tx.same_channel(&current.tx))
            });
            self.leases.push(lease);
        }
        Ok(json!(AgentSessionSubscribePayload {
            threadID: p.threadID,
            epoch: self.epoch,
            latestSeq: self.seq,
            snapshot: snapshot.then(|| self.core.clone()),
            replayedEvents: replayed
        }))
    }
    fn model_pending(&self) -> bool {
        self.provider
            .as_ref()
            .is_some_and(|p| p.adapter.model_pending())
    }

    async fn handle(&mut self, cmd: &Call) -> Result<Value> {
        if matches!(
            cmd.method.as_str(),
            "turn.send" | "turn.cancel" | "session.setModel" | "session.setPermissionMode"
        ) {
            ensure!(!self.model_pending(), "Hermes model change pending");
        }
        let v = cmd.value.clone();
        match cmd.method.as_str() {
            "session.ensure" => {
                let r: AgentSessionEnsureRequest = parse(v)?;
                if self.provider.is_none() || r.launchSpec.providerID != self.core.providerID {
                    self.connect(
                        r.launchSpec,
                        r.resumeSessionID,
                        r.modelID,
                        r.reasoningEffort,
                        r.permissionMode,
                    )
                    .await?;
                }
                return Ok(self.snapshot());
            }
            "session.switchProvider" => {
                let r: AgentSessionSwitchProviderRequest = parse(v)?;
                self.connect(
                    r.launchSpec,
                    None,
                    r.modelID,
                    r.reasoningEffort,
                    r.permissionMode
                        .unwrap_or_else(|| self.core.permissionMode.clone()),
                )
                .await?;
                return Ok(self.snapshot());
            }
            "session.subscribe" => {
                return self
                    .subscribe(parse(v)?, cmd.lease.clone().context("Missing lease")?)
                    .await;
            }
            "turn.send" => self.submit(parse(v)?).await?,
            "turn.cancel" => {
                if state::busy(&self.core) {
                    self.cancel_deadline = Some(Instant::now() + Duration::from_secs(2));
                    self.adapter()?.cancel().await?;
                }
            }
            "session.refreshSubscriptionUsage" => self.refresh_usage().await?,
            "session.setModel" => {
                let p: DaemonSetModelParams = parse(v)?;
                let changed = timeout(
                    Duration::from_secs(10),
                    self.adapter()?.set_model(&p.modelID, p.reasoningEffort),
                )
                .await??;
                if let Some(changed) = changed {
                    self.record(changed).await?;
                }
            }
            "session.setPermissionMode" => {
                let p: DaemonSetPermissionModeParams = parse(v)?;
                timeout(
                    Duration::from_secs(10),
                    self.adapter()?.set_mode(p.mode.clone()),
                )
                .await??;
                self.record(Event::PermissionModeChanged { _0: p.mode })
                    .await?;
                for request in self.core.pendingApprovals.clone() {
                    if let Some(choice) = self.adapter()?.automatic_decision(&request) {
                        self.answer(request.id, Some(choice), None, false).await?;
                    }
                }
            }
            "approval.respond" => {
                let p: DaemonApprovalRespondParams = parse(v)?;
                return self
                    .answer(p.requestID, Some(p.decision), None, false)
                    .await;
            }
            "question.respond" => {
                let p: DaemonQuestionRespondParams = parse(v)?;
                return self
                    .answer(p.requestID, None, Some(p.resolution), false)
                    .await;
            }
            _ => bail!("Method not found"),
        }
        Ok(json!(DaemonEmptyResult { ok: true }))
    }
    fn snapshot(&self) -> Value {
        json!(AgentSessionEnsureResponse {
            threadID: self.core.threadID,
            epoch: self.epoch,
            latestSeq: self.seq,
            snapshot: self.core.clone()
        })
    }
    fn adapter(&mut self) -> Result<&mut Adapter> {
        Ok(&mut self
            .provider
            .as_mut()
            .context("Agent is not connected")?
            .adapter)
    }
    async fn answer(
        &mut self,
        id: String,
        decision: Option<AgentApprovalDecision>,
        resolution: Option<AgentQuestionResolution>,
        expired: bool,
    ) -> Result<Value> {
        use AgentInteractionRespondStatus::*;
        let response = |status| json!(DaemonInteractionRespondResult { status });
        if self.resolved.contains(&id) {
            return Ok(response(AlreadyResolved));
        }
        let event = if let Some(choice) = decision {
            let Some(r) = self.core.pendingApprovals.iter().find(|r| r.id == id) else {
                return Ok(response(NotFound));
            };
            if !expired && r.expiresAt.is_some_and(|d| d.0 <= now().0) {
                return Ok(response(AlreadyResolved));
            }
            if let AgentApprovalDecision::Selected { optionID } = &choice {
                ensure!(
                    r.options.iter().any(|o| &o.id == optionID),
                    "Invalid approval option"
                )
            }
            self.adapter()?.approve(&id, &choice).await?;
            Event::ApprovalResolved {
                requestID: id,
                decision: choice,
                timedOut: expired.then_some(true),
            }
        } else {
            let Some(r) = self.core.pendingQuestions.iter().find(|r| r.id == id) else {
                return Ok(response(NotFound));
            };
            if !expired && r.expiresAt.is_some_and(|d| d.0 <= now().0) {
                return Ok(response(AlreadyResolved));
            }
            let choice = resolution.context("Invalid answer")?;
            self.adapter()?.resolve(&id, &choice).await?;
            Event::QuestionResolved {
                requestID: id,
                resolution: choice,
                timedOut: expired.then_some(true),
            }
        };
        self.record(event).await?;
        Ok(response(Applied))
    }
    async fn expire(&mut self) {
        let time = now().0;
        let expired = |d: Option<SwiftRefDate>| d.is_some_and(|v| v.0 <= time);
        if let Some(r) = self
            .core
            .pendingApprovals
            .iter()
            .find(|r| expired(r.expiresAt))
        {
            let _ = self
                .answer(
                    r.id.clone(),
                    Some(AgentApprovalDecision::Cancelled {}),
                    None,
                    true,
                )
                .await;
        }
        if let Some(r) = self
            .core
            .pendingQuestions
            .iter()
            .find(|r| expired(r.expiresAt))
        {
            let _ = self
                .answer(
                    r.id.clone(),
                    None,
                    Some(AgentQuestionResolution::Cancelled {}),
                    true,
                )
                .await;
        }
        if let Some(v) = &mut self.core.subscriptionUsage {
            let count = v.windows.len();
            v.windows.retain(|w| !expired(w.resetsAt));
            if count != v.windows.len() {
                let value = (!v.windows.is_empty()).then(|| v.clone());
                let _ = self
                    .record(Event::SubscriptionUsageUpdated { _0: value })
                    .await;
                if self.spec.providerID == "antigravity" {
                    let _ = self.refresh_usage().await;
                }
            }
        }
    }
    async fn close(&mut self) {
        if let Some(task) = self.usage.take() {
            task.abort()
        }
        if let Some(mut p) = self.provider.take() {
            p.adapter.close_session().await;
            if let Some(pid) = p.child.id() {
                // The child owns its process group. Stop descendants retaining
                // stdio too, without ever signalling the daemon's group.
                unsafe {
                    libc::kill(-(pid as i32), libc::SIGKILL);
                }
            }
            let _ = p.child.kill().await;
        }
    }
    async fn connect(
        &mut self,
        spec: AgentProviderLaunchSpec,
        resume: Option<String>,
        model: Option<String>,
        effort: Option<String>,
        mode: NativeAgentPermissionMode,
    ) -> Result<()> {
        ensure!(
            !state::busy(&self.core) && !self.model_pending(),
            "Cannot switch provider while a turn is active"
        );
        self.close().await;
        if self.core.providerID != spec.providerID {
            let from = self.core.providerID.clone();
            let pending = self
                .core
                .providerBindings
                .get(&spec.providerID)
                .and_then(|b| b.lastSyncedTurnID.clone());
            let handoff = if self.core.turns.is_empty() {
                None
            } else if let Some(id) = pending {
                (self.core.turns.last().is_some_and(|t| t.id != id)).then(|| {
                    AgentPendingHandoff::Delta {
                        fromProvider: from.clone(),
                        sinceTurnID: id,
                    }
                })
            } else {
                Some(AgentPendingHandoff::Full {
                    fromProvider: Some(from.clone()),
                })
            };
            self.record(Event::ProviderSwitched {
                fromProvider: from,
                toProvider: spec.providerID.clone(),
                pendingHandoff: handoff,
            })
            .await?
        }
        if self.seq > 0 {
            self.epoch += 1;
            self.seq = 0;
            self.ring.clear()
        }
        self.core.connectionState = Connection::Connecting {};
        self.core.permissionMode = mode;
        self.spec = spec;
        self.publish();
        let resume = self
            .core
            .providerBindings
            .get(&self.spec.providerID)
            .map(|b| b.nativeSessionID.clone())
            .or(resume);
        let startup = if self.spec.providerID == "hermes" {
            40
        } else {
            30
        };
        let result = timeout(
            Duration::from_secs(startup),
            self.launch(resume, model, effort),
        )
        .await
        .context("Provider startup timeout")
        .and_then(|r| r);
        match result {
            Ok((provider, ready)) => {
                if !self.core.turns.is_empty() && !provider.adapter.resumed {
                    self.core.pendingHandoff = Some(AgentPendingHandoff::Full {
                        fromProvider: self.core.turns.last().and_then(|t| t.providerID.clone()),
                    });
                }
                self.provider = Some(provider);
                self.record(ready).await?;
                if self.spec.providerID == "antigravity" {
                    let _ = self.refresh_usage().await;
                }
                Ok(())
            }
            Err(e) => {
                self.record(Event::Error {
                    message: e.to_string(),
                    recoverable: false,
                })
                .await?;
                Err(e)
            }
        }
    }
    async fn launch(
        &mut self,
        resume: Option<String>,
        model: Option<String>,
        effort: Option<String>,
    ) -> Result<(Provider, Event)> {
        let mut s = self.spec.clone();
        ensure!(
            !s.providerID.contains('/') && !matches!(s.providerID.as_str(), "." | ".." | ""),
            "Invalid provider"
        );
        let home = self.manager.store.lock().await.home.clone();
        if s.executableOverridePath.is_none()
            && matches!(s.protocolKind, NativeAgentProtocolKind::Acp)
            && let Ok(raw) = tokio::fs::read(
                home.join("adapters")
                    .join(&s.providerID)
                    .join("manifest.json"),
            )
            .await
            && let Ok(m) = serde_json::from_slice::<Value>(&raw)
            && let Some(path) = m["executablePath"]
                .as_str()
                .filter(|v| Path::new(v).is_absolute() && Path::new(v).is_file())
        {
            s.executableOverridePath = Some(path.into());
            if let Ok(args) = parse(m["arguments"].clone()) {
                s.defaultArguments = args
            }
            if let Some(vars) = m["environment"].as_object() {
                for (key, v) in vars {
                    if let Some(v) = v.as_str() {
                        s.extraEnvironment.insert(key.clone(), v.into());
                    }
                }
            }
        }
        let name = s
            .executableOverridePath
            .as_deref()
            .unwrap_or(&s.executableName);
        ensure!(
            !name.contains('/') || Path::new(name).is_absolute(),
            "Invalid executable"
        );
        let exe = platform::executable(name).context("Provider not installed")?;
        let cwd = PathBuf::from(&self.core.workingDirectory);
        ensure!(
            cwd.is_absolute() && cwd.is_dir(),
            "Invalid working directory"
        );
        let skills = tokio::task::spawn_blocking(move || platform::skills(&cwd)).await?;
        let command = || {
            let mut cmd = Command::new(&exe);
            cmd.current_dir(&self.core.workingDirectory)
                .env("PATH", platform::search_path())
                .env_remove("SANTTY_TARGET")
                .envs(&s.extraEnvironment)
                .env_remove("SANTTY_CONTROL_SOCKET")
                .env_remove("SANTTY_PANE_ID")
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .kill_on_drop(true);
            cmd
        };
        let mut child = command()
            .process_group(0)
            .args(&s.defaultArguments)
            .args(&s.extraArguments)
            .env("SANTTY_THREAD_ID", self.core.threadID.to_string())
            .env("SANTTY_DAEMON_SOCKET", &self.manager.socket)
            .stdin(Stdio::piped())
            .spawn()?;
        let mut adapter = Adapter::new(&mut child, s.protocolKind, &s.providerID)?;
        let effort = if model.is_some() {
            effort
        } else {
            effort.or_else(|| self.core.selectedReasoningEffort.clone())
        };
        adapter.configure(
            resume,
            model.or_else(|| self.core.selectedModelID.clone()),
            effort,
            self.core.permissionMode.clone(),
            skills,
        );
        let ready = adapter.start(&self.core.workingDirectory, VERSION).await?;
        let agy_usage = (adapter.supports_agy_usage()
            && s.defaultArguments == ["acp", "--stdio"]
            && s.extraArguments.is_empty())
        .then(|| {
            let mut cmd = command();
            cmd.args(["usage", "--json"]).stdin(Stdio::null());
            cmd
        });
        Ok((
            Provider {
                child,
                adapter,
                agy_usage,
                last_usage_attempt: None,
            },
            ready,
        ))
    }
    async fn submit(&mut self, p: AgentSessionSendTurnRequest) -> Result<()> {
        if self.core.turns.iter().any(|t| t.id == p.turnID) {
            return Ok(());
        }
        let active = state::busy(&self.core);
        ensure!(
            !active || !matches!(p.delivery, AgentPromptDelivery::Standard),
            "A turn is already running"
        );
        ensure!(self.provider.is_some(), "Agent is not connected");
        let mut images = vec![];
        let mut paths = p.imagePaths;
        let mut text = p.wireText;
        for a in p.attachments {
            let url = url::Url::parse(&a.url)?;
            let path = url
                .to_file_path()
                .map_err(|_| anyhow::anyhow!("Invalid attachment"))?;
            if a.isImage {
                paths.push(path.display().to_string())
            } else {
                text.push_str(&format!("\n@{}", path.display()))
            }
        }
        for path in paths {
            let archived = self
                .manager
                .store
                .lock()
                .await
                .dispatch("attachment.archiveImage", json!({"path":path}))?;
            let file = archived["path"]
                .as_str()
                .context("Invalid image")?
                .to_owned();
            if !images.contains(&file) {
                images.push(file)
            }
        }
        if !active {
            if let Some(handoff) = &self.core.pendingHandoff {
                let turns = &self.core.turns;
                let start = match handoff {
                    AgentPendingHandoff::Delta { sinceTurnID, .. } => turns
                        .iter()
                        .position(|t| t.id == *sinceTurnID)
                        .map_or(0, |n| n + 1),
                    _ => 0,
                };
                let mut context = String::new();
                for t in &turns[start..] {
                    context.push_str(&format!("\nUser: {}", t.userText));
                    for item in &t.items {
                        if let AgentTimelineItem::AssistantText { text, .. } = item {
                            context.push_str(&format!("\nAssistant: {text}"))
                        }
                    }
                }
                let offset = context.floor_char_boundary(context.len().saturating_sub(64000));
                text = format!(
                    "Previous conversation:\n{}\n\nCurrent request:\n{text}",
                    &context[offset..]
                );
            }
            self.baseline = timeout(
                Duration::from_secs(12),
                git::turn_tracker::Baseline::capture(&self.core.workingDirectory),
            )
            .await
            .ok()
            .and_then(Result::ok);
            self.record(Event::UserTurnSubmitted {
                turnID: p.turnID.clone(),
                text: p.displayText,
                imagePaths: images.clone(),
                providerID: Some(self.core.providerID.clone()),
                modelID: self.core.selectedModelID.clone(),
            })
            .await?;
        }
        if let Err(e) = self
            .adapter()?
            .begin(&p.turnID, &text, &images, p.delivery)
            .await
        {
            if !active {
                self.record(Event::Error {
                    message: e.to_string(),
                    recoverable: true,
                })
                .await?
            }
            return Err(e);
        }
        if !active {
            self.record(Event::TurnStarted { turnID: p.turnID }).await?
        }
        Ok(())
    }
}
