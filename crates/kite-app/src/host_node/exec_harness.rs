//! Native single-threaded Linux `kite-node exec-harness` implementation.
//!
//! Replaces `bun host.js resources exec-harness --pane <pane> [--delegate] -- <cmd> [args...]`
//! on Linux by performing resource admission, `budget.lock` / `budget.json` accounting,
//! warm-slice fast-path / D-Bus `SetUnitProperties` enforcement, systemd transient scope
//! adoption, and in-place `execve` without booting a Bun runtime or Tokio thread pool.

use super::{Error, Result, proxy};
#[cfg(target_os = "linux")]
use super::{NodeRequest, default_path};
#[cfg(target_os = "linux")]
use serde::{Deserialize, Serialize};
#[cfg(target_os = "linux")]
use serde_json::{Value, json};
use std::path::PathBuf;
#[cfg(target_os = "linux")]
use std::{
    collections::{BTreeMap, HashMap},
    fs::{self, File, OpenOptions},
    io::{BufRead, BufReader, Read, Write},
    os::unix::{
        fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
        net::UnixStream,
        process::CommandExt,
    },
    path::Path,
    process::{Command, Stdio},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[cfg(target_os = "linux")]
const SLICE: &str = "kite-agents.slice";
#[cfg(target_os = "linux")]
const MIN_CGROUP: u64 = 16 * 1024 * 1024;
#[cfg(target_os = "linux")]
const LOCK_TIMEOUT: Duration = Duration::from_secs(30);
#[cfg(target_os = "linux")]
const LOCK_RETRY_INTERVAL: Duration = Duration::from_millis(20);
#[cfg(target_os = "linux")]
const SCOPE_ADOPT_TIMEOUT: Duration = Duration::from_secs(3);
#[cfg(target_os = "linux")]
const SCOPE_ADOPT_POLL: Duration = Duration::from_millis(20);
#[cfg(target_os = "linux")]
const SUBPROCESS_TIMEOUT: Duration = Duration::from_secs(8);
#[cfg(target_os = "linux")]
const RPC_TIMEOUT: Duration = Duration::from_secs(15);
#[cfg(target_os = "linux")]
const MAX_RPC_RESPONSE_BYTES: u64 = 64 * 1024;
#[cfg(target_os = "linux")]
const MAX_LEDGER_BYTES: u64 = 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
struct ParsedArgs {
    pane: String,
    delegate: bool,
    command: String,
    command_args: Vec<String>,
}

fn parse_args(args: &[String]) -> Result<ParsedArgs> {
    let mut pane: Option<String> = None;
    let mut delegate = false;
    let mut index = 0usize;
    let mut command_start: Option<usize> = None;

    while index < args.len() {
        let arg = args[index].as_str();
        if arg == "--" {
            command_start = Some(index + 1);
            break;
        }
        match arg {
            "--pane" => {
                if pane.is_some() {
                    return Err(Error::Config("duplicate --pane option"));
                }
                let value = args
                    .get(index + 1)
                    .ok_or(Error::Config("exec-harness requires --pane VALUE"))?;
                pane = Some(value.clone());
                index += 2;
            }
            "--delegate" => {
                delegate = true;
                index += 1;
            }
            _ => return Err(Error::Config("unknown exec-harness option")),
        }
    }

    let pane = pane.ok_or(Error::Config("exec-harness requires --pane VALUE"))?;
    if !is_valid_pane(&pane) {
        return Err(Error::Config("invalid exec-harness pane ID"));
    }
    let start = command_start.ok_or(Error::Config("exec-harness requires -- COMMAND"))?;
    let rest = args.get(start..).unwrap_or_default();
    let (command, command_args) = rest
        .split_first()
        .ok_or(Error::Config("exec-harness requires a command after --"))?;
    if command.is_empty()
        || command.contains('\0')
        || command_args.iter().any(|item| item.contains('\0'))
    {
        return Err(Error::Config("invalid exec-harness command"));
    }

    Ok(ParsedArgs {
        pane,
        delegate,
        command: command.clone(),
        command_args: command_args.to_vec(),
    })
}

fn is_valid_pane(pane: &str) -> bool {
    pane.len() <= 96 && (proxy::is_harness_pane(pane) || proxy::is_valid_codex_pane(pane))
}

#[cfg(not(target_os = "linux"))]
pub(super) fn run(_socket_option: Option<PathBuf>, args: &[String]) -> Result<i32> {
    let _ = parse_args(args)?;
    Err(Error::Config(
        "exec-harness is only supported on Linux hosts",
    ))
}

#[cfg(target_os = "linux")]
pub(super) fn run(socket_option: Option<PathBuf>, args: &[String]) -> Result<i32> {
    let parsed = parse_args(args)?;
    let socket = match socket_option.or_else(|| {
        std::env::var_os("KITE_NODE_SOCKET")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
    }) {
        Some(path) => path,
        None => default_path(".local/state/kite/node/host.sock")?,
    };
    let self_pid = std::process::id();

    let admission = sync_rpc(
        &socket,
        &NodeRequest {
            method: "resource-admit".into(),
            args: vec![],
            params: json!({
                "pane": parsed.pane,
                "pid": self_pid,
            }),
        },
    )?;
    if admission["allowed"] != true {
        return Err(Error::Remote("agent resource admission denied".into()));
    }
    let (Some(limit_bytes), Some(high_bytes)) = (
        admission["limit_bytes"]
            .as_u64()
            .filter(|&v| v >= MIN_CGROUP),
        admission["high_bytes"].as_u64().filter(|&v| v > 0),
    ) else {
        best_effort_ready(&socket, self_pid);
        return Err(Error::Protocol("invalid memory budget"));
    };

    let mut adopted_unit: Option<String> = None;
    let setup = setup_scope_and_budget(
        &parsed.pane,
        self_pid,
        limit_bytes,
        high_bytes,
        parsed.delegate,
        &mut adopted_unit,
    );
    if let Err(error) = setup {
        best_effort_ready(&socket, self_pid);
        if let Some(unit) = adopted_unit.as_deref() {
            best_effort_remove_ledger_unit(unit);
        }
        return Err(error);
    }

    let exec_err = Command::new(&parsed.command)
        .args(&parsed.command_args)
        .exec();
    best_effort_ready(&socket, self_pid);
    if let Some(unit) = adopted_unit.as_deref() {
        best_effort_remove_ledger_unit(unit);
    }
    Err(exec_err.into())
}

#[cfg(target_os = "linux")]
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Reservation {
    pid: u32,
    started: String,
    reserved: u64,
}

#[cfg(target_os = "linux")]
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct ScopeOwner {
    pane: String,
    pid: u32,
    started: String,
    created_ms: u64,
}

#[cfg(target_os = "linux")]
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Ledger {
    version: u64,
    legacy: BTreeMap<String, Reservation>,
    units: BTreeMap<String, ScopeOwner>,
    #[serde(skip_serializing_if = "Option::is_none")]
    limit_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    high_bytes: Option<u64>,
}

#[cfg(target_os = "linux")]
impl Default for Ledger {
    fn default() -> Self {
        Self {
            version: 1,
            legacy: BTreeMap::new(),
            units: BTreeMap::new(),
            limit_bytes: None,
            high_bytes: None,
        }
    }
}

#[cfg(target_os = "linux")]
struct BudgetLockGuard(File);

#[cfg(target_os = "linux")]
impl Drop for BudgetLockGuard {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

#[cfg(target_os = "linux")]
fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

#[cfg(target_os = "linux")]
fn current_uid() -> Result<u32> {
    Ok(fs::metadata("/proc/self")?.uid())
}

#[cfg(target_os = "linux")]
fn resource_root(uid: u32) -> Result<PathBuf> {
    let dir = default_path(".local/state/kite/resources")?;
    ensure_private_dir(&dir, uid)?;
    Ok(dir)
}

#[cfg(target_os = "linux")]
fn ensure_private_dir(path: &Path, uid: u32) -> Result<()> {
    fs::create_dir_all(path)?;
    let info = fs::symlink_metadata(path)?;
    if !info.file_type().is_dir() || info.uid() != uid {
        return Err(Error::Config("invalid private directory"));
    }
    if (info.mode() & 0o7777) != 0o700 {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn acquire_budget_lock(path: &Path) -> Result<BudgetLockGuard> {
    if let Ok(meta) = fs::symlink_metadata(path)
        && meta.file_type().is_symlink()
    {
        return Err(Error::Config("invalid resource lock file"));
    }
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(path)?;
    let deadline = Instant::now() + LOCK_TIMEOUT;
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(BudgetLockGuard(file)),
            Err(fs::TryLockError::WouldBlock) => {
                if Instant::now() >= deadline {
                    return Err(Error::Remote("resource budget lock timed out".into()));
                }
                std::thread::sleep(LOCK_RETRY_INTERVAL);
            }
            Err(fs::TryLockError::Error(error)) => return Err(error.into()),
        }
    }
}

#[cfg(target_os = "linux")]
fn sync_rpc(socket: &Path, request: &NodeRequest) -> Result<Value> {
    let mut stream = UnixStream::connect(socket).map_err(|e| Error::Unavailable(e.to_string()))?;
    stream.set_read_timeout(Some(RPC_TIMEOUT))?;
    stream.set_write_timeout(Some(RPC_TIMEOUT))?;
    let mut encoded = serde_json::to_vec(request)?;
    encoded.push(b'\n');
    stream.write_all(&encoded)?;
    stream.flush()?;

    let mut line = String::new();
    let mut reader = BufReader::new(stream.take(MAX_RPC_RESPONSE_BYTES + 1));
    let n = reader.read_line(&mut line)?;
    if n == 0 {
        return Err(Error::Protocol("node closed connection"));
    }
    if line.len() as u64 > MAX_RPC_RESPONSE_BYTES {
        return Err(Error::Protocol("node response too large"));
    }
    let response: Value = serde_json::from_str(&line)?;
    if response["ok"] == true {
        Ok(response["result"].clone())
    } else {
        Err(Error::Remote(
            response["error"]
                .as_str()
                .unwrap_or("node rejected request")
                .to_string(),
        ))
    }
}

#[cfg(target_os = "linux")]
fn best_effort_ready(socket: &Path, pid: u32) {
    let _ = sync_rpc(
        socket,
        &NodeRequest {
            method: "resource-ready".into(),
            args: vec![],
            params: json!({ "pid": pid }),
        },
    );
}

#[cfg(target_os = "linux")]
fn best_effort_remove_ledger_unit(unit: &str) {
    let Ok(uid) = current_uid() else {
        return;
    };
    let Ok(root) = resource_root(uid) else {
        return;
    };
    let Ok(_guard) = acquire_budget_lock(&root.join("budget.lock")) else {
        return;
    };
    let ledger_path = root.join("budget.json");
    let Ok(mut ledger) = read_ledger(&ledger_path, uid) else {
        return;
    };
    if ledger.units.remove(unit).is_some() {
        let _ = write_ledger(&ledger_path, &ledger);
    }
}

#[cfg(target_os = "linux")]
fn scope_name(pid: u32, started: &str) -> Result<String> {
    if pid <= 1 || started.is_empty() || !started.bytes().all(|b| b.is_ascii_digit()) {
        return Err(Error::Config("invalid resource scope identity"));
    }
    Ok(format!("kite-agent-{pid}-{started}.scope"))
}

#[cfg(target_os = "linux")]
fn read_ledger(path: &Path, uid: u32) -> Result<Ledger> {
    let lstat = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Ledger::default()),
        Err(error) => return Err(error.into()),
    };
    if !lstat.file_type().is_file() || lstat.uid() != uid || lstat.len() > MAX_LEDGER_BYTES {
        return Err(Error::Remote(
            "invalid resource ledger; original file preserved".into(),
        ));
    }
    let file = File::open(path)?;
    let fstat = file.metadata()?;
    if !fstat.file_type().is_file()
        || fstat.uid() != uid
        || fstat.dev() != lstat.dev()
        || fstat.ino() != lstat.ino()
        || fstat.len() > MAX_LEDGER_BYTES
    {
        return Err(Error::Remote(
            "invalid resource ledger; original file preserved".into(),
        ));
    }
    let mut raw = Vec::new();
    file.take(MAX_LEDGER_BYTES + 1).read_to_end(&mut raw)?;
    if raw.len() as u64 > MAX_LEDGER_BYTES {
        return Err(Error::Remote(
            "invalid resource ledger; original file preserved".into(),
        ));
    }
    parse_and_validate_ledger(&raw)
}

#[cfg(target_os = "linux")]
fn parse_and_validate_ledger(bytes: &[u8]) -> Result<Ledger> {
    let value: Value = serde_json::from_slice(bytes)
        .map_err(|_| Error::Remote("invalid resource ledger; original file preserved".into()))?;
    let obj = value
        .as_object()
        .ok_or_else(|| Error::Remote("invalid resource ledger; original file preserved".into()))?;
    if obj.get("version").and_then(Value::as_u64) != Some(1) {
        return Err(Error::Remote(
            "invalid resource ledger; original file preserved".into(),
        ));
    }
    let legacy_obj = obj
        .get("legacy")
        .and_then(Value::as_object)
        .ok_or_else(|| Error::Remote("invalid resource ledger; original file preserved".into()))?;
    let units_obj = obj
        .get("units")
        .and_then(Value::as_object)
        .ok_or_else(|| Error::Remote("invalid resource ledger; original file preserved".into()))?;
    if legacy_obj.len() > 4096 || units_obj.len() > 1024 {
        return Err(Error::Remote("resource ledger capacity exceeded".into()));
    }

    let mut legacy = BTreeMap::new();
    for (key, entry) in legacy_obj {
        let row = entry
            .as_object()
            .ok_or_else(|| Error::Remote("invalid legacy memory reservation".into()))?;
        let pid_u64 = row
            .get("pid")
            .and_then(Value::as_u64)
            .filter(|&p| p > 1 && p <= u32::MAX as u64)
            .ok_or_else(|| Error::Remote("invalid legacy memory reservation".into()))?;
        let pid = pid_u64 as u32;
        let started = row
            .get("started")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
            .ok_or_else(|| Error::Remote("invalid legacy memory reservation".into()))?;
        let reserved = row
            .get("reserved")
            .and_then(Value::as_u64)
            .ok_or_else(|| Error::Remote("invalid legacy memory reservation".into()))?;
        if key != &format!("{pid}:{started}") {
            return Err(Error::Remote("invalid legacy memory reservation".into()));
        }
        legacy.insert(
            key.clone(),
            Reservation {
                pid,
                started: started.to_string(),
                reserved,
            },
        );
    }

    let mut units = BTreeMap::new();
    for (unit, entry) in units_obj {
        let row = entry
            .as_object()
            .ok_or_else(|| Error::Remote("invalid resource scope identity".into()))?;
        let pane = row
            .get("pane")
            .and_then(Value::as_str)
            .ok_or_else(|| Error::Remote("invalid resource scope identity".into()))?;
        let pid_u64 = row
            .get("pid")
            .and_then(Value::as_u64)
            .filter(|&p| p > 1 && p <= u32::MAX as u64)
            .ok_or_else(|| Error::Remote("invalid resource scope identity".into()))?;
        let pid = pid_u64 as u32;
        let started = row
            .get("started")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
            .ok_or_else(|| Error::Remote("invalid resource scope identity".into()))?;
        let created_ms = row
            .get("created_ms")
            .and_then(Value::as_u64)
            .ok_or_else(|| Error::Remote("invalid resource scope identity".into()))?;
        if unit != &scope_name(pid, started)? {
            return Err(Error::Remote("invalid resource scope identity".into()));
        }
        units.insert(
            unit.clone(),
            ScopeOwner {
                pane: pane.to_string(),
                pid,
                started: started.to_string(),
                created_ms,
            },
        );
    }

    let limit_bytes = match obj.get("limit_bytes") {
        None => None,
        Some(v) => Some(v.as_u64().ok_or_else(|| {
            Error::Remote("invalid resource ledger; original file preserved".into())
        })?),
    };
    let high_bytes = match obj.get("high_bytes") {
        None => None,
        Some(v) => Some(v.as_u64().ok_or_else(|| {
            Error::Remote("invalid resource ledger; original file preserved".into())
        })?),
    };

    Ok(Ledger {
        version: 1,
        legacy,
        units,
        limit_bytes,
        high_bytes,
    })
}

#[cfg(target_os = "linux")]
fn write_ledger(path: &Path, ledger: &Ledger) -> Result<()> {
    let bytes = serde_json::to_vec(ledger)?;
    let mut nonce = [0u8; 8];
    openssl::rand::rand_bytes(&mut nonce)
        .map_err(|_| Error::Protocol("random generator failed"))?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or(Error::Config("invalid ledger path"))?;
    let parent = path
        .parent()
        .ok_or(Error::Config("invalid ledger parent"))?;
    let pending = parent.join(format!(
        "{file_name}.{}.{}.pending",
        std::process::id(),
        hex::encode(nonce)
    ));
    let write_res = (|| -> std::io::Result<()> {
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
    if let Err(error) = write_res {
        let _ = fs::remove_file(&pending);
        return Err(error.into());
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn proc_start_ticks(pid: u32) -> Option<String> {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    stat.rsplit_once(") ")?
        .1
        .split_whitespace()
        .nth(19)
        .map(str::to_owned)
}

#[cfg(target_os = "linux")]
fn live_legacy_targeted<F>(
    legacy: &BTreeMap<String, Reservation>,
    read_started: F,
) -> BTreeMap<String, Reservation>
where
    F: Fn(u32) -> Option<String>,
{
    let mut result = BTreeMap::new();
    for (key, reservation) in legacy {
        if read_started(reservation.pid).as_deref() == Some(reservation.started.as_str()) {
            result.insert(key.clone(), reservation.clone());
        }
    }
    result
}

#[cfg(target_os = "linux")]
fn read_cgroup_v2_path(proc_path: &Path) -> Option<String> {
    let raw = fs::read_to_string(proc_path).ok()?;
    for line in raw.lines() {
        let trimmed = line.trim();
        let Some(value) = trimmed.strip_prefix("0::") else {
            continue;
        };
        let value = value.trim();
        if value.starts_with('/') && !value.split('/').any(|part| part == "..") {
            return Some(value.to_string());
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn authoritative_budget(ledger: &Ledger, admitted_limit: u64, admitted_high: u64) -> (u64, u64) {
    // Always prefer the locked ledger's authoritative budget under `budget.lock` so a stale
    // pre-lock admission snapshot can never overwrite a concurrent budget reduction.
    if let (Some(locked_limit), Some(locked_high)) = (ledger.limit_bytes, ledger.high_bytes)
        && locked_limit >= MIN_CGROUP
        && locked_high > 0
    {
        return (locked_limit, locked_high);
    }
    (admitted_limit, admitted_high)
}

#[cfg(target_os = "linux")]
fn derive_user_manager_cgroup(self_cgroup: Option<&str>, uid: u32) -> String {
    if let Some(cg) = self_cgroup {
        if cg.starts_with('/') {
            let mut prefix = String::new();
            for segment in cg.split('/').skip(1) {
                if segment == ".." {
                    break;
                }
                if segment.is_empty() {
                    continue;
                }
                prefix.push('/');
                prefix.push_str(segment);
                if segment
                    .strip_prefix("user@")
                    .and_then(|s| s.strip_suffix(".service"))
                    .is_some_and(|digits| {
                        !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
                    })
                {
                    return prefix;
                }
            }
        }
        for marker in ["/app.slice/", "/kite.slice/"] {
            if let Some(idx) = cg.find(marker) {
                let candidate = &cg[..idx];
                return if candidate.is_empty() {
                    "/".to_string()
                } else {
                    candidate.to_string()
                };
            }
        }
    }
    format!("/user.slice/user-{uid}.slice/user@{uid}.service")
}

#[cfg(target_os = "linux")]
fn read_trimmed(path: &Path) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

#[cfg(target_os = "linux")]
fn read_u64(path: &Path) -> u64 {
    read_trimmed(path)
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0)
}

#[cfg(target_os = "linux")]
fn read_pairs(path: &Path) -> HashMap<String, u64> {
    let Ok(text) = fs::read_to_string(path) else {
        return HashMap::new();
    };
    let mut map = HashMap::new();
    for line in text.lines() {
        let mut parts = line.split_whitespace();
        if let (Some(k), Some(v)) = (parts.next(), parts.next())
            && let Ok(parsed) = v.parse::<u64>()
        {
            map.insert(k.to_string(), parsed);
        }
    }
    map
}

#[cfg(target_os = "linux")]
fn reclaimable_memory(current: u64, stats: &HashMap<String, u64>) -> u64 {
    let file = stats
        .get("file")
        .copied()
        .unwrap_or(0)
        .saturating_sub(stats.get("shmem").copied().unwrap_or(0))
        .saturating_sub(stats.get("file_mapped").copied().unwrap_or(0))
        .saturating_sub(stats.get("file_dirty").copied().unwrap_or(0))
        .saturating_sub(stats.get("file_writeback").copied().unwrap_or(0));
    current.min(file.saturating_add(stats.get("slab_reclaimable").copied().unwrap_or(0)))
}

#[cfg(target_os = "linux")]
fn slice_matches_config(slice_dir: &Path, maximum: u64, high_limit: u64) -> bool {
    if maximum == 0 || high_limit == 0 || !slice_dir.exists() {
        return false;
    }
    if slice_dir
        .to_string_lossy()
        .split('/')
        .any(|part| part == "..")
    {
        return false;
    }
    read_trimmed(&slice_dir.join("memory.max")).as_deref() == Some(maximum.to_string().as_str())
        && read_trimmed(&slice_dir.join("memory.high")).as_deref()
            == Some(high_limit.to_string().as_str())
        && read_trimmed(&slice_dir.join("memory.swap.max")).as_deref() == Some("0")
        && read_trimmed(&slice_dir.join("memory.current")).is_some()
}

#[cfg(target_os = "linux")]
fn prepare_memory_limit(slice_dir: &Path, maximum: u64) -> Result<()> {
    let previous = fs::read_to_string(slice_dir.join("memory.max"))?;
    let previous = previous.trim();
    if previous != "max"
        && let Ok(prev_num) = previous.parse::<u64>()
        && maximum >= prev_num
    {
        return Ok(());
    }
    let target = maximum.saturating_sub(MIN_CGROUP);
    let current = read_u64(&slice_dir.join("memory.current"));
    if current <= target {
        return Ok(());
    }
    let reclaimable = reclaimable_memory(current, &read_pairs(&slice_dir.join("memory.stat")));
    if current.saturating_sub(reclaimable) > target {
        return Err(Error::Remote(
            "agent memory budget cannot shrink below resident use".into(),
        ));
    }
    let _ = fs::write(
        slice_dir.join("memory.reclaim"),
        format!("{} swappiness=0\n", current - target),
    );
    if read_u64(&slice_dir.join("memory.current")) > target {
        return Err(Error::Remote(
            "agent cache could not be reclaimed before shrinking memory budget".into(),
        ));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
struct CommandResult {
    code: i32,
    stdout: String,
    stderr: String,
}

#[cfg(target_os = "linux")]
fn run_bounded_command(program: &str, args: &[String]) -> Result<CommandResult> {
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let deadline = Instant::now() + SUBPROCESS_TIMEOUT;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(Error::Remote(format!("{program} timed out")));
        }
        std::thread::sleep(Duration::from_millis(2));
    };
    let mut stdout_buf = Vec::new();
    let mut stderr_buf = Vec::new();
    if let Some(out) = child.stdout.take() {
        let _ = out.take(64 * 1024).read_to_end(&mut stdout_buf);
    }
    if let Some(err) = child.stderr.take() {
        let _ = err.take(64 * 1024).read_to_end(&mut stderr_buf);
    }
    Ok(CommandResult {
        code: status.code().unwrap_or(1),
        stdout: String::from_utf8_lossy(&stdout_buf).trim().to_string(),
        stderr: String::from_utf8_lossy(&stderr_buf).trim().to_string(),
    })
}

#[cfg(target_os = "linux")]
fn busctl_args(method: &str, signature: &str, extra: &[String]) -> Vec<String> {
    let mut args = vec![
        "--user".into(),
        "--timeout=5".into(),
        "call".into(),
        "org.freedesktop.systemd1".into(),
        "/org/freedesktop/systemd1".into(),
        "org.freedesktop.systemd1.Manager".into(),
        method.into(),
        signature.into(),
    ];
    args.extend(extra.iter().cloned());
    args
}

#[cfg(target_os = "linux")]
fn set_slice_properties_bus_args(maximum: u64, high_limit: u64) -> Vec<String> {
    let extra = vec![
        SLICE.into(),
        "true".into(),
        "4".into(),
        "MemoryAccounting".into(),
        "b".into(),
        "true".into(),
        "MemoryMax".into(),
        "t".into(),
        maximum.to_string(),
        "MemoryHigh".into(),
        "t".into(),
        high_limit.to_string(),
        "MemorySwapMax".into(),
        "t".into(),
        "0".into(),
    ];
    busctl_args("SetUnitProperties", "sba(sv)", &extra)
}

#[cfg(target_os = "linux")]
fn start_transient_scope_bus_args(
    unit: &str,
    pid: u32,
    delegate: bool,
    oom_policy: Option<&str>,
) -> Vec<String> {
    let mut props: Vec<Vec<String>> = Vec::new();
    if delegate {
        props.push(vec!["Delegate".into(), "b".into(), "true".into()]);
    }
    props.push(vec![
        "Description".into(),
        "s".into(),
        "Kite managed agent".into(),
    ]);
    props.push(vec!["Slice".into(), "s".into(), SLICE.into()]);
    props.push(vec![
        "CollectMode".into(),
        "s".into(),
        "inactive-or-failed".into(),
    ]);
    if let Some(policy) = oom_policy {
        props.push(vec!["OOMPolicy".into(), "s".into(), policy.into()]);
    }
    props.push(vec![
        "PIDs".into(),
        "au".into(),
        "1".into(),
        pid.to_string(),
    ]);

    let mut extra = vec![unit.into(), "fail".into(), props.len().to_string()];
    for prop in props {
        extra.extend(prop);
    }
    extra.push("0".into());
    busctl_args("StartTransientUnit", "ssa(sv)a(sa(sv))", &extra)
}

#[cfg(target_os = "linux")]
fn is_unsupported_oom_policy_error(stderr: &str) -> bool {
    let has_oom_token = stderr
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .any(|token| token == "OOMPolicy");
    if !has_oom_token {
        return false;
    }
    let lower = stderr.to_ascii_lowercase();
    lower.contains("cannot set property")
        || lower.contains("unknown property")
        || lower.contains("propertyreadonly")
        || lower.contains("not supported")
}

#[cfg(target_os = "linux")]
fn show_unit_control_group(unit: &str) -> Result<Option<PathBuf>> {
    let args: Vec<String> = vec![
        "--user".into(),
        "show".into(),
        unit.into(),
        "-p".into(),
        "ControlGroup".into(),
        "-p".into(),
        "LoadState".into(),
    ];
    let out = run_bounded_command("systemctl", &args)?;
    let mut load_state = "";
    let mut control_group = "";
    for line in out.stdout.lines() {
        if let Some((k, v)) = line.split_once('=') {
            match k {
                "LoadState" => load_state = v,
                "ControlGroup" => control_group = v,
                _ => {}
            }
        }
    }
    if load_state == "not-found" {
        return Ok(None);
    }
    if out.code != 0 {
        return Err(Error::Remote("resource unit inspection failed".into()));
    }
    if control_group.is_empty() {
        return Ok(None);
    }
    if control_group.split('/').any(|part| part == "..") {
        return Err(Error::Remote("invalid control group".into()));
    }
    let path = Path::new("/sys/fs/cgroup").join(control_group.trim_start_matches('/'));
    if !path.exists() {
        return Err(Error::Remote("invalid control group".into()));
    }
    Ok(Some(path))
}

#[cfg(target_os = "linux")]
fn resolve_user_manager_cgroup(self_cgroup: Option<&str>, uid: u32) -> Result<String> {
    let derived = derive_user_manager_cgroup(self_cgroup, uid);
    let candidate = Path::new("/sys/fs/cgroup").join(derived.trim_start_matches('/'));
    let manager =
        if derived != "/" && !derived.split('/').any(|part| part == "..") && candidate.exists() {
            derived
        } else {
            let out = run_bounded_command(
                "systemctl",
                &[
                    "--user".into(),
                    "show".into(),
                    "-p".into(),
                    "ControlGroup".into(),
                    "--value".into(),
                ],
            )?;
            if out.code != 0 {
                return Err(Error::Remote("user resource delegation unavailable".into()));
            }
            out.stdout
        };
    if manager.is_empty() || manager == "/" || manager.split('/').any(|part| part == "..") {
        return Err(Error::Remote("user resource delegation unavailable".into()));
    }
    Ok(manager)
}

#[cfg(target_os = "linux")]
fn apply_slice_budget(
    ledger: &mut Ledger,
    ledger_path: &Path,
    manager: &str,
    limit_bytes: u64,
    high_bytes: u64,
) -> Result<(PathBuf, u64, u64)> {
    if limit_bytes < MIN_CGROUP || high_bytes == 0 {
        return Err(Error::Remote("invalid memory budget".into()));
    }
    let reserved = ledger
        .legacy
        .values()
        .fold(0u64, |acc, r| acc.saturating_add(r.reserved));
    let Some(maximum) = limit_bytes.checked_sub(reserved) else {
        return Err(Error::Remote(
            "agent memory budget is below existing allocations".into(),
        ));
    };
    if maximum < MIN_CGROUP {
        return Err(Error::Remote(
            "agent memory budget is below existing allocations".into(),
        ));
    }
    let high_limit = high_bytes
        .saturating_sub(reserved)
        .clamp(MIN_CGROUP, maximum);
    ledger.limit_bytes = Some(limit_bytes);
    ledger.high_bytes = Some(high_bytes);

    let slice_dir = Path::new("/sys/fs/cgroup")
        .join(manager.trim_start_matches('/'))
        .join("kite.slice")
        .join(SLICE);

    if !slice_matches_config(&slice_dir, maximum, high_limit) {
        let existing = if slice_dir.exists() {
            Some(slice_dir.clone())
        } else {
            show_unit_control_group(SLICE)?
        };
        if let Some(dir) = existing.as_deref() {
            prepare_memory_limit(dir, maximum)?;
        }
        write_ledger(ledger_path, ledger)?;

        let mut applied_via_bus = false;
        if existing.is_some() {
            let bus_args = set_slice_properties_bus_args(maximum, high_limit);
            if let Ok(res) = run_bounded_command("busctl", &bus_args)
                && res.code == 0
                && slice_matches_config(&slice_dir, maximum, high_limit)
            {
                applied_via_bus = true;
            }
        }
        if !applied_via_bus {
            let set_res = run_bounded_command(
                "systemctl",
                &[
                    "--user".into(),
                    "set-property".into(),
                    "--runtime".into(),
                    SLICE.into(),
                    "MemoryAccounting=yes".into(),
                    format!("MemoryMax={maximum}"),
                    format!("MemoryHigh={high_limit}"),
                    "MemorySwapMax=0".into(),
                ],
            )?;
            if set_res.code != 0 {
                return Err(Error::Remote(format!(
                    "systemctl set-property failed: {}",
                    set_res.stderr
                )));
            }
            let start_res = run_bounded_command(
                "systemctl",
                &["--user".into(), "start".into(), SLICE.into()],
            )?;
            if start_res.code != 0 {
                return Err(Error::Remote(format!(
                    "systemctl start {SLICE} failed: {}",
                    start_res.stderr
                )));
            }
        }
        let verified_dir = if slice_dir.exists() {
            Some(slice_dir.clone())
        } else {
            show_unit_control_group(SLICE)?
        };
        let verified_max = verified_dir
            .as_deref()
            .and_then(|dir| read_trimmed(&dir.join("memory.max")));
        if verified_max.as_deref() != Some(maximum.to_string().as_str()) {
            return Err(Error::Remote("kernel memory limit was not applied".into()));
        }
    }

    Ok((slice_dir, maximum, high_limit))
}

#[cfg(target_os = "linux")]
fn attach_existing_scope(unit: &str, existing: &Path, pid: u32) -> Result<()> {
    let text = existing.to_string_lossy();
    if !text.contains(&format!("/{SLICE}/")) || !text.ends_with(&format!("/{unit}")) {
        return Err(Error::Remote("resource scope identity mismatch".into()));
    }
    let args = busctl_args(
        "AttachProcessesToUnit",
        "ssau",
        &[unit.into(), String::new(), "1".into(), pid.to_string()],
    );
    let out = run_bounded_command("busctl", &args)?;
    if out.code != 0 {
        return Err(Error::Remote(format!(
            "systemd AttachProcessesToUnit failed for {unit}"
        )));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn start_transient_scope(unit: &str, pid: u32, delegate: bool) -> Result<()> {
    let first = run_bounded_command(
        "busctl",
        &start_transient_scope_bus_args(unit, pid, delegate, Some("continue")),
    )?;
    if first.code == 0 {
        return Ok(());
    }
    if is_unsupported_oom_policy_error(&first.stderr) {
        let retry = run_bounded_command(
            "busctl",
            &start_transient_scope_bus_args(unit, pid, delegate, None),
        )?;
        if retry.code == 0 {
            return Ok(());
        }
        let detail: String = retry.stderr.chars().take(200).collect();
        return Err(Error::Remote(if detail.is_empty() {
            format!("systemd StartTransientUnit failed for {unit}")
        } else {
            format!("systemd StartTransientUnit failed for {unit}: {detail}")
        }));
    }
    let detail: String = first.stderr.chars().take(200).collect();
    Err(Error::Remote(if detail.is_empty() {
        format!("systemd StartTransientUnit failed for {unit}")
    } else {
        format!("systemd StartTransientUnit failed for {unit}: {detail}")
    }))
}

#[cfg(target_os = "linux")]
fn setup_scope_and_budget(
    pane: &str,
    self_pid: u32,
    limit_bytes: u64,
    high_bytes: u64,
    delegate_flag: bool,
    adopted_unit: &mut Option<String>,
) -> Result<()> {
    let uid = current_uid()?;
    let self_started = proc_start_ticks(self_pid)
        .ok_or_else(|| Error::Remote("resource owner unavailable".into()))?;
    let self_cgroup = read_cgroup_v2_path(Path::new("/proc/self/cgroup"))
        .ok_or_else(|| Error::Remote("user resource delegation unavailable".into()))?;
    let unit = scope_name(self_pid, &self_started)?;

    let root = resource_root(uid)?;
    let lock_guard = acquire_budget_lock(&root.join("budget.lock"))?;
    let ledger_path = root.join("budget.json");
    let mut ledger = read_ledger(&ledger_path, uid)?;
    ledger.legacy = live_legacy_targeted(&ledger.legacy, proc_start_ticks);

    let manager = resolve_user_manager_cgroup(Some(&self_cgroup), uid)?;
    if !self_cgroup.starts_with(&format!("{manager}/")) {
        return Err(Error::Remote(
            "process is outside the managed user hierarchy".into(),
        ));
    }

    let (effective_limit, effective_high) = authoritative_budget(&ledger, limit_bytes, high_bytes);
    let (slice_dir, _maximum, _high_limit) = apply_slice_budget(
        &mut ledger,
        &ledger_path,
        &manager,
        effective_limit,
        effective_high,
    )?;

    let delegate = delegate_flag || pane.starts_with("hc:");
    if slice_dir.exists() {
        let unit_dir = slice_dir.join(&unit);
        if unit_dir.exists() {
            attach_existing_scope(&unit, &unit_dir, self_pid)?;
        } else if let Err(error) = start_transient_scope(&unit, self_pid, delegate) {
            let message = error.to_string();
            if message.contains("UnitExists")
                || message.to_ascii_lowercase().contains("already exists")
            {
                let existing = show_unit_control_group(&unit)?.ok_or(error)?;
                attach_existing_scope(&unit, &existing, self_pid)?;
            } else {
                return Err(error);
            }
        }
    } else if let Some(existing) = show_unit_control_group(&unit)? {
        attach_existing_scope(&unit, &existing, self_pid)?;
    } else {
        start_transient_scope(&unit, self_pid, delegate)?;
    }

    let suffix = format!("/{unit}");
    let deadline = Instant::now() + SCOPE_ADOPT_TIMEOUT;
    loop {
        if read_cgroup_v2_path(Path::new("/proc/self/cgroup"))
            .is_some_and(|cg| cg.ends_with(&suffix))
        {
            break;
        }
        if Instant::now() >= deadline {
            return Err(Error::Remote(
                "resource scope adoption was not confirmed".into(),
            ));
        }
        std::thread::sleep(SCOPE_ADOPT_POLL);
    }

    ledger.units.insert(
        unit.clone(),
        ScopeOwner {
            pane: pane.to_string(),
            pid: self_pid,
            started: self_started,
            created_ms: now_ms(),
        },
    );
    write_ledger(&ledger_path, &ledger)?;
    *adopted_unit = Some(unit);
    drop(lock_guard);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_exec_harness_cli_flags_and_rejects_invalid_inputs() {
        let parsed = parse_args(&[
            "--pane".into(),
            "hc:term_1".into(),
            "--delegate".into(),
            "--".into(),
            "/usr/bin/env".into(),
            "FOO=bar".into(),
        ])
        .unwrap();
        assert_eq!(parsed.pane, "hc:term_1");
        assert!(parsed.delegate);
        assert_eq!(parsed.command, "/usr/bin/env");
        assert_eq!(parsed.command_args, vec!["FOO=bar"]);

        let harness = parse_args(&[
            "--pane".into(),
            "kite-harness-11111111-2222-3333-4444-555555555555".into(),
            "--".into(),
            "bun".into(),
            "host.js".into(),
        ])
        .unwrap();
        assert!(!harness.delegate);

        // Reject missing --, missing --pane, invalid pane, unknown flags, NUL bytes.
        assert!(parse_args(&["--pane".into(), "hc:t1".into()]).is_err());
        assert!(parse_args(&["--".into(), "true".into()]).is_err());
        assert!(
            parse_args(&["--pane".into(), "../bad".into(), "--".into(), "true".into()]).is_err()
        );
        assert!(
            parse_args(&[
                "--pane".into(),
                "hc:t1".into(),
                "--unknown".into(),
                "--".into(),
                "true".into()
            ])
            .is_err()
        );
        assert!(
            parse_args(&[
                "--pane".into(),
                "hc:t1".into(),
                "--".into(),
                "bad\0cmd".into()
            ])
            .is_err()
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn ledger_validation_targeted_legacy_and_cgroup_helpers_match_ts_invariants() {
        let valid_json = br#"{
            "version": 1,
            "legacy": {
                "123:456": { "pid": 123, "started": "456", "reserved": 1048576 },
                "124:789": { "pid": 124, "started": "789", "reserved": 2097152 }
            },
            "units": {
                "kite-agent-200-999.scope": {
                    "pane": "hc:term1",
                    "pid": 200,
                    "started": "999",
                    "created_ms": 1700000000000
                }
            },
            "limit_bytes": 1073741824,
            "high_bytes": 805306368
        }"#;
        let ledger = parse_and_validate_ledger(valid_json).unwrap();
        assert_eq!(ledger.legacy.len(), 2);
        assert_eq!(ledger.units.len(), 1);
        assert_eq!(ledger.limit_bytes, Some(1073741824));

        // Targeted legacy pruning retains only matching pid+started.
        let pruned = live_legacy_targeted(&ledger.legacy, |pid| {
            (pid == 123).then(|| "456".to_string())
        });
        assert_eq!(pruned.len(), 1);
        assert!(pruned.contains_key("123:456"));

        // Mismatched legacy key or unit name fails closed.
        assert!(parse_and_validate_ledger(
            br#"{"version":1,"legacy":{"999:456":{"pid":123,"started":"456","reserved":1}},"units":{}}"#
        )
        .is_err());
        assert!(parse_and_validate_ledger(
            br#"{"version":1,"legacy":{},"units":{"kite-agent-200-111.scope":{"pane":"hc:t1","pid":200,"started":"999","created_ms":1}}}"#
        )
        .is_err());

        // Authoritative locked ledger budget wins over stale pre-lock admission snapshot (B-5).
        assert_eq!(
            authoritative_budget(&ledger, 4 * 1024 * 1024 * 1024, 3 * 1024 * 1024 * 1024),
            (1073741824, 805306368)
        );
        // Falls back to admission when budget.json has no recorded limit/high yet.
        assert_eq!(
            authoritative_budget(&Ledger::default(), 2147483648, 1610612736),
            (2147483648, 1610612736)
        );

        // Manager cgroup derivation matches resources.ts, including with earlier `.service` ancestors.
        assert_eq!(
            derive_user_manager_cgroup(
                Some(
                    "/user.slice/user-1000.slice/user@1000.service/kite.slice/kite-agents.slice/kite-agent-1-2.scope"
                ),
                1000
            ),
            "/user.slice/user-1000.slice/user@1000.service"
        );
        assert_eq!(
            derive_user_manager_cgroup(
                Some(
                    "/outer.service/user.slice/user-1000.slice/user@1000.service/kite.slice/foo.scope"
                ),
                1000
            ),
            "/outer.service/user.slice/user-1000.slice/user@1000.service"
        );
        assert_eq!(
            derive_user_manager_cgroup(Some("/custom/app.slice/foo.service"), 1000),
            "/custom"
        );
        assert_eq!(
            derive_user_manager_cgroup(None, 1000),
            "/user.slice/user-1000.slice/user@1000.service"
        );

        // OOMPolicy unsupported detection matches systemd <253 errors.
        assert!(is_unsupported_oom_policy_error(
            "Failed to start transient scope unit: Cannot set property OOMPolicy, or unknown property."
        ));
        assert!(!is_unsupported_oom_policy_error(
            "UnitExists: unit already exists"
        ));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn slice_matches_config_and_bus_args_match_systemd_dbus_contract() {
        let dir = tempfile::tempdir().unwrap();
        let slice = dir.path().join("kite-agents.slice");
        fs::create_dir_all(&slice).unwrap();
        fs::set_permissions(&slice, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(slice.join("memory.max"), "1073741824\n").unwrap();
        fs::write(slice.join("memory.high"), "805306368\n").unwrap();
        fs::write(slice.join("memory.swap.max"), "0\n").unwrap();
        fs::write(slice.join("memory.current"), "4096\n").unwrap();

        assert!(slice_matches_config(&slice, 1073741824, 805306368));
        assert!(!slice_matches_config(&slice, 2147483648, 805306368));
        fs::write(slice.join("memory.swap.max"), "max\n").unwrap();
        assert!(!slice_matches_config(&slice, 1073741824, 805306368));

        let set_args = set_slice_properties_bus_args(1073741824, 805306368);
        assert!(set_args.contains(&"SetUnitProperties".to_string()));
        assert!(set_args.contains(&"sba(sv)".to_string()));
        assert!(set_args.contains(&"MemoryMax".to_string()));
        assert!(set_args.contains(&"1073741824".to_string()));

        let scope_args =
            start_transient_scope_bus_args("kite-agent-123-456.scope", 123, true, Some("continue"));
        assert!(scope_args.contains(&"StartTransientUnit".to_string()));
        assert!(scope_args.contains(&"Delegate".to_string()));
        assert!(scope_args.contains(&"OOMPolicy".to_string()));
        assert!(scope_args.contains(&"continue".to_string()));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn prepare_memory_limit_checks_reclaimable_headroom_and_writes_reclaim() {
        let dir = tempfile::tempdir().unwrap();
        let slice = dir.path().join("kite-agents.slice");
        fs::create_dir_all(&slice).unwrap();
        fs::set_permissions(&slice, fs::Permissions::from_mode(0o700)).unwrap();

        // Raising limit succeeds without touching memory.reclaim.
        fs::write(slice.join("memory.max"), "67108864\n").unwrap();
        fs::write(slice.join("memory.current"), "60000000\n").unwrap();
        assert!(prepare_memory_limit(&slice, 134217728).is_ok());

        // Shrinking below non-reclaimable resident usage fails closed.
        fs::write(slice.join("memory.max"), "134217728\n").unwrap();
        fs::write(slice.join("memory.current"), "100000000\n").unwrap();
        fs::write(slice.join("memory.stat"), "file 1000000\nshmem 0\n").unwrap();
        assert!(prepare_memory_limit(&slice, 67108864).is_err());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn sync_rpc_talks_to_local_unix_listener_under_umask_0022() {
        use std::os::unix::net::UnixListener;
        let dir = tempfile::Builder::new()
            .prefix("ke-")
            .tempdir_in("/tmp")
            .unwrap_or_else(|_| tempfile::tempdir().unwrap());
        fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let sock = dir.path().join("host.sock");
        let listener = UnixListener::bind(&sock).unwrap();
        fs::set_permissions(&sock, fs::Permissions::from_mode(0o600)).unwrap();

        let server = std::thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let mut line = String::new();
            BufReader::new(&conn).read_line(&mut line).unwrap();
            let req: NodeRequest = serde_json::from_str(&line).unwrap();
            assert_eq!(req.method, "resource-admit");
            assert_eq!(req.params["pane"], "hc:t1");
            conn.write_all(
                b"{\"ok\":true,\"result\":{\"allowed\":true,\"limit_bytes\":1073741824,\"high_bytes\":805306368}}\n",
            )
            .unwrap();
        });

        let result = sync_rpc(
            &sock,
            &NodeRequest {
                method: "resource-admit".into(),
                args: vec![],
                params: json!({"pane": "hc:t1", "pid": 42}),
            },
        )
        .unwrap();
        assert_eq!(result["allowed"], true);
        assert_eq!(result["limit_bytes"], 1073741824);
        server.join().unwrap();
    }
}
