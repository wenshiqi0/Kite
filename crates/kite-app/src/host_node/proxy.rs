//! Native unified endpoint proxy for `kite-node backend proxy --pane <pane>`.
//!
//! Replaces spawning `bun host.js proxy --pane <pane>` by bridging:
//! - Managed harness owners (`kite-harness-<uuid>`) over validated `0600` Unix NDJSON sockets.
//! - Codex app-server owners (`hc:<id>` / `codex:<uuid>`) over validated `0600` Unix WebSockets
//!   with RFC 6455 framing and lightweight `turn/start.approvalPolicy` sideband state tracking.

use super::{Config, Error, Result, wire};
use base64::Engine as _;
#[cfg(any(target_os = "linux", test))]
use serde_json::{Value, json};
#[cfg(any(target_os = "linux", test))]
use std::fs::OpenOptions;
#[cfg(target_os = "linux")]
use std::io::Read;
#[cfg(any(target_os = "linux", test))]
use std::io::Write;
#[cfg(any(target_os = "linux", test))]
use std::os::unix::fs::OpenOptionsExt;
#[cfg(any(target_os = "linux", test))]
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use std::{
    collections::HashMap,
    fs,
    os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{
        UnixStream,
        unix::{OwnedReadHalf, OwnedWriteHalf},
    },
    sync::{Mutex, watch},
};

const FRAME_LIMIT: usize = 2 * 1024 * 1024;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(20);
const HANDSHAKE_HEADER_LIMIT: usize = 8192;
#[cfg(target_os = "linux")]
const MAX_REGISTRY_BYTES: u64 = 64 * 1024;
#[cfg(any(target_os = "linux", test))]
const STANDALONE_LOCK_TIMEOUT: Duration = Duration::from_secs(5);
const CLIENT_EOF_DRAIN_TIMEOUT: Duration = Duration::from_millis(200);
const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

#[derive(Clone, Debug, PartialEq, Eq)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) struct CodexEndpoint {
    pub(super) pane: String,
    pub(super) socket: PathBuf,
    pub(super) pid: u32,
    pub(super) start_ticks: String,
    pub(super) state_dir: PathBuf,
    pub(super) catalog_dir: PathBuf,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum PaneEndpoint {
    HarnessNdjson {
        #[allow(dead_code)]
        thread: String,
        socket: PathBuf,
    },
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    CodexWebSocket(CodexEndpoint),
}

enum ProxyErr {
    Backend(String),
    Wire(Error),
}

impl From<Error> for ProxyErr {
    fn from(value: Error) -> Self {
        Self::Wire(value)
    }
}

enum InputOutcome {
    ClientEof,
    ClientClosed,
}

pub(super) fn is_lowercase_uuid(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(index, byte)| {
            if [8, 13, 18, 23].contains(&index) {
                byte == b'-'
            } else {
                byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)
            }
        })
}

pub(super) fn is_hc_id(value: &str) -> bool {
    let bytes = value.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= 64
        && bytes[0].is_ascii_alphanumeric()
        && bytes[1..]
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || *b == b'_' || *b == b'-')
}

pub(super) fn is_harness_pane(pane: &str) -> bool {
    pane.strip_prefix("kite-harness-")
        .is_some_and(is_lowercase_uuid)
}

pub(super) fn is_valid_codex_pane(pane: &str) -> bool {
    pane.strip_prefix("hc:").is_some_and(is_hc_id)
        || pane.strip_prefix("codex:").is_some_and(is_lowercase_uuid)
}

/// Whether `kite-node` serves `backend proxy --pane <pane>` natively in Rust.
///
/// Managed harness panes (`kite-harness-<uuid>`) run natively on all Unix hosts.
/// Codex panes (`hc:*` / `codex:*`) run natively on Linux; macOS falls back to
/// the host helper so `KERN_PROCARGS2` / `proc_pidinfo` verification remains single-sourced.
pub(super) fn handles_natively(pane: &str) -> bool {
    if is_harness_pane(pane) {
        return true;
    }
    if cfg!(target_os = "linux") {
        true
    } else {
        !is_valid_codex_pane(pane)
    }
}

#[cfg(any(target_os = "linux", test))]
pub(super) fn registry_key(pane: &str) -> String {
    let digest = openssl::sha::sha256(pane.as_bytes());
    hex::encode(digest)[..20].to_string()
}

fn env_var(config: &Config, key: &str) -> Option<String> {
    config
        .environment
        .get(key)
        .filter(|v| !v.is_empty())
        .cloned()
        .or_else(|| std::env::var(key).ok().filter(|v| !v.is_empty()))
}

fn home_dir(config: &Config) -> std::result::Result<PathBuf, String> {
    env_var(config, "HOME")
        .map(PathBuf::from)
        .ok_or_else(|| "HOME is not set".to_string())
}

fn current_uid(home: &Path) -> std::result::Result<u32, String> {
    #[cfg(target_os = "linux")]
    {
        let _ = home;
        fs::metadata("/proc/self")
            .map(|m| m.uid())
            .map_err(|_| "failed to inspect current process uid".to_string())
    }
    #[cfg(not(target_os = "linux"))]
    {
        fs::metadata(home)
            .map(|m| m.uid())
            .map_err(|_| "failed to inspect user home uid".to_string())
    }
}

#[cfg(any(target_os = "linux", test))]
fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

fn ensure_private_dir(path: &Path, uid: u32) -> std::result::Result<(), String> {
    fs::create_dir_all(path).map_err(|e| format!("private directory unavailable: {e}"))?;
    let info = fs::symlink_metadata(path).map_err(|_| "invalid private directory".to_string())?;
    if !info.file_type().is_dir() || info.uid() != uid {
        return Err("invalid private directory".to_string());
    }
    if (info.mode() & 0o7777) != 0o700 {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))
            .map_err(|_| "invalid private directory".to_string())?;
    }
    Ok(())
}

/// Verify an owned `0600` Unix socket in a private `0700` parent directory.
/// Matches `packages/runtime/src/socket.ts:requirePrivateSocket`, permitting at most
/// one owned symlink hop (Codex macOS socket alias).
pub(super) fn require_private_socket(path: &Path, uid: u32) -> std::result::Result<(), String> {
    let link =
        fs::symlink_metadata(path).map_err(|_| "backend socket is not private".to_string())?;
    let target = if link.file_type().is_symlink() {
        let dest = fs::read_link(path).map_err(|_| "backend socket is not private".to_string())?;
        if dest.is_absolute() {
            dest
        } else {
            path.parent().unwrap_or_else(|| Path::new(".")).join(dest)
        }
    } else {
        path.to_path_buf()
    };
    let info =
        fs::symlink_metadata(&target).map_err(|_| "backend socket is not private".to_string())?;
    let parent_dir = target
        .parent()
        .ok_or_else(|| "backend socket is not private".to_string())?;
    let real_parent =
        fs::canonicalize(parent_dir).map_err(|_| "backend socket is not private".to_string())?;
    let parent =
        fs::metadata(&real_parent).map_err(|_| "backend socket is not private".to_string())?;
    if link.uid() != uid
        || !info.file_type().is_socket()
        || info.uid() != uid
        || (info.mode() & 0o077) != 0
        || parent.uid() != uid
        || (parent.mode() & 0o077) != 0
    {
        return Err("backend socket is not private".to_string());
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn read_owned_json_file(
    path: &Path,
    max_bytes: u64,
    uid: u32,
) -> std::result::Result<Value, String> {
    let lstat = fs::symlink_metadata(path).map_err(|_| "invalid JSON file".to_string())?;
    if !lstat.file_type().is_file() || lstat.uid() != uid || lstat.len() > max_bytes {
        return Err("invalid JSON file".to_string());
    }
    let file = fs::File::open(path).map_err(|_| "invalid JSON file".to_string())?;
    let fstat = file
        .metadata()
        .map_err(|_| "invalid JSON file".to_string())?;
    if !fstat.file_type().is_file()
        || fstat.uid() != uid
        || fstat.dev() != lstat.dev()
        || fstat.ino() != lstat.ino()
        || fstat.len() > max_bytes
    {
        return Err("invalid JSON file".to_string());
    }
    let mut bytes = Vec::with_capacity((fstat.len() as usize).min(max_bytes as usize));
    file.take(max_bytes + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "invalid JSON file".to_string())?;
    if bytes.len() as u64 > max_bytes {
        return Err("invalid JSON file".to_string());
    }
    serde_json::from_slice(&bytes).map_err(|_| "invalid JSON file".to_string())
}

#[cfg(target_os = "linux")]
fn proc_start_ticks(pid: u32, uid: u32) -> Option<String> {
    let dir = PathBuf::from(format!("/proc/{pid}"));
    if fs::metadata(&dir).ok()?.uid() != uid {
        return None;
    }
    let stat = fs::read_to_string(dir.join("stat")).ok()?;
    stat.rsplit_once(") ")?
        .1
        .split_whitespace()
        .nth(19)
        .map(str::to_owned)
}

#[cfg(target_os = "linux")]
fn proc_argv(pid: u32, uid: u32) -> Option<Vec<String>> {
    let dir = PathBuf::from(format!("/proc/{pid}"));
    if fs::metadata(&dir).ok()?.uid() != uid {
        return None;
    }
    let raw = fs::read(dir.join("cmdline")).ok()?;
    let text = String::from_utf8_lossy(&raw);
    let mut args: Vec<String> = text.split('\0').map(str::to_owned).collect();
    if args.last().is_some_and(String::is_empty) {
        args.pop();
    }
    Some(args)
}

#[cfg(target_os = "linux")]
pub(super) fn read_codex_registry_with<F, G>(
    state_dir: &Path,
    pane: &str,
    uid: u32,
    read_ticks: F,
    read_argv: G,
) -> std::result::Result<CodexEndpoint, String>
where
    F: Fn(u32, u32) -> Option<String>,
    G: Fn(u32, u32) -> Option<Vec<String>>,
{
    if !is_valid_codex_pane(pane) {
        return Err("invalid pane ID".to_string());
    }
    let reg_path = state_dir.join(format!("{}.json", registry_key(pane)));
    let row = read_owned_json_file(&reg_path, MAX_REGISTRY_BYTES, uid)?;
    let obj = row
        .as_object()
        .ok_or_else(|| "backend protocol mismatch".to_string())?;
    let protocol = obj.get("protocol").and_then(Value::as_u64);
    let row_pane = obj.get("pane").and_then(Value::as_str);
    if protocol != Some(1) || row_pane != Some(pane) {
        return Err("backend protocol mismatch".to_string());
    }
    let pid_u64 = obj
        .get("pid")
        .and_then(Value::as_u64)
        .filter(|&p| p > 1 && p <= u32::MAX as u64)
        .ok_or_else(|| "backend process changed".to_string())?;
    let pid = pid_u64 as u32;
    let start_ticks = obj
        .get("start_ticks")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
        .ok_or_else(|| "backend process changed".to_string())?
        .to_string();
    let socket_str = obj
        .get("socket")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "backend identity mismatch".to_string())?;
    if read_ticks(pid, uid).as_deref() != Some(start_ticks.as_str()) {
        return Err("backend process changed".to_string());
    }
    let args = read_argv(pid, uid).ok_or_else(|| "backend identity mismatch".to_string())?;
    let expected_listen = format!("unix://{socket_str}");
    if !args.iter().any(|a| a == "app-server") || !args.iter().any(|a| a == &expected_listen) {
        return Err("backend identity mismatch".to_string());
    }
    let socket = PathBuf::from(socket_str);
    require_private_socket(&socket, uid)?;
    Ok(CodexEndpoint {
        pane: pane.to_string(),
        socket,
        pid,
        start_ticks,
        state_dir: state_dir.to_path_buf(),
        catalog_dir: PathBuf::new(),
    })
}

pub(super) fn resolve_endpoint(
    pane: &str,
    config: &Config,
) -> std::result::Result<PaneEndpoint, String> {
    let home = home_dir(config)?;
    let uid = current_uid(&home)?;
    if let Some(thread) = pane.strip_prefix("kite-harness-") {
        if !is_lowercase_uuid(thread) {
            return Err("invalid harness reference".to_string());
        }
        let root = env_var(config, "KITE_HARNESS_STATE_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".local/state/kite/harnesses"));
        if !root.is_absolute() {
            return Err("harness state directory must be absolute".to_string());
        }
        ensure_private_dir(&root, uid)?;
        let socket = root.join(thread).join("owner.sock");
        require_private_socket(&socket, uid)?;
        return Ok(PaneEndpoint::HarnessNdjson {
            thread: thread.to_string(),
            socket,
        });
    }
    #[cfg(target_os = "linux")]
    {
        let state_dir = home.join(".local/state/kite/codex");
        let mut endpoint =
            read_codex_registry_with(&state_dir, pane, uid, proc_start_ticks, proc_argv)?;
        endpoint.catalog_dir = home.join(".local/share/kite");
        Ok(PaneEndpoint::CodexWebSocket(endpoint))
    }
    #[cfg(not(target_os = "linux"))]
    {
        Err("invalid pane ID".to_string())
    }
}

#[cfg(any(target_os = "linux", test))]
fn sync_directory(dir: &Path) -> std::result::Result<(), String> {
    fs::File::open(dir)
        .and_then(|d| d.sync_all())
        .map_err(|e| e.to_string())
}

#[cfg(any(target_os = "linux", test))]
struct StagedPrivateFile {
    pending: PathBuf,
    target: PathBuf,
    dev: u64,
    ino: u64,
    bytes: Vec<u8>,
    committed: bool,
}

#[cfg(any(target_os = "linux", test))]
impl StagedPrivateFile {
    fn stage(target: &Path, bytes: &[u8]) -> std::result::Result<Self, String> {
        let mut nonce = [0u8; 8];
        openssl::rand::rand_bytes(&mut nonce).map_err(|_| "random generator failed".to_string())?;
        let file_name = target
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or_else(|| "invalid target path".to_string())?;
        let parent = target
            .parent()
            .ok_or_else(|| "invalid target parent".to_string())?;
        let pending = parent.join(format!(
            "{file_name}.{}.{}.pending",
            std::process::id(),
            hex::encode(nonce)
        ));
        let write_result = (|| -> std::io::Result<(u64, u64)> {
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&pending)?;
            file.write_all(bytes)?;
            file.sync_all()?;
            let meta = file.metadata()?;
            Ok((meta.dev(), meta.ino()))
        })();
        let (dev, ino) = match write_result {
            Ok(identity) => identity,
            Err(error) => {
                let _ = fs::remove_file(&pending);
                return Err(error.to_string());
            }
        };
        Ok(Self {
            pending,
            target: target.to_path_buf(),
            dev,
            ino,
            bytes: bytes.to_vec(),
            committed: false,
        })
    }

    fn commit(&mut self) -> std::result::Result<(), String> {
        self.commit_with(sync_directory)
    }

    fn commit_with<S>(&mut self, mut sync_dir: S) -> std::result::Result<(), String>
    where
        S: FnMut(&Path) -> std::result::Result<(), String>,
    {
        if self.committed {
            return Ok(());
        }
        fs::rename(&self.pending, &self.target).map_err(|e| e.to_string())?;
        self.committed = true;
        if let Some(parent) = self.target.parent() {
            sync_dir(parent)?;
        }
        Ok(())
    }

    /// True iff `self.target` still refers to the exact inode and bytes committed by this handle.
    fn matches_target(&self) -> bool {
        if !self.committed {
            return false;
        }
        let Ok(meta) = fs::symlink_metadata(&self.target) else {
            return false;
        };
        if !meta.file_type().is_file() || meta.dev() != self.dev || meta.ino() != self.ino {
            return false;
        }
        fs::read(&self.target).is_ok_and(|current| current == self.bytes)
    }
}

#[cfg(any(target_os = "linux", test))]
impl Drop for StagedPrivateFile {
    fn drop(&mut self) {
        if !self.committed {
            let _ = fs::remove_file(&self.pending);
        }
    }
}

#[cfg(any(target_os = "linux", test))]
fn atomic_write_private(path: &Path, bytes: &[u8]) -> std::result::Result<(), String> {
    let mut staged = StagedPrivateFile::stage(path, bytes)?;
    staged.commit()
}

/// Atomically create `path` with `bytes` only if `path` does not exist (never overwrites).
#[cfg(any(target_os = "linux", test))]
fn atomic_write_private_if_absent(path: &Path, bytes: &[u8]) -> std::result::Result<bool, String> {
    let staged = StagedPrivateFile::stage(path, bytes)?;
    match fs::hard_link(&staged.pending, &staged.target) {
        Ok(()) => {
            let _ = fs::remove_file(&staged.pending);
            if let Some(parent) = staged.target.parent() {
                sync_directory(parent)?;
            }
            Ok(true)
        }
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => Ok(false),
        Err(error) => Err(error.to_string()),
    }
}

#[cfg(any(target_os = "linux", test))]
fn acquire_private_lock(
    lock_path: &Path,
    lock_timeout: Duration,
    error_prefix: &str,
) -> std::result::Result<fs::File, String> {
    if let Ok(meta) = fs::symlink_metadata(lock_path)
        && !meta.file_type().is_file()
    {
        return Err(format!("{error_prefix}: lock path is not a regular file"));
    }
    let lock_file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(lock_path)
        .map_err(|e| format!("{error_prefix}: {e}"))?;
    let deadline = Instant::now() + lock_timeout;
    loop {
        match lock_file.try_lock() {
            Ok(()) => return Ok(lock_file),
            Err(fs::TryLockError::WouldBlock) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(error) => return Err(format!("{error_prefix}: {error}")),
        }
    }
}

#[cfg(any(target_os = "linux", test))]
fn is_supported_approval_policy(policy: &str) -> bool {
    matches!(policy, "never" | "on-request" | "untrusted" | "on-failure")
}

#[cfg(any(target_os = "linux", test))]
enum PreviousPermState {
    Absent,
    NonRegular,
    File(Vec<u8>),
}

#[cfg(any(target_os = "linux", test))]
fn snapshot_permission_file(path: &Path) -> std::result::Result<PreviousPermState, String> {
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(PreviousPermState::Absent);
        }
        Err(error) => return Err(error.to_string()),
    };
    if !meta.file_type().is_file() {
        return Ok(PreviousPermState::NonRegular);
    }
    fs::read(path)
        .map(PreviousPermState::File)
        .map_err(|e| e.to_string())
}

#[cfg(any(target_os = "linux", test))]
enum StagedPermissionChange {
    Write {
        file: StagedPrivateFile,
        previous: PreviousPermState,
    },
    Remove {
        path: PathBuf,
        previous: PreviousPermState,
        removed: bool,
    },
    Noop,
}

#[cfg(any(target_os = "linux", test))]
impl StagedPermissionChange {
    fn commit_with<S>(&mut self, mut sync_dir: S) -> std::result::Result<(), String>
    where
        S: FnMut(&Path) -> std::result::Result<(), String>,
    {
        match self {
            Self::Write { file, .. } => file.commit_with(sync_dir),
            Self::Remove { path, removed, .. } => match fs::remove_file(&*path) {
                Ok(()) => {
                    *removed = true;
                    if let Some(parent) = path.parent() {
                        sync_dir(parent)?;
                    }
                    Ok(())
                }
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
                Err(error) => Err(error.to_string()),
            },
            Self::Noop => Ok(()),
        }
    }

    fn rollback(&self) {
        match self {
            Self::Write { file, previous } if file.matches_target() => match previous {
                PreviousPermState::File(bytes) => {
                    let _ = atomic_write_private(&file.target, bytes);
                }
                PreviousPermState::Absent | PreviousPermState::NonRegular => {
                    if fs::remove_file(&file.target).is_ok()
                        && let Some(parent) = file.target.parent()
                    {
                        let _ = sync_directory(parent);
                    }
                }
            },
            Self::Remove {
                path,
                previous: PreviousPermState::File(bytes),
                removed: true,
            } => {
                let _ = atomic_write_private_if_absent(path, bytes);
            }
            _ => {}
        }
    }
}

#[cfg(any(target_os = "linux", test))]
fn stage_codex_turn_approval_policy_with<F>(
    endpoint: &CodexEndpoint,
    thread_id: &str,
    approval_policy: Option<&str>,
    uid: u32,
    verify_owner: F,
) -> std::result::Result<StagedPermissionChange, String>
where
    F: FnOnce() -> std::result::Result<(u32, String), String>,
{
    if !is_lowercase_uuid(thread_id) {
        return Ok(StagedPermissionChange::Noop);
    }
    let permissions_dir = endpoint.state_dir.join("permissions");
    ensure_private_dir(&permissions_dir, uid)?;
    let path = permissions_dir.join(format!("{thread_id}.json"));
    let previous = snapshot_permission_file(&path)?;
    match approval_policy {
        // An omitted policy leaves the current Codex thread unchanged. Keep the
        // owner-bound record so ACP does not instead use a different host default.
        None => Ok(StagedPermissionChange::Noop),
        Some("") | Some("default") => Ok(StagedPermissionChange::Remove {
            path,
            previous,
            removed: false,
        }),
        Some(policy) if is_supported_approval_policy(policy) => {
            let (pid, start_ticks) = verify_owner()?;
            let payload = json!({
                "protocol": 1,
                "pane": endpoint.pane,
                "pid": pid,
                "start_ticks": start_ticks,
                "thread_id": thread_id,
                "approval_policy": policy,
                "updated_ms": now_ms(),
            });
            let bytes = serde_json::to_vec(&payload).map_err(|e| e.to_string())?;
            Ok(StagedPermissionChange::Write {
                file: StagedPrivateFile::stage(&path, &bytes)?,
                previous,
            })
        }
        Some(_) => Ok(StagedPermissionChange::Noop),
    }
}

#[cfg(any(target_os = "linux", test))]
const CATALOG_LIMIT: usize = 1024 * 1024;

#[cfg(any(target_os = "linux", test))]
fn apply_standalone_human_turn_catalog_bytes(
    raw: &[u8],
    thread_id: &str,
    manual_permission: bool,
) -> std::result::Result<Option<Vec<u8>>, String> {
    if raw.len() > CATALOG_LIMIT {
        return Err("session catalog is full".to_string());
    }
    let mut catalog: Value = serde_json::from_slice(raw).map_err(|e| e.to_string())?;
    let Some(root) = catalog.as_object_mut() else {
        return Ok(None);
    };
    let Some(sessions) = root.get_mut("sessions").and_then(Value::as_array_mut) else {
        return Ok(None);
    };
    let mut changed = false;
    for row in sessions.iter_mut() {
        let Some(obj) = row.as_object_mut() else {
            continue;
        };
        if obj.get("archived").and_then(Value::as_bool) == Some(true)
            || obj.get("provider").and_then(Value::as_str) != Some("codex")
        {
            continue;
        }
        let matches_thread = obj
            .get("reference")
            .and_then(Value::as_object)
            .is_some_and(|r| {
                r.get("kind").and_then(Value::as_str) == Some("id")
                    && r.get("agent").and_then(Value::as_str) == Some("codex")
                    && r.get("value").and_then(Value::as_str) == Some(thread_id)
            });
        if !matches_thread {
            continue;
        }
        let Some(delegation) = obj.get_mut("delegation").and_then(Value::as_object_mut) else {
            break;
        };
        if delegation.get("parent").is_some_and(|p| !p.is_null()) {
            break;
        }
        let policy = delegation.get("policy").and_then(Value::as_str);
        if policy == Some("strict")
            || (matches!(policy, Some("auto" | "isolated_auto")) && manual_permission)
        {
            delegation.insert("policy".to_string(), json!("human_in_the_loop"));
            delegation.remove("inheritedFromParent");
            changed = true;
        }
        break;
    }
    if !changed {
        return Ok(None);
    }
    if let Some(revision) = root.get("revision").and_then(Value::as_u64) {
        root.insert("revision".to_string(), json!(revision + 1));
    }
    root.insert("now_ms".to_string(), json!(now_ms()));
    let bytes = serde_json::to_vec(&catalog).map_err(|e| e.to_string())?;
    if bytes.len() > CATALOG_LIMIT {
        return Err("session catalog is full".to_string());
    }
    Ok(Some(bytes))
}

#[cfg(any(target_os = "linux", test))]
fn observe_codex_proxy_line_with_timeout<F>(
    endpoint: &CodexEndpoint,
    line_bytes: &[u8],
    uid: u32,
    lock_timeout: Duration,
    verify_owner: F,
) -> std::result::Result<(), String>
where
    F: FnOnce() -> std::result::Result<(u32, String), String>,
{
    observe_codex_proxy_line_with_sync(
        endpoint,
        line_bytes,
        uid,
        lock_timeout,
        verify_owner,
        sync_directory,
    )
}

#[cfg(any(target_os = "linux", test))]
fn observe_codex_proxy_line_with_sync<F, S>(
    endpoint: &CodexEndpoint,
    line_bytes: &[u8],
    uid: u32,
    lock_timeout: Duration,
    verify_owner: F,
    mut sync_dir: S,
) -> std::result::Result<(), String>
where
    F: FnOnce() -> std::result::Result<(u32, String), String>,
    S: FnMut(&Path) -> std::result::Result<(), String>,
{
    if line_bytes.is_empty() {
        return Ok(());
    }
    if line_bytes.len() > FRAME_LIMIT {
        return Err("line exceeds limit".to_string());
    }
    let Ok(line) = std::str::from_utf8(line_bytes) else {
        return Ok(());
    };
    if !line.contains("\"turn/start\"") {
        return Ok(());
    }
    let Ok(Value::Object(msg)) = serde_json::from_str::<Value>(line) else {
        return Ok(());
    };
    if msg.get("method").and_then(Value::as_str) != Some("turn/start") {
        return Ok(());
    }
    let Some(params) = msg.get("params").and_then(Value::as_object) else {
        return Ok(());
    };
    let Some(thread_id) = params.get("threadId").and_then(Value::as_str) else {
        return Ok(());
    };
    if !is_lowercase_uuid(thread_id) {
        return Ok(());
    }
    let policy = params.get("approvalPolicy").and_then(Value::as_str);
    let recognized = match policy {
        None | Some("") | Some("default") => true,
        Some(p) => is_supported_approval_policy(p),
    };
    if !recognized {
        return Ok(());
    }
    let explicit_manual = matches!(
        policy,
        Some(p) if is_supported_approval_policy(p) && p != "never"
    );
    let sessions_path = if endpoint.catalog_dir.as_os_str().is_empty() {
        None
    } else {
        let p = endpoint.catalog_dir.join("sessions.json");
        p.exists().then_some(p)
    };
    // Hold `sessions.lock` (when catalog exists) and `permissions.lock` (always, in strict order
    // `sessions.lock` -> `permissions.lock`) across staging, committing, and rollback so all
    // Codex permission writers (Bun UI, Rust UI, ACP) serialize and neither file can widen
    // permissions or clobber concurrent updates on failure.
    let _catalog_lock = if sessions_path.is_some() {
        ensure_private_dir(&endpoint.catalog_dir, uid)?;
        Some(acquire_private_lock(
            &endpoint.catalog_dir.join("sessions.lock"),
            lock_timeout,
            "failed to lock session catalog",
        )?)
    } else {
        None
    };
    ensure_private_dir(&endpoint.state_dir, uid)?;
    let _perm_lock = acquire_private_lock(
        &endpoint.state_dir.join("permissions.lock"),
        lock_timeout,
        "failed to lock codex permissions",
    )?;
    let (previous_raw, next_catalog_bytes) = if let Some(path) = &sessions_path {
        let raw = fs::read(path).map_err(|e| e.to_string())?;
        let next = apply_standalone_human_turn_catalog_bytes(&raw, thread_id, explicit_manual)?;
        (Some(raw), next)
    } else {
        (None, None)
    };
    // Stage permission file BEFORE staging/committing catalog so permissions dir/write failures
    // leave `sessions.json` completely untouched.
    let mut staged_perm =
        stage_codex_turn_approval_policy_with(endpoint, thread_id, policy, uid, verify_owner)?;
    let mut staged_catalog = match (&sessions_path, &next_catalog_bytes) {
        (Some(path), Some(bytes)) => Some(StagedPrivateFile::stage(path, bytes)?),
        _ => None,
    };
    let commit_result = (|| -> std::result::Result<(), String> {
        if let Some(catalog) = staged_catalog.as_mut() {
            catalog.commit_with(&mut sync_dir)?;
        }
        staged_perm.commit_with(&mut sync_dir)
    })();
    if let Err(error) = commit_result {
        staged_perm.rollback();
        if staged_catalog.as_ref().is_some_and(|c| c.matches_target())
            && let (Some(path), Some(raw)) = (&sessions_path, &previous_raw)
        {
            let _ = atomic_write_private(path, raw);
        }
        return Err(error);
    }
    Ok(())
}

#[cfg(any(target_os = "linux", test))]
fn observe_codex_proxy_line_with<F>(
    endpoint: &CodexEndpoint,
    line_bytes: &[u8],
    uid: u32,
    verify_owner: F,
) -> std::result::Result<(), String>
where
    F: FnOnce() -> std::result::Result<(u32, String), String>,
{
    observe_codex_proxy_line_with_timeout(
        endpoint,
        line_bytes,
        uid,
        STANDALONE_LOCK_TIMEOUT,
        verify_owner,
    )
}

#[cfg(target_os = "linux")]
fn observe_codex_proxy_line(
    endpoint: &CodexEndpoint,
    line_bytes: &[u8],
    uid: u32,
) -> std::result::Result<(), String> {
    observe_codex_proxy_line_with(endpoint, line_bytes, uid, || {
        let fresh = read_codex_registry_with(
            &endpoint.state_dir,
            &endpoint.pane,
            uid,
            proc_start_ticks,
            proc_argv,
        )?;
        Ok((fresh.pid, fresh.start_ticks))
    })
}

#[cfg(not(target_os = "linux"))]
fn observe_codex_proxy_line(
    _endpoint: &CodexEndpoint,
    _line_bytes: &[u8],
    _uid: u32,
) -> std::result::Result<(), String> {
    Err("codex proxy observation is unsupported on this platform".to_string())
}

fn encode_masked_frame(opcode: u8, payload: &[u8]) -> std::result::Result<Vec<u8>, String> {
    if payload.len() > FRAME_LIMIT {
        return Err("line exceeds limit".to_string());
    }
    if opcode >= 8 && payload.len() > 125 {
        return Err("invalid control frame".to_string());
    }
    let mut mask = [0u8; 4];
    openssl::rand::rand_bytes(&mut mask).map_err(|_| "random generator failed".to_string())?;
    let header_len = if payload.len() < 126 {
        2
    } else if payload.len() < 65536 {
        4
    } else {
        10
    };
    let mut frame = Vec::with_capacity(header_len + 4 + payload.len());
    frame.push(0x80 | (opcode & 0x0f));
    if payload.len() < 126 {
        frame.push(0x80 | (payload.len() as u8));
    } else if payload.len() < 65536 {
        frame.push(0xfe);
        frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    } else {
        frame.push(0xff);
        frame.extend_from_slice(&(payload.len() as u64).to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (index, byte) in payload.iter().enumerate() {
        frame.push(byte ^ mask[index & 3]);
    }
    Ok(frame)
}

async fn send_masked_frame(
    writer: &Arc<Mutex<OwnedWriteHalf>>,
    opcode: u8,
    payload: &[u8],
) -> std::result::Result<(), String> {
    let frame = encode_masked_frame(opcode, payload)?;
    let mut guard = writer.lock().await;
    guard
        .write_all(&frame)
        .await
        .map_err(|_| "backend disconnected".to_string())?;
    guard
        .flush()
        .await
        .map_err(|_| "backend disconnected".to_string())
}

struct WsReader {
    reader: OwnedReadHalf,
    pending: Vec<u8>,
    offset: usize,
}

impl WsReader {
    fn new(reader: OwnedReadHalf, initial: Vec<u8>) -> Self {
        Self {
            reader,
            pending: initial,
            offset: 0,
        }
    }

    async fn read_into(
        &mut self,
        dst: &mut [u8],
        cancel: &mut watch::Receiver<bool>,
    ) -> std::result::Result<bool, String> {
        let mut filled = 0;
        while filled < dst.len() {
            if *cancel.borrow() {
                return Ok(false);
            }
            let available = self.pending.len() - self.offset;
            if available > 0 {
                let take = available.min(dst.len() - filled);
                dst[filled..filled + take]
                    .copy_from_slice(&self.pending[self.offset..self.offset + take]);
                self.offset += take;
                filled += take;
                if self.offset == self.pending.len() {
                    self.pending.clear();
                    self.offset = 0;
                } else if self.offset > 4096 {
                    self.pending.drain(..self.offset);
                    self.offset = 0;
                }
                continue;
            }
            let read_res = tokio::select! {
                biased;
                changed = cancel.changed() => {
                    if changed.is_err() || *cancel.borrow() {
                        return Ok(false);
                    }
                    continue;
                }
                res = self.reader.read(&mut dst[filled..]) => res,
            };
            let n = read_res.map_err(|_| "backend disconnected".to_string())?;
            if n == 0 {
                return Err("backend disconnected".to_string());
            }
            filled += n;
        }
        Ok(true)
    }
}

async fn ws_connect(socket: &Path) -> std::result::Result<(WsReader, OwnedWriteHalf), String> {
    tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        let mut stream = UnixStream::connect(socket)
            .await
            .map_err(|_| "backend disconnected".to_string())?;
        let mut key_raw = [0u8; 16];
        openssl::rand::rand_bytes(&mut key_raw)
            .map_err(|_| "random generator failed".to_string())?;
        let key = base64::engine::general_purpose::STANDARD.encode(key_raw);
        let request = format!(
            "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
        );
        stream
            .write_all(request.as_bytes())
            .await
            .map_err(|_| "backend disconnected".to_string())?;
        stream
            .flush()
            .await
            .map_err(|_| "backend disconnected".to_string())?;

        let mut buf = Vec::with_capacity(512);
        let mut chunk = [0u8; 1024];
        let header_end = loop {
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                if pos > HANDSHAKE_HEADER_LIMIT {
                    return Err("oversized WebSocket handshake".to_string());
                }
                break pos + 4;
            }
            if buf.len() >= HANDSHAKE_HEADER_LIMIT + 4 {
                return Err("oversized WebSocket handshake".to_string());
            }
            let n = stream
                .read(&mut chunk)
                .await
                .map_err(|_| "backend disconnected".to_string())?;
            if n == 0 {
                return Err("backend disconnected".to_string());
            }
            buf.extend_from_slice(&chunk[..n]);
        };

        let header_bytes = &buf[..header_end];
        if !header_bytes.starts_with(b"HTTP/1.1 101 ") {
            return Err("WebSocket handshake rejected".to_string());
        }
        let header_text: String = header_bytes.iter().map(|&b| b as char).collect();
        let mut fields: HashMap<String, String> = HashMap::new();
        for line in header_text.split("\r\n").skip(1) {
            if let Some((name, value)) = line.split_once(':') {
                fields.insert(name.to_ascii_lowercase(), value.trim().to_string());
            }
        }
        let accept_input = format!("{key}{WS_GUID}");
        let expected = base64::engine::general_purpose::STANDARD
            .encode(openssl::sha::sha1(accept_input.as_bytes()));
        if fields.get("sec-websocket-accept").map(String::as_str) != Some(expected.as_str()) {
            return Err("WebSocket handshake rejected".to_string());
        }
        let leftover = buf[header_end..].to_vec();
        let (read_half, write_half) = stream.into_split();
        Ok((WsReader::new(read_half, leftover), write_half))
    })
    .await
    .map_err(|_| "backend handshake timed out".to_string())?
}

async fn write_wire_chunks<W: AsyncWrite + Unpin>(
    writer: &Arc<Mutex<W>>,
    kind: u8,
    bytes: &[u8],
) -> Result<()> {
    let mut guard = writer.lock().await;
    for chunk in bytes.chunks(wire::FRAME) {
        wire::write(&mut *guard, kind, chunk).await?;
    }
    Ok(())
}

async fn finish_with_error<W: AsyncWrite + Unpin>(
    writer: &Arc<Mutex<W>>,
    message: &str,
) -> Result<()> {
    let line = if message.ends_with('\n') {
        message.to_string()
    } else {
        format!("{message}\n")
    };
    write_wire_chunks(writer, wire::STDERR, line.as_bytes()).await?;
    wire::write(&mut *writer.lock().await, wire::EXIT, &1i32.to_be_bytes()).await
}

async fn finish_ok<W: AsyncWrite + Unpin>(writer: &Arc<Mutex<W>>) -> Result<()> {
    wire::write(&mut *writer.lock().await, wire::EXIT, &0i32.to_be_bytes()).await
}

async fn stop_reader_task(
    cancel_tx: &watch::Sender<bool>,
    task: tokio::task::JoinHandle<std::result::Result<(), ProxyErr>>,
) -> Result<()> {
    let _ = cancel_tx.send(true);
    match task.await {
        Ok(Err(ProxyErr::Wire(err))) => Err(err),
        Ok(Ok(())) | Ok(Err(ProxyErr::Backend(_))) => Ok(()),
        Err(_) => Err(Error::Protocol("proxy reader task failed")),
    }
}

// Every generation talks to the same live owner. Only the owner knows
// when a queued message actually starts running.
pub(super) async fn harness_params(
    config: &Config,
    pane: &str,
    thread: &str,
) -> Result<serde_json::Value> {
    use serde_json::{Value, json};
    if pane.strip_prefix("kite-harness-") != Some(thread) {
        return Ok(Value::Null);
    }
    let Ok(PaneEndpoint::HarnessNdjson { socket, .. }) = resolve_endpoint(pane, config) else {
        return Err(Error::Protocol("managed owner unavailable"));
    };
    tokio::time::timeout(Duration::from_secs(3), async {
        let mut stream = UnixStream::connect(socket).await?;
        super::json_line(
            &mut stream,
            &json!({
                "method":"_kite/standalone-params", "id":1, "params":{"threadId":thread}
            }),
        )
        .await?;
        let mut stream = tokio::io::BufReader::new(stream);
        loop {
            let mut response = super::read_json_bounded(&mut stream, FRAME_LIMIT).await?;
            if response.get("method").is_some() {
                continue; // the owner also broadcasts live updates to attached clients
            }
            if response["id"] != 1 || response.get("result").is_none() {
                return Err(Error::Protocol("invalid owner parameters response"));
            }
            return Ok(response["result"].take());
        }
    })
    .await
    .map_err(|_| Error::Protocol("owner parameters timed out"))?
}

async fn serve_harness_ndjson<R, W>(
    mut input: R,
    writer: Arc<Mutex<W>>,
    socket: PathBuf,
    context: Option<Arc<super::turn_params::Proxy>>,
) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let stream = match UnixStream::connect(&socket).await {
        Ok(stream) => stream,
        Err(error) => return finish_with_error(&writer, &error.to_string()).await,
    };
    let (mut sock_read, mut sock_write) = stream.into_split();
    let (cancel_tx, mut cancel_rx) = watch::channel(false);
    let out_writer = writer.clone();
    let mut read_task = tokio::spawn(async move {
        let mut buf = vec![0u8; wire::FRAME];
        loop {
            if *cancel_rx.borrow() {
                return Ok::<(), ProxyErr>(());
            }
            let read_res = tokio::select! {
                biased;
                changed = cancel_rx.changed() => {
                    if changed.is_err() || *cancel_rx.borrow() {
                        return Ok::<(), ProxyErr>(());
                    }
                    continue;
                }
                res = sock_read.read(&mut buf) => res,
            };
            let n = read_res.map_err(|e| ProxyErr::Backend(e.to_string()))?;
            if n == 0 {
                return Ok::<(), ProxyErr>(());
            }
            // Complete the entire wire frame before observing cancellation.
            wire::write(&mut *out_writer.lock().await, wire::OUTPUT, &buf[..n]).await?;
        }
    });
    let mut write_task = tokio::spawn(async move {
        let mut requests = super::turn_params::ProxyInput::default();
        while let Some((kind, data)) = wire::read(&mut input).await? {
            match kind {
                wire::INPUT => {
                    let data = requests.filter(context.as_deref(), data)?;
                    sock_write
                        .write_all(&data)
                        .await
                        .map_err(|e| ProxyErr::Backend(e.to_string()))?;
                }
                wire::EOF if data.is_empty() => {
                    let _ = sock_write.shutdown().await;
                    return Ok::<InputOutcome, ProxyErr>(InputOutcome::ClientEof);
                }
                _ => return Err(ProxyErr::Wire(Error::Protocol("invalid client frame"))),
            }
        }
        Ok(InputOutcome::ClientClosed)
    });

    tokio::select! {
        read_res = &mut read_task => {
            write_task.abort();
            let _ = write_task.await;
            match read_res {
                Ok(Ok(())) => finish_ok(&writer).await,
                Ok(Err(ProxyErr::Backend(msg))) => finish_with_error(&writer, &msg).await,
                Ok(Err(ProxyErr::Wire(err))) => Err(err),
                Err(_) => Err(Error::Protocol("proxy read task failed")),
            }
        }
        write_res = &mut write_task => {
            match write_res {
                Ok(Ok(InputOutcome::ClientEof)) => {
                    match tokio::time::timeout(CLIENT_EOF_DRAIN_TIMEOUT, &mut read_task).await {
                        Ok(Ok(Err(ProxyErr::Wire(err)))) => return Err(err),
                        Ok(Ok(_)) => {}
                        Ok(Err(_)) => return Err(Error::Protocol("proxy read task failed")),
                        Err(_) => stop_reader_task(&cancel_tx, read_task).await?,
                    }
                    finish_ok(&writer).await
                }
                Ok(Ok(InputOutcome::ClientClosed)) => {
                    stop_reader_task(&cancel_tx, read_task).await?;
                    finish_ok(&writer).await
                }
                Ok(Err(ProxyErr::Backend(msg))) => {
                    stop_reader_task(&cancel_tx, read_task).await?;
                    finish_with_error(&writer, &msg).await
                }
                Ok(Err(ProxyErr::Wire(err))) => {
                    let _ = stop_reader_task(&cancel_tx, read_task).await;
                    Err(err)
                }
                Err(_) => {
                    let _ = stop_reader_task(&cancel_tx, read_task).await;
                    Err(Error::Protocol("proxy write task failed"))
                }
            }
        }
    }
}

async fn serve_codex_websocket<R, W>(
    mut input: R,
    writer: Arc<Mutex<W>>,
    endpoint: CodexEndpoint,
    uid: u32,
    context: Option<Arc<super::turn_params::Proxy>>,
) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let (mut ws_read, sock_write_raw) = match ws_connect(&endpoint.socket).await {
        Ok(pair) => pair,
        Err(msg) => return finish_with_error(&writer, &msg).await,
    };
    let sock_write = Arc::new(Mutex::new(sock_write_raw));
    let (cancel_tx, mut cancel_rx) = watch::channel(false);

    let recv_sock_write = sock_write.clone();
    let output_context = context.clone();
    let mut replies = Vec::new();
    let out_writer = writer.clone();
    let mut receive_task = tokio::spawn(async move {
        let mut message = Vec::new();
        let mut total = 0usize;
        let mut continuing = false;
        loop {
            let mut header = [0u8; 2];
            if !ws_read
                .read_into(&mut header, &mut cancel_rx)
                .await
                .map_err(ProxyErr::Backend)?
            {
                return Ok::<(), ProxyErr>(());
            }
            let a = header[0];
            let b = header[1];
            let opcode = a & 0x0f;
            let fin = (a & 0x80) != 0;
            if (a & 0x70) != 0 || (b & 0x80) != 0 {
                return Err(ProxyErr::Backend("invalid server WebSocket frame".into()));
            }
            let size: usize = match b & 0x7f {
                126 => {
                    let mut ext = [0u8; 2];
                    if !ws_read
                        .read_into(&mut ext, &mut cancel_rx)
                        .await
                        .map_err(ProxyErr::Backend)?
                    {
                        return Ok::<(), ProxyErr>(());
                    }
                    u16::from_be_bytes(ext) as usize
                }
                127 => {
                    let mut ext = [0u8; 8];
                    if !ws_read
                        .read_into(&mut ext, &mut cancel_rx)
                        .await
                        .map_err(ProxyErr::Backend)?
                    {
                        return Ok::<(), ProxyErr>(());
                    }
                    let big = u64::from_be_bytes(ext);
                    if big > FRAME_LIMIT as u64 {
                        return Err(ProxyErr::Backend("oversized backend frame".into()));
                    }
                    big as usize
                }
                n => n as usize,
            };
            if size > FRAME_LIMIT || total.saturating_add(size) > FRAME_LIMIT {
                return Err(ProxyErr::Backend("oversized backend frame".into()));
            }
            if opcode >= 8 && (!fin || size > 125) {
                return Err(ProxyErr::Backend("invalid control frame".into()));
            }
            let mut data = vec![0u8; size];
            if size > 0
                && !ws_read
                    .read_into(&mut data, &mut cancel_rx)
                    .await
                    .map_err(ProxyErr::Backend)?
            {
                return Ok::<(), ProxyErr>(());
            }
            match opcode {
                8 => {
                    let close_len = data.len().min(125);
                    let _ = send_masked_frame(&recv_sock_write, 8, &data[..close_len]).await;
                    return Ok::<(), ProxyErr>(());
                }
                9 => {
                    send_masked_frame(&recv_sock_write, 10, &data)
                        .await
                        .map_err(ProxyErr::Backend)?;
                }
                10 => {}
                0 | 1 => {
                    if (opcode == 0) != continuing {
                        return Err(ProxyErr::Backend("unexpected backend frame".into()));
                    }
                    message.extend_from_slice(&data);
                    total += data.len();
                    continuing = !fin;
                    if fin {
                        if message.contains(&b'\n') {
                            return Err(ProxyErr::Backend("invalid JSONL frame".into()));
                        }
                        message.push(b'\n');
                        if let Some(ctx) = &output_context {
                            ctx.output(&mut replies, &message)?;
                        }
                        // Complete all wire chunks atomically before observing cancellation.
                        write_wire_chunks(&out_writer, wire::OUTPUT, &message).await?;
                        message.clear();
                        total = 0;
                    }
                }
                _ => return Err(ProxyErr::Backend("unexpected backend frame".into())),
            }
        }
    });

    let send_sock_write = sock_write.clone();
    let mut input_task = tokio::spawn(async move {
        let mut requests = super::turn_params::ProxyInput::default();
        let mut pending = Vec::new();
        while let Some((kind, data)) = wire::read(&mut input).await? {
            match kind {
                wire::INPUT => {
                    let data = requests.filter(context.as_deref(), data)?;
                    pending.extend_from_slice(&data);
                    while let Some(nl) = pending.iter().position(|&b| b == b'\n') {
                        if nl > FRAME_LIMIT {
                            return Err(ProxyErr::Backend("line exceeds limit".into()));
                        }
                        if pending[..nl].windows(12).any(|w| w == b"\"turn/start\"") {
                            let ep = endpoint.clone();
                            let line = pending[..nl].to_vec();
                            tokio::task::spawn_blocking(move || {
                                observe_codex_proxy_line(&ep, &line, uid)
                            })
                            .await
                            .map_err(|_| ProxyErr::Backend("proxy observation task failed".into()))?
                            .map_err(ProxyErr::Backend)?;
                        }
                        send_masked_frame(&send_sock_write, 1, &pending[..nl])
                            .await
                            .map_err(ProxyErr::Backend)?;
                        pending.drain(..=nl);
                    }
                    if pending.len() > FRAME_LIMIT {
                        return Err(ProxyErr::Backend("line exceeds limit".into()));
                    }
                }
                wire::EOF if data.is_empty() => {
                    if !pending.is_empty() || requests.incomplete() {
                        return Err(ProxyErr::Backend("incomplete JSONL record".into()));
                    }
                    send_masked_frame(&send_sock_write, 8, &[])
                        .await
                        .map_err(ProxyErr::Backend)?;
                    let _ = send_sock_write.lock().await.shutdown().await;
                    return Ok::<InputOutcome, ProxyErr>(InputOutcome::ClientEof);
                }
                _ => return Err(ProxyErr::Wire(Error::Protocol("invalid client frame"))),
            }
        }
        Ok(InputOutcome::ClientClosed)
    });

    tokio::select! {
        recv_res = &mut receive_task => {
            input_task.abort();
            let _ = input_task.await;
            match recv_res {
                Ok(Ok(())) => finish_ok(&writer).await,
                Ok(Err(ProxyErr::Backend(msg))) => finish_with_error(&writer, &msg).await,
                Ok(Err(ProxyErr::Wire(err))) => Err(err),
                Err(_) => Err(Error::Protocol("proxy receive task failed")),
            }
        }
        input_res = &mut input_task => {
            match input_res {
                Ok(Ok(InputOutcome::ClientEof)) => {
                    match tokio::time::timeout(CLIENT_EOF_DRAIN_TIMEOUT, &mut receive_task).await {
                        Ok(Ok(Err(ProxyErr::Wire(err)))) => return Err(err),
                        Ok(Ok(_)) => {}
                        Ok(Err(_)) => return Err(Error::Protocol("proxy receive task failed")),
                        Err(_) => {
                            let _ = sock_write.lock().await.shutdown().await;
                            stop_reader_task(&cancel_tx, receive_task).await?;
                        }
                    }
                    finish_ok(&writer).await
                }
                Ok(Ok(InputOutcome::ClientClosed)) => {
                    let _ = sock_write.lock().await.shutdown().await;
                    stop_reader_task(&cancel_tx, receive_task).await?;
                    finish_ok(&writer).await
                }
                Ok(Err(ProxyErr::Backend(msg))) => {
                    let _ = sock_write.lock().await.shutdown().await;
                    stop_reader_task(&cancel_tx, receive_task).await?;
                    finish_with_error(&writer, &msg).await
                }
                Ok(Err(ProxyErr::Wire(err))) => {
                    let _ = sock_write.lock().await.shutdown().await;
                    let _ = stop_reader_task(&cancel_tx, receive_task).await;
                    Err(err)
                }
                Err(_) => {
                    let _ = sock_write.lock().await.shutdown().await;
                    let _ = stop_reader_task(&cancel_tx, receive_task).await;
                    Err(Error::Protocol("proxy input task failed"))
                }
            }
        }
    }
}

pub(super) async fn serve<R, W>(
    input: R,
    output: W,
    pane: &str,
    config: &Config,
    context: Option<Arc<super::turn_params::Proxy>>,
) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let writer = Arc::new(Mutex::new(output));
    let home = match home_dir(config) {
        Ok(home) => home,
        Err(msg) => return finish_with_error(&writer, &msg).await,
    };
    let uid = match current_uid(&home) {
        Ok(uid) => uid,
        Err(msg) => return finish_with_error(&writer, &msg).await,
    };
    let endpoint = match resolve_endpoint(pane, config) {
        Ok(endpoint) => endpoint,
        Err(msg) => return finish_with_error(&writer, &msg).await,
    };
    match endpoint {
        PaneEndpoint::HarnessNdjson { socket, .. } => {
            serve_harness_ndjson(input, writer, socket, context).await
        }
        PaneEndpoint::CodexWebSocket(codex) => {
            serve_codex_websocket(input, writer, codex, uid, context).await
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use tokio::net::UnixListener;

    fn short_tempdir() -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix("kp-")
            .tempdir_in("/tmp")
            .unwrap_or_else(|_| tempfile::tempdir().unwrap())
    }

    fn make_private_dir(path: &Path) {
        fs::create_dir_all(path).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }

    #[test]
    fn codex_omitted_approval_keeps_the_verified_thread_record_until_explicit_reset() {
        let dir = short_tempdir();
        let uid = fs::metadata(dir.path()).unwrap().uid();
        let endpoint = CodexEndpoint {
            pane: "hc:term1".into(),
            socket: dir.path().join("owner.sock"),
            pid: 42,
            start_ticks: "123".into(),
            state_dir: dir.path().join("state"),
            catalog_dir: PathBuf::new(),
        };
        let thread = "11111111-2222-3333-4444-555555555555";
        let path = endpoint
            .state_dir
            .join("permissions")
            .join(format!("{thread}.json"));
        let send = |policy: Option<&str>| {
            let mut row = json!({"method":"turn/start","params":{"threadId":thread}});
            if let Some(policy) = policy {
                row["params"]["approvalPolicy"] = json!(policy);
            }
            observe_codex_proxy_line_with(
                &endpoint,
                &serde_json::to_vec(&row).unwrap(),
                uid,
                || Ok((42, "123".into())),
            )
            .unwrap();
        };
        for policy in ["never", "on-request"] {
            send(Some(policy));
            let saved = fs::read(&path).unwrap();
            send(None);
            assert_eq!(fs::read(&path).unwrap(), saved);
        }
        send(Some("default"));
        assert!(!path.exists());
    }

    fn bind_private_socket(path: &Path) -> UnixListener {
        let listener = UnixListener::bind(path).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
        listener
    }

    fn test_uid(dir: &Path) -> u32 {
        current_uid(dir).unwrap()
    }

    fn server_frame(fin: bool, opcode: u8, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        out.push((if fin { 0x80 } else { 0 }) | (opcode & 0x0f));
        if payload.len() < 126 {
            out.push(payload.len() as u8);
        } else if payload.len() < 65536 {
            out.push(126);
            out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        } else {
            out.push(127);
            out.extend_from_slice(&(payload.len() as u64).to_be_bytes());
        }
        out.extend_from_slice(payload);
        out
    }

    async fn read_client_ws_frame(stream: &mut UnixStream) -> (u8, Vec<u8>) {
        let mut hdr = [0u8; 2];
        stream.read_exact(&mut hdr).await.unwrap();
        assert_ne!(hdr[1] & 0x80, 0, "client frame must be masked");
        let opcode = hdr[0] & 0x0f;
        let len: usize = match hdr[1] & 0x7f {
            126 => {
                let mut ext = [0u8; 2];
                stream.read_exact(&mut ext).await.unwrap();
                u16::from_be_bytes(ext) as usize
            }
            127 => {
                let mut ext = [0u8; 8];
                stream.read_exact(&mut ext).await.unwrap();
                u64::from_be_bytes(ext) as usize
            }
            n => n as usize,
        };
        let mut mask = [0u8; 4];
        stream.read_exact(&mut mask).await.unwrap();
        let mut payload = vec![0u8; len];
        stream.read_exact(&mut payload).await.unwrap();
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= mask[i & 3];
        }
        (opcode, payload)
    }

    async fn accept_ws_handshake(stream: &mut UnixStream) {
        let mut buf = Vec::new();
        let mut tmp = [0u8; 256];
        loop {
            let n = stream.read(&mut tmp).await.unwrap();
            assert!(n > 0);
            buf.extend_from_slice(&tmp[..n]);
            if buf.windows(4).any(|w| w == b"\r\n\r\n") {
                break;
            }
        }
        let req = String::from_utf8_lossy(&buf);
        let key = req
            .lines()
            .find_map(|line| {
                let (k, v) = line.split_once(':')?;
                k.eq_ignore_ascii_case("sec-websocket-key")
                    .then(|| v.trim().to_string())
            })
            .expect("missing Sec-WebSocket-Key");
        let accept = base64::engine::general_purpose::STANDARD
            .encode(openssl::sha::sha1(format!("{key}{WS_GUID}").as_bytes()));
        let response = format!(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
        );
        stream.write_all(response.as_bytes()).await.unwrap();
    }

    #[test]
    fn pane_and_registry_key_match_ts_parity() {
        assert!(is_harness_pane(
            "kite-harness-11111111-2222-3333-4444-555555555555"
        ));
        assert!(!is_harness_pane(
            "kite-harness-11111111-2222-3333-4444-55555555555A"
        ));
        assert!(is_valid_codex_pane("hc:term_1-a"));
        assert!(is_valid_codex_pane(
            "codex:11111111-2222-3333-4444-555555555555"
        ));
        assert!(!is_valid_codex_pane("hc:-bad"));
        assert!(!is_valid_codex_pane("../escape"));
        assert_eq!(registry_key("hc:t1").len(), 20);
        // Exact SHA-256 prefix of "hc:t1"
        assert_eq!(
            registry_key("hc:t1"),
            hex::encode(openssl::sha::sha256(b"hc:t1"))[..20]
        );
    }

    #[tokio::test]
    async fn require_private_socket_enforces_mode_parent_and_single_symlink_hop() {
        let root = short_tempdir();
        let private = root.path().join("priv");
        make_private_dir(&private);
        let uid = test_uid(root.path());

        let sock = private.join("owner.sock");
        let _listener = bind_private_socket(&sock);
        assert!(require_private_socket(&sock, uid).is_ok());

        // Single owned symlink hop (macOS Codex alias) is permitted.
        let alias = private.join("alias.sock");
        symlink("owner.sock", &alias).unwrap();
        assert!(require_private_socket(&alias, uid).is_ok());

        // Chained symlinks (2 hops) are rejected.
        let chain = private.join("chain.sock");
        symlink("alias.sock", &chain).unwrap();
        assert!(require_private_socket(&chain, uid).is_err());

        // Group/world-accessible socket (0644) is rejected.
        fs::set_permissions(&sock, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(require_private_socket(&sock, uid).is_err());
        fs::set_permissions(&sock, fs::Permissions::from_mode(0o600)).unwrap();

        // Loose parent directory (0755) is rejected.
        fs::set_permissions(&private, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(require_private_socket(&sock, uid).is_err());
    }

    #[tokio::test]
    async fn harness_ndjson_bridges_stream_and_exits_cleanly_while_client_stdin_open() {
        let root = short_tempdir();
        let thread = "11111111-2222-3333-4444-555555555555";
        let harness_root = root.path().join("harnesses");
        let thread_dir = harness_root.join(thread);
        make_private_dir(&harness_root);
        make_private_dir(&thread_dir);
        let sock = thread_dir.join("owner.sock");
        let listener = bind_private_socket(&sock);

        let server = tokio::spawn(async move {
            let (mut conn, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 64];
            let n = conn.read(&mut buf).await.unwrap();
            assert_eq!(&buf[..n], b"{\"id\":1}\n");
            conn.write_all(b"{\"id\":1,\"ok\":true}\n").await.unwrap();
            // Upstream closes immediately while client stdin remains open.
            drop(conn);
        });

        let (mut client_in, server_in) = tokio::io::duplex(4096);
        let (server_out, mut client_out) = tokio::io::duplex(4096);
        let mut env = std::collections::BTreeMap::new();
        env.insert("HOME".into(), root.path().to_string_lossy().into_owned());
        env.insert(
            "KITE_HARNESS_STATE_DIR".into(),
            harness_root.to_string_lossy().into_owned(),
        );
        let config = Config {
            configuration_version: 1,
            node_id: "proxy-test".into(),
            machine: "proxy-host".into(),
            socket: root.path().join("host.sock"),
            backend: root.path().join("host.js"),
            terminal_path: PathBuf::from("none"),
            bun: PathBuf::from("/nonexistent/bun"),
            systemctl: PathBuf::from("/bin/true"),
            launchctl: None,
            agent_memory_limit_bytes: crate::resources::default_agent_memory_limit(),
            source_path: None,
            push_service_account: None,
            services: vec![],
            sunshine: None,
            environment: env,
        };

        let wake = Arc::new(tokio::sync::Notify::new());
        let pane = format!("kite-harness-{thread}");
        let proxy_task = tokio::spawn(async move {
            serve(
                server_in,
                server_out,
                &pane,
                &config,
                Some(super::super::turn_params::Turns::default().open("test", wake)),
            )
            .await
        });

        // Send input but intentionally keep `client_in` open (no wire::EOF).
        wire::write(&mut client_in, wire::INPUT, b"{\"id\":1}\n")
            .await
            .unwrap();

        let (kind, out) = wire::read(&mut client_out).await.unwrap().unwrap();
        assert_eq!(kind, wire::OUTPUT);
        assert_eq!(out, b"{\"id\":1,\"ok\":true}\n");
        let (kind, exit) = wire::read(&mut client_out).await.unwrap().unwrap();
        assert_eq!(kind, wire::EXIT);
        assert_eq!(exit, 0i32.to_be_bytes());

        proxy_task.await.unwrap().unwrap();
        server.await.unwrap();
        drop(client_in);
    }

    #[tokio::test]
    async fn codex_websocket_handles_fragments_ping_close_and_sideband() {
        let root = short_tempdir();
        let state_dir = root.path().join("codex");
        make_private_dir(&state_dir);
        let sock = state_dir.join("codex-test.sock");
        let listener = bind_private_socket(&sock);
        let uid = test_uid(root.path());
        let thread = "55555555-6666-4777-8888-999999999999";
        let pane = "hc:term1".to_string();
        let endpoint = CodexEndpoint {
            pane: pane.clone(),
            socket: sock.clone(),
            pid: std::process::id(),
            start_ticks: "12345".into(),
            state_dir: state_dir.clone(),
            catalog_dir: PathBuf::new(),
        };

        let server = tokio::spawn(async move {
            let (mut conn, _) = listener.accept().await.unwrap();
            accept_ws_handshake(&mut conn).await;
            let (op, payload) = read_client_ws_frame(&mut conn).await;
            assert_eq!(op, 1);
            assert!(std::str::from_utf8(&payload).unwrap().contains("ping-req"));
            // Send Ping; verify client echoes Pong with identical payload.
            conn.write_all(&server_frame(true, 9, b"hb")).await.unwrap();
            let (pong_op, pong_payload) = read_client_ws_frame(&mut conn).await;
            assert_eq!(pong_op, 10);
            assert_eq!(pong_payload, b"hb");
            // Send fragmented text response across 2 frames + Close frame.
            conn.write_all(&server_frame(false, 1, b"{\"result\":"))
                .await
                .unwrap();
            conn.write_all(&server_frame(true, 0, b"\"ok\"}"))
                .await
                .unwrap();
            conn.write_all(&server_frame(true, 8, &1000u16.to_be_bytes()))
                .await
                .unwrap();
            let (close_op, close_payload) = read_client_ws_frame(&mut conn).await;
            assert_eq!(close_op, 8);
            assert_eq!(close_payload, 1000u16.to_be_bytes());
        });

        let (mut client_in, server_in) = tokio::io::duplex(4096);
        let (server_out, mut client_out) = tokio::io::duplex(4096);
        let writer = Arc::new(Mutex::new(server_out));
        let proxy_task = tokio::spawn(async move {
            serve_codex_websocket(server_in, writer, endpoint, uid, None).await
        });

        wire::write(&mut client_in, wire::INPUT, b"{\"method\":\"ping-req\"}\n")
            .await
            .unwrap();
        let (kind, out) = wire::read(&mut client_out).await.unwrap().unwrap();
        assert_eq!(kind, wire::OUTPUT);
        assert_eq!(out, b"{\"result\":\"ok\"}\n");
        let (kind, exit) = wire::read(&mut client_out).await.unwrap().unwrap();
        assert_eq!(kind, wire::EXIT);
        assert_eq!(exit, 0i32.to_be_bytes());

        proxy_task.await.unwrap().unwrap();
        server.await.unwrap();

        // Also test sideband policy writer/remover independently of /proc.
        let catalog_dir = root.path().join("share-kite");
        make_private_dir(&catalog_dir);
        let child_thread = "66666666-6666-4777-8888-999999999999";
        let sessions_path = catalog_dir.join("sessions.json");
        atomic_write_private(
            &sessions_path,
            &serde_json::to_vec(&json!({
                "version": 1,
                "revision": 3,
                "sessions": [
                    {
                        "id": "a".repeat(32),
                        "provider": "codex",
                        "title": "Standalone strict",
                        "reference": { "source": "kite:codex", "agent": "codex", "kind": "id", "value": thread },
                        "delegation": { "policy": "strict" }
                    },
                    {
                        "id": "b".repeat(32),
                        "provider": "codex",
                        "title": "Child strict",
                        "reference": { "source": "kite:codex", "agent": "codex", "kind": "id", "value": child_thread },
                        "delegation": {
                            "parent": { "machine": "mini", "sessionId": "c".repeat(32) },
                            "policy": "strict"
                        }
                    }
                ]
            }))
            .unwrap(),
        )
        .unwrap();
        let sideband_ep = CodexEndpoint {
            pane: pane.clone(),
            socket: sock,
            pid: 4242,
            start_ticks: "987654".into(),
            state_dir: state_dir.clone(),
            catalog_dir: catalog_dir.clone(),
        };
        let start_line = format!(
            "{{\"method\":\"turn/start\",\"params\":{{\"threadId\":\"{thread}\",\"approvalPolicy\":\"on-request\"}}}}"
        );
        observe_codex_proxy_line_with(&sideband_ep, start_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        let perm_file = state_dir.join("permissions").join(format!("{thread}.json"));
        let saved: Value = serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
        assert_eq!(saved["protocol"], 1);
        assert_eq!(saved["pane"], "hc:term1");
        assert_eq!(saved["pid"], 4242);
        assert_eq!(saved["start_ticks"], "987654");
        assert_eq!(saved["thread_id"], thread);
        assert_eq!(saved["approval_policy"], "on-request");
        assert_eq!(fs::metadata(&perm_file).unwrap().mode() & 0o777, 0o600);
        // Standalone strict promoted to human_in_the_loop on human UI turn.
        let catalog_after: Value =
            serde_json::from_slice(&fs::read(&sessions_path).unwrap()).unwrap();
        assert_eq!(catalog_after["revision"], 4);
        assert_eq!(
            catalog_after["sessions"][0]["delegation"]["policy"],
            "human_in_the_loop"
        );
        // Delegated child strict must NEVER be unlocked by standalone reconciliation.
        let child_line = format!(
            "{{\"method\":\"turn/start\",\"params\":{{\"threadId\":\"{child_thread}\",\"approvalPolicy\":\"never\"}}}}"
        );
        observe_codex_proxy_line_with(&sideband_ep, child_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        let catalog_child: Value =
            serde_json::from_slice(&fs::read(&sessions_path).unwrap()).unwrap();
        assert_eq!(
            catalog_child["sessions"][1]["delegation"]["policy"],
            "strict"
        );
        // Standalone auto must NOT be downgraded by omitted/default approvalPolicy.
        let mut auto_catalog = catalog_child;
        auto_catalog["sessions"][0]["delegation"] = json!({
            "policy": "auto",
            "inheritedFromParent": true,
            "spawnedBy": { "machine": "mini", "sessionId": "d".repeat(32) }
        });
        fs::write(&sessions_path, serde_json::to_vec(&auto_catalog).unwrap()).unwrap();
        let default_line =
            format!("{{\"method\":\"turn/start\",\"params\":{{\"threadId\":\"{thread}\"}}}}");
        observe_codex_proxy_line_with(&sideband_ep, default_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        let catalog_kept: Value =
            serde_json::from_slice(&fs::read(&sessions_path).unwrap()).unwrap();
        assert_eq!(catalog_kept["sessions"][0]["delegation"]["policy"], "auto");
        assert_eq!(
            fs::read(&perm_file).unwrap(),
            serde_json::to_vec(&saved).unwrap()
        );
        assert_eq!(
            catalog_kept["sessions"][0]["delegation"]["inheritedFromParent"],
            true
        );
        // B-1 regression: >256 KiB (320 KiB) turn/start below 2 MiB FRAME_LIMIT MUST still
        // record approvalPolicy and downgrade standalone auto -> human_in_the_loop.
        let large_prompt = "x".repeat(320 * 1024);
        let large_line = format!(
            "{{\"method\":\"turn/start\",\"params\":{{\"threadId\":\"{thread}\",\"approvalPolicy\":\"on-request\",\"input\":[{{\"type\":\"text\",\"text\":\"{large_prompt}\"}}]}}}}"
        );
        assert!(large_line.len() > 256 * 1024 && large_line.len() < FRAME_LIMIT);
        observe_codex_proxy_line_with(&sideband_ep, large_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        let catalog_downgraded: Value =
            serde_json::from_slice(&fs::read(&sessions_path).unwrap()).unwrap();
        assert_eq!(
            catalog_downgraded["sessions"][0]["delegation"]["policy"],
            "human_in_the_loop"
        );
        assert!(
            catalog_downgraded["sessions"][0]["delegation"]
                .get("inheritedFromParent")
                .is_none()
        );
        // B-2 regression: catalog lock contention MUST fail closed, return Err,
        // and NEVER overwrite an existing "on-request" per-turn policy with "never".
        fs::write(
            &sessions_path,
            serde_json::to_vec(&catalog_downgraded).unwrap(),
        )
        .unwrap();
        let saved_before: Value = serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
        assert_eq!(saved_before["approval_policy"], "on-request");
        let never_line = format!(
            "{{\"method\":\"turn/start\",\"params\":{{\"threadId\":\"{thread}\",\"approvalPolicy\":\"never\"}}}}"
        );
        let held_lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(catalog_dir.join("sessions.lock"))
            .unwrap();
        held_lock.try_lock().unwrap();
        let err = observe_codex_proxy_line_with_timeout(
            &sideband_ep,
            never_line.as_bytes(),
            uid,
            Duration::from_millis(60),
            || Ok((4242, "987654".into())),
        )
        .unwrap_err();
        assert!(err.contains("failed to lock session catalog"));
        let saved_after: Value = serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
        assert_eq!(saved_after["approval_policy"], "on-request");
        drop(held_lock);

        // Round 3 B-2 reverse-failure regression (prepare phase): on a standalone `strict`
        // session, if `permissions` dir cannot be created/used (blocked by a regular file),
        // observation MUST fail closed and leave `sessions.json` untouched at `strict`.
        let mut strict_catalog = catalog_downgraded.clone();
        strict_catalog["revision"] = json!(10);
        strict_catalog["sessions"][0]["delegation"] = json!({ "policy": "strict" });
        fs::write(&sessions_path, serde_json::to_vec(&strict_catalog).unwrap()).unwrap();
        let blocked_state_dir = root.path().join("codex-blocked-perms");
        make_private_dir(&blocked_state_dir);
        fs::write(blocked_state_dir.join("permissions"), b"not-a-dir").unwrap();
        let blocked_ep = CodexEndpoint {
            pane: pane.clone(),
            socket: sideband_ep.socket.clone(),
            pid: 4242,
            start_ticks: "987654".into(),
            state_dir: blocked_state_dir,
            catalog_dir: catalog_dir.clone(),
        };
        assert!(
            observe_codex_proxy_line_with(&blocked_ep, start_line.as_bytes(), uid, || {
                Ok((4242, "987654".into()))
            })
            .is_err()
        );
        assert!(
            observe_codex_proxy_line_with(&blocked_ep, never_line.as_bytes(), uid, || {
                Ok((4242, "987654".into()))
            })
            .is_err()
        );
        let strict_unchanged: Value =
            serde_json::from_slice(&fs::read(&sessions_path).unwrap()).unwrap();
        assert_eq!(strict_unchanged["revision"], 10);
        assert_eq!(
            strict_unchanged["sessions"][0]["delegation"]["policy"],
            "strict"
        );

        // Round 3 B-2 reverse-failure regression (commit phase rollback): when target
        // `permissions/<thread>.json` is a directory so rename fails after catalog commit,
        // `sessions.json` MUST be rolled back to `strict` before releasing `sessions.lock`.
        let rollback_state_dir = root.path().join("codex-rollback-perms");
        make_private_dir(&rollback_state_dir);
        let rollback_perms_dir = rollback_state_dir.join("permissions");
        make_private_dir(&rollback_perms_dir);
        fs::create_dir(rollback_perms_dir.join(format!("{thread}.json"))).unwrap();
        let rollback_ep = CodexEndpoint {
            pane: pane.clone(),
            socket: sideband_ep.socket.clone(),
            pid: 4242,
            start_ticks: "987654".into(),
            state_dir: rollback_state_dir,
            catalog_dir: catalog_dir.clone(),
        };
        assert!(
            observe_codex_proxy_line_with(&rollback_ep, start_line.as_bytes(), uid, || {
                Ok((4242, "987654".into()))
            })
            .is_err()
        );
        let strict_rolled_back: Value =
            serde_json::from_slice(&fs::read(&sessions_path).unwrap()).unwrap();
        assert_eq!(strict_rolled_back["revision"], 10);
        assert_eq!(
            strict_rolled_back["sessions"][0]["delegation"]["policy"],
            "strict"
        );

        // Round 4 B-2 post-rename dir-fsync failure regression:
        // (1) Existing `on-request` on `human_in_the_loop` session + `never` turn where rename
        //     succeeds and parent dir fsync fails MUST roll back `perm_file` to `on-request`.
        let mut hitl_catalog = catalog_downgraded.clone();
        hitl_catalog["revision"] = json!(11);
        hitl_catalog["sessions"][0]["delegation"] = json!({ "policy": "human_in_the_loop" });
        fs::write(&sessions_path, serde_json::to_vec(&hitl_catalog).unwrap()).unwrap();
        observe_codex_proxy_line_with(&sideband_ep, start_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        let perm_dir = state_dir.join("permissions");
        let mut saw_never_on_disk = false;
        let sync_err = observe_codex_proxy_line_with_sync(
            &sideband_ep,
            never_line.as_bytes(),
            uid,
            Duration::from_secs(1),
            || Ok((4242, "987654".into())),
            |dir| {
                if dir == perm_dir {
                    let mid: Value =
                        serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
                    saw_never_on_disk = mid["approval_policy"] == "never";
                    Err("simulated permissions dir fsync failure".to_string())
                } else {
                    sync_directory(dir)
                }
            },
        )
        .unwrap_err();
        assert!(saw_never_on_disk);
        assert!(sync_err.contains("simulated permissions dir fsync failure"));
        let restored_perm: Value = serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
        assert_eq!(restored_perm["approval_policy"], "on-request");

        // (2) Existing `on-request` + `"default"` (Remove) where unlink succeeds and parent dir
        //     fsync fails MUST restore `on-request`.
        let reset_sync_line = format!(
            "{{\"method\":\"turn/start\",\"params\":{{\"threadId\":\"{thread}\",\"approvalPolicy\":\"default\"}}}}"
        );
        let mut saw_removed_on_disk = false;
        assert!(
            observe_codex_proxy_line_with_sync(
                &sideband_ep,
                reset_sync_line.as_bytes(),
                uid,
                Duration::from_secs(1),
                || Ok((4242, "987654".into())),
                |dir| {
                    if dir == perm_dir {
                        saw_removed_on_disk = !perm_file.exists();
                        Err("simulated remove dir fsync failure".to_string())
                    } else {
                        sync_directory(dir)
                    }
                },
            )
            .is_err()
        );
        assert!(saw_removed_on_disk);
        let restored_after_remove: Value =
            serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
        assert_eq!(restored_after_remove["approval_policy"], "on-request");

        // (3) Absent perm file + `strict` catalog + `never` turn where both catalog & perm rename
        //     succeed and perm dir fsync fails MUST remove the new `never` file AND roll back
        //     `sessions.json` to `strict` with unchanged revision.
        fs::remove_file(&perm_file).unwrap();
        fs::write(&sessions_path, serde_json::to_vec(&strict_catalog).unwrap()).unwrap();
        let mut saw_strict_unlocked_and_never = false;
        assert!(
            observe_codex_proxy_line_with_sync(
                &sideband_ep,
                never_line.as_bytes(),
                uid,
                Duration::from_secs(1),
                || Ok((4242, "987654".into())),
                |dir| {
                    if dir == perm_dir {
                        let mid_perm: Value =
                            serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
                        let mid_cat: Value =
                            serde_json::from_slice(&fs::read(&sessions_path).unwrap()).unwrap();
                        saw_strict_unlocked_and_never = mid_perm["approval_policy"] == "never"
                            && mid_cat["sessions"][0]["delegation"]["policy"]
                                == "human_in_the_loop";
                        Err("simulated strict+perm dir fsync failure".to_string())
                    } else {
                        sync_directory(dir)
                    }
                },
            )
            .is_err()
        );
        assert!(saw_strict_unlocked_and_never);
        assert!(!perm_file.exists());
        let strict_after_sync_fail: Value =
            serde_json::from_slice(&fs::read(&sessions_path).unwrap()).unwrap();
        assert_eq!(strict_after_sync_fail["revision"], 10);
        assert_eq!(
            strict_after_sync_fail["sessions"][0]["delegation"]["policy"],
            "strict"
        );

        // Round 5 B-2 concurrency & CAS rollback regressions:
        // (1) `permissions.lock` is ALWAYS acquired, both with `sessions.json` present and when
        //     `catalog_dir` is empty / no `sessions.json`.
        fs::write(&sessions_path, serde_json::to_vec(&hitl_catalog).unwrap()).unwrap();
        observe_codex_proxy_line_with(&sideband_ep, start_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        let held_perm_lock = acquire_private_lock(
            &state_dir.join("permissions.lock"),
            Duration::from_secs(1),
            "test perm lock",
        )
        .unwrap();
        let perm_lock_err = observe_codex_proxy_line_with_timeout(
            &sideband_ep,
            never_line.as_bytes(),
            uid,
            Duration::from_millis(60),
            || Ok((4242, "987654".into())),
        )
        .unwrap_err();
        assert!(perm_lock_err.contains("failed to lock codex permissions"));
        let no_catalog_ep = CodexEndpoint {
            pane: pane.clone(),
            socket: sideband_ep.socket.clone(),
            pid: 4242,
            start_ticks: "987654".into(),
            state_dir: state_dir.clone(),
            catalog_dir: PathBuf::new(),
        };
        let no_catalog_lock_err = observe_codex_proxy_line_with_timeout(
            &no_catalog_ep,
            never_line.as_bytes(),
            uid,
            Duration::from_millis(60),
            || Ok((4242, "987654".into())),
        )
        .unwrap_err();
        assert!(no_catalog_lock_err.contains("failed to lock codex permissions"));
        drop(held_perm_lock);

        // (2) Round 5 exact interleaving (Write rollback CAS vs concurrent delete):
        //     existing `never` -> UI writes `on-request`, concurrent update deletes perm file
        //     before `sync_dir` fails -> rollback MUST NOT resurrect stale `never`.
        observe_codex_proxy_line_with(&sideband_ep, never_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        assert!(
            observe_codex_proxy_line_with_sync(
                &sideband_ep,
                start_line.as_bytes(),
                uid,
                Duration::from_secs(1),
                || Ok((4242, "987654".into())),
                |dir| {
                    if dir == perm_dir {
                        let mid: Value =
                            serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
                        assert_eq!(mid["approval_policy"], "on-request");
                        fs::remove_file(&perm_file).unwrap();
                        Err("simulated concurrent delete before sync error".to_string())
                    } else {
                        sync_directory(dir)
                    }
                },
            )
            .is_err()
        );
        assert!(!perm_file.exists());

        // (3) Write rollback CAS vs concurrent replacement: existing `never` -> UI writes
        //     `on-request`, concurrent update replaces perm file with `untrusted` before
        //     `sync_dir` fails -> rollback MUST preserve `untrusted`.
        observe_codex_proxy_line_with(&sideband_ep, never_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        assert!(
            observe_codex_proxy_line_with_sync(
                &sideband_ep,
                start_line.as_bytes(),
                uid,
                Duration::from_secs(1),
                || Ok((4242, "987654".into())),
                |dir| {
                    if dir == perm_dir {
                        let concurrent = serde_json::to_vec(&json!({
                            "protocol": 1,
                            "pane": pane,
                            "pid": 4242,
                            "start_ticks": "987654",
                            "thread_id": thread,
                            "approval_policy": "untrusted",
                            "updated_ms": now_ms() + 1,
                        }))
                        .unwrap();
                        atomic_write_private(&perm_file, &concurrent).unwrap();
                        Err("simulated concurrent replace before sync error".to_string())
                    } else {
                        sync_directory(dir)
                    }
                },
            )
            .is_err()
        );
        let kept_untrusted: Value = serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
        assert_eq!(kept_untrusted["approval_policy"], "untrusted");

        // (4) Remove rollback CAS (`atomic_write_private_if_absent`) vs concurrent creation:
        //     existing `never` -> UI sends `"default"` (unlinks), concurrent update creates
        //     `on-request` before `sync_dir` fails -> rollback hits AlreadyExists and MUST
        //     preserve `on-request`.
        observe_codex_proxy_line_with(&sideband_ep, never_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        assert!(
            observe_codex_proxy_line_with_sync(
                &sideband_ep,
                reset_sync_line.as_bytes(),
                uid,
                Duration::from_secs(1),
                || Ok((4242, "987654".into())),
                |dir| {
                    if dir == perm_dir {
                        assert!(!perm_file.exists());
                        let concurrent = serde_json::to_vec(&json!({
                            "protocol": 1,
                            "pane": pane,
                            "pid": 4242,
                            "start_ticks": "987654",
                            "thread_id": thread,
                            "approval_policy": "on-request",
                            "updated_ms": now_ms() + 1,
                        }))
                        .unwrap();
                        atomic_write_private(&perm_file, &concurrent).unwrap();
                        Err("simulated concurrent create after unlink".to_string())
                    } else {
                        sync_directory(dir)
                    }
                },
            )
            .is_err()
        );
        let kept_on_request: Value =
            serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
        assert_eq!(kept_on_request["approval_policy"], "on-request");

        // PR #97 B-2 regression: updating `strict` -> `human_in_the_loop` (+11 bytes) MUST NOT
        // write a catalog exceeding Bun's 1 MiB readJson limit; fail closed while preserving both
        // the original 1 MiB catalog and existing permission file.
        let mut full_catalog = json!({
            "version": 1,
            "revision": 100000,
            "now_ms": now_ms(),
            "sessions": [
                {
                    "id": "a".repeat(32),
                    "provider": "codex",
                    "title": "Boundary strict",
                    "reference": { "source": "kite:codex", "agent": "codex", "kind": "id", "value": thread },
                    "delegation": { "policy": "strict" }
                },
                {
                    "id": "f".repeat(32),
                    "provider": "future_unknown_provider",
                    "title": "Opaque filler",
                    "opaque": ""
                }
            ]
        });
        let base_len = serde_json::to_vec(&full_catalog).unwrap().len();
        assert!(base_len < CATALOG_LIMIT);
        let pad_len = CATALOG_LIMIT - base_len;
        full_catalog["sessions"][1]["opaque"] = json!("p".repeat(pad_len));
        let exact_1mib = serde_json::to_vec(&full_catalog).unwrap();
        assert_eq!(exact_1mib.len(), CATALOG_LIMIT);
        atomic_write_private(&sessions_path, &exact_1mib).unwrap();
        let full_err =
            observe_codex_proxy_line_with(&sideband_ep, never_line.as_bytes(), uid, || {
                Ok((4242, "987654".into()))
            })
            .unwrap_err();
        assert!(full_err.contains("session catalog is full"));
        assert_eq!(fs::read(&sessions_path).unwrap(), exact_1mib);
        let perm_unchanged: Value = serde_json::from_slice(&fs::read(&perm_file).unwrap()).unwrap();
        assert_eq!(perm_unchanged["approval_policy"], "on-request");
        // Restore compact catalog for subsequent assertions.
        atomic_write_private(&sessions_path, &serde_json::to_vec(&hitl_catalog).unwrap()).unwrap();

        // "default" deletes the override file.
        let reset_line = format!(
            "{{\"method\":\"turn/start\",\"params\":{{\"threadId\":\"{thread}\",\"approvalPolicy\":\"default\"}}}}"
        );
        observe_codex_proxy_line_with(&sideband_ep, reset_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        assert!(!perm_file.exists());

        // Empty string "" also deletes an existing override file (parity with TS `!approvalPolicy`).
        observe_codex_proxy_line_with(&sideband_ep, start_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        assert!(perm_file.exists());
        let empty_line = format!(
            "{{\"method\":\"turn/start\",\"params\":{{\"threadId\":\"{thread}\",\"approvalPolicy\":\"\"}}}}"
        );
        observe_codex_proxy_line_with(&sideband_ep, empty_line.as_bytes(), uid, || {
            Ok((4242, "987654".into()))
        })
        .unwrap();
        assert!(!perm_file.exists());

        // End-to-end B-2 check on serve_codex_websocket: when observe_codex_proxy_line fails
        // (e.g. missing/invalid owner or lock failure), turn/start MUST NOT be forwarded to backend.
        let fail_sock = state_dir.join("codex-fail-closed.sock");
        let fail_listener = bind_private_socket(&fail_sock);
        let forwarded_turn = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let forwarded_clone = forwarded_turn.clone();
        let fail_server = tokio::spawn(async move {
            let (mut conn, _) = fail_listener.accept().await.unwrap();
            accept_ws_handshake(&mut conn).await;
            let mut buf = [0u8; 64];
            if let Ok(n) = conn.read(&mut buf).await
                && n > 0
            {
                forwarded_clone.store(true, std::sync::atomic::Ordering::SeqCst);
            }
        });
        let fail_ep = CodexEndpoint {
            pane: pane.clone(),
            socket: fail_sock,
            pid: 4242,
            start_ticks: "987654".into(),
            state_dir: state_dir.clone(),
            catalog_dir,
        };
        let (mut fail_in, fail_server_in) = tokio::io::duplex(4096);
        let (fail_server_out, mut fail_out) = tokio::io::duplex(4096);
        let fail_writer = Arc::new(Mutex::new(fail_server_out));
        let fail_task = tokio::spawn(async move {
            serve_codex_websocket(fail_server_in, fail_writer, fail_ep, uid, None).await
        });
        let fail_payload = format!("{start_line}\n");
        wire::write(&mut fail_in, wire::INPUT, fail_payload.as_bytes())
            .await
            .unwrap();
        let mut stderr_text = String::new();
        let mut exit_code = 0i32;
        while let Some((kind, payload)) = wire::read(&mut fail_out).await.unwrap() {
            if kind == wire::STDERR {
                stderr_text.push_str(&String::from_utf8_lossy(&payload));
            } else if kind == wire::EXIT {
                exit_code = i32::from_be_bytes(payload.try_into().unwrap());
                break;
            }
        }
        fail_task.await.unwrap().unwrap();
        fail_server.await.unwrap();
        assert!(
            !stderr_text.contains("backend disconnected"),
            "fail-closed observation should fail before backend drop: {stderr_text:?}"
        );
        if cfg!(target_os = "linux") {
            assert!(
                stderr_text.contains("invalid JSON file"),
                "unexpected stderr: {stderr_text:?}"
            );
        } else {
            assert!(
                stderr_text.contains("unsupported on this platform"),
                "unexpected stderr: {stderr_text:?}"
            );
        }
        assert_eq!(exit_code, 1);
        assert!(!forwarded_turn.load(std::sync::atomic::Ordering::SeqCst));
    }

    #[tokio::test]
    async fn codex_websocket_reports_abrupt_disconnect_and_rejects_oversized_or_newline_frames() {
        let root = short_tempdir();
        let state_dir = root.path().join("codex");
        make_private_dir(&state_dir);
        let uid = test_uid(root.path());

        // Case 1: Abrupt EOF without Close frame -> stderr "backend disconnected" + exit 1.
        let sock1 = state_dir.join("drop.sock");
        let listener1 = bind_private_socket(&sock1);
        let server1 = tokio::spawn(async move {
            let (mut conn, _) = listener1.accept().await.unwrap();
            accept_ws_handshake(&mut conn).await;
            conn.write_all(&server_frame(true, 1, b"{\"event\":\"before-drop\"}"))
                .await
                .unwrap();
            drop(conn);
        });
        let (_client_in1, server_in1) = tokio::io::duplex(4096);
        let (server_out1, mut client_out1) = tokio::io::duplex(4096);
        let ep1 = CodexEndpoint {
            pane: "hc:drop".into(),
            socket: sock1,
            pid: 99,
            start_ticks: "1".into(),
            state_dir: state_dir.clone(),
            catalog_dir: PathBuf::new(),
        };
        let t1 = tokio::spawn(async move {
            serve_codex_websocket(
                server_in1,
                Arc::new(Mutex::new(server_out1)),
                ep1,
                uid,
                None,
            )
            .await
        });
        let (k, b) = wire::read(&mut client_out1).await.unwrap().unwrap();
        assert_eq!(k, wire::OUTPUT);
        assert_eq!(b, b"{\"event\":\"before-drop\"}\n");
        let (k, err) = wire::read(&mut client_out1).await.unwrap().unwrap();
        assert_eq!(k, wire::STDERR);
        assert!(String::from_utf8_lossy(&err).contains("backend disconnected"));
        let (k, exit) = wire::read(&mut client_out1).await.unwrap().unwrap();
        assert_eq!(k, wire::EXIT);
        assert_eq!(exit, 1i32.to_be_bytes());
        t1.await.unwrap().unwrap();
        server1.await.unwrap();

        // Case 2: Oversized 64-bit length header rejected BEFORE payload allocation.
        let sock2 = state_dir.join("huge.sock");
        let listener2 = bind_private_socket(&sock2);
        let server2 = tokio::spawn(async move {
            let (mut conn, _) = listener2.accept().await.unwrap();
            accept_ws_handshake(&mut conn).await;
            let mut hdr = vec![0x81u8, 127u8];
            hdr.extend_from_slice(&((FRAME_LIMIT as u64) + 1).to_be_bytes());
            conn.write_all(&hdr).await.unwrap();
            let _ = conn.shutdown().await;
        });
        let (_client_in2, server_in2) = tokio::io::duplex(4096);
        let (server_out2, mut client_out2) = tokio::io::duplex(4096);
        let ep2 = CodexEndpoint {
            pane: "hc:huge".into(),
            socket: sock2,
            pid: 99,
            start_ticks: "1".into(),
            state_dir: state_dir.clone(),
            catalog_dir: PathBuf::new(),
        };
        let t2 = tokio::spawn(async move {
            serve_codex_websocket(
                server_in2,
                Arc::new(Mutex::new(server_out2)),
                ep2,
                uid,
                None,
            )
            .await
        });
        let (k, err) = wire::read(&mut client_out2).await.unwrap().unwrap();
        assert_eq!(k, wire::STDERR);
        assert!(String::from_utf8_lossy(&err).contains("oversized backend frame"));
        let (k, exit) = wire::read(&mut client_out2).await.unwrap().unwrap();
        assert_eq!(k, wire::EXIT);
        assert_eq!(exit, 1i32.to_be_bytes());
        t2.await.unwrap().unwrap();
        server2.await.unwrap();

        // Case 3: Embedded newline inside text frame rejected.
        let sock3 = state_dir.join("nl.sock");
        let listener3 = bind_private_socket(&sock3);
        let server3 = tokio::spawn(async move {
            let (mut conn, _) = listener3.accept().await.unwrap();
            accept_ws_handshake(&mut conn).await;
            conn.write_all(&server_frame(true, 1, b"{\"a\":1}\n{\"b\":2}"))
                .await
                .unwrap();
        });
        let (_client_in3, server_in3) = tokio::io::duplex(4096);
        let (server_out3, mut client_out3) = tokio::io::duplex(4096);
        let ep3 = CodexEndpoint {
            pane: "hc:nl".into(),
            socket: sock3,
            pid: 99,
            start_ticks: "1".into(),
            state_dir,
            catalog_dir: PathBuf::new(),
        };
        let t3 = tokio::spawn(async move {
            serve_codex_websocket(
                server_in3,
                Arc::new(Mutex::new(server_out3)),
                ep3,
                uid,
                None,
            )
            .await
        });
        let (k, err) = wire::read(&mut client_out3).await.unwrap().unwrap();
        assert_eq!(k, wire::STDERR);
        assert!(String::from_utf8_lossy(&err).contains("invalid JSONL frame"));
        let (k, exit) = wire::read(&mut client_out3).await.unwrap().unwrap();
        assert_eq!(k, wire::EXIT);
        assert_eq!(exit, 1i32.to_be_bytes());
        t3.await.unwrap().unwrap();
        server3.await.unwrap();
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn read_codex_registry_validates_pid_ticks_argv_and_socket() {
        let root = short_tempdir();
        let state_dir = root.path().join("codex");
        make_private_dir(&state_dir);
        let uid = test_uid(root.path());
        let sock = state_dir.join("codex-owner.sock");
        let _listener = bind_private_socket(&sock);

        let pane = "hc:pane1";
        let reg_path = state_dir.join(format!("{}.json", registry_key(pane)));
        let reg = json!({
            "protocol": 1,
            "pane": pane,
            "pid": 12345,
            "start_ticks": "777888",
            "socket": sock.to_string_lossy(),
        });
        fs::write(&reg_path, serde_json::to_vec(&reg).unwrap()).unwrap();
        fs::set_permissions(&reg_path, fs::Permissions::from_mode(0o600)).unwrap();

        let ok = read_codex_registry_with(
            &state_dir,
            pane,
            uid,
            |pid, _| (pid == 12345).then(|| "777888".into()),
            |pid, _| {
                (pid == 12345).then(|| {
                    vec![
                        "codex".into(),
                        "app-server".into(),
                        "--listen".into(),
                        format!("unix://{}", sock.display()),
                    ]
                })
            },
        );
        assert!(ok.is_ok());

        // Mismatched start_ticks fails.
        let bad_ticks = read_codex_registry_with(
            &state_dir,
            pane,
            uid,
            |_, _| Some("999999".into()),
            |_, _| {
                Some(vec![
                    "app-server".into(),
                    format!("unix://{}", sock.display()),
                ])
            },
        );
        assert!(bad_ticks.is_err());

        // Missing app-server argv fails.
        let bad_argv = read_codex_registry_with(
            &state_dir,
            pane,
            uid,
            |_, _| Some("777888".into()),
            |_, _| Some(vec!["sleep".into(), "60".into()]),
        );
        assert!(bad_argv.is_err());

        // Symlink registry file fails.
        let real_reg = state_dir.join("real.json");
        fs::rename(&reg_path, &real_reg).unwrap();
        symlink(&real_reg, &reg_path).unwrap();
        let sym_err = read_codex_registry_with(
            &state_dir,
            pane,
            uid,
            |_, _| Some("777888".into()),
            |_, _| {
                Some(vec![
                    "app-server".into(),
                    format!("unix://{}", sock.display()),
                ])
            },
        );
        assert!(sym_err.is_err());
    }

    #[tokio::test]
    async fn cooperative_cancellation_never_corrupts_wire_or_emits_after_exit() {
        let root = short_tempdir();
        let state_dir = root.path().join("codex");
        make_private_dir(&state_dir);
        let uid = test_uid(root.path());

        // Stream rapid frames while client triggers an input-side error (incomplete trailing JSONL + EOF).
        // Cooperative cancellation must finish any active wire::write and emit EXIT strictly last.
        let sock = state_dir.join("stream.sock");
        let listener = bind_private_socket(&sock);
        let server = tokio::spawn(async move {
            let (mut conn, _) = listener.accept().await.unwrap();
            accept_ws_handshake(&mut conn).await;
            let frame = server_frame(true, 1, &vec![b'a'; 4096]);
            for _ in 0..64 {
                if conn.write_all(&frame).await.is_err() {
                    break;
                }
                tokio::task::yield_now().await;
            }
        });

        // Small duplex buffer applies backpressure to wire::write so cancellation collides with active writes.
        let (mut client_in, server_in) = tokio::io::duplex(256);
        let (server_out, mut client_out) = tokio::io::duplex(256);
        let ep = CodexEndpoint {
            pane: "hc:stream".into(),
            socket: sock,
            pid: 99,
            start_ticks: "1".into(),
            state_dir,
            catalog_dir: PathBuf::new(),
        };
        let proxy_task = tokio::spawn(async move {
            serve_codex_websocket(server_in, Arc::new(Mutex::new(server_out)), ep, uid, None).await
        });

        let reader_task = tokio::spawn(async move {
            let mut saw_exit = false;
            let mut saw_stderr = false;
            while let Some((kind, payload)) = wire::read(&mut client_out).await.unwrap() {
                assert!(
                    !saw_exit,
                    "no frame may follow wire::EXIT (got kind={kind})"
                );
                match kind {
                    wire::OUTPUT => assert!(payload.iter().all(|&b| b == b'a' || b == b'\n')),
                    wire::STDERR => {
                        if String::from_utf8_lossy(&payload).contains("incomplete JSONL record") {
                            saw_stderr = true;
                        }
                    }
                    wire::EXIT => {
                        assert_eq!(payload, 1i32.to_be_bytes());
                        saw_exit = true;
                    }
                    other => panic!("unexpected wire frame kind {other}"),
                }
            }
            (saw_exit, saw_stderr)
        });

        // Trigger incomplete-JSONL EOF while backend is streaming backpressured frames.
        wire::write(&mut client_in, wire::INPUT, b"{\"partial\":true")
            .await
            .unwrap();
        wire::write(&mut client_in, wire::EOF, &[]).await.unwrap();

        proxy_task.await.unwrap().unwrap();
        let (saw_exit, saw_stderr) = reader_task.await.unwrap();
        assert!(saw_exit);
        assert!(saw_stderr);
        server.await.unwrap();
    }
}
