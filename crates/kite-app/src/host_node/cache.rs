//! Single-flight coalescing and short-TTL cache for zero-stdin read-only backend actions.
use super::{Config, Error, NodeRequest, Result, effective_terminal_path};
use serde_json::Value;
use std::{
    collections::HashMap,
    future::Future,
    path::Path,
    process::Stdio,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{io::AsyncReadExt, process::Command, sync::watch};

const MAX_CACHE_ENTRIES: usize = 64;
const MAX_CACHED_BYTES: usize = 4 * 1024 * 1024;
const HARNESS_SCAN_IDLE_TTL: Duration = Duration::from_secs(60);
const HARNESS_SCAN_ACTIVE_TTL: Duration = Duration::from_secs(3);
const HARNESS_SCAN_TIMEOUT: Duration = Duration::from_secs(55);
const CATALOG_AND_FACTS_TTL: Duration = Duration::from_secs(3);
const SWARM_AND_IDENTITY_TTL: Duration = Duration::from_secs(2);
const DEFAULT_READ_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct CachedResponse {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum CachePolicy {
    HarnessScan {
        idle_ttl: Duration,
        active_ttl: Duration,
    },
    Fixed {
        ttl: Duration,
        timeout: Duration,
    },
}

impl CachePolicy {
    pub(super) fn timeout(self) -> Duration {
        match self {
            Self::HarnessScan { .. } => HARNESS_SCAN_TIMEOUT,
            Self::Fixed { timeout, .. } => timeout,
        }
    }

    pub(super) fn ttl_for(self, stdout: &[u8]) -> Duration {
        match self {
            Self::HarnessScan {
                idle_ttl,
                active_ttl,
            } => {
                let empty_agents = serde_json::from_slice::<Value>(stdout)
                    .ok()
                    .and_then(|value| {
                        value
                            .get("agents")
                            .and_then(Value::as_array)
                            .map(Vec::is_empty)
                    })
                    .unwrap_or(false);
                if empty_agents { idle_ttl } else { active_ttl }
            }
            Self::Fixed { ttl, .. } => ttl,
        }
    }
}

pub(super) fn policy_for_request(request: &NodeRequest) -> Option<CachePolicy> {
    if request.method != "backend" {
        return None;
    }
    match request.args.first().map(String::as_str)? {
        "harness-scan" => Some(CachePolicy::HarnessScan {
            idle_ttl: HARNESS_SCAN_IDLE_TTL,
            active_ttl: HARNESS_SCAN_ACTIVE_TTL,
        }),
        "catalog-read" | "session-facts" => Some(CachePolicy::Fixed {
            ttl: CATALOG_AND_FACTS_TTL,
            timeout: DEFAULT_READ_TIMEOUT,
        }),
        // Coalesce simultaneous poster requests without caching full attachments.
        "attachment-thumbnail" => Some(CachePolicy::Fixed {
            ttl: Duration::from_secs(30),
            timeout: Duration::from_secs(10),
        }),
        "antigravity-swarm" | "antigravity-swarm-member" | "identity" => Some(CachePolicy::Fixed {
            ttl: SWARM_AND_IDENTITY_TTL,
            timeout: DEFAULT_READ_TIMEOUT,
        }),
        _ => None,
    }
}

pub(super) fn mutates_backend_state(request: &NodeRequest) -> bool {
    request.method == "backend"
        && request.args.first().is_some_and(|action| {
            matches!(
                action.as_str(),
                "catalog-write"
                    | "catalog-note"
                    | "catalog-rename"
                    | "catalog-archive"
                    | "session-open"
                    | "session-create-open"
                    | "session-delete"
                    | "session-archive-release"
                    | "ensure"
                    | "bind"
                    | "upload"
                    | "proxy"
            )
        })
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(super) struct CacheKey {
    config_fingerprint: String,
    args: Vec<String>,
}

impl CacheKey {
    pub(super) fn new(bun: &Path, backend: &Path, config: &Config, args: &[String]) -> Self {
        let terminal = effective_terminal_path(config);
        let config_fingerprint = serde_json::to_string(&(
            bun.to_string_lossy().as_ref(),
            backend.to_string_lossy().as_ref(),
            terminal,
            &config.environment,
        ))
        .unwrap_or_default();
        Self {
            config_fingerprint,
            args: args.to_vec(),
        }
    }
}

type FlightOutcome = std::result::Result<Arc<CachedResponse>, String>;
type FlightRx = watch::Receiver<Option<FlightOutcome>>;

struct Entry {
    response: Arc<CachedResponse>,
    expires_at: Instant,
}

struct Flight {
    id: u64,
    rx: FlightRx,
}

#[derive(Default)]
struct State {
    epoch: u64,
    next_flight_id: u64,
    entries: HashMap<CacheKey, Entry>,
    in_flight: HashMap<CacheKey, Flight>,
}

#[derive(Default)]
pub(super) struct BackendCache {
    state: Mutex<State>,
}

struct FlightGuard<'a> {
    cache: &'a BackendCache,
    key: CacheKey,
    flight_id: u64,
    active: bool,
}

impl Drop for FlightGuard<'_> {
    fn drop(&mut self) {
        if !self.active {
            return;
        }
        let mut state = self
            .cache
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state
            .in_flight
            .get(&self.key)
            .is_some_and(|flight| flight.id == self.flight_id)
        {
            state.in_flight.remove(&self.key);
        }
    }
}

impl BackendCache {
    pub(super) fn invalidate(&self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.epoch = state.epoch.wrapping_add(1);
        state.entries.clear();
        state.in_flight.clear();
    }

    pub(super) async fn get_or_run<F, Fut>(
        &self,
        key: CacheKey,
        policy: CachePolicy,
        mut run: F,
    ) -> Result<Arc<CachedResponse>>
    where
        F: FnMut() -> Fut,
        Fut: Future<Output = Result<CachedResponse>>,
    {
        loop {
            let role = {
                let mut state = self
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let now = Instant::now();
                if let Some(entry) = state.entries.get(&key) {
                    if entry.expires_at > now {
                        return Ok(entry.response.clone());
                    }
                    state.entries.remove(&key);
                }
                if let Some(flight) = state.in_flight.get(&key) {
                    Err(flight.rx.clone())
                } else {
                    let (tx, rx) = watch::channel(None);
                    state.next_flight_id = state.next_flight_id.wrapping_add(1);
                    let flight_id = state.next_flight_id;
                    let epoch = state.epoch;
                    state
                        .in_flight
                        .insert(key.clone(), Flight { id: flight_id, rx });
                    Ok((tx, flight_id, epoch))
                }
            };

            match role {
                Err(mut rx) => {
                    loop {
                        if let Some(outcome) = rx.borrow().clone() {
                            return outcome.map_err(Error::Remote);
                        }
                        if rx.changed().await.is_err() {
                            // Leader was cancelled before publishing; retry cleanly.
                            break;
                        }
                    }
                }
                Ok((tx, flight_id, start_epoch)) => {
                    let mut guard = FlightGuard {
                        cache: self,
                        key: key.clone(),
                        flight_id,
                        active: true,
                    };
                    let result = run().await;
                    let outcome: FlightOutcome = match &result {
                        Ok(resp) => Ok(Arc::new(resp.clone())),
                        Err(error) => Err(error.to_string()),
                    };
                    {
                        let mut state = self
                            .state
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        if state
                            .in_flight
                            .get(&key)
                            .is_some_and(|flight| flight.id == flight_id)
                        {
                            state.in_flight.remove(&key);
                        }
                        guard.active = false;
                        if let Ok(ref response) = outcome
                            && response.exit_code == 0
                            && state.epoch == start_epoch
                            && response.stdout.len().saturating_add(response.stderr.len())
                                <= MAX_CACHED_BYTES
                        {
                            let now = Instant::now();
                            state.entries.retain(|_, entry| entry.expires_at > now);
                            if state.entries.len() >= MAX_CACHE_ENTRIES
                                && let Some(oldest_key) = state
                                    .entries
                                    .iter()
                                    .min_by_key(|(_, entry)| entry.expires_at)
                                    .map(|(k, _)| k.clone())
                            {
                                state.entries.remove(&oldest_key);
                            }
                            let ttl = policy.ttl_for(&response.stdout);
                            state.entries.insert(
                                key,
                                Entry {
                                    response: response.clone(),
                                    expires_at: now + ttl,
                                },
                            );
                        }
                    }
                    let _ = tx.send(Some(outcome.clone()));
                    return match (result, outcome) {
                        (Ok(_), Ok(response)) => Ok(response),
                        (Err(error), _) => Err(error),
                        (_, Err(message)) => Err(Error::Remote(message)),
                    };
                }
            }
        }
    }
}

pub(super) async fn capture_command(
    mut command: Command,
    timeout: Duration,
) -> Result<CachedResponse> {
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    tokio::time::timeout(timeout, async {
        let mut child = command.spawn()?;
        let stdout_pipe = child
            .stdout
            .take()
            .ok_or(Error::Protocol("missing stdout"))?;
        let stderr_pipe = child
            .stderr
            .take()
            .ok_or(Error::Protocol("missing stderr"))?;
        let read_out = async move {
            let mut buf = Vec::new();
            stdout_pipe
                .take((MAX_CACHED_BYTES + 1) as u64)
                .read_to_end(&mut buf)
                .await?;
            if buf.len() > MAX_CACHED_BYTES {
                return Err(Error::Protocol("process output too large"));
            }
            Ok::<Vec<u8>, Error>(buf)
        };
        let read_err = async move {
            let mut buf = Vec::new();
            stderr_pipe
                .take((MAX_CACHED_BYTES + 1) as u64)
                .read_to_end(&mut buf)
                .await?;
            if buf.len() > MAX_CACHED_BYTES {
                return Err(Error::Protocol("process output too large"));
            }
            Ok::<Vec<u8>, Error>(buf)
        };
        let (stdout, stderr) = match tokio::try_join!(read_out, read_err) {
            Ok(pair) => pair,
            Err(error) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return Err(error);
            }
        };
        let status = child.wait().await?;
        Ok(CachedResponse {
            stdout,
            stderr,
            exit_code: status.code().unwrap_or(1),
        })
    })
    .await
    .map_err(|_| Error::Protocol("process timed out"))?
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::sync::Notify;

    fn test_key(tag: &str, args: &[&str]) -> CacheKey {
        CacheKey {
            config_fingerprint: tag.into(),
            args: args.iter().map(|s| (*s).to_string()).collect(),
        }
    }

    #[test]
    fn policy_covers_only_zero_stdin_readonly_backend_actions() {
        let req = |method: &str, args: &[&str]| NodeRequest {
            method: method.into(),
            args: args.iter().map(|s| (*s).to_string()).collect(),
            params: json!({}),
        };
        assert!(matches!(
            policy_for_request(&req("backend", &["harness-scan"])),
            Some(CachePolicy::HarnessScan { .. })
        ));
        assert!(policy_for_request(&req("backend", &["catalog-read"])).is_some());
        assert!(policy_for_request(&req("backend", &["session-facts"])).is_some());
        assert!(policy_for_request(&req("backend", &["antigravity-swarm"])).is_some());
        assert!(policy_for_request(&req("backend", &["antigravity-swarm-member"])).is_some());
        assert!(policy_for_request(&req("backend", &["identity"])).is_some());
        assert!(policy_for_request(&req("backend", &["attachment-thumbnail"])).is_some());
        assert!(policy_for_request(&req("backend", &["attachment-read"])).is_none());

        assert!(policy_for_request(&req("backend", &["catalog-write"])).is_none());
        assert!(policy_for_request(&req("backend", &["catalog-archive"])).is_none());
        assert!(policy_for_request(&req("backend", &["proxy", "--pane", "hc:t1"])).is_none());
        assert!(policy_for_request(&req("backend", &["image-read"])).is_none());
        assert!(policy_for_request(&req("backend", &["session-open"])).is_none());
        assert!(policy_for_request(&req("terminal-api", &["--terminal-path", "none"])).is_none());

        assert!(mutates_backend_state(&req("backend", &["catalog-write"])));
        assert!(mutates_backend_state(&req("backend", &["catalog-archive"])));
        assert!(mutates_backend_state(&req("backend", &["session-open"])));
        assert!(mutates_backend_state(&req(
            "backend",
            &["session-create-open"]
        )));
        assert!(mutates_backend_state(&req("backend", &["session-delete"])));
        assert!(mutates_backend_state(&req(
            "backend",
            &["session-archive-release"]
        )));
        assert!(!mutates_backend_state(&req("backend", &["session-facts"])));
        assert!(!mutates_backend_state(&req("backend", &["catalog-read"])));
        assert!(!mutates_backend_state(&req(
            "terminal-api",
            &["--terminal-path", "none"]
        )));
    }

    #[test]
    fn harness_scan_ttl_is_long_when_idle_and_short_when_harness_agents_exist() {
        let policy = CachePolicy::HarnessScan {
            idle_ttl: Duration::from_secs(60),
            active_ttl: Duration::from_secs(3),
        };
        assert_eq!(
            policy.ttl_for(br#"{"providers":[{"id":"codex"}],"agents":[]}"#),
            Duration::from_secs(60)
        );
        assert_eq!(
            policy.ttl_for(
                br#"{"providers":[{"id":"antigravity"}],"agents":[{"pane_id":"kite-harness-1"}]}"#
            ),
            Duration::from_secs(3)
        );
        assert_eq!(policy.ttl_for(b"not-json"), Duration::from_secs(3));
    }

    #[test]
    fn config_environment_change_produces_distinct_cache_key() {
        let root = tempfile::tempdir().unwrap();
        let mut cfg = super::super::tests::config(root.path());
        let k1 = CacheKey::new(&cfg.bun, &cfg.backend, &cfg, &["harness-scan".into()]);
        cfg.environment.insert("KITE_ENABLE_PLY".into(), "0".into());
        let k2 = CacheKey::new(&cfg.bun, &cfg.backend, &cfg, &["harness-scan".into()]);
        assert_ne!(k1, k2);
    }

    #[tokio::test]
    async fn single_flight_coalesces_concurrent_requests_and_caches_within_ttl() {
        let cache = Arc::new(BackendCache::default());
        let runs = Arc::new(AtomicUsize::new(0));
        let release = Arc::new(Notify::new());
        let started = Arc::new(Notify::new());
        let policy = CachePolicy::Fixed {
            ttl: Duration::from_secs(10),
            timeout: Duration::from_secs(5),
        };

        let mut tasks = Vec::new();
        for _ in 0..5 {
            let cache = cache.clone();
            let runs = runs.clone();
            let release = release.clone();
            let started = started.clone();
            tasks.push(tokio::spawn(async move {
                cache
                    .get_or_run(test_key("cfg", &["catalog-read"]), policy, || {
                        let runs = runs.clone();
                        let release = release.clone();
                        let started = started.clone();
                        async move {
                            runs.fetch_add(1, Ordering::SeqCst);
                            started.notify_one();
                            release.notified().await;
                            Ok(CachedResponse {
                                stdout: b"{\"sessions\":[]}".to_vec(),
                                stderr: Vec::new(),
                                exit_code: 0,
                            })
                        }
                    })
                    .await
                    .unwrap()
            }));
        }

        started.notified().await;
        tokio::time::sleep(Duration::from_millis(20)).await;
        release.notify_waiters();

        for task in tasks {
            let resp = task.await.unwrap();
            assert_eq!(resp.stdout, b"{\"sessions\":[]}");
            assert_eq!(resp.exit_code, 0);
        }
        assert_eq!(runs.load(Ordering::SeqCst), 1);

        // Subsequent sequential call hits cache without re-running.
        let cached = cache
            .get_or_run(test_key("cfg", &["catalog-read"]), policy, || {
                let runs = runs.clone();
                async move {
                    runs.fetch_add(1, Ordering::SeqCst);
                    Ok(CachedResponse {
                        stdout: b"unexpected".to_vec(),
                        stderr: Vec::new(),
                        exit_code: 0,
                    })
                }
            })
            .await
            .unwrap();
        assert_eq!(cached.stdout, b"{\"sessions\":[]}");
        assert_eq!(runs.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn invalidation_blocks_stale_inflight_population_and_forces_fresh_read() {
        let cache = Arc::new(BackendCache::default());
        let runs = Arc::new(AtomicUsize::new(0));
        let started = Arc::new(Notify::new());
        let release = Arc::new(Notify::new());
        let policy = CachePolicy::Fixed {
            ttl: Duration::from_secs(30),
            timeout: Duration::from_secs(5),
        };
        let key = test_key("cfg", &["catalog-read"]);

        let cache_c = cache.clone();
        let runs_c = runs.clone();
        let started_c = started.clone();
        let release_c = release.clone();
        let key_c = key.clone();
        let stale_leader = tokio::spawn(async move {
            cache_c
                .get_or_run(key_c, policy, || {
                    let runs = runs_c.clone();
                    let started = started_c.clone();
                    let release = release_c.clone();
                    async move {
                        runs.fetch_add(1, Ordering::SeqCst);
                        started.notify_one();
                        release.notified().await;
                        Ok(CachedResponse {
                            stdout: b"stale".to_vec(),
                            stderr: Vec::new(),
                            exit_code: 0,
                        })
                    }
                })
                .await
                .unwrap()
        });

        started.notified().await;
        // Mutation invalidates while stale_leader is in flight.
        cache.invalidate();
        release.notify_one();
        assert_eq!(stale_leader.await.unwrap().stdout, b"stale");

        // Next caller must NOT receive the stale response from before invalidation.
        let fresh = cache
            .get_or_run(key, policy, || {
                let runs = runs.clone();
                async move {
                    runs.fetch_add(1, Ordering::SeqCst);
                    Ok(CachedResponse {
                        stdout: b"fresh".to_vec(),
                        stderr: Vec::new(),
                        exit_code: 0,
                    })
                }
            })
            .await
            .unwrap();
        assert_eq!(fresh.stdout, b"fresh");
        assert_eq!(runs.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn nonzero_exit_codes_are_not_cached() {
        let cache = BackendCache::default();
        let runs = Arc::new(AtomicUsize::new(0));
        let policy = CachePolicy::Fixed {
            ttl: Duration::from_secs(30),
            timeout: Duration::from_secs(5),
        };
        let key = test_key("cfg", &["catalog-read"]);

        let first = cache
            .get_or_run(key.clone(), policy, || {
                let runs = runs.clone();
                async move {
                    let n = runs.fetch_add(1, Ordering::SeqCst);
                    Ok(CachedResponse {
                        stdout: Vec::new(),
                        stderr: format!("err-{n}").into_bytes(),
                        exit_code: 1,
                    })
                }
            })
            .await
            .unwrap();
        assert_eq!(first.exit_code, 1);

        let second = cache
            .get_or_run(key, policy, || {
                let runs = runs.clone();
                async move {
                    runs.fetch_add(1, Ordering::SeqCst);
                    Ok(CachedResponse {
                        stdout: b"ok".to_vec(),
                        stderr: Vec::new(),
                        exit_code: 0,
                    })
                }
            })
            .await
            .unwrap();
        assert_eq!(second.exit_code, 0);
        assert_eq!(second.stdout, b"ok");
        assert_eq!(runs.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn capture_command_rejects_oversized_stdout_promptly_without_deadlocking() {
        let mut cmd = Command::new("/usr/bin/python3");
        cmd.args([
            "-c",
            "import sys; sys.stdout.buffer.write(b'x' * (5 * 1024 * 1024)); sys.stdout.buffer.flush()",
        ]);
        let started = Instant::now();
        let err = capture_command(cmd, Duration::from_secs(10))
            .await
            .unwrap_err();
        assert!(
            matches!(err, Error::Protocol("process output too large")),
            "unexpected error: {err}"
        );
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "oversized stdout took too long ({:?}), indicating pipe deadlock",
            started.elapsed()
        );
    }
}
