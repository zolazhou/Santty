use super::*;
use GitActionProgressKind as Event;
use GitStackedAction as Action;

#[derive(Clone)]
pub struct Progress {
    tx: mpsc::Sender<Value>,
    event: GitActionProgressEvent,
}
impl Progress {
    fn message(event: &GitActionProgressEvent) -> Value {
        json!({"jsonrpc":"2.0","method":"git.progress","params":event})
    }
    async fn emit(&self) -> Result<()> {
        timeout(
            Duration::from_secs(5),
            self.tx.send(Self::message(&self.event)),
        )
        .await??;
        Ok(())
    }
    async fn phase(&mut self, phase: Phase, label: &str) -> Result<()> {
        self.event.kind = Event::PhaseStarted;
        self.event.phase = Some(phase);
        self.event.phases = None;
        self.event.label = Some(label.into());
        self.emit().await
    }
    pub fn line(&self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        let mut line = String::new();
        let mut escape = false;
        for c in String::from_utf8_lossy(bytes).chars() {
            if c == '\x1b' {
                escape = true
            } else if escape {
                if c.is_ascii_alphabetic() {
                    escape = false
                }
            } else if !c.is_control() {
                line.push(c)
            }
        }
        if line.trim().is_empty() {
            return;
        }
        let mut event = self.event.clone();
        event.kind = Event::HookOutput;
        event.outputLine = Some(line);
        event.label = None;
        let _ = self.tx.try_send(Self::message(&event));
    }
}
impl Run {
    pub async fn action(
        &self,
        p: GitRunStackedActionRequest,
        tx: mpsc::Sender<Value>,
        store: Store,
    ) -> Result<GitStackedActionResult> {
        let mut phases = vec![];
        if p.featureBranch {
            phases.push(Phase::Branch)
        }
        phases.push(Phase::Commit);
        if !matches!(p.action, Action::Commit) {
            phases.push(Phase::Push)
        }
        if matches!(p.action, Action::CommitPushPR) {
            phases.push(Phase::Pr)
        }
        let mut progress = Progress {
            tx,
            event: GitActionProgressEvent {
                actionID: p.actionID.clone(),
                workingDirectory: self.cwd.display().to_string(),
                action: p.action.clone(),
                kind: Event::ActionStarted,
                phase: None,
                phases: Some(phases),
                label: None,
                outputLine: None,
                errorMessage: None,
                createdBranch: None,
            },
        };
        progress.emit().await?;
        let result = self.perform(p, &mut progress, store).await;
        let event = &mut progress.event;
        event.phases = None;
        event.label = None;
        match &result {
            Ok(value) => {
                event.kind = Event::ActionFinished;
                event.label = Some(value.summaryTitle.clone());
            }
            Err(e) => {
                event.kind = Event::ActionFailed;
                event.errorMessage = Some(e.to_string())
            }
        }
        progress.emit().await?;
        result
    }
    async fn check_branch(&self, expected: Option<&str>) -> Result<()> {
        ensure!(
            self.branch().await?.as_deref() == expected,
            "Branch mismatch: expected {} is no longer checked out",
            expected.unwrap_or("detached HEAD")
        );
        Ok(())
    }
    async fn create_branch(
        &self,
        preferred: &str,
        expected: Option<&str>,
        head: &Option<String>,
    ) -> Result<String> {
        let slug = vcs_engine::slug(preferred);
        let refs = self
            .git(&["for-each-ref", "--format=%(refname:short)", "refs/heads"])
            .await?;
        let mut name = slug.clone();
        let mut n = 2;
        while refs.lines().any(|s| s == name) {
            name = format!("{slug}-{n}");
            n += 1;
        }
        self.git(&["check-ref-format", "--branch", &name]).await?;
        self.check_branch(expected).await?;
        ensure!(
            &self.head().await? == head,
            "HEAD changed while preparing branch"
        );
        self.git(&["checkout", "-b", &name]).await?;
        Ok(name)
    }
    async fn commit(
        &self,
        paths: &[String],
        message: &str,
        branch: Option<&str>,
        progress: &Progress,
    ) -> Result<Option<GitCommitStepResult>> {
        self.check_branch(branch).await?;
        let start = self.head().await?;
        let index = self.cwd.join(
            self.git(&["rev-parse", "--git-path", "index"])
                .await?
                .trim_end_matches('\n'),
        );
        let fingerprint = || -> Result<_> {
            use std::os::unix::fs::MetadataExt;
            match index.metadata() {
                Ok(m) => Ok(Some((m.ino(), m.len(), m.modified()?))),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
                Err(e) => Err(e.into()),
            }
        };
        let before = fingerprint()?;
        let mut shadow = self.shadow(false).await?;
        shadow.run.stage(paths).await?;
        let merge = self
            .query(&["rev-parse", "--verify", "MERGE_HEAD"])
            .await?
            .is_some();
        ensure!(
            !merge || paths.is_empty(),
            "Cannot partially commit a merge"
        );
        if !merge
            && shadow
                .run
                .git(&["diff", "--cached", "--name-only", "-z"])
                .await?
                .is_empty()
        {
            return Ok(None);
        }
        self.check_branch(branch).await?;
        ensure!(self.head().await? == start, "HEAD changed while staging");
        shadow.run.progress = Some(progress.clone());
        let outcome = shadow
            .run
            .exec("git", &["commit", "-F", "-"], message, 180)
            .await
            .and_then(runner::Output::checked);
        // A post-commit hook can be cancelled after Git has already updated HEAD.
        let mut finish = self.clone();
        finish.cancel = watch::channel(false).0;
        let sha = finish.head().await?;
        if sha == start {
            outcome?;
            bail!("Commit did not update HEAD");
        }
        let sha = sha.context("Missing commit SHA")?;
        let mut args = vec!["reset", "--quiet", &sha, "--"];
        if paths.is_empty() {
            args.push(".")
        } else {
            args.extend(paths.iter().map(String::as_str))
        }
        // Preserve any independent staging performed during a long-running hook.
        let failed = fingerprint().ok() != Some(before)
            || finish.check_branch(branch).await.is_err()
            || finish.git(&args).await.is_err();
        if let Err(err) = outcome {
            bail!("Commit {sha} created before interruption: {err}")
        }
        Ok(Some(GitCommitStepResult {
            status: Step::Created,
            commitSha: Some(sha),
            subject: message.lines().next().map(String::from),
            indexSyncFailed: failed,
        }))
    }
    async fn push(&self, branch: &str, progress: &Progress) -> Result<GitPushStepResult> {
        self.check_branch(Some(branch)).await?;
        let upstream = self
            .query(&["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"])
            .await?;
        let remote = match upstream.as_deref().and_then(|v| v.split_once('/')) {
            Some((remote, _)) => remote.to_string(),
            None => self.remote().await?.context("No Git remote configured")?,
        };
        let reference = format!("refs/heads/{branch}:refs/heads/{branch}");
        let upstream_ref = format!("{remote}/{branch}");
        let mut args = vec!["push"];
        if upstream.as_ref() != Some(&upstream_ref) {
            args.push("-u")
        }
        args.extend(["--", &remote, &reference]);
        let mut run = self.clone();
        run.progress = Some(progress.clone());
        run.exec("git", &args, "", 180).await?.checked()?;
        Ok(GitPushStepResult {
            status: Step::Pushed,
            branchName: Some(branch.into()),
            remoteName: Some(remote),
            upstreamRef: Some(upstream_ref),
        })
    }
    async fn perform(
        &self,
        p: GitRunStackedActionRequest,
        progress: &mut Progress,
        store: Store,
    ) -> Result<GitStackedActionResult> {
        let paths = self.validate(p.filePaths.as_deref()).await?;
        let status = self.status(false).await?;
        let mut branch = status.branch;
        let push = !matches!(p.action, Action::Commit);
        let pr = matches!(p.action, Action::CommitPushPR);
        ensure!(
            !push || p.featureBranch || branch.is_some(),
            "Cannot push from detached HEAD"
        );
        if let Some(expected) = &p.expectedBranch {
            self.check_branch(Some(expected)).await?
        }
        if pr && !p.featureBranch && branch == status.defaultBranch {
            let host = status
                .hostKind
                .as_ref()
                .context("Cannot open a request on the base branch")?;
            ensure!(
                self.lookup(
                    host,
                    branch.as_deref().unwrap(),
                    status.defaultBranch.as_deref()
                )
                .await?
                .is_some(),
                "Head is the base branch"
            );
        }
        let mut result = GitStackedActionResult {
            action: p.action.clone(),
            branch: GitBranchStepResult {
                status: Step::SkippedNotRequested,
                name: None,
            },
            commit: GitCommitStepResult {
                status: Step::SkippedNoChanges,
                commitSha: None,
                subject: None,
                indexSyncFailed: false,
            },
            push: GitPushStepResult {
                status: Step::SkippedNotRequested,
                remoteName: None,
                branchName: None,
                upstreamRef: None,
            },
            pr: GitPRStepResult {
                status: Step::SkippedNotRequested,
                url: None,
                number: None,
                title: None,
                baseBranch: None,
                headBranch: None,
                hostKind: None,
            },
            summaryTitle: "Nothing to commit".into(),
            summaryDetail: None,
        };
        let mut message = p
            .commitMessage
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let mut generate = GitGenerateCommitRequest {
            workingDirectory: p.workingDirectory.clone(),
            filePaths: p.filePaths.clone(),
            includeBranch: true,
            settings: p.settings.clone(),
            preferredProviderID: p.preferredProviderID.clone(),
        };
        if p.featureBranch {
            progress
                .phase(Phase::Branch, "Preparing feature branch...")
                .await?;
            let start = self.head().await?;
            let preferred = if let Some(name) = p
                .customBranchName
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                name.into()
            } else if let Some(msg) = &message {
                msg.lines().next().unwrap_or_default().into()
            } else {
                let suggestion = self
                    .generate(&generate)
                    .await?
                    .context("Nothing to commit")?;
                message = Some(suggestion.commitMessage);
                suggestion.branch.unwrap_or(suggestion.subject)
            };
            let name = self
                .create_branch(&preferred, branch.as_deref(), &start)
                .await?;
            result.summaryTitle = format!("Switched to {name}");
            result.summaryDetail = Some("No changes to commit.".into());
            branch = Some(name);
            result.branch = GitBranchStepResult {
                status: Step::Created,
                name: branch.clone(),
            };
            progress.event.createdBranch = branch.clone();
        }
        if message.is_none() {
            progress
                .phase(Phase::Commit, "Generating commit message...")
                .await?;
            generate.includeBranch = false;
            message = self.generate(&generate).await?.map(|s| s.commitMessage);
        }
        if let Some(msg) = message {
            progress.phase(Phase::Commit, "Committing...").await?;
            if let Some(step) = self
                .commit(&paths, &msg, branch.as_deref(), progress)
                .await?
            {
                result.summaryTitle =
                    format!("Committed {}", &step.commitSha.as_ref().unwrap()[..7]);
                result.summaryDetail = if step.indexSyncFailed {
                    Some("Commit succeeded, but synchronizing the partial index failed.".into())
                } else {
                    step.subject.clone()
                };
                result.commit = step;
            }
        }
        if push {
            let name = branch.as_deref().context("No branch")?;
            progress.phase(Phase::Push, "Pushing...").await?;
            result.push = self.push(name, progress).await?;
            let sha = result
                .commit
                .commitSha
                .as_ref()
                .map(|s| format!(" {}", &s[..7]))
                .unwrap_or_default();
            result.summaryTitle = format!("Pushed{sha} to {name}");
            if pr {
                progress
                    .phase(Phase::Pr, "Preparing change request...")
                    .await?;
                let host = status.hostKind.context("Unsupported repository host")?;
                let base = status.defaultBranch.context("Missing default branch")?;
                let (step, request) = self.change_request(&p, &host, name, &base, store).await?;
                let label = match host {
                    Host::Github => "PR",
                    Host::Gitlab => "MR",
                };
                result.summaryTitle = if matches!(step, Step::Created) {
                    format!("Created {label} #{}", request.number)
                } else {
                    format!("Existing {label} #{} updated", request.number)
                };
                result.summaryDetail = Some(request.title.clone());
                result.pr = GitPRStepResult {
                    status: step,
                    url: Some(request.url),
                    number: Some(request.number),
                    title: Some(request.title),
                    baseBranch: Some(request.baseBranch),
                    headBranch: Some(request.headBranch),
                    hostKind: Some(host),
                };
            }
        }
        Ok(result)
    }
}
