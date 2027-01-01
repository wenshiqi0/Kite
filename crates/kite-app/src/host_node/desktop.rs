//! Validated local desktop commands with per-display file locking; Bun owns only X11/platform mechanics.
use super::*;
use base64::Engine;
use serde::{Deserialize, Serialize};
use std::{
    fs::{File, OpenOptions},
    io::Write as _,
    os::unix::fs::MetadataExt,
};

pub const MAX_IMAGE: u64 = 8 * 1024 * 1024;
pub const MAX_HANDOFF_IMAGE: usize = 2 * 1024 * 1024;
const MAX_HANDOFF_BASE64: usize = MAX_HANDOFF_IMAGE.div_ceil(3) * 4;
const MAX_HANDOFF_STDOUT: usize = 3 * 1024 * 1024 + 64 * 1024;

pub const DEFAULT_LOCK_TTL_MS: u64 = 60_000;
pub const MIN_LOCK_TTL_MS: u64 = 1_000;
pub const MAX_LOCK_TTL_MS: u64 = 300_000;
pub const DEFAULT_LOCK_WAIT_MS: u64 = 15_000;
pub const MAX_LOCK_WAIT_MS: u64 = 60_000;
const META_LOCK_TIMEOUT: Duration = Duration::from_secs(5);
const LEASE_FILE_LIMIT: u64 = 16 * 1024;
const LOCK_TOKEN_ENV: &str = "KITE_DESKTOP_LOCK_TOKEN";

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Region {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
}
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Button {
    #[default]
    Left,
    Middle,
    Right,
}
fn window_limit() -> usize {
    16
}
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    Status,
    Windows {
        #[serde(default = "window_limit")]
        limit: usize,
    },
    Lock {
        #[serde(default)]
        holder: Option<String>,
        #[serde(default)]
        ttl_ms: Option<u64>,
        #[serde(default)]
        wait_ms: Option<u64>,
        #[serde(default)]
        lock_token: Option<String>,
    },
    Unlock {
        lock_token: String,
    },
    Screenshot {
        #[serde(default)]
        region: Option<Region>,
        #[serde(default)]
        known_sha256: Option<String>,
        #[serde(default)]
        lock_token: Option<String>,
        #[serde(default)]
        wait_ms: Option<u64>,
    },
    Move {
        x: u32,
        y: u32,
        #[serde(default)]
        lock_token: Option<String>,
        #[serde(default)]
        wait_ms: Option<u64>,
    },
    Click {
        x: u32,
        y: u32,
        #[serde(default)]
        button: Button,
        #[serde(default)]
        lock_token: Option<String>,
        #[serde(default)]
        wait_ms: Option<u64>,
    },
    Scroll {
        dx: i32,
        dy: i32,
        #[serde(default)]
        x: Option<u32>,
        #[serde(default)]
        y: Option<u32>,
        #[serde(default)]
        lock_token: Option<String>,
        #[serde(default)]
        wait_ms: Option<u64>,
    },
    Key {
        keys: Vec<String>,
        #[serde(default)]
        lock_token: Option<String>,
        #[serde(default)]
        wait_ms: Option<u64>,
    },
    Type {
        text: String,
        #[serde(default)]
        lock_token: Option<String>,
        #[serde(default)]
        wait_ms: Option<u64>,
    },
    Launch {
        argv: Vec<String>,
        #[serde(default)]
        cwd: Option<PathBuf>,
        #[serde(default)]
        lock_token: Option<String>,
        #[serde(default)]
        wait_ms: Option<u64>,
    },
}

fn valid_lock_token(token: &str) -> bool {
    (32..=64).contains(&token.len()) && token.bytes().all(|b| b.is_ascii_hexdigit())
}

fn valid_holder(holder: &str) -> bool {
    !holder.is_empty()
        && holder.len() <= 64
        && holder.bytes().all(|b| {
            b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b':' | b'@' | b'/')
        })
}

fn valid_lock_opts(lock_token: &Option<String>, wait_ms: Option<u64>) -> bool {
    lock_token.as_deref().is_none_or(valid_lock_token)
        && wait_ms.is_none_or(|ms| ms <= MAX_LOCK_WAIT_MS)
}

impl Request {
    fn lock_params(&self) -> Option<(Option<&str>, u64)> {
        match self {
            Self::Screenshot {
                lock_token,
                wait_ms,
                ..
            }
            | Self::Move {
                lock_token,
                wait_ms,
                ..
            }
            | Self::Click {
                lock_token,
                wait_ms,
                ..
            }
            | Self::Scroll {
                lock_token,
                wait_ms,
                ..
            }
            | Self::Key {
                lock_token,
                wait_ms,
                ..
            }
            | Self::Type {
                lock_token,
                wait_ms,
                ..
            }
            | Self::Launch {
                lock_token,
                wait_ms,
                ..
            } => Some((
                lock_token.as_deref(),
                wait_ms.unwrap_or(DEFAULT_LOCK_WAIT_MS),
            )),
            Self::Status | Self::Windows { .. } | Self::Lock { .. } | Self::Unlock { .. } => None,
        }
    }

    fn validate(&self) -> Result<()> {
        let valid = match self {
            Self::Windows { limit } => (1..=64).contains(limit),
            Self::Lock {
                holder,
                ttl_ms,
                wait_ms,
                lock_token,
            } => {
                holder.as_deref().is_none_or(valid_holder)
                    && ttl_ms.is_none_or(|ms| (MIN_LOCK_TTL_MS..=MAX_LOCK_TTL_MS).contains(&ms))
                    && valid_lock_opts(lock_token, *wait_ms)
            }
            Self::Unlock { lock_token } => valid_lock_token(lock_token),
            Self::Screenshot {
                region,
                known_sha256,
                lock_token,
                wait_ms,
            } => {
                region.as_ref().is_none_or(|r| {
                    r.width > 0
                        && r.height > 0
                        && u64::from(r.width) * u64::from(r.height) <= 16_777_216
                }) && known_sha256
                    .as_ref()
                    .is_none_or(|sha| sha.len() == 64 && sha.bytes().all(|c| c.is_ascii_hexdigit()))
                    && valid_lock_opts(lock_token, *wait_ms)
            }
            Self::Move {
                lock_token,
                wait_ms,
                ..
            }
            | Self::Click {
                lock_token,
                wait_ms,
                ..
            } => valid_lock_opts(lock_token, *wait_ms),
            Self::Scroll {
                dx,
                dy,
                x,
                y,
                lock_token,
                wait_ms,
            } => {
                (-50..=50).contains(dx)
                    && (-50..=50).contains(dy)
                    && x.is_some() == y.is_some()
                    && valid_lock_opts(lock_token, *wait_ms)
            }
            Self::Key {
                keys,
                lock_token,
                wait_ms,
            } => {
                !keys.is_empty()
                    && keys.len() <= 16
                    && keys.iter().all(|key| {
                        !key.is_empty()
                            && key.len() <= 128
                            && key.split('+').all(|symbol| {
                                !symbol.is_empty()
                                    && symbol
                                        .bytes()
                                        .all(|c| c.is_ascii_alphanumeric() || c == b'_')
                            })
                    })
                    && valid_lock_opts(lock_token, *wait_ms)
            }
            Self::Type {
                text,
                lock_token,
                wait_ms,
            } => {
                text.chars().count() <= 512
                    && text.len() <= 2048
                    && !text.contains('\0')
                    && valid_lock_opts(lock_token, *wait_ms)
            }
            Self::Launch {
                argv,
                cwd,
                lock_token,
                wait_ms,
            } => {
                !argv.is_empty()
                    && argv.len() <= 32
                    && argv.iter().map(String::len).sum::<usize>() <= 8192
                    && argv.iter().all(|s| !s.contains('\0'))
                    && !argv[0].is_empty()
                    && cwd.as_ref().is_none_or(|p| p.is_absolute())
                    && valid_lock_opts(lock_token, *wait_ms)
            }
            Self::Status => true,
        };
        if !valid {
            return Err(Error::Config(
                "invalid desktop parameters; run kite docs desktop/input",
            ));
        }
        Ok(())
    }
}

fn adapter_payload(request: &Request) -> Result<Vec<u8>> {
    let mut value = serde_json::to_value(request)?;
    if let Some(obj) = value.as_object_mut() {
        obj.remove("lock_token");
        obj.remove("wait_ms");
    }
    Ok(serde_json::to_vec(&value)?)
}

// --- Per-display OS file lock + multi-step lease coordination ---------------

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct DesktopLease {
    version: u32,
    display: String,
    token: String,
    holder: String,
    acquired_ms: u64,
    updated_ms: u64,
    expires_ms: u64,
    ttl_ms: u64,
}

struct FileLockGuard(File);

impl Drop for FileLockGuard {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

struct DisplayLockPaths {
    display: String,
    dir: PathBuf,
    exec_lock: PathBuf,
    meta_lock: PathBuf,
    lease_file: PathBuf,
}

fn canonical_display(display: &str) -> &str {
    display.strip_suffix(".0").unwrap_or(display)
}

fn display_lock_paths(node_dir: &Path, display: &str) -> DisplayLockPaths {
    let canonical = canonical_display(display);
    let digest = hex::encode(openssl::sha::sha256(canonical.as_bytes()));
    let key = &digest[..16];
    let dir = node_dir.join("desktop-locks");
    DisplayLockPaths {
        display: display.to_string(),
        exec_lock: dir.join(format!("display-{key}.exec.lock")),
        meta_lock: dir.join(format!("display-{key}.meta.lock")),
        lease_file: dir.join(format!("display-{key}.lease.json")),
        dir,
    }
}

fn current_uid(fallback_dir: &Path) -> Result<u32> {
    #[cfg(target_os = "linux")]
    {
        let _ = fallback_dir;
        Ok(fs::metadata("/proc/self")?.uid())
    }
    #[cfg(not(target_os = "linux"))]
    {
        Ok(fs::metadata(fallback_dir)?.uid())
    }
}

fn ensure_private_lock_dir(dir: &Path) -> Result<u32> {
    fs::create_dir_all(dir)?;
    let info = fs::symlink_metadata(dir)?;
    let uid = current_uid(dir)?;
    if !info.file_type().is_dir() || info.uid() != uid {
        return Err(Error::Remote(
            "desktop: desktop_lock_dir_not_private".into(),
        ));
    }
    if (info.mode() & 0o7777) != 0o700 {
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    }
    Ok(uid)
}

fn open_private_lock_file(path: &Path, uid: u32) -> Result<File> {
    let pre_meta = match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink()
                || !meta.file_type().is_file()
                || meta.uid() != uid
                || (meta.mode() & 0o077) != 0
            {
                return Err(Error::Remote("desktop: desktop_lock_file_invalid".into()));
            }
            Some(meta)
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(err) => return Err(err.into()),
    };
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(path)?;
    let post_meta = file.metadata()?;
    if !post_meta.file_type().is_file() || post_meta.uid() != uid || (post_meta.mode() & 0o077) != 0
    {
        return Err(Error::Remote("desktop: desktop_lock_file_invalid".into()));
    }
    if let Some(pre) = pre_meta
        && (pre.dev() != post_meta.dev() || pre.ino() != post_meta.ino())
    {
        return Err(Error::Remote("desktop: desktop_lock_file_invalid".into()));
    }
    Ok(file)
}

async fn acquire_file_lock_until(
    path: &Path,
    uid: u32,
    deadline: Instant,
) -> Result<FileLockGuard> {
    let file = open_private_lock_file(path, uid)?;
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(FileLockGuard(file)),
            Err(fs::TryLockError::WouldBlock) => {
                let now = Instant::now();
                if now >= deadline {
                    return Err(busy_error());
                }
                let remaining = deadline.saturating_duration_since(now);
                tokio::time::sleep(remaining.min(Duration::from_millis(20))).await;
            }
            Err(fs::TryLockError::Error(error)) => return Err(error.into()),
        }
    }
}

async fn acquire_file_lock(path: &Path, uid: u32, timeout: Duration) -> Result<FileLockGuard> {
    acquire_file_lock_until(path, uid, Instant::now() + timeout).await
}

fn try_acquire_file_lock(path: &Path, uid: u32) -> Result<Option<FileLockGuard>> {
    let file = open_private_lock_file(path, uid)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(FileLockGuard(file))),
        Err(fs::TryLockError::WouldBlock) => Ok(None),
        Err(fs::TryLockError::Error(error)) => Err(error.into()),
    }
}

fn constant_time_eq(a: &str, b: &str) -> bool {
    let a = a.as_bytes();
    let b = b.as_bytes();
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn generate_lock_token() -> Result<String> {
    let mut bytes = [0u8; 16];
    openssl::rand::rand_bytes(&mut bytes)
        .map_err(|_| Error::Protocol("desktop lock random generator failed"))?;
    Ok(hex::encode(bytes))
}

fn now_ms_u64() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

fn atomic_write_lease(path: &Path, lease: &DesktopLease) -> Result<()> {
    let bytes = serde_json::to_vec(lease)?;
    let mut nonce = [0u8; 8];
    openssl::rand::rand_bytes(&mut nonce)
        .map_err(|_| Error::Protocol("desktop lock random generator failed"))?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or(Error::Protocol("invalid desktop lease path"))?;
    let parent = path
        .parent()
        .ok_or(Error::Protocol("invalid desktop lease parent"))?;
    let pending = parent.join(format!(
        "{file_name}.{}.{}.pending",
        std::process::id(),
        hex::encode(nonce)
    ));
    let write_result = (|| -> std::io::Result<()> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&pending)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&pending, path)?;
        File::open(parent)?.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_result {
        let _ = fs::remove_file(&pending);
        return Err(err.into());
    }
    Ok(())
}

fn read_active_lease(path: &Path, uid: u32, now: u64) -> Result<Option<DesktopLease>> {
    let pre_meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(err.into()),
    };
    if pre_meta.file_type().is_symlink()
        || !pre_meta.file_type().is_file()
        || pre_meta.uid() != uid
        || (pre_meta.mode() & 0o077) != 0
        || pre_meta.len() > LEASE_FILE_LIMIT
    {
        return Err(Error::Remote("desktop: desktop_lock_corrupt".into()));
    }
    let file = File::open(path)?;
    let post_meta = file.metadata()?;
    if post_meta.dev() != pre_meta.dev()
        || post_meta.ino() != pre_meta.ino()
        || !post_meta.file_type().is_file()
        || post_meta.uid() != uid
        || (post_meta.mode() & 0o077) != 0
        || post_meta.len() > LEASE_FILE_LIMIT
    {
        return Err(Error::Remote("desktop: desktop_lock_corrupt".into()));
    }
    let lease: DesktopLease = serde_json::from_reader(file)
        .map_err(|_| Error::Remote("desktop: desktop_lock_corrupt".into()))?;
    if lease.version != 1
        || !valid_lock_token(&lease.token)
        || !valid_holder(&lease.holder)
        || !(MIN_LOCK_TTL_MS..=MAX_LOCK_TTL_MS).contains(&lease.ttl_ms)
    {
        return Err(Error::Remote("desktop: desktop_lock_corrupt".into()));
    }
    if lease.expires_ms <= now {
        let _ = fs::remove_file(path);
        return Ok(None);
    }
    Ok(Some(lease))
}

fn locked_error(holder: &str, expires_in_ms: u64) -> Error {
    Error::Remote(format!(
        "desktop: desktop_locked (held by {holder}, expires in {expires_in_ms}ms; wait and retry)"
    ))
}

fn busy_error() -> Error {
    Error::Remote(
        "desktop: desktop_busy (another desktop action is in progress; wait and retry)".into(),
    )
}

fn invalid_token_error() -> Error {
    Error::Remote(
        "desktop: desktop_lock_invalid (lease expired or released; call lock without lock_token)"
            .into(),
    )
}

fn mismatch_error(holder: &str, expires_in_ms: u64) -> Error {
    Error::Remote(format!(
        "desktop: desktop_lock_mismatch (held by {holder}, expires in {expires_in_ms}ms)"
    ))
}

fn contention_error_on_timeout(
    paths: &DisplayLockPaths,
    uid: u32,
    lock_token: Option<&str>,
) -> Error {
    match try_acquire_file_lock(&paths.meta_lock, uid) {
        Ok(Some(_meta)) => {
            let now = now_ms_u64();
            match read_active_lease(&paths.lease_file, uid, now) {
                Ok(Some(lease)) => {
                    let remaining = lease.expires_ms.saturating_sub(now);
                    match lock_token {
                        Some(tok) if constant_time_eq(&lease.token, tok) => busy_error(),
                        Some(_) => mismatch_error(&lease.holder, remaining),
                        None => locked_error(&lease.holder, remaining),
                    }
                }
                Ok(None) => {
                    if lock_token.is_some() {
                        invalid_token_error()
                    } else {
                        busy_error()
                    }
                }
                Err(err) => err,
            }
        }
        Ok(None) => busy_error(),
        Err(err) => err,
    }
}

fn inspect_lock_status(node_dir: &Path, display: &str) -> Value {
    let paths = display_lock_paths(node_dir, display);
    let uid = match ensure_private_lock_dir(&paths.dir) {
        Ok(uid) => uid,
        Err(_) => return json!({"locked": false, "error": "desktop_lock_dir_not_private"}),
    };
    let _meta = match try_acquire_file_lock(&paths.meta_lock, uid) {
        Ok(Some(guard)) => guard,
        Ok(None) => return json!({"locked": true, "busy": true}),
        Err(_) => return json!({"locked": false, "error": "desktop_lock_file_invalid"}),
    };
    let now = now_ms_u64();
    match read_active_lease(&paths.lease_file, uid, now) {
        Ok(Some(lease)) => json!({
            "locked": true,
            "holder": lease.holder,
            "acquired_ms": lease.acquired_ms,
            "expires_ms": lease.expires_ms,
            "expires_in_ms": lease.expires_ms.saturating_sub(now),
            "ttl_ms": lease.ttl_ms,
        }),
        Ok(None) => json!({"locked": false}),
        Err(_) => json!({"locked": false, "error": "desktop_lock_corrupt"}),
    }
}

async fn acquire_desktop_lease(
    node_dir: &Path,
    display: &str,
    holder: Option<&str>,
    ttl_ms: Option<u64>,
    wait_ms: u64,
    lock_token: Option<&str>,
) -> Result<Value> {
    let paths = display_lock_paths(node_dir, display);
    let uid = ensure_private_lock_dir(&paths.dir)?;
    let started = Instant::now();
    let deadline = started + Duration::from_millis(wait_ms);

    loop {
        // Step 1: Pre-check lease state under meta.lock (bounded by remaining wait_ms) BEFORE
        // contending on exec.lock:
        // - Explicit renewal (`Some(tok)`) fails closed immediately if missing/expired or mismatched;
        //   it NEVER waits for a foreign holder to release and NEVER mints a new lease.
        // - New acquisition (`None`) sees an active foreign lease immediately (even while that owner
        //   also holds exec.lock) so timeout reports `desktop_locked` with holder/remaining TTL.
        let pre_blocked = {
            let _meta = acquire_file_lock_until(&paths.meta_lock, uid, deadline).await?;
            let now = now_ms_u64();
            match (lock_token, read_active_lease(&paths.lease_file, uid, now)?) {
                (Some(tok), Some(existing)) => {
                    if !constant_time_eq(&existing.token, tok) {
                        return Err(mismatch_error(
                            &existing.holder,
                            existing.expires_ms.saturating_sub(now),
                        ));
                    }
                    None
                }
                (Some(_), None) => {
                    return Err(invalid_token_error());
                }
                (None, Some(existing)) => {
                    Some((existing.holder, existing.expires_ms.saturating_sub(now)))
                }
                (None, None) => None,
            }
        };

        if let Some((active_holder, expires_in_ms)) = pre_blocked {
            let now = Instant::now();
            if now >= deadline {
                return Err(locked_error(&active_holder, expires_in_ms));
            }
            let remaining = deadline.saturating_duration_since(now);
            let step = Duration::from_millis(expires_in_ms.clamp(20, 100)).min(remaining);
            tokio::time::sleep(step).await;
            continue;
        }

        // Step 2: Acquire exec.lock so lease transition does not race with an in-flight action.
        let Some(_exec) = try_acquire_file_lock(&paths.exec_lock, uid)? else {
            let now = Instant::now();
            if now >= deadline {
                return Err(contention_error_on_timeout(&paths, uid, lock_token));
            }
            let remaining = deadline.saturating_duration_since(now);
            tokio::time::sleep(remaining.min(Duration::from_millis(25))).await;
            continue;
        };

        // Step 3: Re-verify and commit under strict exec.lock -> meta.lock order (zero TOCTOU).
        let held_info = {
            let _meta = acquire_file_lock_until(&paths.meta_lock, uid, deadline).await?;
            let now = now_ms_u64();
            match (lock_token, read_active_lease(&paths.lease_file, uid, now)?) {
                (Some(tok), Some(mut existing)) => {
                    if !constant_time_eq(&existing.token, tok) {
                        return Err(mismatch_error(
                            &existing.holder,
                            existing.expires_ms.saturating_sub(now),
                        ));
                    }
                    let effective_ttl = ttl_ms.unwrap_or(existing.ttl_ms);
                    existing.updated_ms = now;
                    existing.ttl_ms = effective_ttl;
                    existing.expires_ms = now.saturating_add(effective_ttl);
                    if let Some(next_holder) = holder {
                        existing.holder = next_holder.to_string();
                    }
                    atomic_write_lease(&paths.lease_file, &existing)?;
                    return Ok(json!({
                        "locked": true,
                        "renewed": true,
                        "display": existing.display,
                        "token": existing.token,
                        "holder": existing.holder,
                        "acquired_ms": existing.acquired_ms,
                        "expires_ms": existing.expires_ms,
                        "ttl_ms": existing.ttl_ms,
                        "waited_ms": started.elapsed().as_millis().min(u64::MAX as u128) as u64,
                    }));
                }
                (Some(_), None) => {
                    return Err(invalid_token_error());
                }
                (None, None) => {
                    let effective_ttl = ttl_ms.unwrap_or(DEFAULT_LOCK_TTL_MS);
                    let lease = DesktopLease {
                        version: 1,
                        display: paths.display.clone(),
                        token: generate_lock_token()?,
                        holder: holder.unwrap_or("agent").to_string(),
                        acquired_ms: now,
                        updated_ms: now,
                        expires_ms: now.saturating_add(effective_ttl),
                        ttl_ms: effective_ttl,
                    };
                    atomic_write_lease(&paths.lease_file, &lease)?;
                    return Ok(json!({
                        "locked": true,
                        "renewed": false,
                        "display": lease.display,
                        "token": lease.token,
                        "holder": lease.holder,
                        "acquired_ms": lease.acquired_ms,
                        "expires_ms": lease.expires_ms,
                        "ttl_ms": lease.ttl_ms,
                        "waited_ms": started.elapsed().as_millis().min(u64::MAX as u128) as u64,
                    }));
                }
                (None, Some(existing)) => {
                    (existing.holder, existing.expires_ms.saturating_sub(now))
                }
            }
        };
        // Drop exec lock before waiting so the active holder can run actions and unlock.
        drop(_exec);

        let now = Instant::now();
        if now >= deadline {
            return Err(locked_error(&held_info.0, held_info.1));
        }
        let remaining_deadline = deadline.saturating_duration_since(now);
        let step = Duration::from_millis(held_info.1.clamp(20, 100)).min(remaining_deadline);
        tokio::time::sleep(step).await;
    }
}

async fn release_desktop_lease(node_dir: &Path, display: &str, lock_token: &str) -> Result<Value> {
    let paths = display_lock_paths(node_dir, display);
    let uid = ensure_private_lock_dir(&paths.dir)?;
    let _meta = acquire_file_lock(&paths.meta_lock, uid, META_LOCK_TIMEOUT).await?;
    let now = now_ms_u64();
    match read_active_lease(&paths.lease_file, uid, now)? {
        None => Err(invalid_token_error()),
        Some(existing) => {
            if !constant_time_eq(&existing.token, lock_token) {
                return Err(mismatch_error(
                    &existing.holder,
                    existing.expires_ms.saturating_sub(now),
                ));
            }
            let _ = fs::remove_file(&paths.lease_file);
            Ok(json!({
                "locked": false,
                "released": true,
                "display": paths.display,
            }))
        }
    }
}

struct ActionLockGuard {
    _exec: FileLockGuard,
    paths: DisplayLockPaths,
    uid: u32,
    lock_token: Option<String>,
}

impl ActionLockGuard {
    async fn finish(self) {
        if let Some(ref token) = self.lock_token
            && let Ok(_meta) =
                acquire_file_lock(&self.paths.meta_lock, self.uid, Duration::from_secs(2)).await
        {
            let now = now_ms_u64();
            if let Ok(Some(mut lease)) = read_active_lease(&self.paths.lease_file, self.uid, now)
                && constant_time_eq(&lease.token, token)
            {
                lease.updated_ms = now;
                lease.expires_ms = now.saturating_add(lease.ttl_ms);
                let _ = atomic_write_lease(&self.paths.lease_file, &lease);
            }
        }
        // `_exec` drops here after renewing lease.
    }
}

async fn acquire_action_lock(
    node_dir: &Path,
    display: &str,
    lock_token: Option<&str>,
    wait_ms: u64,
) -> Result<ActionLockGuard> {
    let paths = display_lock_paths(node_dir, display);
    let uid = ensure_private_lock_dir(&paths.dir)?;
    let deadline = Instant::now() + Duration::from_millis(wait_ms);

    loop {
        // Fast check without grabbing exec_lock if a foreign lease is clearly active.
        let pre_blocked = {
            let _meta = acquire_file_lock_until(&paths.meta_lock, uid, deadline).await?;
            let now = now_ms_u64();
            match (lock_token, read_active_lease(&paths.lease_file, uid, now)?) {
                (Some(tok), Some(existing)) => {
                    if !constant_time_eq(&existing.token, tok) {
                        return Err(mismatch_error(
                            &existing.holder,
                            existing.expires_ms.saturating_sub(now),
                        ));
                    }
                    None
                }
                (Some(_), None) => {
                    return Err(invalid_token_error());
                }
                (None, Some(existing)) => {
                    Some((existing.holder, existing.expires_ms.saturating_sub(now)))
                }
                (None, None) => None,
            }
        };

        if let Some((holder, expires_in_ms)) = pre_blocked {
            let now = Instant::now();
            if now >= deadline {
                return Err(locked_error(&holder, expires_in_ms));
            }
            let remaining = deadline.saturating_duration_since(now);
            let step = Duration::from_millis(expires_in_ms.clamp(20, 100)).min(remaining);
            tokio::time::sleep(step).await;
            continue;
        }

        let Some(exec) = try_acquire_file_lock(&paths.exec_lock, uid)? else {
            let now = Instant::now();
            if now >= deadline {
                return Err(contention_error_on_timeout(&paths, uid, lock_token));
            }
            let remaining = deadline.saturating_duration_since(now);
            tokio::time::sleep(remaining.min(Duration::from_millis(25))).await;
            continue;
        };

        // Re-verify lease while holding exec_lock (strict exec_lock -> meta_lock order, zero TOCTOU).
        let recheck = {
            let _meta = acquire_file_lock_until(&paths.meta_lock, uid, deadline).await?;
            let now = now_ms_u64();
            match (lock_token, read_active_lease(&paths.lease_file, uid, now)?) {
                (Some(tok), Some(mut existing)) => {
                    if !constant_time_eq(&existing.token, tok) {
                        return Err(mismatch_error(
                            &existing.holder,
                            existing.expires_ms.saturating_sub(now),
                        ));
                    }
                    existing.updated_ms = now;
                    existing.expires_ms = now.saturating_add(existing.ttl_ms);
                    atomic_write_lease(&paths.lease_file, &existing)?;
                    None
                }
                (Some(_), None) => {
                    return Err(invalid_token_error());
                }
                (None, Some(existing)) => {
                    Some((existing.holder, existing.expires_ms.saturating_sub(now)))
                }
                (None, None) => None,
            }
        };

        if let Some((holder, expires_in_ms)) = recheck {
            drop(exec);
            let now = Instant::now();
            if now >= deadline {
                return Err(locked_error(&holder, expires_in_ms));
            }
            let remaining = deadline.saturating_duration_since(now);
            let step = Duration::from_millis(expires_in_ms.clamp(20, 100)).min(remaining);
            tokio::time::sleep(step).await;
            continue;
        }

        return Ok(ActionLockGuard {
            _exec: exec,
            paths,
            uid,
            lock_token: lock_token.map(str::to_owned),
        });
    }
}
pub fn parse(value: Value) -> Result<Request> {
    let request: Request = serde_json::from_value(value.clone())
        .map_err(|_| Error::Config("invalid desktop request; run kite docs desktop/input"))?;
    let canonical = serde_json::to_value(&request)?;
    if value
        .as_object()
        .is_none_or(|o| o.keys().any(|k| canonical.get(k).is_none()))
    {
        return Err(Error::Config("unknown desktop parameter"));
    }
    request.validate()?;
    Ok(request)
}

pub async fn execute(config: &Config, request: Request) -> Result<Value> {
    request.validate()?;
    if cfg!(target_os = "macos") {
        return if matches!(request, Request::Status) {
            Ok(
                json!({"available":false,"reason":"agent_desktop_actions_unavailable_on_macos","backend":"macos"}),
            )
        } else {
            Err(Error::Config(
                "agent desktop actions are not supported on macOS; Sunshine streaming is separate",
            ))
        };
    }
    let Some(display) = config
        .environment
        .get("DISPLAY")
        .filter(|value| !value.is_empty())
    else {
        return if matches!(request, Request::Status) {
            Ok(json!({"available":false,"reason":"display_not_configured","backend":"x11"}))
        } else {
            Err(Error::Config("desktop display is not configured"))
        };
    };
    let node_dir = config
        .socket
        .parent()
        .ok_or(Error::Config("missing node directory"))?;

    match &request {
        Request::Lock {
            holder,
            ttl_ms,
            wait_ms,
            lock_token,
        } => {
            return acquire_desktop_lease(
                node_dir,
                display,
                holder.as_deref(),
                *ttl_ms,
                wait_ms.unwrap_or(DEFAULT_LOCK_WAIT_MS),
                lock_token.as_deref(),
            )
            .await;
        }
        Request::Unlock { lock_token } => {
            return release_desktop_lease(node_dir, display, lock_token).await;
        }
        _ => {}
    }

    let action_guard = if let Some((lock_token, wait_ms)) = request.lock_params() {
        Some(acquire_action_lock(node_dir, display, lock_token, wait_ms).await?)
    } else {
        None
    };

    let directory = node_dir.join("desktop-artifacts");
    let payload = adapter_payload(&request)?;
    let mut command = Command::new(&config.bun);
    command
        .arg(&config.backend)
        .arg("desktop")
        .env_remove("DISPLAY")
        .env_remove("XAUTHORITY")
        .env_remove("DBUS_SESSION_BUS_ADDRESS")
        .envs(&config.environment)
        .env("KITE_DESKTOP_ARTIFACTS", directory)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let exec_result: Result<Value> = tokio::time::timeout(Duration::from_secs(25), async {
        let mut child = command.spawn()?;
        let mut input = child
            .stdin
            .take()
            .ok_or(Error::Protocol("desktop input unavailable"))?;
        input.write_all(&payload).await?;
        input.shutdown().await?;
        drop(input);
        let mut bytes = Vec::new();
        child
            .stdout
            .take()
            .ok_or(Error::Protocol("desktop output unavailable"))?
            .take(256 * 1024 + 1)
            .read_to_end(&mut bytes)
            .await?;
        if bytes.len() > 256 * 1024 {
            return Err(Error::Protocol("desktop result too large"));
        }
        if !child.wait().await?.success() {
            return Err(Error::Protocol("desktop adapter exited"));
        }
        Ok::<Value, Error>(serde_json::from_slice(&bytes)?)
    })
    .await
    .map_err(|_| Error::Protocol("desktop action timed out; inspect before retrying"))
    .and_then(|inner| inner);

    if let Some(guard) = action_guard {
        guard.finish().await;
    }

    let value = exec_result?;
    if value["ok"] != true {
        let code = value["error"].as_str().unwrap_or("desktop_adapter_failed");
        // The adapter reports bounded codes, never command arguments or typed text.
        if matches!(request, Request::Status)
            && matches!(
                code,
                "x11_unavailable" | "wayland_session_unsupported" | "libx11_missing"
            )
        {
            return Ok(json!({"available":false,"reason":code,"backend":"x11"}));
        }
        return Err(Error::Remote(format!(
            "desktop: {}",
            code.chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
                .take(80)
                .collect::<String>()
        )));
    }
    let mut result = value["result"].clone();
    if matches!(request, Request::Status)
        && let Some(obj) = result.as_object_mut()
    {
        obj.insert("lock".into(), inspect_lock_status(node_dir, display));
    }
    Ok(result)
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}

fn unavailable_handoff(reason: &str, backend: &str) -> Value {
    json!({
        "available": false,
        "reason": reason,
        "backend": backend,
        "captured_ms": now_ms(),
    })
}

fn validate_handoff_result(mut result: Value) -> Result<Value> {
    let Some(obj) = result.as_object_mut() else {
        return Err(Error::Protocol("invalid desktop handoff response"));
    };
    let available = obj
        .get("available")
        .and_then(Value::as_bool)
        .ok_or(Error::Protocol("desktop handoff missing availability"))?;
    if !obj.get("backend").is_some_and(Value::is_string) {
        obj.insert(
            "backend".into(),
            json!(if cfg!(target_os = "macos") {
                "macos"
            } else {
                "x11"
            }),
        );
    }
    if !obj.get("captured_ms").is_some_and(Value::is_i64) {
        obj.insert("captured_ms".into(), json!(now_ms()));
    }
    if let Some(encoded) = obj
        .get("screenshot_png_base64")
        .and_then(Value::as_str)
        .map(str::to_owned)
    {
        if !available || encoded.len() > MAX_HANDOFF_BASE64 {
            return Err(Error::Protocol("desktop handoff screenshot exceeds limit"));
        }
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(encoded.as_bytes())
            .map_err(|_| Error::Protocol("invalid desktop handoff base64"))?;
        if decoded.len() > MAX_HANDOFF_IMAGE || !decoded.starts_with(b"\x89PNG\r\n\x1a\n") {
            return Err(Error::Protocol("invalid desktop handoff PNG"));
        }
        let valid_sha = obj
            .get("screenshot_sha256")
            .and_then(Value::as_str)
            .is_some_and(|sha| {
                sha.len() == 64 && sha.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            });
        if !valid_sha {
            return Err(Error::Protocol("invalid desktop handoff sha256"));
        }
    } else if obj
        .get("screenshot_png_base64")
        .is_some_and(|v| !v.is_null())
    {
        return Err(Error::Protocol("invalid desktop handoff screenshot field"));
    }
    Ok(result)
}

pub async fn handoff(config: &Config) -> Result<Value> {
    if cfg!(target_os = "macos") {
        return Ok(unavailable_handoff(
            "agent_desktop_actions_unavailable_on_macos",
            "macos",
        ));
    }
    if config
        .environment
        .get("DISPLAY")
        .is_none_or(String::is_empty)
    {
        return Ok(unavailable_handoff("display_not_configured", "x11"));
    }
    let directory = config
        .socket
        .parent()
        .ok_or(Error::Config("missing node directory"))?
        .join("desktop-artifacts");
    let mut command = Command::new(&config.bun);
    command
        .arg(&config.backend)
        .arg("desktop")
        .env_remove("DISPLAY")
        .env_remove("XAUTHORITY")
        .env_remove("DBUS_SESSION_BUS_ADDRESS")
        .envs(&config.environment)
        .env("KITE_DESKTOP_ARTIFACTS", directory)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let value: Value = tokio::time::timeout(Duration::from_secs(25), async {
        let mut child = command.spawn()?;
        let mut input = child
            .stdin
            .take()
            .ok_or(Error::Protocol("desktop input unavailable"))?;
        input
            .write_all(&serde_json::to_vec(&json!({"action": "handoff"}))?)
            .await?;
        input.shutdown().await?;
        drop(input);
        let mut bytes = Vec::new();
        child
            .stdout
            .take()
            .ok_or(Error::Protocol("desktop output unavailable"))?
            .take((MAX_HANDOFF_STDOUT + 1) as u64)
            .read_to_end(&mut bytes)
            .await?;
        if bytes.len() > MAX_HANDOFF_STDOUT {
            return Err(Error::Protocol("desktop handoff result too large"));
        }
        if !child.wait().await?.success() {
            return Err(Error::Protocol("desktop adapter exited"));
        }
        Ok::<Value, Error>(serde_json::from_slice(&bytes)?)
    })
    .await
    .map_err(|_| Error::Protocol("desktop handoff timed out"))??;
    if value["ok"] != true {
        let code = value["error"].as_str().unwrap_or("desktop_adapter_failed");
        if matches!(
            code,
            "display_not_configured"
                | "x11_unavailable"
                | "wayland_session_unsupported"
                | "libx11_missing"
                | "unsupported_x11_architecture"
        ) {
            return Ok(unavailable_handoff(code, "x11"));
        }
        return Err(Error::Remote(format!(
            "desktop: {}",
            code.chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
                .take(80)
                .collect::<String>()
        )));
    }
    validate_handoff_result(value["result"].clone())
}

pub fn image(socket: &Path, value: &Value) -> Result<Option<Vec<u8>>> {
    if value["unchanged"] == true || value.get("path").is_none() {
        return Ok(None);
    }
    let root = socket
        .parent()
        .ok_or(Error::Protocol("missing artifact root"))?
        .join("desktop-artifacts")
        .canonicalize()?;
    let file = Path::new(
        value["path"]
            .as_str()
            .ok_or(Error::Protocol("image path missing"))?,
    )
    .canonicalize()?;
    if file.parent() != Some(root.as_path())
        || !file
            .file_name()
            .is_some_and(|name| name.to_string_lossy().starts_with("shot-"))
    {
        return Err(Error::Protocol(
            "image is outside the private artifact directory",
        ));
    }
    let metadata = fs::metadata(&file)?;
    if !metadata.is_file() || metadata.len() > MAX_IMAGE {
        return Err(Error::Protocol("invalid desktop image size"));
    }
    let bytes = fs::read(file)?;
    if !bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Err(Error::Protocol("desktop image is not PNG"));
    }
    Ok(Some(bytes))
}

pub struct Cli {
    pub request: Request,
    pub output: Option<PathBuf>,
}
pub fn cli(args: &[String]) -> Result<Cli> {
    let env_token = std::env::var(LOCK_TOKEN_ENV).ok().filter(|v| !v.is_empty());
    cli_with_env_token(args, env_token.as_deref())
}

fn cli_with_env_token(raw_args: &[String], env_token: Option<&str>) -> Result<Cli> {
    let mut lock_token: Option<String> = None;
    let mut wait_ms: Option<u64> = None;
    let mut filtered: Vec<String> = Vec::with_capacity(raw_args.len());
    let mut i = 0;
    let mut after_double_dash = false;
    while i < raw_args.len() {
        let arg = &raw_args[i];
        if after_double_dash {
            filtered.push(arg.clone());
            i += 1;
            continue;
        }
        if arg == "--" {
            after_double_dash = true;
            filtered.push(arg.clone());
            i += 1;
            continue;
        }
        if arg == "--lock-token" {
            let val = raw_args
                .get(i + 1)
                .ok_or(Error::Config("missing --lock-token value"))?;
            lock_token = Some(val.clone());
            i += 2;
            continue;
        }
        if arg == "--wait-ms" {
            let val = raw_args
                .get(i + 1)
                .and_then(|s| s.parse::<u64>().ok())
                .ok_or(Error::Config("invalid --wait-ms value"))?;
            wait_ms = Some(val);
            i += 2;
            continue;
        }
        filtered.push(arg.clone());
        i += 1;
    }

    let args = &filtered;
    let action = args.first().map(String::as_str).unwrap_or("status");
    let mut value = json!({"action":action});
    let number = |index: usize| -> Result<i64> {
        args.get(index)
            .and_then(|s| s.parse().ok())
            .ok_or(Error::Config(
                "desktop coordinate/count is missing or invalid",
            ))
    };
    let mut output = None;
    match action {
        "status" if args.len() <= 1 => {
            if lock_token.is_some() || wait_ms.is_some() {
                return Err(Error::Config("status does not accept lock options"));
            }
        }
        "windows" if args.len() <= 2 => {
            if lock_token.is_some() || wait_ms.is_some() {
                return Err(Error::Config("windows does not accept lock options"));
            }
            if args.len() == 2 {
                value["limit"] = json!(number(1)?);
            }
        }
        "lock" => {
            let mut idx = 1;
            while idx < args.len() {
                match args[idx].as_str() {
                    "--holder" => {
                        idx += 1;
                        value["holder"] = json!(
                            args.get(idx)
                                .ok_or(Error::Config("missing --holder value"))?
                        );
                        idx += 1;
                    }
                    "--ttl-ms" => {
                        idx += 1;
                        let ttl = args
                            .get(idx)
                            .and_then(|s| s.parse::<u64>().ok())
                            .ok_or(Error::Config("invalid --ttl-ms value"))?;
                        value["ttl_ms"] = json!(ttl);
                        idx += 1;
                    }
                    _ => return Err(Error::Config("unknown desktop lock option")),
                }
            }
            if let Some(tok) = lock_token.take() {
                value["lock_token"] = json!(tok);
            }
            if let Some(wait) = wait_ms {
                value["wait_ms"] = json!(wait);
            }
        }
        "unlock" if args.len() == 1 => {
            if wait_ms.is_some() {
                return Err(Error::Config("unlock does not accept --wait-ms"));
            }
            let tok = lock_token
                .take()
                .or_else(|| env_token.map(str::to_owned))
                .ok_or(Error::Config(
                    "unlock requires --lock-token or KITE_DESKTOP_LOCK_TOKEN",
                ))?;
            value["lock_token"] = json!(tok);
        }
        "move" if args.len() == 3 => {
            value["x"] = json!(number(1)?);
            value["y"] = json!(number(2)?);
        }
        "click" if args.len() == 3 || args.len() == 4 => {
            value["x"] = json!(number(1)?);
            value["y"] = json!(number(2)?);
            if let Some(button) = args.get(3) {
                value["button"] = json!(button);
            }
        }
        "scroll" if args.len() == 3 || args.len() == 6 => {
            value["dx"] = json!(number(1)?);
            value["dy"] = json!(number(2)?);
            if args.len() == 6 {
                if args[3] != "--at" {
                    return Err(Error::Config("scroll accepts --at X Y"));
                }
                value["x"] = json!(number(4)?);
                value["y"] = json!(number(5)?);
            }
        }
        "key" => value["keys"] = json!(&args[1..]),
        "type" if args.len() == 2 && args[1] == "--stdin" => {
            use std::io::Read;
            let mut text = String::new();
            std::io::stdin().take(2049).read_to_string(&mut text)?;
            value["text"] = json!(text);
        }
        "launch" => {
            let mut start = 1;
            if args.get(start).map(String::as_str) == Some("--cwd") {
                start += 1;
                let path = args
                    .get(start)
                    .ok_or(Error::Config("launch requires a cwd"))?;
                value["cwd"] = json!(std::env::current_dir()?.join(path));
                start += 1;
            }
            if args.get(start).map(String::as_str) != Some("--") {
                return Err(Error::Config("launch requires -- followed by an argv"));
            }
            value["argv"] = json!(&args[start + 1..]);
        }
        "screenshot" => {
            let mut idx = 1;
            while idx < args.len() {
                match args[idx].as_str() {
                    "--region" => {
                        value["region"] = json!({"x":number(idx+1)?,"y":number(idx+2)?,"width":number(idx+3)?,"height":number(idx+4)?});
                        idx += 5;
                    }
                    "--known-sha256" => {
                        idx += 1;
                        value["known_sha256"] = json!(
                            args.get(idx)
                                .ok_or(Error::Config("missing screenshot hash"))?
                        );
                        idx += 1;
                    }
                    "--output" => {
                        idx += 1;
                        output = Some(PathBuf::from(
                            args.get(idx)
                                .ok_or(Error::Config("missing screenshot destination"))?,
                        ));
                        idx += 1;
                    }
                    _ => return Err(Error::Config("unknown screenshot option")),
                }
            }
        }
        _ => {
            return Err(Error::Config(
                "unknown desktop command; run kite docs desktop",
            ));
        }
    }
    if matches!(
        action,
        "screenshot" | "move" | "click" | "scroll" | "key" | "type" | "launch"
    ) {
        if let Some(tok) = lock_token.or_else(|| env_token.map(str::to_owned)) {
            value["lock_token"] = json!(tok);
        }
        if let Some(wait) = wait_ms {
            value["wait_ms"] = json!(wait);
        }
    }
    Ok(Cli {
        request: parse(value)?,
        output,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn malformed_actions_and_option_injection_never_reach_the_adapter() {
        for value in [
            json!({"action":"shell","command":"bad"}),
            json!({"action":"status","command":"bad"}),
            json!({"action":"key","keys":["--window"]}),
            json!({"action":"scroll","dx":0,"dy":51}),
            json!({"action":"scroll","dx":0,"dy":1,"x":2}),
            json!({"action":"launch","argv":["app"],"cwd":"relative"}),
        ] {
            assert!(parse(value).is_err());
        }
        assert!(parse(json!({"action":"type","text":"test\n你好"})).is_ok());
    }
    #[tokio::test]
    async fn an_unconfigured_desktop_is_not_a_healthy_desktop() {
        let root = tempfile::tempdir().unwrap();
        let config = super::super::tests::config(root.path());
        let (expected_reason, expected_backend) = if cfg!(target_os = "macos") {
            ("agent_desktop_actions_unavailable_on_macos", "macos")
        } else {
            ("display_not_configured", "x11")
        };
        let status = execute(&config, Request::Status).await.unwrap();
        assert_eq!(status["available"], false);
        assert_eq!(status["reason"], expected_reason);
        assert_eq!(status["backend"], expected_backend);
        let snap = handoff(&config).await.unwrap();
        assert_eq!(snap["available"], false);
        assert_eq!(snap["reason"], expected_reason);
        assert_eq!(snap["backend"], expected_backend);
        assert!(snap["captured_ms"].as_i64().is_some_and(|ms| ms > 0));
        assert!(
            execute(
                &config,
                Request::Move {
                    x: 1,
                    y: 1,
                    lock_token: None,
                    wait_ms: None,
                },
            )
            .await
            .is_err()
        );
    }

    #[test]
    fn lock_cli_and_request_validation_enforces_bounds_and_preserves_launch_argv() {
        let valid_tok = "a".repeat(32);
        assert!(
            parse(json!({"action":"lock","holder":"agent-1","ttl_ms":5000,"wait_ms":1000})).is_ok()
        );
        assert!(parse(json!({"action":"unlock","lock_token":valid_tok})).is_ok());
        assert!(
            parse(json!({"action":"click","x":1,"y":2,"lock_token":valid_tok,"wait_ms":500}))
                .is_ok()
        );

        for bad in [
            json!({"action":"lock","holder":"has space"}),
            json!({"action":"lock","holder":""}),
            json!({"action":"lock","ttl_ms":999}),
            json!({"action":"lock","ttl_ms":300_001}),
            json!({"action":"lock","wait_ms":60_001}),
            json!({"action":"lock","lock_token":"not-hex"}),
            json!({"action":"unlock"}),
            json!({"action":"unlock","lock_token":"short"}),
            json!({"action":"click","x":1,"y":2,"wait_ms":60_001}),
            json!({"action":"status","lock_token":valid_tok}),
        ] {
            assert!(parse(bad.clone()).is_err(), "expected error for {bad}");
        }

        // CLI: `--lock-token` / `--wait-ms` after `--` in `launch` must pass verbatim to argv.
        let launch = cli_with_env_token(
            &[
                "launch".into(),
                "--wait-ms".into(),
                "1200".into(),
                "--".into(),
                "my-app".into(),
                "--lock-token".into(),
                "app-value".into(),
                "--wait-ms".into(),
                "999999".into(),
            ],
            Some(&valid_tok),
        )
        .unwrap();
        match launch.request {
            Request::Launch {
                argv,
                lock_token,
                wait_ms,
                ..
            } => {
                assert_eq!(
                    argv,
                    vec!["my-app", "--lock-token", "app-value", "--wait-ms", "999999"]
                );
                assert_eq!(lock_token.as_deref(), Some(valid_tok.as_str()));
                assert_eq!(wait_ms, Some(1200));
            }
            other => panic!("unexpected request: {other:?}"),
        }

        // CLI: exported KITE_DESKTOP_LOCK_TOKEN must NOT break `status` or `windows`,
        // and IS picked up automatically by `unlock` and mutating actions.
        assert!(matches!(
            cli_with_env_token(&["status".into()], Some(&valid_tok))
                .unwrap()
                .request,
            Request::Status
        ));
        assert!(matches!(
            cli_with_env_token(&["unlock".into()], Some(&valid_tok)).unwrap().request,
            Request::Unlock { lock_token } if lock_token == valid_tok
        ));
        assert!(cli_with_env_token(&["unlock".into()], None).is_err());

        // `adapter_payload` strips `lock_token` and `wait_ms` so secrets never reach Bun stdin.
        let stripped: Value = serde_json::from_slice(
            &adapter_payload(&Request::Click {
                x: 10,
                y: 20,
                button: Button::Left,
                lock_token: Some(valid_tok),
                wait_ms: Some(500),
            })
            .unwrap(),
        )
        .unwrap();
        assert!(stripped.get("lock_token").is_none());
        assert!(stripped.get("wait_ms").is_none());
        assert_eq!(stripped["x"], 10);
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn desktop_lock_waits_for_release_protects_tokens_and_isolates_displays() {
        let root = tempfile::tempdir().unwrap();
        let node_dir = root.path();

        // 1. Agent A acquires `:10` lock; status exposes holder/expiry but NEVER token.
        let lock_a =
            acquire_desktop_lease(node_dir, ":10", Some("agent-a"), Some(5_000), 1_000, None)
                .await
                .unwrap();
        assert_eq!(lock_a["locked"], true);
        assert_eq!(lock_a["renewed"], false);
        assert_eq!(lock_a["holder"], "agent-a");
        let token_a = lock_a["token"].as_str().unwrap().to_string();
        assert_eq!(token_a.len(), 32);

        let status = inspect_lock_status(node_dir, ":10.0");
        assert_eq!(status["locked"], true);
        assert_eq!(status["holder"], "agent-a");
        assert!(
            status.get("token").is_none(),
            "status must never leak secret lock token"
        );

        // 2. Display isolation: `:11` acquires immediately while `:10` is locked.
        let lock_11 =
            acquire_desktop_lease(node_dir, ":11", Some("agent-11"), Some(5_000), 0, None)
                .await
                .unwrap();
        assert_eq!(lock_11["locked"], true);

        // 3. Mismatched unlock fails closed and preserves Agent A's lock.
        let wrong_tok = "b".repeat(32);
        let mismatch_unlock = release_desktop_lease(node_dir, ":10", &wrong_tok)
            .await
            .err()
            .unwrap()
            .to_string();
        assert!(
            mismatch_unlock.contains("desktop_lock_mismatch"),
            "unexpected unlock mismatch error: {mismatch_unlock}"
        );
        assert_eq!(inspect_lock_status(node_dir, ":10")["locked"], true);

        // 4. Stale/mismatched token on action fails closed immediately without waiting.
        let action_start = Instant::now();
        let err = acquire_action_lock(node_dir, ":10", Some(&wrong_tok), 2_000)
            .await
            .err()
            .unwrap()
            .to_string();
        assert!(
            err.contains("desktop_lock_mismatch") && err.contains("agent-a"),
            "unexpected error: {err}"
        );
        assert!(
            action_start.elapsed() < Duration::from_millis(500),
            "mismatched action token must fail immediately without waiting"
        );

        // 5. Agent B waiting for `:10.0` (canonicalized to `:10`) times out with holder details when wait=120ms.
        let timeout_err =
            acquire_desktop_lease(node_dir, ":10.0", Some("agent-b"), Some(5_000), 120, None)
                .await
                .err()
                .unwrap()
                .to_string();
        assert!(timeout_err.contains("desktop_locked") && timeout_err.contains("agent-a"));

        // 6. Agent B waits while Agent A releases after 120ms -> Agent B acquires promptly!
        let dir_clone = node_dir.to_path_buf();
        let tok_clone = token_a.clone();
        let releaser = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(120)).await;
            release_desktop_lease(&dir_clone, ":10", &tok_clone)
                .await
                .unwrap()
        });
        let lock_b =
            acquire_desktop_lease(node_dir, ":10.0", Some("agent-b"), Some(5_000), 3_000, None)
                .await
                .unwrap();
        let rel = releaser.await.unwrap();
        assert_eq!(rel["released"], true);
        assert_eq!(lock_b["locked"], true);
        assert_eq!(lock_b["holder"], "agent-b");
        assert!(lock_b["waited_ms"].as_u64().unwrap() >= 80);
        let token_b = lock_b["token"].as_str().unwrap().to_string();
        assert_ne!(token_a, token_b);

        // 7. Re-locking with matching token renews cleanly.
        let renewed = acquire_desktop_lease(
            node_dir,
            ":10",
            Some("agent-b"),
            Some(10_000),
            0,
            Some(&token_b),
        )
        .await
        .unwrap();
        assert_eq!(renewed["renewed"], true);
        assert_eq!(renewed["token"], token_b);

        // 8. Releasing Agent B unlocks cleanly; old token fails closed on action, renewal, and second unlock.
        assert_eq!(
            release_desktop_lease(node_dir, ":10", &token_b)
                .await
                .unwrap()["released"],
            true
        );
        let invalid_err = acquire_action_lock(node_dir, ":10", Some(&token_b), 0)
            .await
            .err()
            .unwrap()
            .to_string();
        assert!(
            invalid_err.contains("desktop_lock_invalid"),
            "unexpected error: {invalid_err}"
        );
        let renew_after_release = acquire_desktop_lease(
            node_dir,
            ":10",
            Some("agent-b"),
            Some(5_000),
            1_000,
            Some(&token_b),
        )
        .await
        .err()
        .unwrap()
        .to_string();
        assert!(
            renew_after_release.contains("desktop_lock_invalid"),
            "released token renewal must fail closed instead of minting new lease: {renew_after_release}"
        );
        assert_eq!(
            inspect_lock_status(node_dir, ":10")["locked"],
            false,
            "failed renewal must not create a new lease"
        );
        let second_unlock = release_desktop_lease(node_dir, ":10", &token_b)
            .await
            .err()
            .unwrap()
            .to_string();
        assert!(
            second_unlock.contains("desktop_lock_invalid"),
            "unlock with already-released token must fail closed: {second_unlock}"
        );
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn desktop_lock_renewal_never_mints_new_lease_and_respects_wait_bounds() {
        let root = tempfile::tempdir().unwrap();
        let node_dir = root.path();

        // 1. B-8: Agent A acquires a short lease; Agent B immediately tries explicit renewal with a
        //    mismatched valid-format token and wait_ms=2000 -> MUST fail closed immediately instead
        //    of waiting for A to expire and minting a new lease.
        let lock_a = acquire_desktop_lease(node_dir, ":20", Some("agent-a"), Some(1_000), 0, None)
            .await
            .unwrap();
        let token_a = lock_a["token"].as_str().unwrap().to_string();
        let other_tok = "c".repeat(32);

        let mismatch_start = Instant::now();
        let mismatch_renew = acquire_desktop_lease(
            node_dir,
            ":20",
            Some("agent-b"),
            Some(5_000),
            2_000,
            Some(&other_tok),
        )
        .await
        .err()
        .unwrap()
        .to_string();
        assert!(
            mismatch_renew.contains("desktop_lock_mismatch") && mismatch_renew.contains("agent-a"),
            "unexpected mismatch renewal error: {mismatch_renew}"
        );
        assert!(
            mismatch_start.elapsed() < Duration::from_millis(400),
            "mismatched explicit renewal must fail immediately, took {:?}",
            mismatch_start.elapsed()
        );

        // 2. B-8: Expire Agent A's lease -> explicit renewal and unlock with expired token BOTH fail
        //    closed with `desktop_lock_invalid` and leave display unlocked.
        let paths = display_lock_paths(node_dir, ":20");
        let mut lease: DesktopLease =
            serde_json::from_slice(&fs::read(&paths.lease_file).unwrap()).unwrap();
        lease.expires_ms = 1;
        atomic_write_lease(&paths.lease_file, &lease).unwrap();

        let expired_renew = acquire_desktop_lease(
            node_dir,
            ":20",
            Some("agent-a"),
            Some(5_000),
            1_000,
            Some(&token_a),
        )
        .await
        .err()
        .unwrap()
        .to_string();
        assert!(
            expired_renew.contains("desktop_lock_invalid"),
            "expired token renewal must fail closed: {expired_renew}"
        );
        assert_eq!(inspect_lock_status(node_dir, ":20")["locked"], false);

        // Re-write expired lease to verify unlock on expired lease also fails closed.
        atomic_write_lease(&paths.lease_file, &lease).unwrap();
        let expired_unlock = release_desktop_lease(node_dir, ":20", &token_a)
            .await
            .err()
            .unwrap()
            .to_string();
        assert!(
            expired_unlock.contains("desktop_lock_invalid"),
            "expired unlock must fail closed: {expired_unlock}"
        );

        // 3. B-9: Fixture holds `meta.lock` directly ->
        //    - `inspect_lock_status` returns busy in a single non-blocking attempt (NOT 2s).
        //    - `acquire_desktop_lease(wait_ms=0)` and `acquire_action_lock(wait_ms=0)` fail
        //      immediately (NOT 5s).
        //    - `acquire_desktop_lease(wait_ms=100)` respects 100ms bound (NOT 5s).
        let uid = ensure_private_lock_dir(&paths.dir).unwrap();
        {
            let _held_meta = try_acquire_file_lock(&paths.meta_lock, uid)
                .unwrap()
                .expect("acquire fixture meta.lock");

            let status_start = Instant::now();
            let status = inspect_lock_status(node_dir, ":20");
            assert_eq!(status["locked"], true);
            assert_eq!(status["busy"], true);
            assert!(
                status_start.elapsed() < Duration::from_millis(200),
                "status must be single-attempt non-blocking, took {:?}",
                status_start.elapsed()
            );

            let lock_zero_start = Instant::now();
            let lock_zero = acquire_desktop_lease(node_dir, ":20", Some("b"), None, 0, None)
                .await
                .err()
                .unwrap()
                .to_string();
            assert!(lock_zero.contains("desktop_busy"), "got: {lock_zero}");
            assert!(
                lock_zero_start.elapsed() < Duration::from_millis(200),
                "wait_ms=0 lock must not block 5s on meta.lock, took {:?}",
                lock_zero_start.elapsed()
            );

            let act_zero_start = Instant::now();
            let act_zero = acquire_action_lock(node_dir, ":20", None, 0)
                .await
                .err()
                .unwrap()
                .to_string();
            assert!(act_zero.contains("desktop_busy"), "got: {act_zero}");
            assert!(
                act_zero_start.elapsed() < Duration::from_millis(200),
                "wait_ms=0 action must not block 5s on meta.lock, took {:?}",
                act_zero_start.elapsed()
            );

            let lock_bounded_start = Instant::now();
            let lock_bounded = acquire_desktop_lease(node_dir, ":20", Some("b"), None, 100, None)
                .await
                .err()
                .unwrap()
                .to_string();
            assert!(lock_bounded.contains("desktop_busy"), "got: {lock_bounded}");
            assert!(
                lock_bounded_start.elapsed() < Duration::from_millis(600),
                "wait_ms=100 lock must respect remaining deadline, took {:?}",
                lock_bounded_start.elapsed()
            );
        }

        // 4. B-9: Fixture holds `exec.lock` WITH an active lease (simulating Agent A mid-screenshot)
        //    -> Agent B requesting `lock(wait_ms=0)` or lock-less action `wait_ms=0` receives
        //    `desktop_locked` with holder & expiry (NOT `desktop_busy`).
        //    Meanwhile Agent A's own explicit token with wait_ms=0 gets `desktop_busy`.
        let active_a =
            acquire_desktop_lease(node_dir, ":20", Some("agent-a"), Some(5_000), 0, None)
                .await
                .unwrap();
        let active_tok_a = active_a["token"].as_str().unwrap().to_string();
        {
            let _held_exec = try_acquire_file_lock(&paths.exec_lock, uid)
                .unwrap()
                .expect("acquire fixture exec.lock");

            let b_lock_err = acquire_desktop_lease(node_dir, ":20", Some("agent-b"), None, 0, None)
                .await
                .err()
                .unwrap()
                .to_string();
            assert!(
                b_lock_err.contains("desktop_locked")
                    && b_lock_err.contains("agent-a")
                    && b_lock_err.contains("expires in"),
                "lock contention under active lease must report desktop_locked with holder/TTL, got: {b_lock_err}"
            );

            let b_act_err = acquire_action_lock(node_dir, ":20", None, 0)
                .await
                .err()
                .unwrap()
                .to_string();
            assert!(
                b_act_err.contains("desktop_locked") && b_act_err.contains("agent-a"),
                "action contention under active lease must report desktop_locked, got: {b_act_err}"
            );

            // Also verify direct `contention_error_on_timeout` for exec.lock-only race with active lease.
            let timeout_err = contention_error_on_timeout(&paths, uid, None).to_string();
            assert!(
                timeout_err.contains("desktop_locked") && timeout_err.contains("agent-a"),
                "exec.lock timeout with active lease must report desktop_locked, got: {timeout_err}"
            );

            let self_busy = acquire_action_lock(node_dir, ":20", Some(&active_tok_a), 0)
                .await
                .err()
                .unwrap()
                .to_string();
            assert!(
                self_busy.contains("desktop_busy"),
                "owner overlapping own action on exec.lock should report desktop_busy, got: {self_busy}"
            );

            // And if owner's lease expires while waiting on exec.lock, explicit renewal fails closed.
            let mut exp_lease: DesktopLease =
                serde_json::from_slice(&fs::read(&paths.lease_file).unwrap()).unwrap();
            exp_lease.expires_ms = 1;
            atomic_write_lease(&paths.lease_file, &exp_lease).unwrap();
            let timeout_expired =
                contention_error_on_timeout(&paths, uid, Some(&active_tok_a)).to_string();
            assert!(
                timeout_expired.contains("desktop_lock_invalid"),
                "exec.lock timeout after own lease expired must report desktop_lock_invalid, got: {timeout_expired}"
            );

            // 5. B-9: Fixture holds `exec.lock` WITHOUT any active lease (pure single-step action)
            //    -> lock-less callers receive `desktop_busy`.
            let pure_busy_lock =
                acquire_desktop_lease(node_dir, ":20", Some("agent-b"), None, 0, None)
                    .await
                    .err()
                    .unwrap()
                    .to_string();
            assert!(
                pure_busy_lock.contains("desktop_busy"),
                "pure exec.lock contention without lease must report desktop_busy, got: {pure_busy_lock}"
            );
            let pure_busy_act = acquire_action_lock(node_dir, ":20", None, 0)
                .await
                .err()
                .unwrap()
                .to_string();
            assert!(
                pure_busy_act.contains("desktop_busy"),
                "pure exec.lock action contention without lease must report desktop_busy, got: {pure_busy_act}"
            );
        }
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn expired_lease_auto_reclaims_and_concurrent_actions_serialize_end_to_end() {
        let root = tempfile::tempdir().unwrap();
        let mut config = super::super::tests::config(root.path());
        config.environment.insert("DISPLAY".into(), ":99".into());

        // Fake adapter binary (sh script) that records overlap in a counter file and echoes stdin.
        let overlap_flag = root.path().join("overlap.txt");
        let active_flag = root.path().join("active.txt");
        let stdin_capture = root.path().join("last_stdin.json");
        let script = root.path().join("fake-bun.sh");
        fs::write(
            &script,
            format!(
                r#"#!/bin/sh
set -eu
cat > "{stdin}"
if [ -f "{active}" ]; then
  echo "OVERLAP" > "{overlap}"
fi
touch "{active}"
sleep 0.12
rm -f "{active}"
printf '{{"ok":true,"result":{{"dispatched":true,"display":":99"}}}}\n'
"#,
                stdin = stdin_capture.display(),
                active = active_flag.display(),
                overlap = overlap_flag.display(),
            ),
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
        config.bun = script;
        config.backend = root.path().join("unused-backend");

        // 1. Two concurrent lock-less actions serialize cleanly under exec.lock (zero overlap!).
        let (r1, r2) = tokio::join!(
            execute(
                &config,
                Request::Click {
                    x: 1,
                    y: 2,
                    button: Button::Left,
                    lock_token: None,
                    wait_ms: Some(5_000),
                },
            ),
            execute(
                &config,
                Request::Click {
                    x: 3,
                    y: 4,
                    button: Button::Left,
                    lock_token: None,
                    wait_ms: Some(5_000),
                },
            ),
        );
        assert!(r1.is_ok() && r2.is_ok(), "r1={r1:?} r2={r2:?}");
        assert!(
            !overlap_flag.exists(),
            "concurrent desktop actions overlapped!"
        );

        // 2. Acquire short 1s lease, execute action with token (strips token from adapter stdin),
        //    then simulate expiry and verify another agent automatically reclaims!
        let locked = execute(
            &config,
            Request::Lock {
                holder: Some("agent-1".into()),
                ttl_ms: Some(1_000),
                wait_ms: Some(1_000),
                lock_token: None,
            },
        )
        .await
        .unwrap();
        let token = locked["token"].as_str().unwrap().to_string();

        execute(
            &config,
            Request::Move {
                x: 5,
                y: 6,
                lock_token: Some(token.clone()),
                wait_ms: Some(1_000),
            },
        )
        .await
        .unwrap();
        let forwarded: Value = serde_json::from_slice(&fs::read(&stdin_capture).unwrap()).unwrap();
        assert!(
            forwarded.get("lock_token").is_none(),
            "lock_token leaked to adapter stdin"
        );
        assert!(
            forwarded.get("wait_ms").is_none(),
            "wait_ms leaked to adapter stdin"
        );

        // Expire the lease file directly and verify Agent 2 reclaims without waiting.
        let paths = display_lock_paths(config.socket.parent().unwrap(), ":99");
        let mut lease: DesktopLease =
            serde_json::from_slice(&fs::read(&paths.lease_file).unwrap()).unwrap();
        lease.expires_ms = 1;
        atomic_write_lease(&paths.lease_file, &lease).unwrap();

        let reclaimed = execute(
            &config,
            Request::Lock {
                holder: Some("agent-2".into()),
                ttl_ms: Some(5_000),
                wait_ms: Some(0),
                lock_token: None,
            },
        )
        .await
        .unwrap();
        assert_eq!(reclaimed["holder"], "agent-2");
        assert_ne!(reclaimed["token"], token);

        // `status` returns lock holder/expiry without leaking secret token or blocking.
        let status = execute(&config, Request::Status).await.unwrap();
        assert_eq!(status["lock"]["locked"], true);
        assert_eq!(status["lock"]["holder"], "agent-2");
        assert!(status["lock"].get("token").is_none());

        // 3. Fail-closed on corrupt/world-readable lease file (preserving file).
        fs::set_permissions(&paths.lease_file, fs::Permissions::from_mode(0o644)).unwrap();
        let perm_err = execute(
            &config,
            Request::Lock {
                holder: Some("agent-3".into()),
                ttl_ms: Some(5_000),
                wait_ms: Some(0),
                lock_token: None,
            },
        )
        .await
        .err()
        .unwrap()
        .to_string();
        assert!(
            perm_err.contains("desktop_lock_corrupt"),
            "unexpected error: {perm_err}"
        );
    }
    #[test]
    fn desktop_handoff_validates_png_magic_sha256_and_size_bounds() {
        let valid_png = b"\x89PNG\r\n\x1a\nfake-body";
        let valid_b64 = base64::engine::general_purpose::STANDARD.encode(valid_png);
        let ok = validate_handoff_result(json!({
            "available": true,
            "backend": "x11",
            "display": ":10",
            "width": 1280,
            "height": 720,
            "active_window": {"id": "0x1", "title": "Terminal", "x": 0, "y": 0, "width": 800, "height": 600},
            "screenshot_png_base64": valid_b64,
            "screenshot_sha256": "a".repeat(64),
            "captured_ms": 12345
        }))
        .unwrap();
        assert_eq!(ok["available"], true);
        assert_eq!(ok["active_window"]["title"], "Terminal");

        // Reject non-PNG bytes
        let bad_png = base64::engine::general_purpose::STANDARD.encode(b"not-a-png");
        assert!(
            validate_handoff_result(json!({
                "available": true,
                "backend": "x11",
                "screenshot_png_base64": bad_png,
                "screenshot_sha256": "a".repeat(64),
                "captured_ms": 12345
            }))
            .is_err()
        );

        // Reject oversized PNG (> 2 MiB)
        let mut huge = b"\x89PNG\r\n\x1a\n".to_vec();
        huge.resize(MAX_HANDOFF_IMAGE + 1, 0);
        let huge_b64 = base64::engine::general_purpose::STANDARD.encode(&huge);
        assert!(
            validate_handoff_result(json!({
                "available": true,
                "backend": "x11",
                "screenshot_png_base64": huge_b64,
                "screenshot_sha256": "a".repeat(64),
                "captured_ms": 12345
            }))
            .is_err()
        );

        // Reject invalid sha256
        assert!(
            validate_handoff_result(json!({
                "available": true,
                "backend": "x11",
                "screenshot_png_base64": valid_b64,
                "screenshot_sha256": "not-hex",
                "captured_ms": 12345
            }))
            .is_err()
        );
    }

    #[tokio::test]
    async fn host_node_handoff_wire_round_trips_through_core_parser() {
        let root = tempfile::tempdir().unwrap();
        let config = super::super::tests::config(root.path());

        // Unavailable handoff produced by host_node::desktop::handoff parses cleanly in Core.
        let unavailable_value = handoff(&config).await.unwrap();
        let unavailable_bytes = serde_json::to_vec(&unavailable_value).unwrap();
        let unavailable_ctx =
            crate::core::parse_handoff_response("host-1".into(), &unavailable_bytes).unwrap();
        assert_eq!(unavailable_ctx.host_id, "host-1");
        assert!(!unavailable_ctx.available);
        assert!(unavailable_ctx.screenshot_png.is_none());
        assert!(unavailable_ctx.reason.is_some());

        // Validated available handoff wire payload round-trips byte-for-byte into Core.
        let png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
        let encoded = base64::engine::general_purpose::STANDARD.encode(png);
        let validated = validate_handoff_result(json!({
            "available": true,
            "backend": "x11",
            "display": ":10",
            "active_window": {
                "id": "0x100",
                "title": "Code — Kite",
                "x": 10,
                "y": 20,
                "width": 1920,
                "height": 1080
            },
            "width": 1920,
            "height": 1080,
            "screenshot_png_base64": encoded,
            "screenshot_sha256": "c".repeat(64),
            "captured_ms": 1733640000123i64
        }))
        .unwrap();
        let wire_bytes = serde_json::to_vec(&validated).unwrap();
        let ctx = crate::core::parse_handoff_response("host-1".into(), &wire_bytes).unwrap();
        assert!(ctx.available);
        assert_eq!(ctx.backend, "x11");
        assert_eq!(ctx.display.as_deref(), Some(":10"));
        assert_eq!(ctx.active_window_title.as_deref(), Some("Code — Kite"));
        assert_eq!((ctx.width, ctx.height), (1920, 1080));
        assert_eq!(ctx.screenshot_png.as_deref(), Some(png.as_slice()));
        assert_eq!(ctx.screenshot_sha256, Some("c".repeat(64)));
        assert_eq!(ctx.captured_ms, 1733640000123);
    }
}
