use super::*;

static NEXT_SKILL_REFRESH: AtomicU64 = AtomicU64::new(1);
static ACTIVE_SKILL_REFRESHES: OnceLock<Mutex<BTreeMap<(usize, AgentKey), u64>>> = OnceLock::new();

fn active_skill_refreshes() -> &'static Mutex<BTreeMap<(usize, AgentKey), u64>> {
    ACTIVE_SKILL_REFRESHES.get_or_init(|| Mutex::new(BTreeMap::new()))
}

struct SkillRefreshTicket {
    core_ptr: usize,
    key: AgentKey,
    seq: u64,
    finished: bool,
}

impl SkillRefreshTicket {
    fn begin(core: &Arc<AppCore>, key: AgentKey) -> Self {
        let core_ptr = Arc::as_ptr(core) as usize;
        let seq = NEXT_SKILL_REFRESH.fetch_add(1, Ordering::Relaxed);
        lock(active_skill_refreshes()).insert((core_ptr, key.clone()), seq);
        Self {
            core_ptr,
            key,
            seq,
            finished: false,
        }
    }

    fn finish(mut self) -> bool {
        self.finished = true;
        let mut active = lock(active_skill_refreshes());
        let lookup = (self.core_ptr, self.key.clone());
        if active.get(&lookup) == Some(&self.seq) {
            active.remove(&lookup);
            true
        } else {
            false
        }
    }
}

impl Drop for SkillRefreshTicket {
    fn drop(&mut self) {
        if self.finished {
            return;
        }
        let mut active = lock(active_skill_refreshes());
        let lookup = (self.core_ptr, self.key.clone());
        if active.get(&lookup) == Some(&self.seq) {
            active.remove(&lookup);
        }
    }
}

impl AppCore {
    /// Refresh only on explicit picker entry or retry; normal chat polling stays cheap.
    pub async fn refresh_skills(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let (generation, host_id, agent, key, client, ticket) = {
                let _guard = core.operations.lock().await;
                let c = core.connection()?;
                let generation = core.generation.load(Ordering::SeqCst);
                let agent = core
                    .snapshot()
                    .agents
                    .into_iter()
                    .find(|a| a.terminal_id == id)
                    .ok_or_else(|| AppError::State("agent unavailable".into()))?;
                let key = AgentKey::new(&c.host.id, &agent);
                let conversation = core.agent_conversation(&c.host.id, &agent);
                let client = core
                    .chat_clients
                    .lock()
                    .await
                    .get(&key)
                    .cloned()
                    .ok_or_else(|| AppError::State("chat backend unavailable".into()))?;
                let ticket = {
                    let mut drafts = lock(&core.skill_drafts);
                    let draft = drafts.entry(key.clone()).or_default();
                    draft.loading = true;
                    draft.details.clear();
                    SkillRefreshTicket::begin(&core, key.clone())
                };
                core.publish_skills(&conversation, &key);
                (generation, c.host.id.clone(), agent, key, client, ticket)
            };
            let result = match agent.cwd.as_deref() {
                Some(cwd) => client.list_skills(cwd).await,
                None => Err(composer::Error::Invalid(
                    "session working directory unavailable",
                )),
            };
            let should_publish = {
                let mut drafts = lock(&core.skill_drafts);
                if ticket.finish() {
                    if core.generation.load(Ordering::SeqCst) == generation {
                        if let Some(draft) = drafts.get_mut(&key) {
                            draft.finish(result);
                            true
                        } else {
                            false
                        }
                    } else {
                        if let Some(draft) = drafts.get_mut(&key) {
                            draft.loading = false;
                        }
                        false
                    }
                } else {
                    false
                }
            };
            if should_publish && core.generation.load(Ordering::SeqCst) == generation {
                let conversation = core.agent_conversation(&host_id, &agent);
                core.publish_skills(&conversation, &key);
            }
            Ok(())
        })
        .await
    }

    pub async fn select_skill(
        self: &Arc<Self>,
        id: String,
        path: String,
        selected: bool,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let agent = core
                .snapshot()
                .agents
                .into_iter()
                .find(|a| a.terminal_id == id)
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            let key = AgentKey::new(&c.host.id, &agent);
            lock(&core.skill_drafts)
                .entry(key.clone())
                .or_default()
                .select(&path, selected)?;
            core.publish_skills(&core.agent_conversation(&c.host.id, &agent), &key);
            Ok(())
        })
        .await
    }

    pub(super) fn publish_skills(&self, conversation: &ConversationKey, key: &AgentKey) {
        self.update_live(conversation, |live| {
            if live.agent.as_ref().is_some_and(|a| a.key == *key) {
                live.composer.skills = lock(&self.skill_drafts)
                    .get(key)
                    .cloned()
                    .unwrap_or_default();
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ChatSkill;
    use russh::keys::{PrivateKey, ssh_key::private::Ed25519Keypair};
    use russh::server::{self, Auth, Msg, Session as ServerSession};
    use russh::{Channel, ChannelId};
    use serde_json::{Value, json};
    use tokio::net::TcpListener;
    use tokio::sync::{mpsc, oneshot};

    const THREAD: &str = "12345678-1234-1234-1234-123456789abc";

    struct Secrets;
    impl SecretStorage for Secrets {
        fn read(&self, _: &str) -> Result<Option<Vec<u8>>, String> {
            Ok(None)
        }
        fn write(&self, _: &str, _: &[u8]) -> Result<(), String> {
            Ok(())
        }
    }
    struct Quiet;
    impl Observer for Quiet {
        fn changed(&self, _: Snapshot) {}
    }

    type SkillRequest = (Value, oneshot::Sender<Value>);

    struct SkillsPeer {
        seen: Arc<Mutex<Vec<Value>>>,
        skills_requests: mpsc::UnboundedSender<SkillRequest>,
        channels: BTreeMap<ChannelId, Vec<u8>>,
        active: bool,
    }

    fn send_json(
        session: &mut ServerSession,
        channel: ChannelId,
        value: Value,
    ) -> Result<(), russh::Error> {
        session.data(channel, format!("{value}\n").into_bytes())
    }

    fn close_exec(
        session: &mut ServerSession,
        channel: ChannelId,
        status: u32,
    ) -> Result<(), russh::Error> {
        session.exit_status_request(channel, status)?;
        session.eof(channel)?;
        session.close(channel)
    }

    impl server::Handler for SkillsPeer {
        type Error = russh::Error;

        async fn auth_none(&mut self, _: &str) -> Result<Auth, Self::Error> {
            Ok(Auth::Accept)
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
            let command = String::from_utf8(data.to_vec()).unwrap();
            session.channel_success(channel)?;
            if command.ends_with("api-version") {
                send_json(
                    session,
                    channel,
                    json!({"api":1,"backendProtocol":6,"harnessApi":2,"terminalBridgeApi":2,"terminalBackend":"herdr_core"}),
                )?;
                return close_exec(session, channel, 0);
            }
            assert!(
                command.contains("proxy --pane"),
                "unexpected command {command}"
            );
            self.channels.insert(channel, Vec::new());
            Ok(())
        }

        async fn data(
            &mut self,
            channel: ChannelId,
            data: &[u8],
            session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            let buffer = self.channels.get_mut(&channel).unwrap();
            buffer.extend_from_slice(data);
            while let Some(end) = buffer.iter().position(|byte| *byte == b'\n') {
                let line: Vec<_> = buffer.drain(..=end).collect();
                let request: Value = serde_json::from_slice(&line).unwrap();
                lock(&self.seen).push(request.clone());
                let Some(method) = request["method"].as_str() else {
                    continue;
                };
                if method == "initialized" {
                    continue;
                }
                if method == "skills/list" {
                    let (reply_tx, reply_rx) = oneshot::channel();
                    let _ = self.skills_requests.send((request.clone(), reply_tx));
                    let handle = session.handle();
                    let id = request["id"].clone();
                    tokio::spawn(async move {
                        if let Ok(result) = reply_rx.await {
                            let line = format!("{}\n", json!({"id": id, "result": result}));
                            let _ = handle.data(channel, line.into_bytes()).await;
                        }
                    });
                    continue;
                }
                let result = match method {
                    "initialize" => json!({"serverInfo":{"name":"kite-harness"}}),
                    "model/list" => json!({
                        "data": [{
                            "model": "fixture",
                            "displayName": "Fixture",
                            "description": "",
                            "hidden": false,
                            "isDefault": true,
                            "defaultReasoningEffort": "high",
                            "supportedReasoningEfforts": [{"reasoningEffort": "high", "description": "High"}],
                            "inputModalities": ["text"]
                        }],
                        "nextCursor": null
                    }),
                    "thread/loaded/list" => json!({"data": [THREAD]}),
                    "config/read" => json!({
                        "config": {
                            "model": "fixture",
                            "model_reasoning_effort": "high",
                            "session_settings": []
                        }
                    }),
                    "thread/resume" => {
                        json!({"thread": {"id": THREAD, "status": {"type": "active"}}})
                    }
                    "thread/turns/list" => json!({
                        "data": if self.active {
                            vec![json!({"id": "turn-1", "status": "inProgress"})]
                        } else {
                            vec![]
                        },
                        "nextCursor": null
                    }),
                    "turn/interrupt" => {
                        self.active = false;
                        send_json(
                            session,
                            channel,
                            json!({
                                "method": "turn/completed",
                                "params": {"threadId": THREAD, "turn": {"id": "turn-1", "status": "interrupted"}}
                            }),
                        )?;
                        json!({})
                    }
                    other => panic!("unexpected native request {other}"),
                };
                send_json(
                    session,
                    channel,
                    json!({"id": request["id"], "result": result}),
                )?;
            }
            Ok(())
        }
    }

    struct SkillsFixture {
        core: Arc<AppCore>,
        client: Arc<ChatClient>,
        agent: Agent,
        seen: Arc<Mutex<Vec<Value>>>,
        skills_requests: mpsc::UnboundedReceiver<SkillRequest>,
        ssh: Arc<Session>,
        listener: JoinHandle<()>,
        _directory: tempfile::TempDir,
    }

    impl SkillsFixture {
        async fn start(provider: &str) -> Self {
            let config = Arc::new(server::Config {
                keys: vec![PrivateKey::from(Ed25519Keypair::from_seed(&[3u8; 32]))],
                auth_rejection_time: Duration::ZERO,
                auth_rejection_time_initial: Some(Duration::ZERO),
                ..Default::default()
            });
            let agent = json!({
                "terminal_id": format!("kite-harness-{THREAD}"),
                "pane_id": format!("kite-harness-{THREAD}"),
                "workspace_id": "owned",
                "tab_id": "owned",
                "cwd": "/project",
                "agent": provider,
                "agent_status": "working",
                "revision": 1,
                "interactive_ready": true,
                "agent_session": {
                    "source": "kite:harness",
                    "agent": provider,
                    "kind": "id",
                    "value": THREAD
                }
            });
            let seen = Arc::new(Mutex::new(Vec::new()));
            let (skills_tx, skills_rx) = mpsc::unbounded_channel();
            let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let peer_seen = seen.clone();
            let listener = tokio::spawn(async move {
                while let Ok((socket, _)) = listener.accept().await {
                    let handler = SkillsPeer {
                        seen: peer_seen.clone(),
                        skills_requests: skills_tx.clone(),
                        channels: BTreeMap::new(),
                        active: true,
                    };
                    let config = config.clone();
                    tokio::spawn(async move {
                        if let Ok(session) = server::run_stream(config, socket, handler).await {
                            let _ = session.await;
                        }
                    });
                }
            });
            let ssh = Arc::new(
                Session::connect_keyless(
                    &Target {
                        host: "127.0.0.1".into(),
                        port,
                        username: "fixture".into(),
                    },
                    &AuthRegistry::loopback_for_test(),
                )
                .await
                .unwrap(),
            );
            let agent: Agent = serde_json::from_value(agent).unwrap();
            let client = Arc::new(
                ChatClient::connect(&ssh, &agent.pane_id, THREAD)
                    .await
                    .unwrap(),
            );
            let core = AppCore::with_auth(
                Arc::new(Secrets),
                Arc::new(Quiet),
                AuthRegistry::loopback_for_test(),
            );
            let directory = tempfile::tempdir().unwrap();
            *lock(&core.store) = Some(Store::open(directory.path()).unwrap());
            let connection = Arc::new(Connected {
                machine: None,
                generation: 0,
                host: Host {
                    id: "host-a".into(),
                    host: "127.0.0.1".into(),
                    port,
                    username: "fixture".into(),
                    terminal_path: None,
                    stream_host: None,
                    sunshine_port: 47989,
                },
                ssh: ssh.clone(),
                terminal: TerminalClient::HerdrCore(Arc::new(TerminalApi::new(
                    ssh.clone(),
                    "/fixture/herdr-core",
                ))),
                version: Some("fixture".into()),
                path: Some("/fixture/herdr-core".into()),
                capability: None,
                history_capabilities: Default::default(),
                supports_history_window: false,
                supports_compact_history: false,
                supports_attachment_thumbnail: false,
                supports_resource_summary: false,
                supports_catalog_watch: false,
                supports_workspace_watch: false,
                supports_session_create_open: false,
                provider_scan: Mutex::new(ProviderScanState::default()),
            });
            core.chat_clients
                .lock()
                .await
                .insert(AgentKey::new(&connection.host.id, &agent), client.clone());
            *lock(&core.connected) = Some(connection);
            let conversation = ConversationKey::new("host-a", &agent.terminal_id);
            core.select(Some(conversation.clone()), |state| {
                state.selected_host = Some("host-a".into());
                state.agents = vec![agent.clone()];
                state.providers = vec![providers::Provider {
                    id: provider.into(),
                    managed_chat: true,
                    models: true,
                    attachments: true,
                    skills: true,
                    usage: false,
                    pause: false,
                    terminal: false,
                    release: true,
                }];
            });
            core.update_live(&conversation, |live| {
                live.composer.ready = true;
                live.composer.selection = client.initial.clone();
            });
            Self {
                core,
                client,
                agent,
                seen,
                skills_requests: skills_rx,
                ssh,
                listener,
                _directory: directory,
            }
        }

        async fn next_skills_request(&mut self) -> SkillRequest {
            tokio::time::timeout(Duration::from_secs(5), self.skills_requests.recv())
                .await
                .expect("timed out waiting for skills/list RPC")
                .expect("skills/list request channel closed")
        }

        async fn stop(self) {
            self.ssh.close().await.unwrap();
            self.listener.abort();
        }
    }

    fn skills_response(cwd: &str, names: &[&str]) -> Value {
        let skills: Vec<Value> = names
            .iter()
            .map(|name| {
                json!({
                    "name": name,
                    "description": format!("Use {name}"),
                    "path": format!("/skills/{name}/SKILL.md"),
                    "enabled": true
                })
            })
            .collect();
        json!({"data": [{"cwd": cwd, "skills": skills, "errors": []}]})
    }

    #[tokio::test]
    async fn refresh_skills_does_not_block_interrupt_agent_while_rpc_is_in_flight() {
        let mut fixture = SkillsFixture::start("antigravity").await;
        let id = fixture.agent.terminal_id.clone();

        let refresh = tokio::spawn({
            let core = fixture.core.clone();
            let id = id.clone();
            async move { core.refresh_skills(id).await }
        });

        let (request, reply) = fixture.next_skills_request().await;
        assert_eq!(request["params"]["cwds"], json!(["/project"]));
        assert!(fixture.core.snapshot().composer.skills.loading);
        assert!(fixture.core.operations.try_lock().is_ok());

        tokio::time::timeout(
            Duration::from_secs(2),
            fixture.core.interrupt_agent(id.clone()),
        )
        .await
        .expect("interrupt_agent must not block on in-flight skills/list")
        .unwrap();
        assert_eq!(fixture.client.runtime().phase(), ResponseActivity::Idle);
        assert_eq!(
            lock(&fixture.seen)
                .iter()
                .filter(|r| r["method"] == "turn/interrupt")
                .count(),
            1
        );

        reply
            .send(skills_response("/project", &["report"]))
            .unwrap();
        refresh.await.unwrap().unwrap();

        let skills = fixture.core.snapshot().composer.skills;
        assert!(!skills.loading);
        assert!(skills.loaded);
        assert_eq!(
            skills
                .available
                .iter()
                .map(|s| s.name.as_str())
                .collect::<Vec<_>>(),
            ["report"]
        );
        let core_ptr = Arc::as_ptr(&fixture.core) as usize;
        assert!(
            !lock(active_skill_refreshes())
                .keys()
                .any(|(ptr, _)| *ptr == core_ptr)
        );
        fixture.stop().await;
    }

    #[tokio::test]
    async fn concurrent_refresh_skills_ignores_stale_responses_in_either_order() {
        let mut fixture = SkillsFixture::start("antigravity").await;
        let id = fixture.agent.terminal_id.clone();

        // Newer refresh finishes first; older slow refresh must not clobber it.
        let slow = tokio::spawn({
            let core = fixture.core.clone();
            let id = id.clone();
            async move { core.refresh_skills(id).await }
        });
        let (_, slow_reply) = fixture.next_skills_request().await;

        let fast = tokio::spawn({
            let core = fixture.core.clone();
            let id = id.clone();
            async move { core.refresh_skills(id).await }
        });
        let (_, fast_reply) = fixture.next_skills_request().await;

        fast_reply
            .send(skills_response("/project", &["fresh"]))
            .unwrap();
        fast.await.unwrap().unwrap();
        let after_fast = fixture.core.snapshot().composer.skills;
        assert!(!after_fast.loading);
        assert_eq!(
            after_fast
                .available
                .iter()
                .map(|s| s.name.as_str())
                .collect::<Vec<_>>(),
            ["fresh"]
        );

        slow_reply
            .send(skills_response("/project", &["stale"]))
            .unwrap();
        slow.await.unwrap().unwrap();
        let after_slow = fixture.core.snapshot().composer.skills;
        assert!(!after_slow.loading);
        assert_eq!(
            after_slow
                .available
                .iter()
                .map(|s| s.name.as_str())
                .collect::<Vec<_>>(),
            ["fresh"]
        );

        // Older refresh finishes while a newer refresh is still in flight; loading must remain true.
        let first = tokio::spawn({
            let core = fixture.core.clone();
            let id = id.clone();
            async move { core.refresh_skills(id).await }
        });
        let (_, first_reply) = fixture.next_skills_request().await;

        let second = tokio::spawn({
            let core = fixture.core.clone();
            let id = id.clone();
            async move { core.refresh_skills(id).await }
        });
        let (_, second_reply) = fixture.next_skills_request().await;

        first_reply
            .send(skills_response("/project", &["older"]))
            .unwrap();
        first.await.unwrap().unwrap();
        let while_second_inflight = fixture.core.snapshot().composer.skills;
        assert!(while_second_inflight.loading);
        assert_eq!(
            while_second_inflight
                .available
                .iter()
                .map(|s| s.name.as_str())
                .collect::<Vec<_>>(),
            ["fresh"]
        );

        second_reply
            .send(skills_response("/project", &["newest"]))
            .unwrap();
        second.await.unwrap().unwrap();
        let after_second = fixture.core.snapshot().composer.skills;
        assert!(!after_second.loading);
        assert_eq!(
            after_second
                .available
                .iter()
                .map(|s| s.name.as_str())
                .collect::<Vec<_>>(),
            ["newest"]
        );

        let core_ptr = Arc::as_ptr(&fixture.core) as usize;
        assert!(
            !lock(active_skill_refreshes())
                .keys()
                .any(|(ptr, _)| *ptr == core_ptr)
        );
        fixture.stop().await;
    }

    #[tokio::test]
    async fn stale_generation_refresh_does_not_overwrite_draft_or_newer_host() {
        let mut fixture = SkillsFixture::start("antigravity").await;
        let id = fixture.agent.terminal_id.clone();
        let key_a = AgentKey::new("host-a", &fixture.agent);

        let initial = tokio::spawn({
            let core = fixture.core.clone();
            let id = id.clone();
            async move { core.refresh_skills(id).await }
        });
        let (_, initial_reply) = fixture.next_skills_request().await;
        initial_reply
            .send(skills_response("/project", &["existing"]))
            .unwrap();
        initial.await.unwrap().unwrap();

        let in_flight = tokio::spawn({
            let core = fixture.core.clone();
            let id = id.clone();
            async move { core.refresh_skills(id).await }
        });
        let (_, stale_reply) = fixture.next_skills_request().await;
        assert!(fixture.core.snapshot().composer.skills.loading);

        // Simulate disconnect / switch to another host while skills/list is in flight.
        fixture.core.generation.fetch_add(1, Ordering::SeqCst);
        let key_b = AgentKey::new("host-b", &fixture.agent);
        let host_b_skill = ChatSkill {
            name: "host-b-skill".into(),
            description: "Host B skill".into(),
            path: "/skills/host-b-skill/SKILL.md".into(),
            display_name: None,
            short_description: None,
        };
        lock(&fixture.core.skill_drafts).insert(
            key_b.clone(),
            SkillDraft {
                available: vec![host_b_skill.clone()],
                loaded: true,
                ..SkillDraft::default()
            },
        );
        let conversation_b = ConversationKey::new("host-b", &id);
        fixture.core.select(Some(conversation_b.clone()), |state| {
            state.selected_host = Some("host-b".into());
            state.agents = vec![fixture.agent.clone()];
        });
        fixture.core.publish_skills(&conversation_b, &key_b);

        stale_reply
            .send(skills_response("/project", &["stale-host-a"]))
            .unwrap();
        in_flight.await.unwrap().unwrap();

        // Host B's live skills remain untouched.
        assert_eq!(
            fixture.core.snapshot().composer.skills.available,
            vec![host_b_skill]
        );
        // Host A's draft is neither overwritten with stale results nor stuck loading.
        let draft_a = lock(&fixture.core.skill_drafts)
            .get(&key_a)
            .cloned()
            .unwrap();
        assert!(!draft_a.loading);
        assert!(draft_a.loaded);
        assert_eq!(
            draft_a
                .available
                .iter()
                .map(|s| s.name.as_str())
                .collect::<Vec<_>>(),
            ["existing"]
        );

        let core_ptr = Arc::as_ptr(&fixture.core) as usize;
        assert!(
            !lock(active_skill_refreshes())
                .keys()
                .any(|(ptr, _)| *ptr == core_ptr)
        );
        fixture.stop().await;
    }

    #[test]
    fn stale_catalog_and_selection_updates_cannot_cross_hosts_or_threads() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Quiet));
        let agent: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id":"same-pane", "agent":"codex", "agent_status":"idle", "workspace_id":"w", "tab_id":"t", "pane_id":"p", "cwd":"/project", "revision":1,
            "agent_session":{"source":"kite:codex","agent":"codex","kind":"id","value":"thread-a"}
        })).unwrap();
        let key = AgentKey::new("host-a", &agent);
        let skill = ChatSkill {
            name: "report".into(),
            description: "Write a report".into(),
            path: "/skills/report/SKILL.md".into(),
            display_name: Some("Project progress report".into()),
            short_description: Some("Summarize project progress".into()),
        };
        lock(&core.skill_drafts).insert(
            key.clone(),
            SkillDraft {
                available: vec![skill.clone()],
                selected: vec![skill.clone()],
                loaded: true,
                ..SkillDraft::default()
            },
        );
        let conversation = ConversationKey::new("host-a", &agent.terminal_id);
        core.select(Some(conversation.clone()), |s| {
            s.selected_host = Some("host-a".into());
            s.agents = vec![agent];
        });
        core.publish_skills(&conversation, &key);
        assert_eq!(
            core.snapshot().composer.skills.selected.as_slice(),
            std::slice::from_ref(&skill)
        );
        // A late update for the first host stays with that host's session.
        core.select(Some(ConversationKey::new("host-b", "same-pane")), |s| {
            s.selected_host = Some("host-b".into());
        });
        core.publish_skills(&conversation, &key);
        assert!(core.snapshot().composer.skills.selected.is_empty());
        // The pane moved to another thread, so its old draft no longer applies.
        core.select(Some(conversation.clone()), |s| {
            s.selected_host = Some("host-a".into());
            s.agents[0].agent_session.as_mut().unwrap().value = "thread-b".into();
        });
        core.publish_skills(&conversation, &key);
        assert!(core.snapshot().composer.skills.available.is_empty());
        core.update(|s| {
            s.agents[0].agent_session.as_mut().unwrap().value = "thread-a".into();
        });
        core.publish_skills(&conversation, &key);
        assert_eq!(core.snapshot().composer.skills.selected, [skill]);
    }
}
