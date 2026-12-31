use super::*;
use kite_agent::notifications::{Fact, Ledger, Page};
use std::{fs::OpenOptions, io::Write, sync::Mutex};
use tokio::task::JoinHandle;

pub(super) struct Journal {
    ledger: Mutex<Ledger>,
    path: PathBuf,
    pub last_scan: AtomicU64,
    pub core_connected: std::sync::atomic::AtomicBool,
}
#[derive(Deserialize)]
struct Facts {
    facts: Vec<SourceFact>,
}
#[derive(Deserialize)]
struct SourceFact {
    session_id: String,
    title: String,
    source: String,
    status: String,
    revision: u64,
    thread: String,
    controls: String,
    controls_known: bool,
    lifecycle: bool,
    interaction: Option<kite_agent::notifications::Interaction>,
}
pub(super) struct Watch(pub JoinHandle<()>);
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Reminder {
    session_id: String,
    day: i64,
    created: i64,
    title: String,
}

// A bad or stale coordinator file cannot interrupt normal host notifications.
fn daily_reminder(path: &Path, now: i64) -> Option<Reminder> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.is_file() || meta.permissions().mode() & 0o077 != 0 || meta.len() > 2048 {
        return None;
    }
    let reminder: Reminder = serde_json::from_slice(&fs::read(path).ok()?).ok()?;
    let seconds = now.div_euclid(1000);
    ((0..86400).contains(&seconds.saturating_sub(reminder.created))
        && reminder.day.abs_diff(reminder.created.div_euclid(86400)) <= 1)
        .then_some(reminder)
}
impl Drop for Watch {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl Journal {
    pub fn open(directory: &Path, node: &str) -> Result<Self> {
        let path = directory.join("notifications.json");
        let ledger = match fs::read(&path) {
            Ok(bytes) => {
                if bytes.len() > 4 * 1024 * 1024 {
                    return Err(Error::Protocol("notification journal too large"));
                }
                let value: Ledger = serde_json::from_slice(&bytes)?;
                if !value.valid(node) {
                    return Err(Error::Protocol(
                        "invalid notification journal identity/version",
                    ));
                }
                value
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ledger::new(node.into()),
            Err(error) => return Err(error.into()),
        };
        Ok(Self {
            ledger: Mutex::new(ledger),
            path,
            last_scan: AtomicU64::new(0),
            core_connected: false.into(),
        })
    }
    pub fn page(&self, after: Option<&str>) -> Result<Page> {
        if after.is_some_and(|after| after.len() > 192) {
            return Err(Error::Protocol("notification cursor too long"));
        }
        Ok(self
            .ledger
            .lock()
            .map_err(|_| Error::Protocol("notification journal locked"))?
            .page(after))
    }
    pub(super) fn path(&self) -> &Path {
        &self.path
    }
    pub fn event(&self, id: &str) -> Result<Option<kite_agent::notifications::Event>> {
        if id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Error::Protocol("invalid notification identity"));
        }
        Ok(self
            .ledger
            .lock()
            .map_err(|_| Error::Protocol("notification journal locked"))?
            .event(id))
    }
    fn ingest(&self, facts: &[Fact], now: i64) -> Result<bool> {
        let mut guard = self
            .ledger
            .lock()
            .map_err(|_| Error::Protocol("notification journal locked"))?;
        let mut next = guard.clone();
        let mut changed = next.observe(facts, now);
        if let Some(reminder) =
            daily_reminder(&self.path.with_file_name("proactive-reminder.json"), now)
        {
            changed |= next.remind(&reminder.session_id, reminder.day, &reminder.title, now);
        }
        if changed {
            let bytes = serde_json::to_vec(&next)?;
            if bytes.len() > 4 * 1024 * 1024 {
                return Err(Error::Protocol("notification journal too large"));
            }
            let temporary = self.path.with_extension("pending");
            let mut file = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&temporary)?;
            file.write_all(&bytes)?;
            file.sync_all()?;
            fs::rename(temporary, &self.path)?;
            if let Some(parent) = self.path.parent() {
                fs::File::open(parent)?.sync_all()?;
            }
            *guard = next;
        }
        self.last_scan.store(now.max(0) as u64, Ordering::Relaxed);
        Ok(changed)
    }
}
fn source_to_fact(source: SourceFact) -> Fact {
    let questions = if source.controls_known {
        kite_agent::async_input::history(&source.thread, source.controls.as_bytes())
            .pending
            .into_iter()
            .map(|pending| pending.prompt.id)
            .collect()
    } else {
        Vec::new()
    };
    let terminal = kite_agent::notifications::terminal_from_controls(source.controls.as_bytes());
    // Managed harness providers (`antigravity`/`ply`/`dsh`/`pi`) record both a terminal
    // `failed: true` event_msg and `state.status = "failed"`. Normalizing status to
    // `"done"` when the terminal record already represents `Kind::Failed` prevents
    // emitting duplicate Failed notices for the same turn or stale Failed alerts on restart.
    let status = if source.lifecycle
        && source.source.starts_with("kite-harness-")
        && terminal
            .as_ref()
            .is_some_and(|t| t.kind == kite_agent::notifications::Kind::Failed)
        && matches!(source.status.as_str(), "failed" | "error")
    {
        "done".into()
    } else {
        source.status
    };
    Fact {
        session_id: source.session_id,
        title: source.title,
        source: source.source,
        status,
        revision: source.revision,
        questions,
        questions_known: source.controls_known,
        lifecycle: source.lifecycle,
        interaction: source.interaction,
        terminal,
    }
}

// A single subscription per Node generation. Events are invalidations only:
// after a reconnect, gap or missed snapshot we re-read the authoritative
// inventory and provider state. No input, question or approval is replayed.
async fn subscribe(node: &std::sync::Weak<Node>, wake: &tokio::sync::Notify) -> Result<()> {
    let config = node
        .upgrade()
        .ok_or(Error::Protocol("node gone"))?
        .config
        .current()?;
    if detect_terminal_backend(&config) != "herdr_core" {
        return Ok(());
    }
    let path = effective_terminal_path(&config);
    let mut child = Command::new(&path)
        .arg("connect")
        .envs(&config.environment)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()?;
    let mut input = child
        .stdin
        .take()
        .ok_or(Error::Protocol("missing core input"))?;
    let mut output = BufReader::new(
        child
            .stdout
            .take()
            .ok_or(Error::Protocol("missing core output"))?,
    );
    json_line(
        &mut input,
        &json!({"jsonrpc":"2.0","id":1,"method":"events.subscribe","params":{}}),
    )
    .await?;
    let first = tokio::time::timeout(
        Duration::from_secs(10),
        read_json_bounded(&mut output, 4 * 1024 * 1024),
    )
    .await
    .map_err(|_| Error::Protocol("Core subscription timed out"))??;
    if first["id"] != 1
        || !first["result"]["terminals"].is_array()
        || !first["result"]["seq"].is_u64()
    {
        return Err(Error::Protocol("invalid Core snapshot"));
    }
    if let Some(n) = node.upgrade() {
        n.notification_journal()?
            .core_connected
            .store(true, Ordering::Relaxed);
    }
    wake.notify_one();
    loop {
        let message = tokio::time::timeout(
            Duration::from_secs(60),
            read_json_bounded(&mut output, 4 * 1024 * 1024),
        )
        .await
        .map_err(|_| Error::Protocol("Core heartbeat timed out"))??;
        let Some(n) = node.upgrade() else {
            return Ok(());
        };
        if n.draining() || effective_terminal_path(&n.config.current()?) != path {
            return Ok(());
        }
        match message["method"].as_str() {
            Some("event" | "missed") => wake.notify_one(),
            Some("heartbeat") => {}
            _ => return Err(Error::Protocol("invalid Core event")),
        }
    }
}

const ACTIVE_SCAN_INTERVAL: Duration = Duration::from_secs(2);
const IDLE_SESSIONS_MAX_INTERVAL: Duration = Duration::from_secs(15);
const IDLE_EMPTY_MAX_INTERVAL: Duration = Duration::from_secs(30);
const WAKE_DEBOUNCE: Duration = Duration::from_millis(200);

fn has_active_work(facts: &[Fact]) -> bool {
    facts.iter().any(|fact| {
        matches!(
            fact.status.as_str(),
            "working" | "blocked" | "question" | "pending" | "starting" | "running"
        ) || !fact.questions.is_empty()
            || fact.interaction.is_some()
    })
}

#[derive(Debug, Default)]
struct ScanBackoff {
    idle_streak: u32,
}

impl ScanBackoff {
    fn reset(&mut self) {
        self.idle_streak = 0;
    }

    fn next_interval(
        &mut self,
        scan_ok: bool,
        changed: bool,
        has_facts: bool,
        active_work: bool,
        core_connected: bool,
    ) -> Duration {
        if scan_ok && (changed || active_work) {
            self.idle_streak = 0;
            return ACTIVE_SCAN_INTERVAL;
        }
        let max_interval = if scan_ok && !has_facts && core_connected {
            IDLE_EMPTY_MAX_INTERVAL
        } else {
            IDLE_SESSIONS_MAX_INTERVAL
        };
        let shift = self.idle_streak.min(4);
        self.idle_streak = self.idle_streak.saturating_add(1);
        let secs = ACTIVE_SCAN_INTERVAL.as_secs().saturating_mul(1u64 << shift);
        Duration::from_secs(secs).min(max_interval)
    }
}

pub(super) fn start(node: &Arc<Node>) -> Watch {
    let wake = node.notification_wake.clone();
    let node = Arc::downgrade(node);
    Watch(tokio::spawn(async move {
        let subscriber = node.clone();
        let events = wake.clone();
        let _subscription = Watch(tokio::spawn(async move {
            loop {
                let _ = subscribe(&subscriber, &events).await;
                let Some(n) = subscriber.upgrade() else {
                    return;
                };
                if let Some(journal) = &n.notifications {
                    journal.core_connected.store(false, Ordering::Relaxed);
                }
                if n.draining() {
                    return;
                }
                drop(n);
                tokio::time::sleep(Duration::from_secs(3)).await;
            }
        }));
        let mut backoff = ScanBackoff::default();
        loop {
            let Some(node) = node.upgrade() else { return };
            let observation = node.observation_gate.read().await;
            if node.draining() {
                return;
            }
            let core_connected = node
                .notifications
                .as_ref()
                .is_some_and(|journal| journal.core_connected.load(Ordering::Relaxed));
            let result = async {
                let config = node.config.current()?;
                let mut command = Command::new(&config.bun);
                command
                    .arg(&config.backend)
                    .args(["notification-facts", "--terminal-path"])
                    .arg(effective_terminal_path(&config))
                    .envs(&config.environment);
                let bytes = bounded_output(command).await?;
                let source: Facts = serde_json::from_slice(&bytes)?;
                if source.facts.len() > 1024 {
                    return Err(Error::Protocol("notification fact capacity exceeded"));
                }
                let facts: Vec<_> = source.facts.into_iter().map(source_to_fact).collect();
                let has_facts = !facts.is_empty();
                let active_work = has_active_work(&facts);
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_millis()
                    .min(i64::MAX as u128) as i64;
                let changed = node.notification_journal()?.ingest(&facts, now)?;
                Ok::<_, Error>((changed, has_facts, active_work))
            }
            .await;
            let delay = match result {
                Ok((changed, has_facts, active_work)) => {
                    backoff.next_interval(true, changed, has_facts, active_work, core_connected)
                }
                Err(_) => {
                    log::debug!("notification fact scan unavailable");
                    backoff.next_interval(false, false, false, false, core_connected)
                }
            };
            drop(observation);
            drop(node);
            // Harnesses and app-server changes can occur without a PTY event, so keep a
            // bounded fallback poll while backing off aggressively when idle.
            tokio::select! {
                _ = wake.notified() => {
                    backoff.reset();
                    tokio::time::sleep(WAKE_DEBOUNCE).await;
                }
                _ = tokio::time::sleep(delay) => {}
            }
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn daily_inbox_notice_is_private_deduplicated_and_preserves_chat_state() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("proactive-reminder.json");
        let journal = Journal::open(root.path(), "node").unwrap();
        let mut fact = Fact {
            session_id: "saved".into(),
            title: "chat".into(),
            source: "owner".into(),
            status: "working".into(),
            revision: 1,
            questions: vec![],
            questions_known: true,
            lifecycle: false,
            terminal: None,
            interaction: None,
        };
        fs::write(
            &path,
            br#"{"day":1,"created":90000,"title":"todo","session_id":"saved"}"#,
        )
        .unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        journal.ingest(&[fact.clone()], 90000000).unwrap();
        assert!(journal.page(Some("node:0")).unwrap().events.is_empty());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let unbound = tempfile::tempdir().unwrap();
        let other = Journal::open(unbound.path(), "other").unwrap();
        fs::copy(&path, unbound.path().join("proactive-reminder.json")).unwrap();
        assert!(!other.ingest(&[], 90000000).unwrap());
        assert!(journal.ingest(&[fact.clone()], 90000000).unwrap());
        let journal = Journal::open(root.path(), "node").unwrap();
        assert!(!journal.ingest(&[fact.clone()], 91000000).unwrap());
        fact.status = "idle".into();
        journal.ingest(&[fact], 92000000).unwrap();
        let events = journal.page(Some("node:0")).unwrap().events;
        assert_eq!(events.len(), 2);
        assert_eq!(events[0].title, "todo");
        assert_eq!(events[0].kind, kite_agent::notifications::Kind::Attention);
        assert!(events[0].interaction.is_none());
        assert_eq!(events[1].kind, kite_agent::notifications::Kind::Completed);
        assert!(daily_reminder(&path, 180000000).is_none());
        fs::write(
            &path,
            br#"{"day":2,"created":180000,"title":"next day","session_id":"saved"}"#,
        )
        .unwrap();
        assert!(journal.ingest(&[], 180000000).unwrap());
        assert!(!journal.ingest(&[], 180000000).unwrap());
        assert_eq!(
            journal.page(Some("node:2")).unwrap().events[0].title,
            "next day"
        );
    }
    #[test]
    fn atomic_journal_survives_restart_and_uses_private_permissions() {
        let temporary = tempfile::tempdir().unwrap();
        let journal = Journal::open(temporary.path(), "node").unwrap();
        let fact = |status: &str, revision| Fact {
            session_id: "session".into(),
            title: "name".into(),
            source: "source".into(),
            status: status.into(),
            revision,
            questions: Vec::new(),
            questions_known: true,
            lifecycle: false,
            terminal: None,
            interaction: None,
        };
        journal.ingest(&[fact("working", 1)], 1).unwrap();
        journal.ingest(&[fact("idle", 2)], 2).unwrap();
        let restored = Journal::open(temporary.path(), "node").unwrap();
        assert_eq!(restored.page(Some("node:0")).unwrap().events.len(), 1);
        assert_eq!(
            fs::metadata(temporary.path().join("notifications.json"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        assert!(Journal::open(temporary.path(), "other-node").is_err());
    }

    #[test]
    fn managed_harness_failed_turn_emits_single_failed_event_and_all_providers_map_accurately() {
        use kite_agent::notifications::{Interaction, InteractionKind, Kind};

        let temporary = tempfile::tempdir().unwrap();
        let journal = Journal::open(temporary.path(), "node").unwrap();

        // Managed harness (`antigravity`/`ply`/`dsh`/`pi`): working -> failed with terminal failed:true
        // must emit exactly ONE Kind::Failed (never Completed, never duplicate Failed).
        for provider in ["antigravity", "ply", "dsh", "pi"] {
            let sid = format!("sess-{provider}");
            let src = format!("kite-harness-{provider}:hash");
            let working = source_to_fact(SourceFact {
                session_id: sid.clone(),
                title: provider.into(),
                source: src.clone(),
                status: "working".into(),
                revision: 1,
                thread: provider.into(),
                controls: String::new(),
                controls_known: true,
                lifecycle: true,
                interaction: None,
            });
            let blocked = source_to_fact(SourceFact {
                session_id: sid.clone(),
                title: provider.into(),
                source: src.clone(),
                status: "blocked".into(),
                revision: 2,
                thread: provider.into(),
                controls: String::new(),
                controls_known: true,
                lifecycle: true,
                interaction: None,
            });
            let failed = source_to_fact(SourceFact {
                session_id: sid.clone(),
                title: provider.into(),
                source: src.clone(),
                status: "failed".into(),
                revision: 3,
                thread: provider.into(),
                controls: r#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t-fail","failed":true}}"#.into(),
                controls_known: true,
                lifecycle: true,
                interaction: None,
            });
            let completed = source_to_fact(SourceFact {
                session_id: sid.clone(),
                title: provider.into(),
                source: src.clone(),
                status: "done".into(),
                revision: 4,
                thread: provider.into(),
                controls: r#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t-ok","failed":false}}"#.into(),
                controls_known: true,
                lifecycle: true,
                interaction: None,
            });
            journal.ingest(&[working], 10).unwrap();
            journal.ingest(&[blocked], 11).unwrap();
            journal.ingest(&[failed], 12).unwrap();
            journal.ingest(&[completed], 13).unwrap();
        }

        // Claude session: working -> AskUserQuestion -> blocked -> failed -> working -> idle
        let claude_working = source_to_fact(SourceFact {
            session_id: "sess-claude".into(),
            title: "Claude".into(),
            source: "term-c:hash".into(),
            status: "working".into(),
            revision: 1,
            thread: "claude-thread".into(),
            controls: String::new(),
            controls_known: true,
            lifecycle: false,
            interaction: None,
        });
        let claude_question = source_to_fact(SourceFact {
            session_id: "sess-claude".into(),
            title: "Claude".into(),
            source: "term-c:hash".into(),
            status: "question".into(),
            revision: 2,
            thread: "claude-thread".into(),
            controls: r#"{"type":"response_item","payload":{"type":"function_call","call_id":"toolu_1","name":"ask_question","arguments":"{\"questions\":[{\"question\":\"Deploy?\"}]}"}}"#.into(),
            controls_known: true,
            lifecycle: false,
            interaction: Some(Interaction {
                kind: InteractionKind::Question,
                id: "toolu_1".into(),
                turn_id: None,
                command: None,
                cwd: None,
                question: Some("Deploy?".into()),
            }),
        });
        let claude_done = source_to_fact(SourceFact {
            session_id: "sess-claude".into(),
            title: "Claude".into(),
            source: "term-c:hash".into(),
            status: "idle".into(),
            revision: 4,
            thread: "claude-thread".into(),
            controls: String::new(),
            controls_known: true,
            lifecycle: false,
            interaction: None,
        });
        journal
            .ingest(std::slice::from_ref(&claude_working), 20)
            .unwrap();
        journal.ingest(&[claude_question], 21).unwrap();
        journal.ingest(&[claude_working], 22).unwrap();
        journal.ingest(&[claude_done], 23).unwrap();

        let events = journal.page(Some("node:0")).unwrap().events;
        for provider in ["antigravity", "ply", "dsh", "pi"] {
            let sid = format!("sess-{provider}");
            let kinds: Vec<_> = events
                .iter()
                .filter(|e| e.session_id == sid)
                .map(|e| e.kind)
                .collect();
            assert_eq!(kinds, vec![Kind::Attention, Kind::Failed, Kind::Completed]);
        }
        let claude_kinds: Vec<_> = events
            .iter()
            .filter(|e| e.session_id == "sess-claude")
            .map(|e| e.kind)
            .collect();
        assert_eq!(claude_kinds, vec![Kind::Question, Kind::Completed]);
    }

    #[test]
    fn idle_backoff_expands_when_empty_and_resets_on_active_work_or_wake() {
        let mut backoff = ScanBackoff::default();
        let intervals: Vec<Duration> = (0..6)
            .map(|_| backoff.next_interval(true, false, false, false, true))
            .collect();
        assert_eq!(
            intervals,
            vec![
                Duration::from_secs(2),
                Duration::from_secs(4),
                Duration::from_secs(8),
                Duration::from_secs(16),
                Duration::from_secs(30),
                Duration::from_secs(30),
            ]
        );
        // Active work immediately returns to 2s cadence.
        assert_eq!(
            backoff.next_interval(true, false, true, true, true),
            Duration::from_secs(2)
        );
        // Idle with unarchived sessions caps at 15s.
        let session_intervals: Vec<Duration> = (0..5)
            .map(|_| backoff.next_interval(true, false, true, false, true))
            .collect();
        assert_eq!(
            session_intervals,
            vec![
                Duration::from_secs(2),
                Duration::from_secs(4),
                Duration::from_secs(8),
                Duration::from_secs(15),
                Duration::from_secs(15),
            ]
        );
        // Explicit wake reset returns next idle probe to 2s.
        backoff.reset();
        assert_eq!(
            backoff.next_interval(true, false, false, false, true),
            Duration::from_secs(2)
        );
    }

    #[test]
    fn active_work_detection_tracks_status_questions_and_interactions() {
        use kite_agent::notifications::{Interaction, InteractionKind};

        let base = Fact {
            session_id: "s".into(),
            title: "t".into(),
            source: "src".into(),
            status: "idle".into(),
            revision: 1,
            questions: Vec::new(),
            questions_known: true,
            lifecycle: false,
            terminal: None,
            interaction: None,
        };
        assert!(!has_active_work(&[]));
        assert!(!has_active_work(std::slice::from_ref(&base)));

        let mut working = base.clone();
        working.status = "working".into();
        assert!(has_active_work(&[working]));

        let mut with_question = base.clone();
        with_question.questions = vec!["q1".into()];
        assert!(has_active_work(&[with_question]));

        let mut with_interaction = base;
        with_interaction.interaction = Some(Interaction {
            kind: InteractionKind::Approval,
            id: "a1".into(),
            turn_id: None,
            command: None,
            cwd: None,
            question: None,
        });
        assert!(has_active_work(&[with_interaction]));
    }
}
