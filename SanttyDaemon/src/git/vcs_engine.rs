use super::*;
use GitInProgressOperation as Operation;

pub fn empty() -> GitWorkingTreeStatus {
    GitWorkingTreeStatus {
        isGitRepository: false,
        repoRoot: None,
        branch: None,
        isDetachedHead: false,
        isUnbornHead: false,
        upstreamRef: None,
        aheadCount: 0,
        behindCount: 0,
        defaultBranch: None,
        inProgressOperation: None,
        hasMergeConflicts: false,
        files: vec![],
        hostKind: None,
        existingPullRequest: None,
    }
}

pub fn kind(xy: &str) -> Kind {
    if xy.contains(['R', 'C']) {
        Kind::Renamed
    } else if xy.contains('D') {
        Kind::Deleted
    } else if xy.contains('A') {
        Kind::Added
    } else {
        Kind::Modified
    }
}
pub fn numstat(raw: &str) -> HashMap<&str, (i64, i64, bool)> {
    let mut fields = raw.split_terminator('\0');
    let mut stats = HashMap::new();
    while let Some(entry) = fields.next() {
        let mut values = entry.splitn(3, '\t');
        if let (Some(a), Some(d), Some(mut name)) = (values.next(), values.next(), values.next()) {
            if name.is_empty() {
                fields.next();
                let Some(path) = fields.next() else { break };
                name = path;
            }
            stats.insert(
                name,
                (
                    a.parse().unwrap_or(0),
                    d.parse().unwrap_or(0),
                    a == "-" || d == "-",
                ),
            );
        }
    }
    stats
}
async fn untracked(path: PathBuf) -> (i64, i64, bool) {
    use tokio::io::AsyncReadExt;
    let mut bytes = vec![];
    if let Ok(meta) = path.symlink_metadata()
        && meta.is_file()
    {
        if meta.len() > 2097152 {
            return (0, 0, true);
        }
        if let Ok(file) = tokio::fs::File::open(path).await {
            let _ = file.take(2097152).read_to_end(&mut bytes).await;
        }
    }
    if bytes.iter().take(8192).any(|&b| b == 0) {
        return (0, 0, true);
    }
    (
        bytes.split_inclusive(|&b| b == b'\n').count() as i64,
        0,
        false,
    )
}
impl Run {
    pub async fn remote(&self) -> Result<Option<String>> {
        let names = self.git(&["remote"]).await?;
        Ok(names
            .lines()
            .find(|&v| v == "origin")
            .or_else(|| names.lines().next())
            .map(String::from))
    }
    pub async fn branch(&self) -> Result<Option<String>> {
        self.query(&["symbolic-ref", "--quiet", "--short", "HEAD"])
            .await
    }
    pub async fn head(&self) -> Result<Option<String>> {
        self.query(&["rev-parse", "--verify", "HEAD"]).await
    }
    async fn default_branch(&self, remote: Option<&str>) -> Result<Option<String>> {
        if let Some(name) = remote
            && let Some(refname) = self
                .query(&[
                    "symbolic-ref",
                    "--quiet",
                    "--short",
                    &format!("refs/remotes/{name}/HEAD"),
                ])
                .await?
        {
            return Ok(Some(refname.trim_start_matches(&format!("{name}/")).into()));
        }
        let refs = self
            .git(&[
                "for-each-ref",
                "--format=%(refname)",
                "refs/heads",
                "refs/remotes",
            ])
            .await?;
        for name in ["main", "master"] {
            let local = format!("refs/heads/{name}");
            let upstream = format!("refs/remotes/{}/{name}", remote.unwrap_or_default());
            if refs.lines().any(|s| s == local || s == upstream) {
                return Ok(Some(name.into()));
            }
        }
        Ok(None)
    }
    pub async fn status(&self, lookup: bool) -> Result<GitWorkingTreeStatus> {
        let mut status = empty();
        status.isGitRepository = true;
        status.repoRoot = Some(self.cwd.display().to_string());
        let raw = self
            .git(&[
                "status",
                "--porcelain=v2",
                "--branch",
                "--untracked-files=all",
                "-z",
            ])
            .await?;
        let mut records = raw.split_terminator('\0');
        while let Some(rec) = records.next() {
            if let Some(v) = rec.strip_prefix("# branch.head ") {
                status.isDetachedHead = v == "(detached)";
                if !status.isDetachedHead {
                    status.branch = Some(v.into())
                }
            } else if let Some(v) = rec.strip_prefix("# branch.oid ") {
                status.isUnbornHead = v == "(initial)"
            } else if let Some(v) = rec.strip_prefix("# branch.upstream ") {
                status.upstreamRef = Some(v.into())
            } else if let Some(v) = rec.strip_prefix("# branch.ab ") {
                if let Some((a, b)) = v.split_once(' ') {
                    status.aheadCount = a.parse()?;
                    status.behindCount = b.trim_start_matches('-').parse()?;
                }
            } else {
                let n = match rec.as_bytes().first() {
                    Some(b'1') => 8,
                    Some(b'2') => 9,
                    Some(b'u') => 10,
                    Some(b'?') => 1,
                    _ => continue,
                };
                let path = rec
                    .splitn(n + 1, ' ')
                    .nth(n)
                    .context("Malformed git status")?;
                let xy = if n == 1 {
                    ".."
                } else {
                    rec.get(2..4).context("Malformed git status")?
                };
                status.hasMergeConflicts |= n == 10;
                status.files.push(GitChangedFile {
                    path: path.into(),
                    previousPath: if n == 9 {
                        records.next().map(String::from)
                    } else {
                        None
                    },
                    kind: match n {
                        1 => Kind::Added,
                        10 => Kind::Modified,
                        _ => kind(xy),
                    },
                    isStaged: n != 10 && !xy.starts_with('.'),
                    isUnstaged: n == 10 || !xy.ends_with('.'),
                    isUntracked: n == 1,
                    isUnmerged: n == 10,
                    addedLines: 0,
                    removedLines: 0,
                    isBinary: false,
                });
            }
        }
        let raw = self
            .git(&[
                "diff",
                "--numstat",
                "--no-ext-diff",
                "-M",
                "-z",
                if status.isUnbornHead {
                    "--cached"
                } else {
                    "HEAD"
                },
                "--",
            ])
            .await?;
        let stats = numstat(&raw);
        for file in &mut status.files {
            (file.addedLines, file.removedLines, file.isBinary) =
                if let Some(stat) = stats.get(file.path.as_str()) {
                    *stat
                } else if file.isUntracked {
                    untracked(self.cwd.join(&file.path)).await
                } else {
                    (0, 0, false)
                };
        }
        let dir = PathBuf::from(
            self.git(&["rev-parse", "--absolute-git-dir"])
                .await?
                .trim_end(),
        );
        status.inProgressOperation = [
            ("MERGE_HEAD", Operation::Merge),
            ("CHERRY_PICK_HEAD", Operation::CherryPick),
            ("REVERT_HEAD", Operation::Revert),
            ("sequencer", Operation::Sequencer),
        ]
        .into_iter()
        .find_map(|(file, op)| dir.join(file).exists().then_some(op));
        let remote = self.remote().await?;
        status.defaultBranch = self.default_branch(remote.as_deref()).await?;
        if let Some(remote) = remote {
            status.hostKind = self.detect_host(&remote).await?;
            if lookup
                && !status.isUnbornHead
                && let (Some(host), Some(branch)) = (&status.hostKind, &status.branch)
            {
                status.existingPullRequest = self.lookup(host, branch, None).await.ok().flatten();
            }
        }
        Ok(status)
    }
    pub async fn validate(&self, paths: Option<&[String]>) -> Result<Vec<String>> {
        let conflicts = self
            .git(&["diff", "--name-only", "--diff-filter=U", "-z"])
            .await?;
        ensure!(
            conflicts.is_empty(),
            "Unresolved merge conflicts: {}",
            conflicts.replace('\0', " ")
        );
        let Some(paths) = paths else {
            return Ok(vec![]);
        };
        ensure!(!paths.is_empty(), "Empty path selection");
        let mut result = vec![];
        for name in paths {
            ensure!(
                !name.is_empty()
                    && Path::new(name)
                        .components()
                        .all(|c| matches!(c, std::path::Component::Normal(_))),
                "Invalid file path: {name}"
            );
            if !result.contains(name) {
                result.push(name.clone());
            }
        }
        Ok(result)
    }
    pub async fn stage(&self, paths: &[String]) -> Result<()> {
        let mut args = vec!["add", "-A", "--"];
        if paths.is_empty() {
            args.push(".")
        } else {
            args.extend(paths.iter().map(String::as_str))
        }
        self.git(&args).await?;
        Ok(())
    }
    // Temporary trees for writers and turn diffs own their objects as well
    // as their index. Only real commits store blobs in the repository.
    pub async fn shadow(&self, private_objects: bool) -> Result<Shadow> {
        let temp = tempfile::tempdir()?;
        let mut run = self.clone();
        run.env.insert("GIT_INDEX_FILE", temp.path().join("index"));
        if private_objects {
            let path = self.git(&["rev-parse", "--git-path", "objects"]).await?;
            let objects = temp.path().join("objects");
            std::fs::create_dir(&objects)?;
            run.env.insert("GIT_OBJECT_DIRECTORY", objects);
            run.env.insert(
                "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                self.cwd.join(path.trim_end_matches('\n')),
            );
        }
        let head = self.head().await?;
        run.git(&["read-tree", head.as_deref().unwrap_or("--empty")])
            .await?;
        Ok(Shadow { run, _temp: temp })
    }
}
pub struct Shadow {
    pub run: Run,
    _temp: tempfile::TempDir,
}

pub fn slug(subject: &str) -> String {
    let raw = subject
        .split_once(':')
        .filter(|(prefix, _)| !prefix.contains(' '))
        .map_or(subject, |(_, s)| s);
    let mut text = String::new();
    for ch in raw.to_lowercase().chars() {
        if ch.is_alphanumeric() || ch == '/' || ch == '_' {
            text.push(ch)
        } else if !text.ends_with('-') {
            text.push('-')
        }
    }
    let slug = text
        .split('/')
        .map(|s| s.trim_matches(['-', '_']))
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("/");
    let short = slug.chars().take(64).collect::<String>();
    let trimmed = short.trim_matches(['-', '/']);
    if trimmed.is_empty() {
        "update-changes".into()
    } else {
        trimmed.into()
    }
}
