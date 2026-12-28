use super::*;
use vcs_engine::{Shadow, kind, numstat};

pub struct Baseline {
    shadow: Shadow,
    tree: String,
}
impl Baseline {
    pub async fn capture(cwd: &str) -> Result<Self> {
        let repo = Run::repo(cwd, watch::channel(false).0)
            .await?
            .context("Not a repository")?;
        let shadow = repo.shadow(true).await?;
        shadow.run.stage(&[]).await?;
        let tree = shadow.run.git(&["write-tree"]).await?.trim().into();
        Ok(Self { shadow, tree })
    }
    pub async fn finish(self) -> Result<Option<AgentTurnChangesSummary>> {
        let run = self.shadow.run;
        run.stage(&[]).await?;
        let tree = run.git(&["write-tree"]).await?;
        let tree = tree.trim();
        if tree == self.tree {
            return Ok(None);
        }
        let raw = run
            .git(&["diff", "-M", "--numstat", "-z", &self.tree, tree, "--"])
            .await?;
        let stats = numstat(&raw);
        let raw = run
            .git(&["diff", "-M", "--name-status", "-z", &self.tree, tree, "--"])
            .await?;
        let mut tokens = raw.split_terminator('\0');
        let mut result = AgentTurnChangesSummary {
            files: vec![],
            totalAddedLines: 0,
            totalRemovedLines: 0,
            repoRootPath: Some(run.cwd.display().to_string()),
        };
        while let Some(code) = tokens.next() {
            if result.files.len() >= 200 {
                break;
            }
            let kind = kind(code);
            let old = if matches!(kind, Kind::Renamed) {
                tokens.next()
            } else {
                None
            };
            let name = tokens.next().context("Missing file name")?;
            let (add, remove, binary) = stats.get(name).copied().unwrap_or_default();
            let mut args = vec![
                "diff",
                "--no-ext-diff",
                "--no-textconv",
                "-M",
                &self.tree,
                tree,
                "--",
                name,
            ];
            args.extend(old);
            let patch = if binary {
                None
            } else {
                Some(text_gen::limit(&run.git(&args).await?, 128000))
            };
            result.totalAddedLines += add;
            result.totalRemovedLines += remove;
            result.files.push(AgentTurnFileChange {
                kind,
                path: name.into(),
                previousPath: old.map(String::from),
                addedLines: add,
                removedLines: remove,
                isBinary: binary,
                unifiedPatch: patch,
            });
        }
        Ok(Some(result))
    }
}
