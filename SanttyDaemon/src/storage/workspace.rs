//! A projection only. Never open the workspace writer lock or create its parent.
use super::*;
use MobileWorkspaceLayoutNode as Node;
use santty_daemon_proto::UnixMsI64;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Saved {
    version: u32,
    #[serde(rename = "localWorkspaceID")]
    local_id: Option<SwiftUuid>,
    local_workspace_name: Option<String>,
    workspace_kind: Option<String>,
    herdr_remote: Option<Remote>,
    #[serde(rename = "selectedTabID")]
    selected: Option<SwiftUuid>,
    tabs: Vec<Tab>,
    other_local_workspaces: Option<Vec<Other>>,
    sidebar: Option<Sidebar>,
}
#[derive(Deserialize)]
struct Remote {
    id: String,
    name: String,
}
#[derive(Deserialize)]
struct Sidebar {
    tab: Tab,
}
#[derive(Deserialize)]
struct Other {
    id: SwiftUuid,
    name: String,
    kind: Option<String>,
    #[serde(rename = "herdrRemote")]
    remote: Option<Remote>,
    #[serde(rename = "selectedTabID")]
    selected: Option<SwiftUuid>,
    tabs: Vec<Tab>,
}
#[derive(Deserialize)]
struct Tab {
    id: SwiftUuid,
    layout: Option<Node>,
    panes: Vec<Pane>,
    #[serde(rename = "focusedPaneID")]
    focused: Option<SwiftUuid>,
    #[serde(rename = "customTitle")]
    title: Option<String>,
}
#[derive(Deserialize)]
struct Pane {
    id: SwiftUuid,
    kind: String,
    name: Option<String>,
    title: String,
    cwd: Option<String>,
    #[serde(rename = "browserURL")]
    url: Option<String>,
    herdr: Option<Binding>,
    #[serde(rename = "herdrViewer")]
    viewer: Option<bool>,
    #[serde(rename = "agentSession")]
    agent: Option<MobileWorkspaceAgentSession>,
}
#[derive(Deserialize)]
struct Binding {
    #[serde(rename = "coreID")]
    core: String,
    address: String,
    remote: Option<bool>,
}
fn layout(node: Node, panes: &[Pane], order: &mut Vec<SwiftUuid>) -> Option<Node> {
    match node {
        Node::Panel { _0: id } => {
            if !panes.iter().any(|p| p.id == id) {
                return None;
            }
            order.push(id);
            Some(Node::Panel { _0: id })
        }
        Node::Split {
            axis,
            children,
            fractions,
        } => {
            let mut nodes = vec![];
            let mut sizes = vec![];
            for (i, child) in children.into_iter().enumerate() {
                if let Some(n) = layout(child, panes, order) {
                    nodes.push(n);
                    sizes.push(fractions.get(i).copied().filter(|&x| x > 0.).unwrap_or(1.));
                }
            }
            if nodes.len() < 2 {
                return nodes.pop();
            }
            let sum: f64 = sizes.iter().sum();
            Some(Node::Split {
                axis,
                children: nodes,
                fractions: sizes.iter().map(|x| x / sum).collect(),
            })
        }
    }
}
impl Tab {
    fn project(mut self) -> MobileWorkspaceTab {
        let mut order = vec![];
        let layout = self.layout.and_then(|l| layout(l, &self.panes, &mut order));
        self.panes.sort_by_key(|p| {
            order
                .iter()
                .position(|&id| id == p.id)
                .unwrap_or(usize::MAX)
        });
        let panes: Vec<_> = self
            .panes
            .into_iter()
            .map(|p| MobileWorkspacePane {
                id: p.id,
                kind: serde_json::from_value(json!(p.kind))
                    .unwrap_or(MobileWorkspacePaneKind::LocalTerminal),
                name: p.name,
                title: p.title,
                cwd: p.cwd,
                browserURL: p.url,
                agentSession: p.agent,
                herdr: p.herdr.map(|h| MobileWorkspaceHerdrBinding {
                    coreID: h.core,
                    address: h.address,
                    remote: h.remote.unwrap_or(false),
                    viewerOnly: p.viewer.unwrap_or(false),
                }),
            })
            .collect();
        let title = self
            .title
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                panes
                    .iter()
                    .find(|p| Some(p.id) == self.focused)
                    .or(panes.first())
                    .map(|p| {
                        p.name
                            .as_deref()
                            .filter(|s| !s.is_empty())
                            .unwrap_or(&p.title)
                    })
            })
            .unwrap_or("Tab")
            .to_owned();
        MobileWorkspaceTab {
            id: self.id,
            title,
            focusedPaneID: self.focused,
            panes,
            layout,
        }
    }
}
impl Other {
    fn project(self, is_sidebar: bool) -> MobileWorkspaceItem {
        MobileWorkspaceItem {
            id: self.id,
            name: self.name,
            kind: if self.kind.as_deref() == Some("herdr") {
                MobileWorkspaceKind::Herdr
            } else {
                MobileWorkspaceKind::Local
            },
            isSidebar: is_sidebar,
            remoteCoreID: self.remote.as_ref().map(|r| r.id.clone()),
            remoteCoreName: self.remote.map(|r| r.name),
            selectedTabID: self.selected,
            tabs: self.tabs.into_iter().map(Tab::project).collect(),
        }
    }
}
impl Saved {
    fn project(self) -> Vec<MobileWorkspaceItem> {
        let id = self
            .local_id
            .unwrap_or_else(|| "00000000-0000-0000-0000-000000000002".parse().unwrap());
        let name = self
            .local_workspace_name
            .filter(|s| !s.is_empty())
            .or_else(|| self.herdr_remote.as_ref().map(|r| r.name.clone()))
            .unwrap_or_else(|| "Workspace".into());
        let main = Other {
            id,
            name,
            kind: self.workspace_kind,
            remote: self.herdr_remote,
            selected: self.selected,
            tabs: self.tabs,
        };
        let mut items = vec![main.project(false)];
        items.extend(
            self.other_local_workspaces
                .unwrap_or_default()
                .into_iter()
                .map(|w| w.project(false)),
        );
        if let Some(side) = self.sidebar
            && !side.tab.panes.is_empty()
        {
            let sidebar = Other {
                id: "00000000-0000-0000-0000-000000000001".parse().unwrap(),
                name: "Sidebar".into(),
                kind: Some("herdr".into()),
                remote: None,
                selected: Some(side.tab.id),
                tabs: vec![side.tab],
            };
            items.push(sidebar.project(true));
        }
        items
    }
}
pub struct Reader {
    path: PathBuf,
    hash: Option<[u8; 32]>,
    pub tx: watch::Sender<MobileWorkspaceSnapshot>,
}
impl Reader {
    pub fn new(home: &Path) -> Self {
        let (tx, _) = watch::channel(MobileWorkspaceSnapshot {
            available: false,
            revision: 0,
            updatedAtMs: UnixMsI64(0),
            selectedWorkspaceID: None,
            workspaces: vec![],
        });
        Self {
            path: home.join("workspace/workspace.json"),
            hash: None,
            tx,
        }
    }
    pub fn refresh(&mut self) {
        let mut bytes = vec![];
        let file = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&self.path);
        let workspaces = if let Ok(f) = file
            && f.metadata()
                .is_ok_and(|m| m.is_file() && m.len() <= 4194304)
            && f.take(4194305).read_to_end(&mut bytes).is_ok()
            && bytes.len() <= 4194304
        {
            let hash = Sha256::digest(&bytes).into();
            if self.hash == Some(hash) {
                return;
            }
            let Ok(raw) = serde_json::from_slice::<Saved>(&bytes) else {
                return;
            };
            if raw.version != 10 {
                return;
            }
            self.hash = Some(hash);
            raw.project()
        } else {
            if self.hash.take().is_none() {
                return;
            }
            vec![]
        };
        let revision = self.tx.borrow().revision + 1;
        self.tx.send_replace(MobileWorkspaceSnapshot {
            available: self.hash.is_some(),
            revision,
            updatedAtMs: UnixMsI64(
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_millis() as i64,
            ),
            selectedWorkspaceID: workspaces.first().map(|w| w.id),
            workspaces,
        });
    }
}
