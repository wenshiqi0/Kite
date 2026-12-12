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
    fn ingest(&self, facts: &[Fact], now: i64) -> Result<()> {
        let mut guard = self
            .ledger
            .lock()
            .map_err(|_| Error::Protocol("notification journal locked"))?;
        let mut next = guard.clone();
        if next.observe(facts, now) {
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
        Ok(())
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
    // Managed harness providers (`antigravity`/`ply`/`dsh`) record both a terminal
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

pub(super) fn start(node: &Arc<Node>) -> Watch {
    let node = Arc::downgrade(node);
    Watch(tokio::spawn(async move {
        let wake = Arc::new(tokio::sync::Notify::new());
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
        loop {
            let Some(node) = node.upgrade() else { return };
            let observation = node.observation_gate.read().await;
            if node.draining() {
                return;
            }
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
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_millis()
                    .min(i64::MAX as u128) as i64;
                node.notification_journal()?.ingest(&facts, now)
            }
            .await;
            if result.is_err() {
                log::debug!("notification fact scan unavailable");
            }
            drop(observation);
            drop(node);
            // Harnesses and app-server changes can occur without a PTY event.
            tokio::select! {
                _=wake.notified()=>tokio::time::sleep(Duration::from_millis(200)).await,
                _=tokio::time::sleep(Duration::from_secs(2))=>{}
            }
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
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
    fn managed_harness_failed_turn_emits_single_failed_event_and_all_five_providers_map_accurately()
    {
        use kite_agent::notifications::{Interaction, InteractionKind, Kind};

        let temporary = tempfile::tempdir().unwrap();
        let journal = Journal::open(temporary.path(), "node").unwrap();

        // Managed harness (`antigravity`/`ply`/`dsh`): working -> failed with terminal failed:true
        // must emit exactly ONE Kind::Failed (never Completed, never duplicate Failed).
        for provider in ["antigravity", "ply", "dsh"] {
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
        for provider in ["antigravity", "ply", "dsh"] {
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
}
