//! Host sampling, persistent startup reservations and the configurable agent budget.
use super::*;
use crate::resources::{
    GIB, HostResources, PLACEMENT_SAMPLE_MAX_AGE, RawResources, ResourceTracker,
    STARTUP_RESERVATION,
};
use kite_telemetry::{RecorderConfig, TelemetryPoint, TelemetryRecorder};
use std::{fs::OpenOptions, io::Write, os::unix::fs::MetadataExt};
use tokio::task::JoinHandle;

/// Re-run Bun cgroup configure/orphan verification every 5 minutes once enforced.
const CONFIGURE_RECHECK_MS: u64 = 300_000;
/// Maximum number of compact history points included in regular `resources` snapshots.
const INLINE_HISTORY_POINTS: usize = 60;
/// Background sampling interval (pure-Rust zero-subprocess on Linux and macOS).
const WATCH_INTERVAL_SECS: u64 = 3;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Reservation {
    pid: u32,
    started: String,
    pane: String,
    bytes: u64,
    expires_ms: u64,
}

struct State {
    limit: u64,
    configured: bool,
    configured_ms: u64,
    tracker: ResourceTracker,
    profile: HostResources,
    recorder: TelemetryRecorder,
    reservations: Vec<Reservation>,
    problem: Option<String>,
}

pub(super) struct Resources {
    state: Mutex<State>,
    reservation_file: PathBuf,
    native_sampling: bool,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

fn is_uuid(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}

fn valid_resource_pane(pane: &str) -> bool {
    if pane.len() > 96 {
        return false;
    }
    let harness = pane.strip_prefix("kite-harness-").is_some_and(is_uuid);
    let herdr_core = pane.strip_prefix("hc:").is_some_and(|id| {
        !id.is_empty()
            && id.len() <= 64
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
    });
    let direct_codex = pane.strip_prefix("codex:").is_some_and(is_uuid);
    harness || herdr_core || direct_codex
}

fn identity(pid: u32) -> Option<String> {
    let directory = PathBuf::from(format!("/proc/{pid}"));
    if fs::metadata(&directory).ok()?.uid() != fs::metadata("/proc/self").ok()?.uid() {
        return None;
    }
    let stat = fs::read_to_string(directory.join("stat")).ok()?;
    stat.rsplit_once(") ")?
        .1
        .split_whitespace()
        .nth(19)
        .map(str::to_owned)
}

fn atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let pending = path.with_extension(format!("resource-{}.pending", std::process::id()));
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&pending)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(pending, path)?;
    if let Some(parent) = path.parent() {
        fs::File::open(parent)?.sync_all()?;
    }
    Ok(())
}

async fn platform(node: &Node, action: &str, input: Option<Value>) -> Result<Vec<u8>> {
    let config = node.config.current()?;
    let helper = &config.backend;
    let mut command = Command::new(&config.bun);
    command
        .arg(helper)
        .arg("resources")
        .arg(action)
        .args(["--terminal-path"])
        .arg(effective_terminal_path(&config))
        .envs(&config.environment)
        .env("KITE_HOST_BACKEND_PATH", &node.config.backend);
    if let Some(input) = input {
        command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        tokio::time::timeout(Duration::from_secs(30), async {
            let mut child = command.spawn()?;
            let mut stdin = child
                .stdin
                .take()
                .ok_or(Error::Protocol("missing resource input"))?;
            stdin.write_all(&serde_json::to_vec(&input)?).await?;
            drop(stdin);
            let output = child.wait_with_output().await?;
            if output.stdout.len() > 1024 * 1024 || output.stderr.len() > 4096 {
                return Err(Error::Protocol("resource output too large"));
            }
            if !output.status.success() {
                return Err(Error::Remote(
                    String::from_utf8_lossy(&output.stderr)
                        .chars()
                        .take(400)
                        .collect(),
                ));
            }
            Ok(output.stdout)
        })
        .await
        .map_err(|_| Error::Protocol("resource configuration timed out"))?
    } else {
        bounded_output(command).await
    }
}

impl Resources {
    pub fn open(directory: &Path, limit: u64) -> Result<Self> {
        Self::open_with_sampler(
            directory,
            limit,
            cfg!(any(target_os = "linux", target_os = "macos")),
        )
    }

    pub(crate) fn open_with_sampler(
        directory: &Path,
        limit: u64,
        native_sampling: bool,
    ) -> Result<Self> {
        let reservation_file = directory.join("resource-reservations.json");
        let history_file = directory.join("telemetry-history.json");
        let reservations = match fs::read(&reservation_file) {
            Ok(bytes) if bytes.len() <= 65536 => {
                serde_json::from_slice::<Vec<Reservation>>(&bytes)?
            }
            Ok(_) => return Err(Error::Protocol("resource reservation file too large")),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(error) => return Err(error.into()),
        };
        if reservations.len() > 128 {
            return Err(Error::Protocol("resource reservation capacity exceeded"));
        }
        let recorder = TelemetryRecorder::open(history_file, RecorderConfig::default());
        Ok(Self {
            reservation_file,
            native_sampling,
            state: Mutex::new(State {
                limit,
                configured: false,
                configured_ms: 0,
                tracker: ResourceTracker::default(),
                profile: HostResources::default(),
                recorder,
                reservations,
                problem: None,
            }),
        })
    }

    fn save(&self, state: &State) -> Result<()> {
        atomic(
            &self.reservation_file,
            &serde_json::to_vec(&state.reservations)?,
        )
    }

    async fn refresh(&self, node: &Node, state: &mut State) -> Result<()> {
        if cfg!(target_os = "macos") {
            let raw: RawResources = if self.native_sampling {
                #[cfg(target_os = "macos")]
                {
                    tokio::task::spawn_blocking(kite_telemetry::sample_macos_host)
                        .await
                        .map_err(|_| Error::Protocol("native telemetry sampling task failed"))??
                        .into()
                }
                #[cfg(not(target_os = "macos"))]
                {
                    unreachable!()
                }
            } else {
                let bytes = platform(node, "sample", None).await?;
                serde_json::from_slice(&bytes)?
            };
            let mut profile = state.tracker.observe(raw, 0, 0, false);
            if profile.available {
                state.recorder.record(profile.to_telemetry_point());
                profile.history = state.recorder.recent(INLINE_HISTORY_POINTS);
            }
            state.profile = profile;
            return Ok(());
        }
        if node.config.source_path.is_none() {
            return Err(Error::Config(
                "resource control requires a persistent host configuration",
            ));
        }
        let now = now_ms();
        let before = state.reservations.len();
        state.reservations.retain(|item| {
            item.expires_ms > now && identity(item.pid).as_deref() == Some(&item.started)
        });
        if before != state.reservations.len() {
            self.save(state)?;
        }
        if !state.configured || now.saturating_sub(state.configured_ms) >= CONFIGURE_RECHECK_MS {
            let configure = async {
                platform(node, "orphans", None).await?;
                platform(
                    node,
                    "configure",
                    Some(json!({"limit_bytes":state.limit,"high_bytes":state.limit})),
                )
                .await?;
                Ok::<(), Error>(())
            }
            .await;
            match configure {
                Ok(()) => {
                    state.configured = true;
                    state.configured_ms = now;
                    state.problem = None;
                }
                Err(error) => {
                    state.configured = false;
                    state.problem = Some(error.to_string());
                }
            }
        }
        let raw: RawResources = if self.native_sampling {
            #[cfg(target_os = "linux")]
            {
                tokio::task::spawn_blocking(kite_telemetry::sample_linux_host)
                    .await
                    .map_err(|_| Error::Protocol("native telemetry sampling task failed"))??
                    .into()
            }
            #[cfg(not(target_os = "linux"))]
            {
                let bytes = platform(node, "sample", None).await?;
                serde_json::from_slice(&bytes)?
            }
        } else {
            let bytes = platform(node, "sample", None).await?;
            serde_json::from_slice(&bytes)?
        };
        if raw.uncontained_owners > 0 {
            state.configured = false;
            state.problem = Some("managed agent processes remain outside the memory budget".into());
        }
        let reserved = state.reservations.iter().map(|item| item.bytes).sum();
        let mut profile = state
            .tracker
            .observe(raw, state.limit, reserved, state.configured);
        profile.problem = state.problem.clone();
        if profile.available {
            state.recorder.record(profile.to_telemetry_point());
            profile.history = state.recorder.recent(INLINE_HISTORY_POINTS);
        }
        state.profile = profile;
        Ok(())
    }

    pub async fn history(&self) -> Value {
        let state = self.state.lock().await;
        let points: Vec<TelemetryPoint> = state
            .recorder
            .recent(kite_telemetry::DEFAULT_HISTORY_CAPACITY);
        json!({
            "available": state.profile.available,
            "sampled_at_ms": state.profile.sampled_at_ms,
            "power_profile": state.profile.power_profile,
            "cpu_temp_c": state.profile.cpu_temp_c,
            "gpu": state.profile.gpu,
            "storage_temp_c": state.profile.storage_temp_c,
            "package_power_watts": state.profile.package_power_watts,
            "sensors": state.profile.sensors,
            "points": points,
        })
    }

    pub async fn telemetry_summary(&self) -> Value {
        let state = self.state.lock().await;
        json!({
            "available": state.profile.available,
            "sampledAtMs": state.profile.sampled_at_ms,
            "cpuPercent": state.profile.cpu_percent,
            "cpuCores": state.profile.cpu_cores,
            "cpuThreads": state.profile.cpu_threads,
            "cpuFreqMhz": state.profile.cpu_freq_mhz,
            "cpuTempC": state.profile.cpu_temp_c,
            "gpuPercent": state.profile.gpu.as_ref().and_then(|g| g.utilization_percent),
            "gpuTempC": state.profile.gpu.as_ref().and_then(|g| g.temperature_c),
            "storageTempC": state.profile.storage_temp_c,
            "powerWatts": state.profile.package_power_watts,
            "powerProfile": state.profile.power_profile.as_ref().and_then(kite_telemetry::PowerProfile::compact_label),
            "historyPoints": state.recorder.len(),
        })
    }

    pub async fn flush_history(&self) {
        let mut state = self.state.lock().await;
        let _ = state.recorder.flush();
    }

    pub async fn profile(&self, node: &Node) -> HostResources {
        let mut state = self.state.lock().await;
        if now_ms().saturating_sub(state.profile.sampled_at_ms) > 5000
            && let Err(error) = self.refresh(node, &mut state).await
        {
            state.profile.available = false;
            state.profile.can_start_agents = false;
            state.profile.problem = Some(error.to_string());
        }
        state.profile.clone()
    }

    pub async fn placement(&self) -> Option<u32> {
        let state = self.state.lock().await;
        let age_ms = now_ms().checked_sub(state.profile.sampled_at_ms)?;
        if Duration::from_millis(age_ms) > PLACEMENT_SAMPLE_MAX_AGE {
            return None;
        }
        state.profile.placement_score()
    }

    pub async fn admit(&self, node: &Node, pane: &str, pid: u32) -> Result<Value> {
        if cfg!(target_os = "macos") {
            return Err(Error::Config(
                "agent memory budgets are not supported on macOS",
            ));
        }
        if !valid_resource_pane(pane) {
            return Err(Error::Protocol("invalid resource pane"));
        }
        let started = identity(pid).ok_or(Error::Protocol("invalid resource process identity"))?;
        let mut state = self.state.lock().await;
        self.refresh(node, &mut state).await?;
        if let Some(existing) = state
            .reservations
            .iter()
            .find(|item| item.pid == pid && item.started == started)
        {
            return Ok(
                json!({"allowed":true,"limit_bytes":state.limit,"high_bytes":state.limit,"reserved_bytes":existing.bytes}),
            );
        }
        if !state.profile.can_start_agents || state.reservations.len() >= 128 {
            return Ok(json!({"allowed":false,"reason":state.profile.reason}));
        }
        let bytes = STARTUP_RESERVATION.min(state.profile.memory_total_bytes / 4);
        state.reservations.push(Reservation {
            pid,
            started,
            pane: pane.into(),
            bytes,
            expires_ms: now_ms().saturating_add(120_000),
        });
        self.save(&state)?;
        Ok(
            json!({"allowed":true,"limit_bytes":state.limit,"high_bytes":state.limit,"reserved_bytes":bytes}),
        )
    }

    pub async fn ready(&self, pid: u32) -> Result<Value> {
        let mut state = self.state.lock().await;
        state.reservations.retain(|item| item.pid != pid);
        self.save(&state)?;
        Ok(json!({"released":true}))
    }

    pub async fn set_limit(&self, node: &Node, limit: u64) -> Result<HostResources> {
        if cfg!(target_os = "macos") {
            return Err(Error::Config(
                "agent memory budgets are not supported on macOS",
            ));
        }
        let source = node
            .config
            .source_path
            .as_ref()
            .ok_or(Error::Config("resource configuration is not persistent"))?;
        let mut state = self.state.lock().await;
        self.refresh(node, &mut state).await?;
        if limit < GIB / 4
            || limit
                > state
                    .profile
                    .memory_total_bytes
                    .saturating_sub(512 * 1024 * 1024)
        {
            return Err(Error::Protocol("invalid agent memory budget"));
        }
        let committed = state.profile.agent_memory_used_bytes.saturating_add(
            state
                .reservations
                .iter()
                .map(|item| item.bytes)
                .sum::<u64>(),
        );
        if limit < committed.saturating_add(64 * 1024 * 1024) {
            return Err(Error::Protocol(
                "agent budget is below current use and reservations",
            ));
        }
        let mut configuration: Value = serde_json::from_slice(&fs::read(source)?)?;
        configuration["agent_memory_limit_bytes"] = limit.into();
        platform(
            node,
            "configure",
            Some(json!({"limit_bytes":limit,"high_bytes":limit})),
        )
        .await?;
        state.limit = limit;
        atomic(source, &serde_json::to_vec_pretty(&configuration)?)?;
        state.configured = true;
        state.configured_ms = now_ms();
        self.refresh(node, &mut state).await?;
        Ok(state.profile.clone())
    }
}

pub(super) struct Watch(JoinHandle<()>);
impl Drop for Watch {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(super) fn start(node: &Arc<Node>) -> Watch {
    let weak = Arc::downgrade(node);
    Watch(tokio::spawn(async move {
        loop {
            let Some(node) = weak.upgrade() else { return };
            let gate = node.observation_gate.read().await;
            if node.draining() {
                node.resources.flush_history().await;
                return;
            }
            {
                let mut state = node.resources.state.lock().await;
                if let Err(error) = node.resources.refresh(&node, &mut state).await {
                    state.profile.available = false;
                    state.profile.can_start_agents = false;
                    state.profile.problem = Some(error.to_string());
                }
            }
            drop(gate);
            drop(node);
            tokio::time::sleep(Duration::from_secs(WATCH_INTERVAL_SECS)).await;
        }
    }))
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    fn fixture(root: &Path) -> Node {
        let interpreter = root.join("resource-interpreter");
        fs::write(&interpreter, "#!/usr/bin/python3\nimport json,sys,time\nfrom pathlib import Path\nr=Path(__file__).parent\na=sys.argv[3]\np=r/'sample.json'\nv=json.loads(p.read_text())\nif a=='configure':\n q=json.load(sys.stdin);v['agent_effective_limit_bytes']=q['limit_bytes'];p.write_text(json.dumps(v));print('{}')\nelif a=='orphans':print('{}')\nelif a=='sample':v['sampled_at_ms']=int(time.time()*1000);print(json.dumps(v))\nelse:raise AssertionError(a)\n").unwrap();
        fs::set_permissions(&interpreter, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(root.join("sample.json"),serde_json::to_vec(&json!({
            "sampled_at_ms":1000,"cpu_total_ticks":100,"cpu_idle_ticks":50,"cpu_cores":4,"load_average":[0.0,0.0,0.0],
            "memory_total_bytes":20*GIB,"memory_available_bytes":10*GIB,"swap_total_bytes":GIB,"swap_used_bytes":0,
            "memory_pressure_some":0.0,"memory_pressure_full":0.0,"agent_current_bytes":8*GIB,"agent_reclaimable_bytes":0,
            "agent_reserved_bytes":0,"agent_effective_limit_bytes":10*GIB,"agent_cpu_usage_usec":0,
            "agent_process_count":2,"agent_oom_kills":0,"enforced":true,"uncontained_owners":0,"processes":[]
        })).unwrap()).unwrap();
        let mut config = super::super::tests::config(root);
        config.bun = interpreter;
        config.source_path = Some(root.join("config.json"));
        fs::write(
            config.source_path.as_ref().unwrap(),
            serde_json::to_vec(&config).unwrap(),
        )
        .unwrap();
        Node {
            config,
            started: Instant::now(),
            requests: AtomicU64::new(0),
            backend_calls: AtomicU64::new(0),
            lifecycle_last_scan: AtomicU64::new(0),
            lifecycle_reclaimed: AtomicU64::new(0),
            lifecycle_scan: Mutex::new(()),
            lifecycle_wake: tokio::sync::Notify::new(),
            notification_wake: Arc::new(tokio::sync::Notify::new()),
            turns: Default::default(),
            backend_cache: Default::default(),
            resources: Resources::open_with_sampler(root, 10 * GIB, false).unwrap(),
            account_usage: Default::default(),
            permits: Arc::new(Semaphore::new(4)),
            notifications: None,
            push: None,
            notification_problem: None,
            push_problem: None,
            services: Mutex::new(None),
            integration_health: Mutex::new(None),
            upgrade: None,
            observation_gate: RwLock::new(()),
        }
    }

    #[tokio::test]
    async fn placement_control_reads_only_fresh_admissible_samples() {
        use crate::resources::MemoryPressure;

        let root = tempfile::tempdir().unwrap();
        let node = fixture(root.path());
        node.resources.state.lock().await.profile = HostResources {
            available: true,
            sampled_at_ms: now_ms(),
            cpu_percent: Some(10.0),
            cpu_cores: 4,
            memory_total_bytes: 20 * GIB,
            memory_available_bytes: 10 * GIB,
            agent_memory_used_bytes: 4 * GIB,
            agent_memory_limit_bytes: 10 * GIB,
            agent_process_count: 2,
            limit_enforced: true,
            memory_pressure: MemoryPressure::Normal,
            can_start_agents: true,
            ..HostResources::default()
        };
        let request = NodeRequest::new("resource-placement");
        assert_eq!(node.control(&request).await.unwrap(), json!({"score": 602}));
        node.resources.state.lock().await.profile.sampled_at_ms = now_ms().saturating_sub(16_000);
        assert_eq!(
            node.control(&request).await.unwrap(),
            json!({"score": null})
        );
        assert!(node.resources.state.lock().await.reservations.is_empty());
    }

    #[tokio::test]
    async fn concurrent_starts_share_persisted_reservations_without_overcommit() {
        let root = tempfile::tempdir().unwrap();
        let node = fixture(root.path());
        let mut a = std::process::Command::new("/bin/sleep")
            .arg("20")
            .spawn()
            .unwrap();
        let mut b = std::process::Command::new("/bin/sleep")
            .arg("20")
            .spawn()
            .unwrap();
        let (first, second) = tokio::join!(
            node.resources.admit(&node, "hc:t1", a.id()),
            node.resources.admit(&node, "hc:t2", b.id())
        );
        let first = first.unwrap();
        let second = second.unwrap();
        assert_eq!(
            [first["allowed"] == true, second["allowed"] == true]
                .into_iter()
                .filter(|v| *v)
                .count(),
            1
        );
        let restored = Resources::open(root.path(), 10 * GIB).unwrap();
        assert_eq!(restored.state.lock().await.reservations.len(), 1);
        let successful = if first["allowed"] == true {
            a.id()
        } else {
            b.id()
        };
        node.resources.ready(successful).await.unwrap();
        assert!(node.resources.state.lock().await.reservations.is_empty());
        a.kill().unwrap();
        b.kill().unwrap();
        a.wait().unwrap();
        b.wait().unwrap();
    }

    #[tokio::test]
    async fn limit_changes_are_persistent_and_unsafe_shrinks_are_rejected() {
        let root = tempfile::tempdir().unwrap();
        let node = fixture(root.path());
        let before = fs::read(root.path().join("config.json")).unwrap();
        assert!(node.resources.set_limit(&node, 7 * GIB).await.is_err());
        assert_eq!(fs::read(root.path().join("config.json")).unwrap(), before);
        let profile = node.resources.set_limit(&node, 12 * GIB).await.unwrap();
        assert!(profile.limit_enforced);
        assert_eq!(profile.agent_memory_limit_bytes, 12 * GIB);
        let saved: Value =
            serde_json::from_slice(&fs::read(root.path().join("config.json")).unwrap()).unwrap();
        assert_eq!(saved["agent_memory_limit_bytes"], 12 * GIB);
    }

    #[tokio::test]
    async fn cache_does_not_block_lowering_the_resident_memory_budget() {
        let root = tempfile::tempdir().unwrap();
        let node = fixture(root.path());
        let path = root.path().join("sample.json");
        let mut sample: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        sample["agent_reclaimable_bytes"] = (5 * GIB).into();
        fs::write(&path, serde_json::to_vec(&sample).unwrap()).unwrap();
        let profile = node.resources.set_limit(&node, 5 * GIB).await.unwrap();
        assert_eq!(profile.agent_memory_used_bytes, 3 * GIB);
        assert_eq!(profile.agent_memory_limit_bytes, 5 * GIB);
        assert!(profile.limit_enforced);
        let saved: Value =
            serde_json::from_slice(&fs::read(root.path().join("config.json")).unwrap()).unwrap();
        assert_eq!(saved["agent_memory_limit_bytes"], 5 * GIB);
        assert!(node.resources.set_limit(&node, 2 * GIB).await.is_err());
    }

    #[test]
    fn corrupt_reservations_fail_closed_and_preserve_the_original_file() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("resource-reservations.json");
        fs::write(&path, b"not-json").unwrap();
        assert!(Resources::open(root.path(), 10 * GIB).is_err());
        assert_eq!(fs::read(path).unwrap(), b"not-json");
    }

    #[tokio::test]
    async fn records_telemetry_history_and_exposes_resource_history_endpoint() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("sample.json");
        let node = fixture(root.path());
        let mut sample: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        sample["cpu_freq_mhz"] = 3200.into();
        sample["power_profile"] = json!({
            "driver": "amd-pstate-epp",
            "governor": "powersave",
            "epp": "balance_performance",
            "platform_profile": "balanced",
            "boost": true
        });
        sample["gpu"] = json!({
            "name": "amdgpu (1002:1900)",
            "driver": "amdgpu",
            "utilization_percent": 15.0,
            "temperature_c": 46.0,
            "power_watts": 14.2,
            "clock_mhz": 800
        });
        sample["thermal"] = json!({
            "cpu_temp_c": 57.5,
            "gpu_temp_c": 46.0,
            "storage_temp_c": 38.0,
            "package_power_watts": 14.2,
            "sensors": []
        });
        fs::write(&path, serde_json::to_vec(&sample).unwrap()).unwrap();

        let profile = node.resources.profile(&node).await;
        assert!(profile.available);
        assert_eq!(profile.cpu_temp_c, Some(57.5));
        assert_eq!(profile.cpu_freq_mhz, Some(3200));
        assert_eq!(profile.package_power_watts, Some(14.2));
        assert_eq!(profile.history.len(), 1);
        assert_eq!(profile.history[0].cpu_temp_c, Some(57.5));

        let summary: HostResources = serde_json::from_value(
            node.control(&NodeRequest::new("resource-summary"))
                .await
                .unwrap(),
        )
        .unwrap();
        let mut expected = profile;
        expected.history.clear();
        expected.processes.clear();
        assert_eq!(summary, expected);

        let history = node
            .control(&NodeRequest::new("resource-history"))
            .await
            .unwrap();
        assert_eq!(history["points"].as_array().unwrap().len(), 1);
        assert_eq!(history["cpu_temp_c"], 57.5);
        assert!(root.path().join("telemetry-history.json").exists());
    }

    #[tokio::test]
    async fn admits_herdr_core_and_direct_codex_panes_and_rejects_invalid_handles() {
        let root = tempfile::tempdir().unwrap();
        let node = fixture(root.path());
        let pid = std::process::id();

        let hc = node.resources.admit(&node, "hc:t1", pid).await.unwrap();
        assert_eq!(hc["allowed"], true);
        let direct = node
            .resources
            .admit(&node, "codex:11111111-2222-3333-4444-555555555555", pid)
            .await
            .unwrap();
        assert_eq!(direct["allowed"], true);

        for invalid in ["hc:", "hc:../bad", "codex:not-a-uuid", "bad-pane"] {
            assert!(
                node.resources.admit(&node, invalid, pid).await.is_err(),
                "expected invalid pane `{invalid}` to be rejected"
            );
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod macos_tests {
    use super::*;

    fn macos_node(root: &Path) -> Node {
        let mut config = super::super::tests::config(root);
        let config_path = root.join("config.json");
        config.source_path = Some(config_path.clone());
        atomic(&config_path, &serde_json::to_vec(&config).unwrap()).unwrap();
        assert_eq!(fs::metadata(&config_path).unwrap().mode() & 0o777, 0o600);
        Node {
            config,
            started: Instant::now(),
            requests: AtomicU64::new(0),
            backend_calls: AtomicU64::new(0),
            lifecycle_last_scan: AtomicU64::new(0),
            lifecycle_reclaimed: AtomicU64::new(0),
            lifecycle_scan: Mutex::new(()),
            lifecycle_wake: tokio::sync::Notify::new(),
            notification_wake: Arc::new(tokio::sync::Notify::new()),
            turns: Default::default(),
            backend_cache: Default::default(),
            resources: Resources::open(root, 10 * GIB).unwrap(),
            account_usage: Default::default(),
            permits: Arc::new(Semaphore::new(4)),
            notifications: None,
            push: None,
            notification_problem: None,
            push_problem: None,
            services: Mutex::new(None),
            integration_health: Mutex::new(None),
            upgrade: None,
            observation_gate: RwLock::new(()),
        }
    }

    #[tokio::test]
    async fn samples_macos_telemetry_honestly_while_rejecting_cgroup_budgets() {
        let root = tempfile::tempdir().unwrap();
        let node = macos_node(root.path());

        let first = node.resources.profile(&node).await;
        assert!(first.available);
        assert!(!first.budget_supported);
        assert!(!first.limit_enforced);
        assert_eq!(first.agent_memory_limit_bytes, 0);
        assert!(first.memory_total_bytes > 0);
        assert!(first.cpu_cores >= 1);
        assert!(first.cpu_threads >= first.cpu_cores);
        assert_eq!(first.history.len(), 1);

        // Force a second sample so CPU counter deltas produce cpu_percent and placement score.
        tokio::time::sleep(Duration::from_millis(80)).await;
        {
            let mut state = node.resources.state.lock().await;
            node.resources.refresh(&node, &mut state).await.unwrap();
        }
        let second = node.resources.profile(&node).await;
        assert!(second.cpu_percent.is_some());

        let summary: HostResources = serde_json::from_value(
            node.control(&NodeRequest::new("resource-summary"))
                .await
                .unwrap(),
        )
        .unwrap();
        assert!(summary.available);
        assert!(!summary.budget_supported);
        assert!(!summary.limit_enforced);
        assert!(summary.history.is_empty());
        assert!(summary.processes.is_empty());

        let history = node
            .control(&NodeRequest::new("resource-history"))
            .await
            .unwrap();
        assert_eq!(history["available"], true);
        assert!(!history["points"].as_array().unwrap().is_empty());

        let telemetry = node.resources.telemetry_summary().await;
        assert_eq!(telemetry["available"], true);
        assert!(telemetry["cpuCores"].as_u64().unwrap() >= 1);

        let placement = node
            .control(&NodeRequest::new("resource-placement"))
            .await
            .unwrap();
        assert_eq!(placement["score"], json!(second.placement_score()));

        // Budget enforcement endpoints remain explicitly rejected on macOS.
        assert!(node.resources.set_limit(&node, 8 * GIB).await.is_err());
        assert!(
            node.resources
                .admit(&node, "hc:t1", std::process::id())
                .await
                .is_err()
        );
    }
}
