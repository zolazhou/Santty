use super::*;
use std::collections::HashSet;
use std::os::unix::{
    fs::{FileTypeExt, MetadataExt},
    net::UnixStream,
};

fn sockets() -> Vec<PathBuf> {
    let mut paths = vec![];
    let mut seen = HashSet::new();
    let mut add = |p: PathBuf| {
        if p.is_absolute()
            && p.symlink_metadata()
                .is_ok_and(|m| m.file_type().is_socket() && m.uid() == unsafe { libc::geteuid() })
            && seen.insert(p.clone())
        {
            paths.push(p)
        }
    };
    for k in ["NVIM", "NVIM_LISTEN_ADDRESS"] {
        if let Some(v) = env::var_os(k) {
            add(v.into())
        }
    }
    let mut dirs = vec![
        env::temp_dir(),
        PathBuf::from("/tmp"),
        PathBuf::from(format!("/run/user/{}", unsafe { libc::geteuid() })),
    ];
    if let Some(dir) = env::var_os("XDG_RUNTIME_DIR") {
        dirs.push(dir.into())
    }
    for root in dirs {
        for e in fs::read_dir(root).into_iter().flatten().flatten() {
            if !e.file_name().to_string_lossy().starts_with("nvim") {
                continue;
            }
            add(e.path());
            if e.file_type().is_ok_and(|t| t.is_dir()) {
                for nested in fs::read_dir(e.path()).into_iter().flatten().flatten() {
                    add(nested.path());
                    if nested.file_type().is_ok_and(|t| t.is_dir()) {
                        for leaf in fs::read_dir(nested.path()).into_iter().flatten().flatten() {
                            if leaf.file_name().to_string_lossy().starts_with("nvim") {
                                add(leaf.path())
                            }
                        }
                    }
                }
            }
        }
    }
    paths
}
fn call(stream: &mut UnixStream, method: &str, params: Value) -> Result<Value> {
    stream.write_all(&rmp_serde::to_vec(&json!([0, 1, method, params]))?)?;
    let mut reply: Value = rmp_serde::from_read(stream.take(1024 * 1024))?;
    ensure!(
        reply[0] == 1 && reply[1] == 1 && reply[2].is_null(),
        "Invalid Neovim response"
    );
    Ok(reply[3].take())
}
fn connect(socket: &Path, millis: u64) -> Result<UnixStream> {
    let mut stream = UnixStream::connect(socket)?;
    stream.set_read_timeout(Some(Duration::from_millis(millis)))?;
    stream.set_write_timeout(Some(Duration::from_millis(millis)))?;
    ensure!(
        call(&mut stream, "nvim_get_mode", json!([]))?["blocking"] == false,
        "Neovim is busy"
    );
    Ok(stream)
}
fn probe(socket: &Path) -> Result<(PathBuf, i32)> {
    let mut stream = connect(socket, 250)?;
    let cwd: String = serde_json::from_value(call(
        &mut stream,
        "nvim_call_function",
        json!(["getcwd", []]),
    )?)?;
    let pid = serde_json::from_value(call(
        &mut stream,
        "nvim_call_function",
        json!(["getpid", []]),
    )?)?;
    Ok((cwd.into(), pid))
}
fn open_at(socket: &Path, path: &Path, p: &DaemonOpenInNeovimParams) -> Result<()> {
    let mut stream = connect(socket, 800)?;
    let ok = call(
        &mut stream,
        "nvim_exec_lua",
        json!([
            include_str!("open-file.lua"),
            [path, p.line.unwrap_or(0), p.column.unwrap_or(0)]
        ]),
    )?;
    ensure!(ok == true, "Neovim open failed");
    Ok(())
}
pub fn open(p: DaemonOpenInNeovimParams) -> Result<Value> {
    let path = p.path.trim();
    let file = if let Some(s) = path.strip_prefix("~/") {
        PathBuf::from(env::var("HOME")?).join(s)
    } else {
        Path::new(&p.workingDirectory).join(path)
    };
    let file = file.canonicalize().unwrap_or(file);
    let mut candidates = vec![];
    for socket in sockets() {
        if let Ok((cwd, pid)) = probe(&socket) {
            let preferred = p.preferredPIDs.iter().position(|x| *x == pid);
            let depth = if file.starts_with(&cwd) {
                cwd.components().count()
            } else {
                0
            };
            candidates.push((preferred, std::cmp::Reverse(depth), pid, cwd, socket));
        }
    }
    candidates.sort_by_key(|(rank, depth, ..)| (rank.is_none(), *depth, *rank));
    for (rank, _, pid, cwd, socket) in candidates {
        if open_at(&socket, &file, &p).is_ok() {
            return Ok(json!(AgentNeovimOpenResult {
                opened: true,
                resolvedPath: file.display().to_string(),
                socketPath: Some(socket.display().to_string()),
                pid: Some(pid),
                matchedPreferredPID: rank.map(|_| pid),
                workingDirectory: Some(cwd.display().to_string())
            }));
        }
    }
    Ok(json!({"opened":false,"resolvedPath":file}))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn headless_open() -> Result<()> {
        if Command::new("nvim").arg("--version").output().is_err() {
            return Ok(());
        }
        let dir = tempfile::tempdir()?;
        let file = dir.path().join("a file");
        fs::write(&file, "one\ntwo\n")?;
        let socket = dir.path().join("editor.sock");
        let mut child = Command::new("nvim")
            .args(["--headless", "-u", "NONE", "-i", "NONE", "--listen"])
            .arg(&socket)
            .current_dir(dir.path())
            .stdin(Stdio::null())
            .spawn()?;
        let result = (|| -> Result<()> {
            for _ in 0..100 {
                if socket.exists() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20))
            }
            let (_, pid) = probe(&socket)?;
            ensure!(pid == child.id() as i32);
            open_at(
                &socket,
                &file,
                &DaemonOpenInNeovimParams {
                    workingDirectory: dir.path().display().to_string(),
                    path: "a file".into(),
                    line: Some(2),
                    column: Some(2),
                    preferredPIDs: vec![],
                },
            )?;
            let mut stream = connect(&socket, 800)?;
            ensure!(call(&mut stream, "nvim_win_get_cursor", json!([0]))? == json!([2, 1]));
            Ok(())
        })();
        let _ = child.kill();
        child.wait()?;
        result
    }
}
