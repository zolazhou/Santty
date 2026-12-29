//! Short-lived, host-resolved model discovery. No command or environment
//! from the RPC caller is executed during a probe.
use super::*;
use NativeAgentProtocolKind as Kind;
use std::collections::HashMap;
use tokio::process::{Child, Command};
use tokio::sync::OnceCell;

type Probe = Arc<OnceCell<std::result::Result<Value, String>>>;
#[derive(Default)]
pub(super) struct Probes(Mutex<HashMap<String, Probe>>);
impl Probes {
    pub(super) async fn get(&self, server: &Server, v: Value) -> Result<Value> {
        let p: DaemonProbeProviderModelsParams = serde_json::from_value(v)?;
        let provider = p.providerID;
        let cell = self
            .0
            .lock()
            .await
            .entry(provider.clone())
            .or_default()
            .clone();
        let value = cell
            .get_or_init(|| async {
                // Hermes may need to bring up its local gateway before session/new.
                let seconds = if provider == "hermes" { 40 } else { 15 };
                match timeout(Duration::from_secs(seconds), discover(server, &provider)).await {
                    Ok(v) => v.map_err(|e| e.to_string()),
                    Err(_) => Err("Model probe timed out".into()),
                }
            })
            .await
            .clone();
        let mut map = self.0.lock().await;
        if map.get(&provider).is_some_and(|p| Arc::ptr_eq(p, &cell)) {
            map.remove(&provider);
        }
        value.map_err(anyhow::Error::msg)
    }
}
async fn discover(server: &Server, id: &str) -> Result<Value> {
    let list: Vec<AgentProviderAvailability> = serde_json::from_value(
        server
            .store
            .lock()
            .await
            .dispatch("providers.list", Value::Null)?,
    )?;
    let spec = list
        .into_iter()
        .find(|p| p.providerID == id && p.installed)
        .context("Provider not installed")?;
    let cwd = env::var("HOME")?;
    let mut cmd = Command::new(
        spec.resolvedExecutablePath
            .context("No provider executable")?,
    );
    cmd.env("PATH", santtyd::adapters::platform::search_path())
        .current_dir(&cwd)
        .args(spec.defaultArguments)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let mut child = cmd.spawn()?;
    let models = probe(&mut child, &spec.protocolKind, id, &cwd).await;
    let _ = child.kill().await;
    let params = DaemonUpdateModelCatalogParams {
        providerID: id.into(),
        models: models?,
    };
    server
        .store
        .lock()
        .await
        .dispatch("models.updateCache", json!(params))
}
async fn probe(
    child: &mut Child,
    kind: &Kind,
    provider: &str,
    cwd: &str,
) -> Result<Vec<NativeAgentModelInfo>> {
    let mut adapter = santtyd::adapters::Adapter::new(child, kind.clone(), provider)?;
    let models = adapter.discover(cwd, VERSION).await;
    adapter.close_session().await;
    models
}
