mod change_request;
mod runner;
mod text_gen;
pub mod turn_tracker;
mod vcs_engine;
mod workflow;

use super::*;
use AgentTurnFileChangeKind as Kind;
use GitActionPhase as Phase;
use GitChangeRequestHostKind as Host;
use GitStepStatus as Step;
use runner::Run;
use santtyd::adapters::platform;
use serde_json::from_value as parse;
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};
use tokio::sync::{Mutex, mpsc, watch};
use workflow::Progress;

type Store = Arc<Mutex<storage::Store>>;
type Cancel = watch::Sender<bool>;
#[derive(Default)]
pub struct Workflow {
    actions: Mutex<HashMap<String, Cancel>>,
    repos: Mutex<HashSet<PathBuf>>,
    slots: Mutex<(usize, bool)>,
}
pub struct Peer {
    tx: mpsc::Sender<Value>,
    rx: mpsc::Receiver<Value>,
}
impl Default for Peer {
    fn default() -> Self {
        let (tx, rx) = mpsc::channel(128);
        Self { tx, rx }
    }
}
impl Peer {
    pub async fn next(&mut self) -> Option<Value> {
        self.rx.recv().await
    }
}
enum Job {
    Status(DaemonGitStatusParams),
    Generate(GitGenerateCommitRequest),
    Action(GitRunStackedActionRequest),
}
impl Workflow {
    pub async fn drain(&self) -> bool {
        let mut slots = self.slots.lock().await;
        slots.1 = true;
        slots.0 == 0
    }
    pub async fn idle(&self) -> bool {
        self.slots.lock().await.0 == 0
    }
    pub async fn cancel(&self, params: Value) -> Result<Value> {
        let p: DaemonGitCancelParams = parse(params)?;
        if let Some(token) = self.actions.lock().await.get(&p.actionID) {
            token.send_replace(true);
        }
        Ok(json!({"ok":true}))
    }
    // Register before returning to the read loop so even a pipelined cancel
    // sees the action. The same FIFO carries progress and the final reply.
    pub async fn start(
        self: &Arc<Self>,
        peer: &Peer,
        store: Store,
        req: SanttyDaemonRPCRequest,
        local: bool,
    ) -> Result<()> {
        let mut params = req.params.unwrap_or_default();
        if !local && let Some(settings) = params.get_mut("settings").and_then(Value::as_object_mut)
        {
            settings.remove("executableOverridePath");
        }
        let job = match req.method.as_str() {
            "git.status" => Job::Status(parse(params)?),
            "git.generateCommitMessage" => Job::Generate(parse(params)?),
            "git.runStackedAction" => Job::Action(parse(params)?),
            _ => bail!("Method not found"),
        };
        let mut count = self.slots.lock().await;
        ensure!(!count.1, "Daemon draining");
        ensure!(count.0 < 32, "Too many concurrent Git operations");
        let cancel = watch::channel(false).0;
        let key = if let Job::Action(p) = &job {
            let mut actions = self.actions.lock().await;
            ensure!(
                !p.actionID.is_empty() && !actions.contains_key(&p.actionID),
                "Invalid or duplicate action ID"
            );
            actions.insert(p.actionID.clone(), cancel.clone());
            Some(p.actionID.clone())
        } else {
            None
        };
        count.0 += 1;
        let this = self.clone();
        let tx = peer.tx.clone();
        tokio::spawn(async move {
            let work = this.execute(job, cancel.clone(), tx.clone(), store);
            tokio::pin!(work);
            let result = tokio::select! {
                result=&mut work=>result,
                _=tx.closed()=>{cancel.send_replace(true);work.await}
            };
            if let Some(k) = key {
                this.actions.lock().await.remove(&k);
            }
            let reply = match result {
                Ok(v) => json!({"jsonrpc":"2.0","id":req.id,"result":v}),
                Err(e) => {
                    json!({"jsonrpc":"2.0","id":req.id,"error":{"code":-32000,"message":e.to_string()}})
                }
            };
            let _ = timeout(Duration::from_secs(10), tx.send(reply)).await;
            this.slots.lock().await.0 -= 1;
        });
        Ok(())
    }
    async fn execute(
        &self,
        job: Job,
        token: Cancel,
        tx: mpsc::Sender<Value>,
        store: Store,
    ) -> Result<Value> {
        let cwd = match &job {
            Job::Status(p) => &p.workingDirectory,
            Job::Generate(p) => &p.workingDirectory,
            Job::Action(p) => &p.workingDirectory,
        };
        let Some(run) = Run::repo(cwd, token).await? else {
            ensure!(
                matches!(job, Job::Status(_)),
                "Directory is not a Git repository."
            );
            return Ok(json!(vcs_engine::empty()));
        };
        match job {
            Job::Status(p) => Ok(json!(run.status(p.includeRemotePRLookup).await?)),
            Job::Generate(p) => {
                Ok(json!(run.generate(&p).await?.context(
                    "No changes available to generate a commit message."
                )?))
            }
            Job::Action(p) => {
                ensure!(
                    self.repos.lock().await.insert(run.cwd.clone()),
                    "Another operation is running in this repository"
                );
                let result = run.action(p, tx, store).await;
                self.repos.lock().await.remove(&run.cwd);
                Ok(json!(result?))
            }
        }
    }
}
