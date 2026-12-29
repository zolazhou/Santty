use std::{
    collections::HashSet,
    env, fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::OnceLock,
};

/// Use the user's initial PATH first, so an explicit launcher or test harness wins.
pub fn search_path() -> &'static std::ffi::OsStr {
    static PATH: OnceLock<std::ffi::OsString> = OnceLock::new();
    PATH.get_or_init(|| {
        let mut dirs: Vec<_> = env::split_paths(&env::var_os("PATH").unwrap_or_default())
            .filter(|p| p.is_absolute())
            .collect();
        let home = PathBuf::from(env::var_os("HOME").unwrap_or_default());
        if let Some(shell) = env::var_os("SHELL").map(PathBuf::from)
            && shell.is_absolute()
            && shell.is_file()
            && let Ok(mut proc) = std::process::Command::new(shell)
                .args(["-lc", "printf '%s' \"$PATH\""])
                .current_dir(&home)
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::null())
                .spawn()
        {
            for _ in 0..40 {
                if let Ok(Some(status)) = proc.try_wait() {
                    if status.success()
                        && let Some(mut pipe) = proc.stdout.take()
                    {
                        let mut path = String::new();
                        let _ = std::io::Read::read_to_string(&mut pipe, &mut path);
                        dirs.extend(
                            env::split_paths(path.lines().last().unwrap_or_default())
                                .filter(|p| p.is_absolute()),
                        );
                    }
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(25));
            }
            if proc.try_wait().ok().flatten().is_none() {
                let _ = proc.kill();
                let _ = proc.wait();
            }
        }
        for dir in [
            ".santty/bin",
            ".local/bin",
            ".cargo/bin",
            ".bun/bin",
            ".npm-global/bin",
            ".local/share/mise/shims",
            "bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ] {
            dirs.push(home.join(dir));
        }
        let mut seen = HashSet::new();
        dirs.retain(|p| p.is_absolute() && seen.insert(p.clone()));
        env::join_paths(dirs).unwrap_or_default()
    })
}
pub fn executable(name: &str) -> Option<PathBuf> {
    env::split_paths(search_path())
        .map(|dir| dir.join(name))
        .find(|p| {
            p.metadata()
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
}

pub fn skills(cwd: &Path) -> HashSet<String> {
    use std::io::Read;
    let home = PathBuf::from(env::var_os("HOME").unwrap_or_default());
    let mut roots = vec![];
    for base in [cwd, &home] {
        for name in [
            ".agents",
            ".claude",
            ".gemini",
            ".codex",
            ".opencode",
            ".pi",
            ".pi/agent",
            ".config/opencode",
            ".gemini/config",
            ".gemini/antigravity-cli",
            ".gemini/antigravity-cli/builtin",
        ] {
            roots.push(base.join(name).join("skills"));
        }
    }
    for dir in [".claude/plugins", ".gemini/config/plugins"] {
        for e in fs::read_dir(home.join(dir)).into_iter().flatten().flatten() {
            roots.push(e.path().join("skills"))
        }
    }
    let mut names = HashSet::new();
    for root in roots {
        for e in fs::read_dir(root)
            .into_iter()
            .flatten()
            .flatten()
            .take(4096)
        {
            let path = e.path().join("SKILL.md");
            if !path.is_file() {
                continue;
            }
            names.insert(e.file_name().to_string_lossy().to_lowercase());
            let mut body = String::new();
            if let Ok(file) = fs::File::open(path)
                && file.take(8192).read_to_string(&mut body).is_ok()
                && body.starts_with("---")
            {
                for line in body.lines().skip(1).take_while(|s| s.trim() != "---") {
                    if let Some(name) = line.strip_prefix("name:") {
                        names.insert(name.trim().trim_matches(['\'', '"']).to_lowercase());
                    }
                }
            }
        }
    }
    names
}
