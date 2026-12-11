//! Local SSH recovery acceptance. The peer rejects every work-starting command.
use super::*;
use russh::keys::PrivateKey;
use russh::server::{self, Auth, Msg, Session as ServerSession};
use russh::{Channel, ChannelId};
use serde_json::{Value, json};
use tokio::net::TcpListener;

struct Secrets {
    key: String,
}
impl SecretStorage for Secrets {
    fn read(&self, _: &str) -> Result<Option<Vec<u8>>, String> {
        Ok(Some(self.key.as_bytes().to_vec()))
    }
    fn write(&self, _: &str, _: &[u8]) -> Result<(), String> {
        Ok(())
    }
}
struct Silent;
impl Observer for Silent {
    fn changed(&self, _: Snapshot) {}
}
async fn until(mut check: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(8), async {
        while !check() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("recovery condition timed out");
}
fn finish(
    session: &mut ServerSession,
    channel: ChannelId,
    bytes: Vec<u8>,
) -> Result<(), russh::Error> {
    if !bytes.is_empty() {
        session.data(channel, bytes)?;
    }
    session.exit_status_request(channel, 0)?;
    session.eof(channel)?;
    session.close(channel)
}
struct Peer {
    catalog: Value,
    seen: Arc<Mutex<Vec<String>>>,
    push_registrations: Arc<Mutex<Vec<Value>>>,
    pending: BTreeMap<ChannelId, Vec<u8>>,
    push_channels: BTreeSet<ChannelId>,
    reject_auth: bool,
    blocked_catalog: Arc<AtomicBool>,
}
impl server::Handler for Peer {
    type Error = russh::Error;
    async fn auth_none(&mut self, _: &str) -> Result<Auth, Self::Error> {
        Ok(if self.reject_auth {
            Auth::Reject {
                proceed_with_methods: None,
                partial_success: false,
            }
        } else {
            Auth::Accept
        })
    }
    async fn channel_open_session(
        &mut self,
        _: Channel<Msg>,
        reply: server::ChannelOpenHandle,
        _: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        Ok(())
    }
    async fn exec_request(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let command = String::from_utf8_lossy(data).to_string();
        lock(&self.seen).push(command.clone());
        assert!(
            ![
                "session-open",
                "catalog-write",
                "agent.start",
                "workspace.create",
                "turn/start"
            ]
            .iter()
            .any(|s| command.contains(s)),
            "recovery replayed work: {command}"
        );
        session.channel_success(channel)?;
        if command.contains("catalog-read") && self.blocked_catalog.load(Ordering::SeqCst) {
            return Ok(());
        }
        if command.contains("herdr-api") {
            self.pending.insert(channel, vec![]);
            return Ok(());
        }
        if command.contains("push-register") {
            self.pending.insert(channel, vec![]);
            self.push_channels.insert(channel);
            return Ok(());
        }
        let output = if command.ends_with("api-version") {
            json!({"api":1,"backendProtocol":5,"harnessApi":2}).to_string()
        } else if command == "/bin/sh -s" {
            "path=/owned/herdr\ncapability=herdr-api-bridge-v1\nversion=fixture\n".into()
        } else if command.contains("desktop-handoff") {
            json!({
                "available": true,
                "backend": "x11",
                "display": ":10",
                "active_window": {
                    "id": "0x1",
                    "title": "Kite Workspace",
                    "x": 0,
                    "y": 0,
                    "width": 1280,
                    "height": 720
                },
                "width": 1280,
                "height": 720,
                "screenshot_png_base64": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
                "screenshot_sha256": "b".repeat(64),
                "captured_ms": 1733640000000i64
            })
            .to_string()
        } else if command.contains("catalog-read") {
            self.catalog.to_string()
        } else if command.ends_with("harness-scan") {
            json!({"providers":[],"agents":[]}).to_string()
        } else if command.ends_with("account-usage") {
            json!([crate::ProviderAccountUsage {
                provider: "codex".into(),
                usage: crate::AccountUsage {
                    status: crate::UsageStatus::Ready,
                    plan: Some("fixture-plan".into()),
                    ..Default::default()
                },
            }])
            .to_string()
        } else if command.contains("session-facts") {
            json!({"facts":[]}).to_string()
        } else if command.contains("notifications") {
            json!({"version":1,"node_id":"fixture","cursor":"","events":[]}).to_string()
        } else {
            "{}".into()
        };
        finish(session, channel, output.into_bytes())
    }
    async fn data(
        &mut self,
        channel: ChannelId,
        bytes: &[u8],
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let Some(buffer) = self.pending.get_mut(&channel) else {
            return Ok(());
        };
        buffer.extend_from_slice(bytes);
        if !buffer.contains(&b'\n') {
            return Ok(());
        }
        let request: Value = serde_json::from_slice(buffer).unwrap();
        if self.push_channels.remove(&channel) {
            lock(&self.push_registrations).push(request.clone());
            let channel_name = request["channel"].as_str().unwrap_or("fcm");
            let privacy_mode = request["privacy_mode"].as_str().unwrap_or("generic");
            let registered = if channel_name == "fcm" {
                request["token"].is_string()
            } else {
                request["endpoint"].is_string()
            };
            let configured = channel_name != "fcm";
            return finish(
                session,
                channel,
                format!(
                    "{}\n",
                    json!({
                        "configured": configured,
                        "registered": registered,
                        "channel": channel_name,
                        "privacy_mode": privacy_mode
                    })
                )
                .into_bytes(),
            );
        }
        let method = request["method"].as_str().unwrap();
        lock(&self.seen).push(method.into());
        let result = match method {
            "ping" => json!({"type":"pong","version":"fixture"}),
            "agent.list" => json!({"type":"agent_list","agents":[]}),
            method => panic!("recovery sent unexpected RPC {method}"),
        };
        finish(
            session,
            channel,
            format!("{}\n", json!({"id":request["id"],"result":result})).into_bytes(),
        )
    }
}
pub(super) struct Fixture {
    pub(super) core: Arc<AppCore>,
    directory: tempfile::TempDir,
    secrets: Arc<Secrets>,
    listener: JoinHandle<()>,
    seen: Arc<Mutex<Vec<String>>>,
    push_registrations: Arc<Mutex<Vec<Value>>>,
    connections: Arc<AtomicU64>,
    blocked_catalog: Arc<AtomicBool>,
}
impl Fixture {
    pub(super) async fn new(reject_auth: bool) -> Self {
        let key = kite_ssh::generate_ed25519("owned-recovery").unwrap();
        let secrets = Arc::new(Secrets {
            key: key.private_key_openssh.clone(),
        });
        let config = Arc::new(server::Config {
            keys: vec![PrivateKey::from_openssh(&key.private_key_openssh).unwrap()],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let record = kite_agent::sessions::Record::draft(
            "a".repeat(32),
            "codex".into(),
            "Original conversation".into(),
            None,
            1,
        );
        let catalog = json!({"revision":1,"now_ms":1,"sessions":[record]});
        let seen = Arc::new(Mutex::new(vec![]));
        let push_registrations = Arc::new(Mutex::new(vec![]));
        let connections = Arc::new(AtomicU64::new(0));
        let seen_server = seen.clone();
        let push_server = push_registrations.clone();
        let accepts = connections.clone();
        let server_catalog = catalog.clone();
        let blocked_catalog = Arc::new(AtomicBool::new(false));
        let server_block = blocked_catalog.clone();
        let listener = tokio::spawn(async move {
            loop {
                let (socket, _) = listener.accept().await.unwrap();
                accepts.fetch_add(1, Ordering::SeqCst);
                let peer = Peer {
                    catalog: server_catalog.clone(),
                    seen: seen_server.clone(),
                    push_registrations: push_server.clone(),
                    pending: BTreeMap::new(),
                    push_channels: BTreeSet::new(),
                    reject_auth,
                    blocked_catalog: server_block.clone(),
                };
                let config = config.clone();
                tokio::spawn(async move {
                    if let Ok(session) = server::run_stream(config, socket, peer).await {
                        let _ = session.await;
                    }
                });
            }
        });
        let directory = tempfile::tempdir().unwrap();
        let core = AppCore::with_auth(
            secrets.clone(),
            Arc::new(Silent),
            AuthRegistry::loopback_for_test(),
        );
        core.initialize(
            directory.path().into(),
            "fixture".into(),
            LegacyImport {
                source: "fixture".into(),
                host: Some(Host {
                    id: "host".into(),
                    host: "127.0.0.1".into(),
                    port,
                    username: "fixture".into(),
                    herdr_path: Some("/owned/herdr".into()),
                    stream_host: None,
                    sunshine_port: 47989,
                }),
                trusted_keys: vec![(format!("127.0.0.1:{port}"), key.public_key_openssh)],
            },
        )
        .await
        .unwrap();
        core.install_catalog("host", &serde_json::from_value(catalog).unwrap())
            .unwrap();
        let cache = ConversationKey::new("host", "a".repeat(32)).cache_key();
        lock(&core.store).as_ref().unwrap().write_document(&ConversationKey::cache_document_of(&cache), &json!({"messages":[{"id":"retained","role":"Assistant","text":"Cached original conversation","intermediate":false,"tool":null,"question_replies":[]}],"available":true,"viewed_ms":1})).unwrap();
        core.open_session("a".repeat(32)).await.unwrap();
        core.set_connection_intent(Some("host".into())).unwrap();
        Self {
            core,
            directory,
            secrets,
            listener,
            seen,
            push_registrations,
            connections,
            blocked_catalog,
        }
    }
    pub(super) async fn stop(&self) {
        self.core.disconnect().await.unwrap();
        self.listener.abort();
    }
}

#[tokio::test]
async fn switching_saved_conversations_does_not_wait_for_an_unresponsive_catalog() {
    let f = Fixture::new(false).await;
    f.core.restore_connection().await.unwrap();
    until(|| f.core.snapshot().connection == ConnectionPhase::Connected).await;
    f.blocked_catalog.store(true, Ordering::SeqCst);
    let records = (0..8)
        .map(|index| {
            kite_agent::sessions::Record::draft(
                format!("view-{index}"),
                "codex".into(),
                format!("Owned view {index}"),
                None,
                1,
            )
        })
        .collect();
    f.core
        .install_catalog(
            "host",
            &kite_agent::sessions::Catalog {
                revision: 5,
                now_ms: 1,
                sessions: records,
            },
        )
        .unwrap();
    for index in 0..8 {
        let id = format!("view-{index}");
        tokio::time::timeout(Duration::from_millis(500), f.core.open_session(id.clone()))
            .await
            .expect("view selection waited for a remote catalog/history request")
            .unwrap();
        assert_eq!(
            f.core.snapshot().selected_session.as_deref(),
            Some(id.as_str())
        );
    }
    f.blocked_catalog.store(false, Ordering::SeqCst);
    f.stop().await;
}

#[tokio::test]
async fn a_lost_transport_recovers_the_same_conversation_without_replaying_work() {
    let f = Fixture::new(false).await;
    f.core.restore_connection().await.unwrap();
    until(|| f.core.snapshot().connection == ConnectionPhase::Connected).await;
    let generation = f.core.generation.load(Ordering::SeqCst);
    let old = f.core.connection().unwrap();
    old.ssh.close().await.unwrap();
    f.core.network_changed(true);
    until(|| {
        f.core.generation.load(Ordering::SeqCst) > generation
            && f.core.snapshot().connection == ConnectionPhase::Connected
    })
    .await;
    let snapshot = f.core.snapshot();
    assert_eq!(snapshot.selected_session, Some("a".repeat(32)));
    assert_eq!(snapshot.sessions.len(), 1);
    assert_eq!(
        snapshot.conversation[0].text(),
        "Cached original conversation"
    );
    assert!(f.connections.load(Ordering::SeqCst) >= 2);
    assert!(
        lock(&f.seen)
            .iter()
            .all(|s| !s.contains("session-open") && !s.contains("turn/start"))
    );
    // Process teardown preserves the requested host; a new Core restores its saved session cache.
    f.core.disconnect_inner(false).await.unwrap();
    let next = AppCore::with_auth(
        f.secrets.clone(),
        Arc::new(Silent),
        AuthRegistry::loopback_for_test(),
    );
    next.initialize(
        f.directory.path().into(),
        "recreated".into(),
        LegacyImport {
            source: "fixture".into(),
            host: None,
            trusted_keys: vec![],
        },
    )
    .await
    .unwrap();
    next.restore_connection().await.unwrap();
    until(|| next.snapshot().connection == ConnectionPhase::Connected).await;
    assert_eq!(next.snapshot().selected_session, Some("a".repeat(32)));
    assert_eq!(
        next.snapshot().conversation[0].text(),
        "Cached original conversation"
    );
    next.disconnect().await.unwrap();
    f.stop().await;
}

#[tokio::test]
async fn switching_hosts_cancels_the_previous_hosts_pending_retry() {
    let f = Fixture::new(false).await;
    f.core.network_changed(false);
    f.core
        .schedule_recovery("host", f.core.generation.load(Ordering::SeqCst));
    let mut other = f.core.host("host").unwrap();
    other.id = "other".into();
    f.core.save_host(other).await.unwrap();
    f.core.connect("other".into()).await.unwrap();
    until(|| f.core.snapshot().selected_host.as_deref() == Some("other")).await;
    f.core.network_changed(true);
    until(|| f.core.snapshot().connection == ConnectionPhase::Connected).await;
    tokio::time::sleep(Duration::from_millis(1100)).await;
    assert_eq!(f.core.snapshot().selected_host.as_deref(), Some("other"));
    assert_eq!(lock(&f.core.desired_connection).as_deref(), Some("other"));
    f.stop().await;
}

#[tokio::test]
async fn an_invalid_connection_intent_cannot_block_chat_initialization_or_start_a_connection() {
    let f = Fixture::new(false).await;
    let file = f.directory.path().join("connection-intent.json");
    std::fs::write(&file, b"corrupt intent").unwrap();
    let next = AppCore::with_auth(
        f.secrets.clone(),
        Arc::new(Silent),
        AuthRegistry::loopback_for_test(),
    );
    next.initialize(
        f.directory.path().into(),
        "recreated".into(),
        LegacyImport {
            source: "fixture".into(),
            host: None,
            trusted_keys: vec![],
        },
    )
    .await
    .unwrap();
    next.restore_connection().await.unwrap();
    assert!(next.snapshot().initialized);
    assert_eq!(next.snapshot().connection, ConnectionPhase::Disconnected);
    assert_eq!(std::fs::read(&file).unwrap(), b"corrupt intent");
    assert_eq!(f.connections.load(Ordering::SeqCst), 0);
    f.stop().await;
}

#[tokio::test]
async fn offline_retries_wait_and_manual_disconnect_cancels_pending_and_persisted_recovery() {
    let f = Fixture::new(false).await;
    f.core.network_changed(false);
    let generation = f.core.generation.load(Ordering::SeqCst);
    f.core.schedule_recovery("host", generation);
    tokio::time::sleep(Duration::from_millis(1100)).await;
    assert_eq!(f.connections.load(Ordering::SeqCst), 0);
    f.core.network_changed(true);
    until(|| f.core.snapshot().connection == ConnectionPhase::Connected).await;
    f.core.network_changed(false);
    f.core
        .schedule_recovery("host", f.core.generation.load(Ordering::SeqCst));
    f.core.disconnect().await.unwrap();
    let accepted = f.connections.load(Ordering::SeqCst);
    f.core.network_changed(true);
    tokio::time::sleep(Duration::from_millis(1100)).await;
    assert_eq!(f.connections.load(Ordering::SeqCst), accepted);
    assert_eq!(f.core.snapshot().connection, ConnectionPhase::Disconnected);
    let next = AppCore::with_auth(
        f.secrets.clone(),
        Arc::new(Silent),
        AuthRegistry::loopback_for_test(),
    );
    next.initialize(
        f.directory.path().into(),
        "recreated".into(),
        LegacyImport {
            source: "fixture".into(),
            host: None,
            trusted_keys: vec![],
        },
    )
    .await
    .unwrap();
    next.restore_connection().await.unwrap();
    assert_eq!(next.snapshot().connection, ConnectionPhase::Disconnected);
    f.stop().await;
}

#[tokio::test]
async fn a_recreated_process_restores_only_the_requested_connection_and_auth_failure_stops_retrying()
 {
    let f = Fixture::new(true).await;
    let next = AppCore::with_auth(
        f.secrets.clone(),
        Arc::new(Silent),
        AuthRegistry::loopback_for_test(),
    );
    next.initialize(
        f.directory.path().into(),
        "recreated".into(),
        LegacyImport {
            source: "fixture".into(),
            host: None,
            trusted_keys: vec![],
        },
    )
    .await
    .unwrap();
    next.restore_connection().await.unwrap();
    until(|| next.snapshot().connection == ConnectionPhase::Failed).await;
    assert_eq!(
        next.snapshot().failure.unwrap().code,
        FailureCode::Authentication
    );
    assert!(lock(&next.desired_connection).is_none());
    let accepted = f.connections.load(Ordering::SeqCst);
    next.network_changed(true);
    tokio::time::sleep(Duration::from_millis(1100)).await;
    assert_eq!(f.connections.load(Ordering::SeqCst), accepted);
    next.disconnect().await.unwrap();
    f.stop().await;
}

struct RecordingMediaSink {
    takeover: AtomicBool,
    takeover_enables: AtomicU64,
}
impl RecordingMediaSink {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            takeover: AtomicBool::new(false),
            takeover_enables: AtomicU64::new(0),
        })
    }
}
impl MediaSink for RecordingMediaSink {
    fn configure_audio(&self, _: kite_stream::AudioFormat) {}
    fn submit_audio(&self, _: &[u8]) {}
    fn supports(&self, _: kite_stream::VideoFormat) -> bool {
        true
    }
    fn configure(&self, _: kite_stream::VideoFormat) -> bool {
        true
    }
    fn submit(&self, _: &[u8], _: kite_stream::FrameInfo) -> bool {
        true
    }
    fn set_input(&self, _: Option<Arc<dyn kite_stream::InputSender>>) {}
    fn rendered_frames(&self) -> u64 {
        1
    }
    fn failure_code(&self) -> i32 {
        0
    }
    fn set_takeover(&self, enabled: bool) {
        self.takeover.store(enabled, Ordering::SeqCst);
        if enabled {
            self.takeover_enables.fetch_add(1, Ordering::SeqCst);
        }
    }
    fn stop(&self) {}
}

#[tokio::test]
async fn desktop_auto_resumes_in_watch_only_mode_and_clears_stale_sync_errors_on_reconnect() {
    let f = Fixture::new(false).await;
    f.core.restore_connection().await.unwrap();
    until(|| f.core.snapshot().connection == ConnectionPhase::Connected).await;

    // Simulate an active streaming desktop with takeover enabled AND a stale history failure banner.
    let sink = RecordingMediaSink::new();
    f.core.desktop_wanted.store(true, Ordering::SeqCst);
    *lock(&f.core.media) = Some(sink.clone());
    f.core.update(|s| s.desktop.phase = DesktopPhase::Streaming);
    f.core.set_takeover(true).await.unwrap();
    assert!(sink.takeover.load(Ordering::SeqCst));
    assert_eq!(sink.takeover_enables.load(Ordering::SeqCst), 1);

    let key = ConversationKey::new("host", "a".repeat(32));
    f.core.update_live(&key, |live| {
        live.history_status.failed = true;
        live.history_status.details = "transient transport drop".into();
    });
    assert!(f.core.snapshot().history_status.failed);

    let gen_before = f.core.generation.load(Ordering::SeqCst);
    let desktop_gen_before = f.core.desktop_generation.load(Ordering::SeqCst);
    let old = f.core.connection().unwrap();
    old.ssh.close().await.unwrap();
    f.core.network_changed(true);

    // Wait for automatic reconnect and automatic watch-only desktop resume.
    until(|| {
        f.core.generation.load(Ordering::SeqCst) > gen_before
            && f.core.snapshot().connection == ConnectionPhase::Connected
            && f.core.desktop_generation.load(Ordering::SeqCst) > desktop_gen_before
    })
    .await;

    let recovered = f.core.snapshot();
    // Takeover MUST NEVER be auto-enabled on reconnect!
    assert!(!recovered.desktop.takeover);
    assert!(!sink.takeover.load(Ordering::SeqCst));
    assert_eq!(
        sink.takeover_enables.load(Ordering::SeqCst),
        1,
        "reconnect must never re-enable takeover"
    );
    assert!(f.core.desktop_wanted.load(Ordering::SeqCst));
    // Stale history failure cleared cleanly without manual retry_history().
    assert!(!recovered.history_status.failed);
    assert!(recovered.history_status.details.is_empty());
    // Cached conversation retained.
    assert_eq!(
        recovered.conversation[0].text(),
        "Cached original conversation"
    );

    // Explicit stop_desktop clears intent so a subsequent reconnect will NOT auto-resume desktop.
    f.core.stop_desktop().await.unwrap();
    assert!(!f.core.desktop_wanted.load(Ordering::SeqCst));
    assert!(lock(&f.core.media).is_none());
    let gen_before_second = f.core.generation.load(Ordering::SeqCst);
    f.core.connection().unwrap().ssh.close().await.unwrap();
    f.core.network_changed(true);
    until(|| {
        f.core.generation.load(Ordering::SeqCst) > gen_before_second
            && f.core.snapshot().connection == ConnectionPhase::Connected
    })
    .await;
    tokio::time::sleep(Duration::from_millis(150)).await;
    assert!(
        f.core.desktop_job.lock().await.is_none(),
        "explicit stop_desktop must prevent auto-resume on later reconnect"
    );
    assert!(lock(&f.core.media).is_none());
    assert_eq!(f.core.snapshot().desktop.phase, DesktopPhase::Idle);
    assert!(!f.core.snapshot().desktop.takeover);
    f.stop().await;
}

#[tokio::test]
async fn capture_desktop_handoff_and_zero_gms_push_register_match_wire_contracts() {
    let f = Fixture::new(false).await;
    f.core.restore_connection().await.unwrap();
    until(|| f.core.snapshot().connection == ConnectionPhase::Connected).await;

    let handoff = f.core.capture_desktop_handoff("host".into()).await.unwrap();
    assert_eq!(handoff.host_id, "host");
    assert!(handoff.available);
    assert_eq!(handoff.backend, "x11");
    assert_eq!(handoff.display.as_deref(), Some(":10"));
    assert_eq!(
        handoff.active_window_title.as_deref(),
        Some("Kite Workspace")
    );
    assert_eq!((handoff.width, handoff.height), (1280, 720));
    assert!(
        handoff
            .screenshot_png
            .as_deref()
            .is_some_and(|b| b.starts_with(b"\x89PNG\r\n\x1a\n"))
    );
    assert_eq!(handoff.screenshot_sha256, Some("b".repeat(64)));
    assert_eq!(handoff.captured_ms, 1733640000000);
    // Handoff must NEVER auto-send chat messages or touch turn/start.
    assert!(
        lock(&f.seen)
            .iter()
            .all(|cmd| !cmd.contains("turn/start") && !cmd.contains("prompt"))
    );
    // Wrong host rejected cleanly.
    assert!(
        f.core
            .capture_desktop_handoff("other".into())
            .await
            .is_err()
    );

    // Zero-GMS ntfy registration matches exact host wire contract.
    let status = f
        .core
        .register_push_channel(PushRegistrationRequest {
            device_id: "android-dev".into(),
            channel: PushChannel::Ntfy,
            token: None,
            project_id: String::new(),
            endpoint: Some("https://ntfy.sh/kite-alerts".into()),
            privacy_mode: PushPrivacyMode::Generic,
        })
        .await
        .unwrap();
    assert!(status.configured);
    assert!(status.registered);
    assert_eq!(status.channel, PushChannel::Ntfy);
    assert_eq!(status.privacy_mode, PushPrivacyMode::Generic);

    // UnifiedPush revoke.
    let revoke = f
        .core
        .register_push_channel(PushRegistrationRequest {
            device_id: "android-dev".into(),
            channel: PushChannel::UnifiedPush,
            token: None,
            project_id: String::new(),
            endpoint: None,
            privacy_mode: PushPrivacyMode::Labels,
        })
        .await
        .unwrap();
    assert!(revoke.configured);
    assert!(!revoke.registered);
    assert_eq!(revoke.channel, PushChannel::UnifiedPush);
    assert_eq!(revoke.privacy_mode, PushPrivacyMode::Labels);

    let recorded = lock(&f.push_registrations).clone();
    assert_eq!(recorded.len(), 2);
    assert_eq!(recorded[0]["channel"], "ntfy");
    assert_eq!(recorded[0]["endpoint"], "https://ntfy.sh/kite-alerts");
    assert_eq!(recorded[1]["channel"], "unifiedpush");
    assert!(recorded[1]["endpoint"].is_null());
    assert_eq!(recorded[1]["privacy_mode"], "labels");
    f.stop().await;
}
