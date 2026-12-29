mod files;
mod neovim;
mod render;
mod threads;
mod workspace;
use super::*;
use std::{
    fs,
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
};
use threads::Threads;
use tokio::sync::watch;
const NOT_FOUND: &str = "Agent thread not found.";
pub fn read_saved(data: &Path, p: AgentThreadReadRequest) -> Result<Value> {
    let db = rusqlite::Connection::open_with_flags(
        data.join("threads.sqlite"),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )?;
    Threads(db).read(p)
}
pub(crate) fn private_dir(path: &Path) -> Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)?;
    use std::os::unix::fs::MetadataExt;
    let dir = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)?;
    let meta = dir.metadata()?;
    ensure!(
        meta.uid() == unsafe { libc::geteuid() } && meta.mode() & 0o1002 == 0,
        "Invalid storage directory"
    );
    let canonical = path.canonicalize()?;
    ensure!(
        canonical.parent().is_some()
            && env::var_os("HOME")
                .and_then(|v| PathBuf::from(v).canonicalize().ok())
                .as_ref()
                != Some(&canonical),
        "Use a dedicated storage directory"
    );
    dir.set_permissions(fs::Permissions::from_mode(0o700))?;
    Ok(())
}
pub(crate) fn atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut f = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
    f.as_file()
        .set_permissions(fs::Permissions::from_mode(0o600))?;
    f.write_all(bytes)?;
    f.as_file().sync_all()?;
    f.persist(path)?;
    Ok(())
}
#[derive(serde::Serialize, serde::Deserialize, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Catalog {
    version: u64,
    models_by_provider: std::collections::BTreeMap<String, Vec<NativeAgentModelInfo>>,
    favorites: Vec<AgentModelFavorite>,
}

fn favorite_id(models: &[NativeAgentModelInfo], id: &mut String) {
    if let Some(family) = models.iter().find(|m| {
        m.reasoningOptions
            .iter()
            .any(|o| o.variantModelID.as_ref() == Some(id))
    }) {
        id.clone_from(&family.id);
    }
}

fn group_antigravity(catalog: &mut AgentModelCatalogSnapshot) {
    let Some(models) = catalog.modelsByProvider.get_mut("antigravity") else {
        return;
    };
    *models = santtyd::adapters::group_variants(std::mem::take(models));
    let mut seen = std::collections::HashSet::new();
    catalog.favorites.retain_mut(|f| {
        if f.providerID != "antigravity" {
            return true;
        }
        favorite_id(models, &mut f.modelID);
        seen.insert(f.modelID.clone())
    });
}

pub struct Store {
    pub(crate) threads: Threads,
    data: PathBuf,
    pub(crate) home: PathBuf,
    pub workspace: workspace::Reader,
    pub catalog_tx: watch::Sender<AgentModelCatalogSnapshot>,
}
impl Store {
    pub fn open(data: &Path, home: &Path) -> Result<Self> {
        private_dir(data)?;
        let catalog: Catalog = match fs::read(data.join("model-catalog.json")) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Catalog {
                version: 1,
                ..Default::default()
            },
            Err(e) => return Err(e.into()),
        };
        ensure!(catalog.version == 1, "Unsupported catalog");
        let mut snapshot = AgentModelCatalogSnapshot {
            revision: 1,
            modelsByProvider: catalog.models_by_provider,
            favorites: catalog.favorites,
        };
        group_antigravity(&mut snapshot);
        let (catalog_tx, _) = watch::channel(snapshot);
        Ok(Self {
            workspace: workspace::Reader::new(home),
            threads: Threads::open(data)?,
            data: data.into(),
            home: home.into(),
            catalog_tx,
        })
    }
    fn save_catalog(&self, mut next: AgentModelCatalogSnapshot) -> Result<Value> {
        next.revision += 1;
        let doc = Catalog {
            version: 1,
            models_by_provider: next.modelsByProvider.clone(),
            favorites: next.favorites.clone(),
        };
        atomic(
            &self.data.join("model-catalog.json"),
            &serde_json::to_vec(&doc)?,
        )?;
        self.catalog_tx.send_replace(next.clone());
        Ok(json!(next))
    }
    pub fn dispatch(&mut self, method: &str, v: Value) -> Result<Value> {
        use serde_json::from_value as parse;
        let id = || parse::<DaemonThreadIDParams>(v.clone()).map(|p| p.threadID);
        match method {
            "thread.list" => Ok(json!(self.threads.list(parse(v)?)?)),
            "thread.get" => Ok(json!(self.threads.load(id()?)?)),
            "thread.read" => self.threads.read(parse(v)?),
            "thread.fork" => Ok(json!(self.threads.fork(parse(v)?)?)),
            "thread.save" => {
                self.threads.save(&parse(v)?)?;
                Ok(json!({"ok":true}))
            }
            "thread.togglePin" => {
                self.threads.0.execute(
                    "UPDATE threads SET is_pinned=NOT is_pinned WHERE id=?",
                    [id()?.to_string()],
                )?;
                Ok(json!({"ok":true}))
            }
            "thread.delete" => {
                self.threads.delete(id()?)?;
                Ok(json!({"ok":true}))
            }
            "attachment.upload" | "attachment.get" | "attachment.archiveImage" => {
                files::attachment(&self.data.join("attachments"), method, v)
            }
            "workspace.snapshot" => {
                self.workspace.refresh();
                Ok(json!(*self.workspace.tx.borrow()))
            }
            "workspace.openInNeovim" => neovim::open(parse(v)?),
            "workspace.readFile" => files::read_file(parse(v)?),
            "workspace.listFiles" => files::list(parse(v)?),
            "providers.list" => files::providers(&self.home),
            "models.catalog" => Ok(json!(*self.catalog_tx.borrow())),
            "models.updateCache" => {
                let p: DaemonUpdateModelCatalogParams = parse(v)?;
                let mut next = self.catalog_tx.borrow().clone();
                if p.providerID.is_empty()
                    || p.models.is_empty()
                    || next
                        .modelsByProvider
                        .get(&p.providerID)
                        .is_some_and(|old| json!(old) == json!(p.models))
                {
                    return Ok(json!(next));
                }
                let antigravity = p.providerID == "antigravity";
                next.modelsByProvider.insert(p.providerID, p.models);
                if antigravity {
                    group_antigravity(&mut next);
                }
                self.save_catalog(next)
            }
            "models.setFavorite" => {
                let p: DaemonSetModelFavoriteParams = parse(v)?;
                let mut p = DaemonSetModelFavoriteParams {
                    modelID: p.modelID.trim().to_string(),
                    ..p
                };
                let mut next = self.catalog_tx.borrow().clone();
                if p.providerID == "antigravity"
                    && let Some(models) = next.modelsByProvider.get(&p.providerID)
                {
                    favorite_id(models, &mut p.modelID);
                }
                if p.providerID.is_empty()
                    || p.modelID.is_empty()
                    || next
                        .favorites
                        .iter()
                        .any(|f| f.modelID == p.modelID && f.providerID == p.providerID)
                        == p.isFavorite
                {
                    return Ok(json!(next));
                }
                next.favorites
                    .retain(|x| x.providerID != p.providerID || x.modelID != p.modelID);
                if p.isFavorite {
                    next.favorites.push(AgentModelFavorite {
                        providerID: p.providerID,
                        modelID: p.modelID,
                    })
                }
                self.save_catalog(next)
            }
            _ => bail!("Method not found"),
        }
    }
}
