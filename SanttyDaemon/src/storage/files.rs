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
    let root = fs::canonicalize(p.workingDirectory)?;
    let path = root.join(p.path).canonicalize()?;
    ensure!(
        path.starts_with(root) && path.is_file(),
        "Invalid workspace path"
    );
    let mut buf = vec![];
    let file = fs::File::open(&path)?;
    let len = file.metadata()?.len();
    file.take(p.maxBytes.clamp(1, 1024 * 1024) as u64)
        .read_to_end(&mut buf)?;
    let binary = buf.contains(&0);
    let file = AgentWorkspaceFileContent {
        resolvedPath: path.display().to_string(),
        content: if binary {
            String::new()
        } else {
            String::from_utf8_lossy(&buf).into_owned()
        },
        truncated: len > buf.len() as u64,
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
            "opencode",
            "OpenCode",
            "opencode",
            NativeAgentProtocolKind::Acp,
            vec!["acp".into()],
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
    ] {
        let path = env::split_paths(&env::var_os("PATH").unwrap_or_default())
            .map(|d| d.join(exe))
            .find(|p| executable(p));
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
        for e in entries.flatten() {
            #[derive(serde::Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Manifest {
                id: String,
                name: String,
                executable_path: PathBuf,
                #[serde(default)]
                arguments: Vec<String>,
            }
            let Ok(bytes) = fs::read(e.path().join("manifest.json")) else {
                continue;
            };
            let Ok(m) = serde_json::from_slice::<Manifest>(&bytes) else {
                continue;
            };
            if !m.executable_path.is_absolute() {
                continue;
            }
            out.retain(|entry| entry.providerID != m.id);
            out.push(AgentProviderAvailability {
                providerID: m.id,
                displayName: m.name,
                protocolKind: NativeAgentProtocolKind::Acp,
                executableName: m
                    .executable_path
                    .file_name()
                    .unwrap_or_default()
                    .to_string_lossy()
                    .into_owned(),
                defaultArguments: m.arguments,
                installed: executable(&m.executable_path),
                resolvedExecutablePath: Some(m.executable_path.display().to_string()),
                isManagedAdapter: true,
            });
        }
    }
    Ok(json!(out))
}
fn executable(path: &Path) -> bool {
    path.metadata()
        .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}
