use super::*;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};

#[derive(Clone)]
pub(super) struct Run {
    pub cwd: PathBuf,
    pub env: HashMap<&'static str, PathBuf>,
    pub cancel: Cancel,
    pub progress: Option<Progress>,
}
pub(super) struct Output {
    pub success: bool,
    pub out: String,
    pub err: String,
}
impl Output {
    pub fn checked(self) -> Result<String> {
        if self.success {
            return Ok(self.out);
        }
        let detail = if self.err.trim().is_empty() {
            self.out
        } else {
            self.err
        };
        bail!(
            "Command failed: {}",
            detail.trim().chars().take(4096).collect::<String>()
        )
    }
}
struct Group(i32);
impl Drop for Group {
    fn drop(&mut self) {
        if self.0 > 0 {
            // Each invocation has its own process group, including hooks.
            unsafe {
                libc::kill(-self.0, libc::SIGKILL);
            }
        }
    }
}
async fn collect(
    mut pipe: impl AsyncRead + Unpin,
    progress: Option<&Progress>,
    limit: usize,
) -> Result<String> {
    let mut buf = [0; 8192];
    let mut bytes = vec![];
    let mut line = vec![];
    loop {
        let n = pipe.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        if let Some(p) = progress {
            for b in &buf[..n] {
                if matches!(*b, b'\n' | b'\r') || line.len() >= 4096 {
                    p.line(&line);
                    line.clear()
                } else {
                    line.push(*b)
                }
            }
        }
        if bytes.len() < limit {
            bytes.extend_from_slice(&buf[..n.min(limit - bytes.len())]);
        } else if progress.is_none() {
            bail!("Git output exceeded limit")
        }
    }
    if let Some(p) = progress {
        p.line(&line)
    }
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}
impl Run {
    pub async fn repo(cwd: &str, cancel: Cancel) -> Result<Option<Self>> {
        ensure!(Path::new(cwd).is_absolute(), "Invalid working directory");
        if !Path::new(cwd).is_dir() {
            return Ok(None);
        }
        let mut run = Self {
            cwd: cwd.into(),
            env: Default::default(),
            cancel,
            progress: None,
        };
        let Some(path) = run.query(&["rev-parse", "--show-toplevel"]).await? else {
            return Ok(None);
        };
        run.cwd = path.into();
        Ok(Some(run))
    }
    pub async fn exec(
        &self,
        program: &str,
        args: &[&str],
        input: &str,
        seconds: u64,
    ) -> Result<Output> {
        let mut cancelled = self.cancel.subscribe();
        ensure!(!*cancelled.borrow(), "Git action cancelled");
        let exe = platform::executable(program)
            .with_context(|| format!("Missing executable: {program}"))?;
        let mut cmd = tokio::process::Command::new(exe);
        for var in [
            "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_INDEX_FILE",
            "GIT_OBJECT_DIRECTORY",
            "GIT_COMMON_DIR",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES",
            "GIT_PREFIX",
            "GIT_NAMESPACE",
            "GIT_CONFIG_COUNT",
        ] {
            cmd.env_remove(var);
        }
        let mut child = cmd
            .args(args)
            .current_dir(&self.cwd)
            .env("LC_ALL", "C")
            .env("PATH", platform::search_path())
            .env("GIT_OPTIONAL_LOCKS", "0")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_LITERAL_PATHSPECS", "1")
            .envs(&self.env)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .kill_on_drop(true)
            .spawn()?;
        let mut guard = Group(child.id().context("Process unavailable")? as i32);
        let mut stdin = child.stdin.take().unwrap();
        let out = child.stdout.take().unwrap();
        let err = child.stderr.take().unwrap();
        let result = tokio::select! {
            _=cancelled.changed()=>Err(anyhow::anyhow!("Git action cancelled")),
            _=sleep(Duration::from_secs(seconds))=>Err(anyhow::anyhow!("{program} timed out")),
            result=async{
                let (_,out,err,status)=tokio::try_join!(
                    async move {let _=stdin.write_all(input.as_bytes()).await;drop(stdin);Ok::<_,anyhow::Error>(())},
                    collect(out,self.progress.as_ref(),32*1024*1024),
                    collect(err,self.progress.as_ref(),1024*1024),
                    async{Ok(child.wait().await?)}
                )?;
                Ok(Output{out,err,success:status.success()})
            }=>result,
        };
        if result.is_ok() {
            guard.0 = 0
        } else {
            drop(guard);
            let _ = child.wait().await;
        }
        result
    }
    pub async fn git(&self, args: &[&str]) -> Result<String> {
        self.exec("git", args, "", 30).await?.checked()
    }
    pub async fn query(&self, args: &[&str]) -> Result<Option<String>> {
        let output = self.exec("git", args, "", 15).await?;
        Ok(output
            .success
            .then(|| output.out.trim_end_matches('\n').to_string())
            .filter(|s| !s.is_empty()))
    }
}
