use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use sha2::{Digest, Sha256};
const MAX: u64 = 25 * 1024 * 1024;
fn image(path: &Path) -> Result<Vec<u8>> {
    let mut bytes = vec![];
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    ensure!(file.metadata()?.is_file(), "Invalid file");
    file.take(MAX + 1).read_to_end(&mut bytes)?;
    ensure!(
        !bytes.is_empty() && bytes.len() <= MAX as usize,
        "Invalid image size"
    );
    Ok(bytes)
}
fn mime(ext: &str) -> Option<&str> {
    match ext {
        "jpg" | "jpeg" => Some("jpeg"),
        "tif" | "tiff" => Some("tiff"),
        "png" | "webp" | "gif" | "heic" | "heif" | "bmp" | "avif" => Some(ext),
        _ => None,
    }
}
pub fn attachment(dir: &Path, method: &str, v: Value) -> Result<Value> {
    private_dir(dir)?;
    let (data, name) = match method {
        "attachment.get" => {
            let p: DaemonGetAttachmentParams = serde_json::from_value(v)?;
            let path = dir.join(p.pathOrID.trim());
            if path.parent() != Some(dir) {
                return Ok(json!({}));
            }
            let Ok(bytes) = image(&path) else {
                return Ok(json!({}));
            };
            let ext = path
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or_default();
            return Ok(
                json!({"attachmentID":path.file_name().unwrap().to_string_lossy(),"mimeType":format!("image/{}",mime(ext).unwrap_or("png")),"base64Data":STANDARD.encode(bytes)}),
            );
        }
        "attachment.upload" => {
            let p: DaemonUploadAttachmentParams = serde_json::from_value(v)?;
            (
                STANDARD
                    .decode(p.base64Data)
                    .context("Invalid base64 image data")?,
                p.filename,
            )
        }
        _ => {
            let p: DaemonArchiveImageParams = serde_json::from_value(v)?;
            let Ok(data) = image(Path::new(&p.path)) else {
                return Ok(json!({}));
            };
            (data, p.path)
        }
    };
    if data.is_empty() || data.len() > MAX as usize {
        return Ok(json!({}));
    }
    let ext = Path::new(&name)
        .extension()
        .unwrap_or_default()
        .to_string_lossy()
        .to_lowercase();
    let ext = if mime(&ext).is_some() { &ext } else { "png" };
    let id = format!("{}.{ext}", hex::encode(&Sha256::digest(&data)[..16]));
    let path = dir.join(&id);
    atomic(&path, &data)?;
    if method == "attachment.upload" {
        Ok(json!({"attachment":{"attachmentID":id,"path":path}}))
    } else {
        Ok(json!({"path":path}))
    }
}
pub fn read_file(p: DaemonReadWorkspaceFileParams) -> Result<Value> {
    let root = Path::new(&p.workingDirectory);
    let requested = root.join(p.path.trim());
    let path = match requested.canonicalize() {
        Ok(path) => path,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(json!({})),
        Err(e) => return Err(e.into()),
    };
    ensure!(
        path.starts_with(root.canonicalize()?) && path.is_file(),
        "Invalid workspace path"
    );
    let mut buf = vec![];
    let file = fs::File::open(&path)?;
    let len = file.metadata()?.len();
    let limit = p.maxBytes.clamp(1024, 512 * 1024) as usize;
    file.take(limit as u64 + 1).read_to_end(&mut buf)?;
    let truncated = buf.len() > limit;
    buf.truncate(limit);
    let binary = buf.iter().take(8192).any(|&b| b == 0);
    let mut content = if binary {
        String::new()
    } else {
        String::from_utf8_lossy(&buf).into_owned()
    };
    if truncated && content.ends_with('\u{fffd}') {
        content.pop();
    }
    let file = AgentWorkspaceFileContent {
        // Keep the caller's path (e.g. /tmp on macOS) after checking the canonical target.
        resolvedPath: threads::normalized(&requested)?,
        content,
        truncated,
        byteCount: len as i64,
        isBinary: binary,
    };
    Ok(json!({"file":file}))
}
pub fn list(p: DaemonListWorkspaceFilesParams) -> Result<Value> {
    let root = Path::new(&p.workingDirectory);
    let mut stack = vec![root.to_owned()];
    let mut files = vec![];
    let query = p.query.to_lowercase();
    while let Some(dir) = stack.pop() {
        for entry in fs::read_dir(dir)?.flatten() {
            let path = entry.path();
            let kind = entry.file_type()?;
            if kind.is_dir()
                && !matches!(
                    entry.file_name().to_str(),
                    Some(".git" | "node_modules" | ".build" | "target")
                )
            {
                stack.push(path)
            } else if kind.is_file() {
                let name = path.strip_prefix(root)?.to_string_lossy();
                if name.to_lowercase().contains(&query) {
                    files.push(name.into_owned())
                }
            }
        }
    }
    files.sort();
    files.truncate(p.limit.clamp(1, 5000) as usize);
    Ok(json!({"files":files}))
}
pub fn providers(home: &Path) -> Result<Value> {
    let mut out = Vec::new();
    for (id, name, exe, kind, args) in [
        (
            "antigravity",
            "Antigravity",
            "agy",
            NativeAgentProtocolKind::Acp,
            vec!["acp".into(), "--stdio".into()],
        ),
        (
            "codex",
            "Codex",
            "codex",
            NativeAgentProtocolKind::CodexAppServer,
            vec!["app-server".into()],
        ),
        (
            "pi",
            "pi",
            "pi",
            NativeAgentProtocolKind::PiRPC,
            vec!["--mode".into(), "rpc".into()],
        ),
        (
            "claude-acp",
            "Claude Code",
            "claude-agent-acp",
            NativeAgentProtocolKind::Acp,
            vec![],
        ),
        (
            "opencode",
            "OpenCode",
            "opencode",
            NativeAgentProtocolKind::Acp,
            vec!["acp".into()],
        ),
        (
            "hermes",
            "Hermes Agent",
            "hermes-acp",
            NativeAgentProtocolKind::Acp,
            vec![],
        ),
    ] {
        let path = santtyd::adapters::platform::executable(exe);
        out.push(AgentProviderAvailability {
            providerID: id.into(),
            displayName: name.into(),
            protocolKind: kind,
            executableName: exe.into(),
            defaultArguments: args,
            installed: path.is_some(),
            resolvedExecutablePath: path.map(|p| p.display().to_string()),
            isManagedAdapter: false,
        });
    }
    if let Ok(entries) = fs::read_dir(home.join("adapters")) {
        let builtins = out.len();
        for e in entries.flatten() {
            if e.file_name().as_encoded_bytes().starts_with(b".") {
                continue;
            }
            #[derive(serde::Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Manifest {
                id: String,
                name: String,
                executable_path: PathBuf,
                arguments: Option<Vec<String>>,
            }
            let Ok(bytes) = fs::read(e.path().join("manifest.json")) else {
                continue;
            };
            let Ok(m) = serde_json::from_slice::<Manifest>(&bytes) else {
                continue;
            };
            if m.id.is_empty() || !m.executable_path.is_absolute() {
                continue;
            }
            let installed = executable(&m.executable_path);
            let path = m.executable_path.display().to_string();
            let builtin = out[..builtins]
                .iter_mut()
                .find(|entry| entry.providerID == m.id);
            if let Some(entry) = builtin {
                if installed && matches!(entry.protocolKind, NativeAgentProtocolKind::Acp) {
                    entry.executableName = path.clone();
                    entry.resolvedExecutablePath = Some(path);
                    entry.installed = true;
                    entry.isManagedAdapter = true;
                    if let Some(args) = m.arguments {
                        entry.defaultArguments = args;
                    }
                }
                continue;
            }
            out.push(AgentProviderAvailability {
                providerID: m.id,
                displayName: m.name,
                protocolKind: NativeAgentProtocolKind::Acp,
                executableName: path.clone(),
                defaultArguments: m.arguments.unwrap_or_default(),
                installed,
                resolvedExecutablePath: installed.then_some(path),
                isManagedAdapter: true,
            });
        }
        out[builtins..].sort_by_key(|entry| entry.displayName.to_lowercase());
    }
    Ok(json!(out))
}
fn executable(path: &Path) -> bool {
    path.metadata()
        .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}
