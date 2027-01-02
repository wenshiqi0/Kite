//! Local SSH recovery acceptance. The peer rejects every work-starting command.
use super::*;
use russh::keys::PrivateKey;
use russh::server::{self, Auth, Msg, Session as ServerSession};
use russh::{Channel, ChannelId};
use serde_json::{Value, json};
use std::collections::VecDeque;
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
fn finish_status(
    session: &mut ServerSession,
    channel: ChannelId,
    status: u32,
    bytes: Vec<u8>,
) -> Result<(), russh::Error> {
    if !bytes.is_empty() {
        session.data(channel, bytes)?;
    }
    session.exit_status_request(channel, status)?;
    session.eof(channel)?;
    session.close(channel)
}
fn finish(
    session: &mut ServerSession,
    channel: ChannelId,
    bytes: Vec<u8>,
) -> Result<(), russh::Error> {
    finish_status(session, channel, 0, bytes)
}
fn gzip_bytes(bytes: &[u8]) -> Vec<u8> {
    use std::io::Write;
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder.write_all(bytes).unwrap();
    encoder.finish().unwrap()
}
fn encode_catalog_read(command: &str, catalog: &Value) -> Vec<u8> {
    use std::hash::{Hash, Hasher};
    let mut stable = catalog.clone();
    if let Some(obj) = stable.as_object_mut() {
        obj.remove("now_ms");
    }
    let raw = serde_json::to_vec(&stable).unwrap();
    let mut h1 = std::collections::hash_map::DefaultHasher::new();
    raw.hash(&mut h1);
    let a = h1.finish();
    let mut h2 = std::collections::hash_map::DefaultHasher::new();
    raw.len().hash(&mut h2);
    a.hash(&mut h2);
    let b = h2.finish();
    let stamp = format!("{a:016x}{b:016x}{a:016x}{b:016x}");
    let now_ms = catalog["now_ms"].as_i64().unwrap_or(0);
    let known = command
        .split("--name '")
        .nth(1)
        .and_then(|rest| rest.split('\'').next())
        .unwrap_or("");
    let mut frame = format!("kite-catalog-v1\n{stamp}\n{now_ms}\n").into_bytes();
    if known != stamp {
        frame.extend(gzip_bytes(format!("{catalog}\n").as_bytes()));
    }
    frame
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum PeerMode {
    CoreBridge,
    HerdrCore,
    NoHerdr,
    SessionHandoff,
    FutureProvider,
    WorkspacePush,
}
struct Peer {
    mode: PeerMode,
    catalog: Value,
    seen: Arc<Mutex<Vec<String>>>,
    push_registrations: Arc<Mutex<Vec<Value>>>,
    worktree_requests: Arc<Mutex<Vec<Value>>>,
    catalog_writes: Arc<Mutex<Vec<Value>>>,
    prompt_sends: Arc<Mutex<Vec<String>>>,
    opened_handoff: bool,
    pending: BTreeMap<ChannelId, Vec<u8>>,
    push_channels: BTreeSet<ChannelId>,
    worktree_create_channels: BTreeSet<ChannelId>,
    worktree_remove_channels: BTreeSet<ChannelId>,
    catalog_write_channels: BTreeSet<ChannelId>,
    session_create_open_channels: BTreeSet<ChannelId>,
    probe_channels: BTreeSet<ChannelId>,
    workspace_channels: BTreeSet<ChannelId>,
    workspace_interests: Arc<Mutex<Vec<Value>>>,
    notification_responses: Arc<Mutex<VecDeque<(u32, Value)>>>,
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
        let forbidden: &[&str] = match self.mode {
            PeerMode::CoreBridge => &[
                "session-open",
                "catalog-write",
                "agent.start",
                "workspace.create",
                "turn/start",
            ],
            PeerMode::HerdrCore
            | PeerMode::NoHerdr
            | PeerMode::FutureProvider
            | PeerMode::WorkspacePush => &[
                "session-open",
                "agent.start",
                "workspace.create",
                "turn/start",
            ],
            PeerMode::SessionHandoff => &[],
        };
        assert!(
            !forbidden.iter().any(|s| command.contains(s)),
            "recovery replayed work: {command}"
        );
        session.channel_success(channel)?;
        if command.contains("catalog-watch") {
            use std::io::Write;
            assert!(command.contains("--terminal-path"));
            self.workspace_channels.insert(channel);
            self.pending.insert(channel, Vec::new());
            let mut frames = vec![json!({
                "stamp": "a".repeat(64), "revision": 1, "now_ms": 2,
                "changed": self.catalog["sessions"],
            })];
            match self.mode {
                PeerMode::WorkspacePush => {
                    frames.extend([
                        json!({"workspace":{"topic":"inventory","value":{"terminal":[],"agents":[],"providers":[]}}}),
                        json!({"workspace":{"topic":"facts","value":{"changed":[{
                            "session_id": "a".repeat(32), "thread": "", "controls": "", "controls_known": false,
                            "interaction": null, "git_workspace": {
                                "repo_name": "Kite", "repo_root": "/home/fixture/workspace/Kite",
                                "branch": "pushed", "linked": true, "write_locked": false
                            }
                        }],"removed":[]}}}),
                        json!({"workspace":{"topic":"notifications","value":"1"}}),
                        json!({"workspace":{"topic":"admission","value":crate::resources::HostResources::default()}}),
                    ]);
                }
                PeerMode::NoHerdr => {
                    frames.push(json!({"workspace":{"topic":"facts","value":{"changed":[{
                        "session_id": "a".repeat(32), "thread": "", "controls": "", "controls_known": false,
                        "interaction": null, "git_workspace": {
                            "repo_name": "Kite", "repo_root": "/home/fixture/workspace/Kite",
                            "branch": "feat/wave2", "linked": true, "write_locked": false
                        }
                    }],"removed":[]}}}));
                }
                _ => {}
            }
            for frame in frames {
                let mut gzip =
                    flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
                gzip.write_all(frame.to_string().as_bytes()).unwrap();
                let bytes = gzip.finish().unwrap();
                let mut wire = (bytes.len() as u32).to_be_bytes().to_vec();
                wire.extend_from_slice(&bytes);
                session.data(channel, wire)?;
            }
            return Ok(());
        }
        if command.contains("session-create-open") && self.mode == PeerMode::SessionHandoff {
            self.pending.insert(channel, vec![]);
            self.session_create_open_channels.insert(channel);
            return Ok(());
        }
        if command.contains("catalog-read") && self.blocked_catalog.load(Ordering::SeqCst) {
            return Ok(());
        }
        if command.contains("catalog-write") && self.mode != PeerMode::CoreBridge {
            self.pending.insert(channel, vec![]);
            self.catalog_write_channels.insert(channel);
            return Ok(());
        }
        if command.contains("terminal-api") {
            self.pending.insert(channel, vec![]);
            return Ok(());
        }
        if command.contains("push-register") {
            self.pending.insert(channel, vec![]);
            self.push_channels.insert(channel);
            return Ok(());
        }
        if command.contains("worktrees create") {
            self.pending.insert(channel, vec![]);
            self.worktree_create_channels.insert(channel);
            return Ok(());
        }
        if command.contains("worktrees remove") {
            self.pending.insert(channel, vec![]);
            self.worktree_remove_channels.insert(channel);
            return Ok(());
        }
        if command == "/bin/sh -s" && self.mode != PeerMode::CoreBridge {
            self.pending.insert(channel, vec![]);
            self.probe_channels.insert(channel);
            return Ok(());
        }
        let output = if command.ends_with("api-version") {
            match self.mode {
                PeerMode::CoreBridge => json!({
                    "api": 1,
                    "backendProtocol": kite_agent::composer::BACKEND_PROTOCOL,
                    "harnessApi": 2,
                    "worktreeApi": 1,
                    "terminalBackend": "herdr_core", "terminalBridgeApi":2
                })
                .to_string(),
                PeerMode::HerdrCore | PeerMode::SessionHandoff => json!({
                    "api": 1,
                    "backendProtocol": kite_agent::composer::BACKEND_PROTOCOL,
                    "harnessApi": 2,
                    "worktreeApi": 1,
                    "terminalBackend": "herdr_core", "terminalBridgeApi": 2
                })
                .to_string(),
                PeerMode::NoHerdr | PeerMode::FutureProvider | PeerMode::WorkspacePush => json!({
                    "api": 1,
                    "backendProtocol": kite_agent::composer::BACKEND_PROTOCOL,
                    "harnessApi": 2,
                    "worktreeApi": 1,
                    "terminalBackend": "none", "terminalBridgeApi": 2,
                    "configurationApi": 2,
                    "configuration": {
                        "terminal": { "executable": null },
                        "sunshine": null
                    }
                })
                .to_string(),
            }
        } else if command == "/bin/sh -s" {
            "path=/owned/herdr-core\ncapability=herdr-core-cli-v1\nversion=hc 0.1.23\n".into()
        } else if command.contains("session-handoff-brief") {
            json!({
                "session_id": "a".repeat(32),
                "title": "Original conversation",
                "provider": "codex",
                "cwd": "/home/fixture/Kite",
                "git_workspace": {
                    "repo_name": "Kite",
                    "repo_root": "/home/fixture/Kite",
                    "branch": "feat/wave3",
                    "linked": true,
                    "write_locked": false
                },
                "git_status_summary": "M crates/kite-app/src/core.rs",
                "git_diff_stat": "1 file changed, 20 insertions(+)",
                "recent_summary": "User: prepare wave 3\nAssistant: contract locked",
                "suggested_prompt": "Continue Wave 3 handoff implementation from feat/wave3.",
                "captured_ms": 1733640000123i64
            })
            .to_string()
        } else if command.contains("session-open") && self.mode == PeerMode::SessionHandoff {
            self.opened_handoff = true;
            let reference = json!({
                "source": "kite:claude",
                "agent": "claude",
                "kind": "id",
                "value": "claude-handoff-1"
            });
            let mut opened_record = None;
            if let Some(sessions) = self.catalog["sessions"].as_array_mut()
                && let Some(record) = sessions
                    .iter_mut()
                    .find(|r| r["id"].as_str().is_some_and(|id| command.contains(id)))
            {
                record["reference"] = reference.clone();
                record["terminal_id"] = "hc:t9".into();
                record["pane_id"] = "hc:t9".into();
                record["archived"] = json!(false);
                opened_record = Some(record.clone());
            }
            let rev = self.catalog["revision"].as_u64().unwrap_or(1);
            json!({
                "agent": {
                    "terminal_id": "hc:t9",
                    "name": "Claude",
                    "agent": "claude",
                    "title": "Handoff",
                    "agent_status": "idle",
                    "workspace_id": "default",
                    "tab_id": "default:t9",
                    "pane_id": "hc:t9",
                    "cwd": "/home/fixture/Kite",
                    "revision": 1,
                    "launch_pending": false,
                    "interactive_ready": true,
                    "state_change_seq": 1,
                    "agent_session": reference
                },
                "record": opened_record.unwrap(),
                "revision": rev
            })
            .to_string()
        } else if command.contains("worktrees list") {
            json!({
                "roots": ["/home/fixture/workspace"],
                "repos": [{
                    "repo_root": "/home/fixture/workspace/Kite",
                    "repo_name": "Kite",
                    "worktrees": [{
                        "path": "/home/fixture/workspace/Kite",
                        "branch": "main",
                        "head_sha": "e494561",
                        "linked": false,
                        "dirty": false,
                        "active_session_ids": ["a".repeat(32)],
                        "write_locked_by": null
                    }]
                }]
            })
            .to_string()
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
            return finish(
                session,
                channel,
                encode_catalog_read(&command, &self.catalog),
            );
        } else if command.ends_with("harness-scan") {
            if self.mode == PeerMode::NoHerdr {
                json!({
                    "providers": [{
                        "id": "antigravity",
                        "managed_chat": true,
                        "models": true,
                        "attachments": true,
                        "skills": false,
                        "usage": true,
                        "pause": false,
                        "terminal": false,
                        "release": true
                    }],
                    "agents": [{
                        "terminal_id": "kite-harness-antigravity-1",
                        "name": "Antigravity",
                        "agent": "antigravity",
                        "title": "Harness task",
                        "agent_status": "idle",
                        "workspace_id": "kite-harness",
                        "tab_id": "kite-harness:1",
                        "pane_id": "kite-harness-antigravity-1",
                        "cwd": "/home/fixture/workspace/Kite",
                        "revision": 1,
                        "launch_pending": false,
                        "interactive_ready": true,
                        "state_change_seq": 1,
                        "agent_session": {
                            "source": "kite:harness",
                            "agent": "antigravity",
                            "kind": "id",
                            "value": "00000000-0000-0000-0000-000000000001"
                        }
                    }]
                })
                .to_string()
            } else if self.mode == PeerMode::FutureProvider {
                json!({
                    "providers": [
                        {
                            "id": "codex",
                            "managed_chat": true,
                            "models": true,
                            "attachments": true,
                            "skills": true,
                            "usage": true,
                            "pause": true,
                            "terminal": true,
                            "release": true
                        },
                        {
                            "id": "antigravity",
                            "managed_chat": true,
                            "models": true,
                            "attachments": true,
                            "skills": true,
                            "usage": true,
                            "pause": false,
                            "terminal": false,
                            "release": true
                        },
                        {
                            "id": "pi",
                            "managed_chat": true,
                            "models": true,
                            "attachments": true,
                            "skills": true,
                            "usage": false,
                            "pause": false,
                            "terminal": false,
                            "release": true
                        },
                        {
                            "id": "future_acme",
                            "managed_chat": true,
                            "models": true,
                            "future_flag": true
                        }
                    ],
                    "agents": [
                        {
                            "terminal_id": "kite-harness-antigravity-1",
                            "name": "Antigravity",
                            "agent": "antigravity",
                            "title": "Harness task",
                            "agent_status": "idle",
                            "workspace_id": "kite-harness",
                            "tab_id": "kite-harness:1",
                            "pane_id": "kite-harness-antigravity-1",
                            "cwd": "/home/fixture/workspace/Kite",
                            "revision": 1,
                            "launch_pending": false,
                            "interactive_ready": true,
                            "state_change_seq": 1,
                            "agent_session": {
                                "source": "kite:harness",
                                "agent": "antigravity",
                                "kind": "id",
                                "value": "00000000-0000-0000-0000-000000000001"
                            }
                        },
                        {
                            "terminal_id": "kite-harness-future-1",
                            "pane_id": "kite-harness-future-1",
                            "agent": "future_acme",
                            "agent_status": "working",
                            "future_field": true
                        }
                    ]
                })
                .to_string()
            } else if self.mode == PeerMode::SessionHandoff {
                json!({
                    "providers": [
                        {
                            "id": "claude",
                            "managed_chat": false,
                            "models": false,
                            "attachments": false,
                            "skills": false,
                            "usage": true,
                            "pause": false,
                            "terminal": true,
                            "release": true
                        },
                        {
                            "id": "codex",
                            "managed_chat": true,
                            "models": true,
                            "attachments": true,
                            "skills": true,
                            "usage": true,
                            "pause": false,
                            "terminal": true,
                            "release": true
                        }
                    ],
                    "agents": []
                })
                .to_string()
            } else {
                json!({"providers":[],"agents":[]}).to_string()
            }
        } else if command.ends_with("account-usage") {
            json!([
                AccountUsageRow {
                    provider: "codex".into(),
                    account_label: Some("Work Pro".into()),
                    usage: crate::AccountUsage {
                        status: crate::UsageStatus::Ready,
                        plan: Some("fixture-plan".into()),
                        ..Default::default()
                    },
                },
                AccountUsageRow {
                    provider: "claude".into(),
                    account_label: Some("Personal Max".into()),
                    usage: crate::AccountUsage {
                        status: crate::UsageStatus::Unavailable,
                        unavailable: crate::UsageUnavailable::NoData,
                        plan: Some("max".into()),
                        ..Default::default()
                    },
                },
            ])
            .to_string()
        } else if command.contains("session-facts") {
            let body = json!({
                "facts": [{
                    "session_id": "a".repeat(32),
                    "thread": "",
                    "controls": "",
                    "controls_known": false,
                    "interaction": null,
                    "git_workspace": {
                        "repo_name": "Kite",
                        "repo_root": "/home/fixture/workspace/Kite",
                        "branch": "feat/wave2",
                        "linked": true,
                        "write_locked": false
                    }
                }]
            })
            .to_string();
            return finish(session, channel, gzip_bytes(body.as_bytes()));
        } else if command.contains(" resources") {
            let body = json!(crate::resources::HostResources::default()).to_string();
            return finish(session, channel, gzip_bytes(body.as_bytes()));
        } else if command.contains("notifications") {
            if let Some((status, value)) = lock(&self.notification_responses).pop_front() {
                return finish_status(session, channel, status, value.to_string().into_bytes());
            }
            if self.mode == PeerMode::WorkspacePush {
                json!({"node_id":"fixture","cursor":"fixture:0","reset":false,"more":false,"events":[]}).to_string()
            } else {
                json!({"version":1,"node_id":"fixture","cursor":"","events":[]}).to_string()
            }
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
        if self.workspace_channels.contains(&channel) {
            while let Some(end) = buffer.iter().position(|byte| *byte == b'\n') {
                let line: Vec<_> = buffer.drain(..=end).collect();
                lock(&self.workspace_interests).push(serde_json::from_slice(&line).unwrap());
            }
            return Ok(());
        }
        if self.probe_channels.contains(&channel) {
            let script = String::from_utf8_lossy(buffer).to_string();
            if !script.contains("exit 127") {
                return Ok(());
            }
            self.probe_channels.remove(&channel);
            if matches!(self.mode, PeerMode::HerdrCore | PeerMode::SessionHandoff)
                && script.contains("herdr-core-cli-v1")
            {
                return finish(
                    session,
                    channel,
                    b"path=/owned/herdr-core\ncapability=herdr-core-cli-v1\nversion=hc 0.1.23\n"
                        .to_vec(),
                );
            }
            return finish_status(session, channel, 127, Vec::new());
        }
        if self.session_create_open_channels.contains(&channel) {
            if let Ok(req) = serde_json::from_slice::<Value>(buffer) {
                self.session_create_open_channels.remove(&channel);
                self.opened_handoff = true;
                let id = req["id"].as_str().unwrap().to_string();
                let provider = req["provider"].as_str().unwrap().to_string();
                let title = req["title"].as_str().unwrap_or("").to_string();
                let cwd = req["cwd"].as_str().map(str::to_owned);
                let reference = json!({
                    "source": format!("kite:{provider}"),
                    "agent": provider,
                    "kind": "id",
                    "value": "claude-handoff-1"
                });
                let next_rev = self.catalog["revision"].as_u64().unwrap_or(1) + 1;
                self.catalog["revision"] = next_rev.into();
                let mut record = serde_json::to_value(kite_agent::sessions::Record::draft(
                    id, provider, title, cwd, 2,
                ))
                .unwrap();
                record["handoff"] = req["handoff"].clone();
                record["reference"] = reference.clone();
                record["terminal_id"] = "hc:t9".into();
                record["pane_id"] = "hc:t9".into();
                record["workspace_id"] = "default".into();
                self.catalog["sessions"]
                    .as_array_mut()
                    .unwrap()
                    .push(record.clone());
                lock(&self.catalog_writes).push(self.catalog.clone());
                let reply = json!({
                    "agent": {
                        "terminal_id": "hc:t9",
                        "name": "Claude",
                        "agent": "claude",
                        "title": "Handoff",
                        "agent_status": "idle",
                        "workspace_id": "default",
                        "tab_id": "default:t9",
                        "pane_id": "hc:t9",
                        "cwd": "/home/fixture/Kite",
                        "revision": 1,
                        "launch_pending": false,
                        "interactive_ready": true,
                        "state_change_seq": 1,
                        "agent_session": reference
                    },
                    "record": record,
                    "revision": next_rev
                });
                return finish(session, channel, reply.to_string().into_bytes());
            }
            return Ok(());
        }
        if self.catalog_write_channels.contains(&channel) {
            if let Ok(mut written) = serde_json::from_slice::<Value>(buffer) {
                self.catalog_write_channels.remove(&channel);
                let next_rev = written["revision"].as_u64().unwrap_or(1) + 1;
                written["revision"] = next_rev.into();
                self.catalog = written.clone();
                lock(&self.catalog_writes).push(written.clone());
                return finish(session, channel, written.to_string().into_bytes());
            }
            return Ok(());
        }
        if !buffer.contains(&b'\n') {
            return Ok(());
        }
        let request: Value = serde_json::from_slice(buffer).unwrap();
        if self.worktree_create_channels.remove(&channel) {
            lock(&self.worktree_requests).push(request.clone());
            let branch = request["branch"].as_str().unwrap_or("feat/new");
            let path = request["path"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| format!("/home/fixture/workspace/Kite-{branch}"));
            return finish(
                session,
                channel,
                format!(
                    "{}\n",
                    json!({
                        "worktree": {
                            "path": path,
                            "branch": branch,
                            "head_sha": "abcdef1",
                            "linked": true,
                            "dirty": false,
                            "active_session_ids": [],
                            "write_locked_by": null
                        }
                    })
                )
                .into_bytes(),
            );
        }
        if self.worktree_remove_channels.remove(&channel) {
            lock(&self.worktree_requests).push(request.clone());
            let path = request["path"].as_str().unwrap_or("");
            return finish(
                session,
                channel,
                format!("{}\n", json!({"removed": true, "path": path})).into_bytes(),
            );
        }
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
            "agent.list" => {
                let mut agents = Vec::new();
                if matches!(self.mode, PeerMode::HerdrCore | PeerMode::SessionHandoff) {
                    agents.extend([
                        json!({
                            "terminal_id":"hc:t1", "pane_id":"hc:t1", "tab_id":"hc:t1", "workspace_id":"hc",
                            "name":"hc_codex", "agent":"codex", "title":"Codex", "cwd":"/home/fixture/Kite",
                            "agent_status":"blocked", "revision":3, "interactive_ready":true,
                            "agent_session":{"source":"kite:codex", "agent":"codex", "kind":"id", "value":"hc-thread-1"}
                        }),
                        json!({
                            "terminal_id":"hc:t2", "pane_id":"hc:t2", "tab_id":"hc:t2", "workspace_id":"hc",
                            "name":"plain_shell", "cwd":"/tmp", "agent_status":"idle", "revision":0
                        }),
                    ]);
                }
                if self.opened_handoff {
                    agents.push(json!({
                        "terminal_id":"hc:t9", "pane_id":"hc:t9", "tab_id":"hc:t9", "workspace_id":"hc",
                        "name":"hc_claude", "agent":"claude", "title":"Claude", "cwd":"/home/fixture/Kite",
                        "agent_status":"idle", "revision":1, "interactive_ready":true,
                        "agent_session":{"source":"kite:claude", "agent":"claude", "kind":"id", "value":"claude-handoff-1"}
                    }));
                }
                json!({"type":"agent_list","agents":agents})
            }
            "agent.read" if self.mode == PeerMode::SessionHandoff => {
                json!({"read":{"text":""}})
            }
            "agent.prompt" if self.mode == PeerMode::SessionHandoff => {
                assert_eq!(request["params"]["target"], "hc:t9");
                lock(&self.prompt_sends).push(request["params"]["text"].as_str().unwrap().into());
                json!({"type":"ok"})
            }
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
    worktree_requests: Arc<Mutex<Vec<Value>>>,
    connections: Arc<AtomicU64>,
    blocked_catalog: Arc<AtomicBool>,
    workspace_interests: Arc<Mutex<Vec<Value>>>,
    notification_responses: Arc<Mutex<VecDeque<(u32, Value)>>>,
}
impl Fixture {
    pub(super) async fn new(reject_auth: bool) -> Self {
        Self::with_mode(reject_auth, PeerMode::CoreBridge).await
    }
    async fn with_mode(reject_auth: bool, mode: PeerMode) -> Self {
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
        let mut sessions = vec![record];
        if mode == PeerMode::WorkspacePush {
            sessions.push(kite_agent::sessions::Record::draft(
                "b".repeat(32),
                "antigravity".into(),
                "Second conversation".into(),
                None,
                1,
            ));
        }
        if mode == PeerMode::FutureProvider {
            sessions.push(kite_agent::sessions::Record::draft(
                "f".repeat(32),
                "future_acme".into(),
                "Future provider session".into(),
                Some("/home/fixture/workspace/Kite".into()),
                2,
            ));
        }
        let catalog = json!({"revision":1,"now_ms":2,"sessions":sessions});
        let seen = Arc::new(Mutex::new(vec![]));
        let push_registrations = Arc::new(Mutex::new(vec![]));
        let worktree_requests = Arc::new(Mutex::new(vec![]));
        let catalog_writes = Arc::new(Mutex::new(vec![]));
        let prompt_sends = Arc::new(Mutex::new(vec![]));
        let connections = Arc::new(AtomicU64::new(0));
        let seen_server = seen.clone();
        let push_server = push_registrations.clone();
        let worktree_server = worktree_requests.clone();
        let catalog_writes_server = catalog_writes.clone();
        let prompt_sends_server = prompt_sends.clone();
        let accepts = connections.clone();
        let server_catalog = catalog.clone();
        let blocked_catalog = Arc::new(AtomicBool::new(false));
        let server_block = blocked_catalog.clone();
        let workspace_interests = Arc::new(Mutex::new(Vec::new()));
        let notification_responses = Arc::new(Mutex::new(VecDeque::new()));
        let server_interests = workspace_interests.clone();
        let server_notices = notification_responses.clone();
        let listener = tokio::spawn(async move {
            loop {
                let (socket, _) = listener.accept().await.unwrap();
                accepts.fetch_add(1, Ordering::SeqCst);
                let peer = Peer {
                    mode,
                    catalog: server_catalog.clone(),
                    seen: seen_server.clone(),
                    push_registrations: push_server.clone(),
                    worktree_requests: worktree_server.clone(),
                    catalog_writes: catalog_writes_server.clone(),
                    prompt_sends: prompt_sends_server.clone(),
                    opened_handoff: false,
                    pending: BTreeMap::new(),
                    push_channels: BTreeSet::new(),
                    worktree_create_channels: BTreeSet::new(),
                    worktree_remove_channels: BTreeSet::new(),
                    catalog_write_channels: BTreeSet::new(),
                    session_create_open_channels: BTreeSet::new(),
                    probe_channels: BTreeSet::new(),
                    workspace_channels: BTreeSet::new(),
                    workspace_interests: server_interests.clone(),
                    notification_responses: server_notices.clone(),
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
                    terminal_path: match mode {
                        PeerMode::CoreBridge => Some("/owned/herdr-core".into()),
                        PeerMode::HerdrCore
                        | PeerMode::NoHerdr
                        | PeerMode::SessionHandoff
                        | PeerMode::FutureProvider
                        | PeerMode::WorkspacePush => None,
                    },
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
            worktree_requests,
            connections,
            blocked_catalog,
            workspace_interests,
            notification_responses,
        }
    }
    pub(super) async fn stop(&self) {
        self.core.disconnect().await.unwrap();
        self.listener.abort();
    }
}

#[tokio::test]
async fn connected_workspace_uses_push_updates_without_periodic_ssh_reads() {
    let f = Fixture::with_mode(false, PeerMode::WorkspacePush).await;
    f.core.restore_connection().await.unwrap();
    until(|| {
        f.core.snapshot().sessions.iter().any(|session| {
            session
                .git_workspace
                .as_ref()
                .is_some_and(|git| git.branch == "pushed")
        }) && f.core.snapshot().host_resources.is_some()
    })
    .await;
    // Allow the initial inbox cursor to be read before counting the steady state.
    until(|| {
        lock(&f.seen)
            .iter()
            .any(|command| command.contains("notifications"))
    })
    .await;
    let connected = lock(&f.seen).clone();
    assert!(
        connected
            .iter()
            .any(|command| command.contains("catalog-watch"))
    );
    assert!(
        !connected
            .iter()
            .any(|command| command.contains("session-facts"))
    );
    tokio::time::sleep(Duration::from_secs(11)).await;
    let after = lock(&f.seen).clone();
    assert_eq!(&after[connected.len()..], &[] as &[String]);
    assert_eq!(f.core.snapshot().connection, ConnectionPhase::Connected);
    // Selection can change locally while every host topic is still silent.
    let next = "b".repeat(32);
    f.core
        .select(Some(ConversationKey::new("host", &next)), |_| {});
    until(|| {
        lock(&f.workspace_interests)
            .last()
            .and_then(|interest| interest["history"].as_str())
            == Some(next.as_str())
    })
    .await;

    let resources = WorkspaceSubscription::new(f.core.watch_resources());
    until(|| {
        lock(&f.workspace_interests)
            .last()
            .is_some_and(|interest| interest["resources"] == true)
    })
    .await;
    resources.cancel_subscription();
    until(|| {
        lock(&f.workspace_interests)
            .last()
            .is_some_and(|interest| interest["resources"] == false)
    })
    .await;

    let feed = Arc::new(f.core.watch_swarm(next, true).unwrap().unwrap());
    let reader = {
        let feed = feed.clone();
        tokio::spawn(async move { feed.next().await })
    };
    until(|| {
        lock(&f.workspace_interests)
            .last()
            .is_some_and(|interest| interest["swarm"].is_object())
    })
    .await;
    assert!(!reader.is_finished());
    feed.close();
    assert!(
        tokio::time::timeout(Duration::from_secs(1), reader)
            .await
            .unwrap()
            .unwrap()
            .is_none()
    );
    until(|| {
        lock(&f.workspace_interests)
            .last()
            .is_some_and(|interest| interest["swarm"].is_null())
    })
    .await;
    f.stop().await;
}

#[tokio::test]
async fn confirmed_streamed_history_updates_the_cache_without_a_history_command() {
    let f = Fixture::with_mode(false, PeerMode::WorkspacePush).await;
    f.core.restore_connection().await.unwrap();
    until(|| f.core.snapshot().host_resources.is_some()).await;
    let key = f.core.selected().unwrap();
    let reference = kite_terminal::api::AgentSession {
        source: "kite:codex".into(),
        agent: "codex".into(),
        kind: "id".into(),
        value: "owned-thread".into(),
    };
    let text = "Already streamed";
    let mut record = f.core.session_record(&key.host, &key.conversation).unwrap();
    record.reference = Some(reference.clone());
    record.preview = text.into();
    f.core
        .install_catalog(
            &key.host,
            &kite_agent::sessions::Catalog {
                revision: 2,
                now_ms: 3,
                sessions: vec![record],
            },
        )
        .unwrap();
    f.core.cancel_selected_history_source();
    let controls_stamp = kite_agent::fingerprint("");
    let history = Arc::new(history::History {
        key: history::key(&reference),
        available: true,
        page: Some(history::Page {
            start: "1:2:0:128".into(),
            end: "1:2:128:128".into(),
            anchor: Some("a".repeat(64)),
            controls_stamp: Some(controls_stamp.clone()),
            ..Default::default()
        }),
        ..Default::default()
    });
    let notice = serde_json::from_value(json!({
        "reference": reference,
        "stamp": "1:2:256:1337:media-v3",
        "receipt": {
            "base": history.receipt_cursor().unwrap(),
            "page": {
                "start": "1:2:128:256",
                "end": "1:2:256:256",
                "has_older": true,
                "has_newer": false,
                "anchor": "b".repeat(64),
                "controls_stamp": controls_stamp,
                "controls_unchanged": true
            },
            "items": [{
                "id": "streamed",
                "offset": 128,
                "text_hash": kite_agent::fingerprint(text),
                "intermediate": false
            }],
            "controls": ""
        }
    }))
    .unwrap();
    f.core.update_live(&key, |live| {
        live.history = Some(history);
        live.history_notice = Some(Arc::new(notice));
        live.apply_streamed(vec![kite_agent::interaction::StreamedMessage {
            id: "streamed".into(),
            text: text.into(),
            turn: 1,
            active: false,
            intermediate: false,
            ..Default::default()
        }]);
    });
    let seen = lock(&f.seen).len();
    let connection = f.core.connection().unwrap();
    f.core
        .refresh_conversation_history(&connection, &key, connection.generation)
        .await
        .unwrap();
    assert_eq!(
        f.core.read_live(&key, |live| {
            (
                live.history
                    .as_ref()
                    .unwrap()
                    .page
                    .as_ref()
                    .unwrap()
                    .end
                    .clone(),
                live.base_conversation
                    .iter()
                    .filter(|item| item.id == "streamed")
                    .count(),
                live.conversation
                    .iter()
                    .filter(|item| item.id == "streamed")
                    .count(),
            )
        }),
        Some(("1:2:256:256".into(), 1, 1))
    );
    assert!(
        !lock(&f.seen)[seen..]
            .iter()
            .any(|cmd| cmd.contains("history") || cmd == "/bin/sh -s")
    );
    f.stop().await;
}

#[tokio::test]
async fn notification_push_retries_reads_and_uncommitted_pages_without_another_signal() {
    let f = Fixture::with_mode(false, PeerMode::WorkspacePush).await;
    let inbox_file = f.directory.path().join("notifications.json");
    let requests = || {
        lock(&f.seen)
            .iter()
            .filter(|cmd| cmd.contains("notifications"))
            .count()
    };
    let page = |sequence: u64, more: bool| {
        json!({
            "node_id": "fixture", "cursor": format!("fixture:{sequence}"), "reset": false, "more": more,
            "events": [{
                "id": format!("{sequence:064x}"), "sequence": sequence, "created_ms": 1,
                "session_id": "a".repeat(32), "title": "Original conversation",
                "kind": "completed", "source": "fixture"
            }]
        })
    };
    f.core.restore_connection().await.unwrap();
    until(|| inbox_file.exists()).await;
    let before = requests();
    lock(&f.notification_responses).extend([(1, json!({})), (0, page(1, false))]);
    f.core.notification_sync_wake.notify_one();
    until(|| f.core.snapshot().notification_problem.is_some() && requests() > before).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(requests(), before + 1);
    until(|| f.core.notifications().len() == 1 && f.core.snapshot().notification_problem.is_none())
        .await;

    let backup = f.directory.path().join("inbox-backup");
    std::fs::rename(&inbox_file, &backup).unwrap();
    std::fs::create_dir(&inbox_file).unwrap();
    let before = requests();
    lock(&f.notification_responses).extend([
        (0, page(2, true)),
        (0, page(2, true)),
        (0, page(3, false)),
    ]);
    f.core.notification_sync_wake.notify_one();
    until(|| f.core.snapshot().notification_problem.is_some() && requests() > before).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(requests(), before + 1);
    assert_eq!(f.core.notifications().len(), 1);
    std::fs::remove_dir(&inbox_file).unwrap();
    std::fs::rename(backup, inbox_file).unwrap();
    until(|| f.core.notifications().len() == 3 && f.core.snapshot().notification_problem.is_none())
        .await;
    assert_eq!(requests(), before + 3);
    f.stop().await;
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

#[tokio::test]
async fn herdr_free_host_connects_cleanly_runs_harness_worktrees_and_persists_git_workspace() {
    let f = Fixture::with_mode(false, PeerMode::NoHerdr).await;
    f.core.restore_connection().await.unwrap();
    until(|| {
        let s = f.core.snapshot();
        s.connection == ConnectionPhase::Connected
            && s.sessions.iter().any(|row| row.git_workspace.is_some())
    })
    .await;

    let snapshot = f.core.snapshot();
    assert_eq!(snapshot.terminal_backend, TerminalBackendKind::None);
    assert!(snapshot.terminal_path.is_none());
    assert!(snapshot.terminal_version.is_none());
    assert!(snapshot.failure.is_none());
    assert_eq!(snapshot.providers.len(), 1);
    assert_eq!(snapshot.providers[0].id, "antigravity");
    assert_eq!(snapshot.agents.len(), 1);
    assert_eq!(snapshot.agents[0].terminal_id, "kite-harness-antigravity-1");
    assert!(
        lock(&f.seen)
            .iter()
            .any(|cmd| cmd.contains("catalog-watch") && cmd.contains("--terminal-path 'none'")),
        "Herdr-free host should pass --terminal-path 'none' to catalog-watch"
    );

    let session = snapshot
        .sessions
        .iter()
        .find(|row| row.id == "a".repeat(32))
        .unwrap();
    let gw = session.git_workspace.as_ref().unwrap();
    assert_eq!(gw.repo_name, "Kite");
    assert_eq!(gw.branch, "feat/wave2");
    assert!(gw.linked);

    // Worktrees list / create / remove over SSH on Herdr-free host.
    let inventory = f.core.list_worktrees("host".into()).await.unwrap();
    assert_eq!(inventory.host_id, "host");
    assert_eq!(inventory.repos.len(), 1);
    assert_eq!(inventory.repos[0].repo_name, "Kite");

    let created = f
        .core
        .create_worktree(
            "host".into(),
            CreateWorktreeRequest {
                repo_root: "/home/fixture/workspace/Kite".into(),
                branch: "feat/new-wt".into(),
                base_ref: Some("origin/main".into()),
                path: Some("/home/fixture/workspace/Kite-new".into()),
                create_branch: true,
            },
        )
        .await
        .unwrap();
    assert_eq!(created.path, "/home/fixture/workspace/Kite-new");
    assert_eq!(created.branch, "feat/new-wt");

    f.core
        .remove_worktree(
            "host".into(),
            "/home/fixture/workspace/Kite-new".into(),
            false,
        )
        .await
        .unwrap();
    let reqs = lock(&f.worktree_requests).clone();
    assert_eq!(reqs.len(), 2);
    assert_eq!(reqs[0]["create_branch"], true);
    assert_eq!(reqs[1]["force"], false);

    // Cached git_workspace survives disconnect & AppCore reopen.
    f.core.disconnect_inner(false).await.unwrap();
    let reopened = AppCore::with_auth(
        f.secrets.clone(),
        Arc::new(Silent),
        AuthRegistry::loopback_for_test(),
    );
    reopened
        .initialize(
            f.directory.path().into(),
            "reopened".into(),
            LegacyImport {
                source: "fixture".into(),
                host: None,
                trusted_keys: vec![],
            },
        )
        .await
        .unwrap();
    let cached_session = reopened
        .snapshot()
        .sessions
        .into_iter()
        .find(|row| row.id == "a".repeat(32))
        .unwrap();
    assert_eq!(
        cached_session
            .git_workspace
            .as_ref()
            .map(|w| w.branch.as_str()),
        Some("feat/wave2")
    );
    f.stop().await;
}

#[tokio::test]
async fn core_host_discovers_terminals_through_the_node() {
    let f = Fixture::with_mode(false, PeerMode::HerdrCore).await;
    f.core.restore_connection().await.unwrap();
    until(|| {
        let s = f.core.snapshot();
        s.connection == ConnectionPhase::Connected && !s.agents.is_empty()
    })
    .await;

    let snapshot = f.core.snapshot();
    assert_eq!(snapshot.terminal_backend, TerminalBackendKind::HerdrCore);
    assert_eq!(snapshot.terminal_path.as_deref(), Some("/owned/herdr-core"));
    assert_eq!(snapshot.terminal_version.as_deref(), Some("hc 0.1.23"));
    assert_eq!(snapshot.agents.len(), 2);
    assert_eq!(snapshot.agents[0].terminal_id, "hc:t1");
    assert_eq!(snapshot.agents[0].pane_id, "hc:t1");
    assert_eq!(snapshot.agents[0].agent.as_deref(), Some("codex"));
    assert_eq!(snapshot.agents[0].agent_status, "blocked");
    assert_eq!(
        snapshot.agents[0].cwd.as_deref(),
        Some("/home/fixture/Kite")
    );
    assert_eq!(
        snapshot.agents[0]
            .agent_session
            .as_ref()
            .map(|r| (r.source.as_str(), r.value.as_str())),
        Some(("kite:codex", "hc-thread-1"))
    );
    // Plain bash shell stays untagged (`agent = None`, `agent_status = "idle"`).
    assert_eq!(snapshot.agents[1].terminal_id, "hc:t2");
    assert_eq!(snapshot.agents[1].agent, None);
    assert_eq!(snapshot.agents[1].agent_status, "idle");
    assert_eq!(snapshot.agents[1].agent_session, None);
    f.stop().await;
}

async fn spawn_handoff_peer(
    key: &kite_ssh::KeyPair,
) -> (
    u16,
    JoinHandle<()>,
    Arc<Mutex<Vec<Value>>>,
    Arc<Mutex<Vec<String>>>,
) {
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
        Some("/home/fixture/Kite".into()),
        1,
    );
    let catalog = json!({"revision":1,"now_ms":100,"sessions":[record]});
    let seen = Arc::new(Mutex::new(vec![]));
    let push_registrations = Arc::new(Mutex::new(vec![]));
    let worktree_requests = Arc::new(Mutex::new(vec![]));
    let catalog_writes = Arc::new(Mutex::new(vec![]));
    let prompt_sends = Arc::new(Mutex::new(vec![]));
    let blocked_catalog = Arc::new(AtomicBool::new(false));
    let cw = catalog_writes.clone();
    let ps = prompt_sends.clone();
    let handle = tokio::spawn(async move {
        loop {
            let (socket, _) = listener.accept().await.unwrap();
            let peer = Peer {
                mode: PeerMode::SessionHandoff,
                catalog: catalog.clone(),
                seen: seen.clone(),
                push_registrations: push_registrations.clone(),
                worktree_requests: worktree_requests.clone(),
                catalog_writes: cw.clone(),
                prompt_sends: ps.clone(),
                opened_handoff: false,
                pending: BTreeMap::new(),
                push_channels: BTreeSet::new(),
                worktree_create_channels: BTreeSet::new(),
                worktree_remove_channels: BTreeSet::new(),
                catalog_write_channels: BTreeSet::new(),
                session_create_open_channels: BTreeSet::new(),
                probe_channels: BTreeSet::new(),
                workspace_channels: BTreeSet::new(),
                workspace_interests: Arc::new(Mutex::new(Vec::new())),
                notification_responses: Arc::new(Mutex::new(VecDeque::new())),
                reject_auth: false,
                blocked_catalog: blocked_catalog.clone(),
            };
            let config = config.clone();
            tokio::spawn(async move {
                if let Ok(session) = server::run_stream(config, socket, peer).await {
                    let _ = session.await;
                }
            });
        }
    });
    (port, handle, catalog_writes, prompt_sends)
}

#[tokio::test]
async fn cross_host_session_handoff_prepares_drafts_and_sends_once_when_explicitly_requested() {
    let key = kite_ssh::generate_ed25519("handoff-test").unwrap();
    let (src_port, src_listener, _src_writes, _src_sends) = spawn_handoff_peer(&key).await;
    let (dst_port, dst_listener, dst_writes, dst_sends) = spawn_handoff_peer(&key).await;

    let directory = tempfile::tempdir().unwrap();
    let secrets = Arc::new(Secrets {
        key: key.private_key_openssh.clone(),
    });
    let client =
        ClientCore::with_auth(secrets, Arc::new(Silent), AuthRegistry::loopback_for_test());
    client
        .initialize(
            directory.path().into(),
            "handoff-client".into(),
            LegacyImport {
                source: "fixture".into(),
                host: None,
                trusted_keys: vec![
                    (
                        format!("127.0.0.1:{src_port}"),
                        key.public_key_openssh.clone(),
                    ),
                    (
                        format!("127.0.0.1:{dst_port}"),
                        key.public_key_openssh.clone(),
                    ),
                ],
            },
        )
        .await
        .unwrap();
    client
        .save_host(Host {
            id: "host-src".into(),
            host: "127.0.0.1".into(),
            port: src_port,
            username: "fixture".into(),
            terminal_path: None,
            stream_host: None,
            sunshine_port: 47989,
        })
        .await
        .unwrap();
    client
        .save_host(Host {
            id: "host-dst".into(),
            host: "127.0.0.1".into(),
            port: dst_port,
            username: "fixture".into(),
            terminal_path: None,
            stream_host: None,
            sunshine_port: 47989,
        })
        .await
        .unwrap();

    client.connect("host-src".into()).await.unwrap();
    until(|| {
        client.snapshot().host_connections.iter().any(|ws| {
            ws.host_id == "host-src"
                && ws.connection == ConnectionPhase::Connected
                && !ws.sessions.is_empty()
        })
    })
    .await;

    let src_session_id = "a".repeat(32);
    let brief = client
        .prepare_session_handoff("host-src".into(), src_session_id.clone())
        .await
        .unwrap();
    assert_eq!(brief.source_host_id, "host-src");
    assert_eq!(brief.source_session_id, src_session_id);
    assert_eq!(brief.source_provider, "codex");
    assert_eq!(brief.title, "Original conversation");
    assert_eq!(
        brief.git_workspace.as_ref().map(|w| w.branch.as_str()),
        Some("feat/wave3")
    );
    assert_eq!(
        brief.git_status_summary.as_deref(),
        Some("M crates/kite-app/src/core.rs")
    );
    assert!(brief.suggested_prompt.contains("feat/wave3"));

    // Disconnected target host is rejected cleanly.
    let disconnected_err = client
        .execute_session_handoff(ExecuteSessionHandoffRequest {
            source_host_id: "host-src".into(),
            source_session_id: src_session_id.clone(),
            target_host_id: "host-dst".into(),
            target_provider: "claude".into(),
            target_cwd: Some("/home/fixture/Kite".into()),
            title: None,
            prompt: "Draft prompt".into(),
            send_immediately: false,
        })
        .await;
    assert!(disconnected_err.is_err());

    // Connect target host and wait for provider discovery.
    client.connect("host-dst".into()).await.unwrap();
    until(|| {
        client.snapshot().host_connections.iter().any(|ws| {
            ws.host_id == "host-dst"
                && ws.connection == ConnectionPhase::Connected
                && ws.providers.iter().any(|p| p.id == "claude")
        })
    })
    .await;

    // Unsupported provider on target host is rejected cleanly.
    let unsupported_err = client
        .execute_session_handoff(ExecuteSessionHandoffRequest {
            source_host_id: "host-src".into(),
            source_session_id: src_session_id.clone(),
            target_host_id: "host-dst".into(),
            target_provider: "ply".into(),
            target_cwd: None,
            title: None,
            prompt: "Draft prompt".into(),
            send_immediately: false,
        })
        .await;
    assert!(unsupported_err.is_err());

    // Safe default (send_immediately = false): creates session with persisted handoff origin,
    // selects (host-dst, new_session_id), returns initial_draft, and NEVER sends a turn.
    let draft_result = client
        .execute_session_handoff(ExecuteSessionHandoffRequest {
            source_host_id: "host-src".into(),
            source_session_id: src_session_id.clone(),
            target_host_id: "host-dst".into(),
            target_provider: "claude".into(),
            target_cwd: Some("/home/fixture/Kite".into()),
            title: Some("Handoff draft".into()),
            prompt: "Review Wave 3 diff".into(),
            send_immediately: false,
        })
        .await
        .unwrap();
    assert_eq!(draft_result.host_id, "host-dst");
    assert!(!draft_result.session_id.is_empty());
    assert_eq!(draft_result.initial_draft, "Review Wave 3 diff");
    assert!(!draft_result.sent);
    assert!(
        lock(&dst_sends).is_empty(),
        "draft handoff must never send a turn"
    );

    let snap = client.snapshot();
    assert_eq!(snap.selected_host.as_deref(), Some("host-dst"));
    assert_eq!(
        snap.selected_session.as_deref(),
        Some(draft_result.session_id.as_str())
    );
    let created = snap
        .sessions
        .iter()
        .find(|s| s.id == draft_result.session_id)
        .expect("handoff draft session present in snapshot");
    let origin = created
        .handoff
        .as_ref()
        .expect("handoff provenance persisted");
    assert_eq!(origin.from_host_id.as_deref(), Some("host-src"));
    assert_eq!(origin.from_session_id, src_session_id);
    assert_eq!(origin.from_provider, "codex");
    assert_eq!(origin.from_title.as_deref(), Some("Original conversation"));
    assert!(origin.handed_off_at_ms > 0);
    assert!(
        lock(&dst_writes).iter().any(|cat| {
            cat["sessions"].as_array().is_some_and(|rows| {
                rows.iter().any(|row| {
                    row["id"] == draft_result.session_id
                        && row["handoff"]["from_session_id"] == src_session_id
                })
            })
        }),
        "catalog-write must persist handoff origin on target host"
    );

    // Explicit opt-in (send_immediately = true): activates target session and submits prompt ONCE.
    let immediate_result = client
        .execute_session_handoff(ExecuteSessionHandoffRequest {
            source_host_id: "host-src".into(),
            source_session_id: src_session_id,
            target_host_id: "host-dst".into(),
            target_provider: "claude".into(),
            target_cwd: Some("/home/fixture/Kite".into()),
            title: Some("Handoff live".into()),
            prompt: "Execute handoff turn once".into(),
            send_immediately: true,
        })
        .await
        .unwrap();
    assert_eq!(immediate_result.host_id, "host-dst");
    assert!(!immediate_result.session_id.is_empty());
    assert!(immediate_result.initial_draft.is_empty());
    assert!(immediate_result.sent);
    let sends = lock(&dst_sends).clone();
    assert_eq!(sends.len(), 1, "immediate handoff must submit exactly once");
    assert!(sends[0].contains("Execute handoff turn once"));

    client.disconnect_all().await.unwrap();
    src_listener.abort();
    dst_listener.abort();
}

#[tokio::test]
async fn future_host_provider_is_ignored_without_hiding_known_harnesses() {
    let f = Fixture::with_mode(false, PeerMode::FutureProvider).await;
    f.core.restore_connection().await.unwrap();
    until(|| {
        let s = f.core.snapshot();
        s.connection == ConnectionPhase::Connected && !s.providers.is_empty()
    })
    .await;

    let snapshot = f.core.snapshot();
    assert!(snapshot.failure.is_none());
    let provider_ids: Vec<&str> = snapshot.providers.iter().map(|p| p.id.as_str()).collect();
    assert_eq!(provider_ids, vec!["codex", "antigravity", "pi"]);
    assert_eq!(snapshot.agents.len(), 1);
    assert_eq!(snapshot.agents[0].terminal_id, "kite-harness-antigravity-1");

    // Unknown saved catalog records remain visible with their original provider ID,
    // while explicit activation/resume refuses unsupported providers without starting host work.
    let future_session = snapshot
        .sessions
        .iter()
        .find(|row| row.id == "f".repeat(32))
        .expect("saved future-provider session should remain in catalog");
    assert_eq!(future_session.provider, "future_acme");
    assert_eq!(future_session.status, "saved");

    let err = f.core.resume_session("f".repeat(32)).await.unwrap_err();
    assert!(err.to_string().contains("not supported"));
    assert!(
        !lock(&f.seen).iter().any(|cmd| cmd.contains("session-open")),
        "resuming an unsupported future provider must not invoke session-open on the host"
    );

    f.stop().await;
}

#[tokio::test]
async fn follow_retry_gap_autodrain_monotonic_load_notification_and_titles_work_over_ssh() {
    let make_history_frame =
        |stamp: &str, start: u64, end: u64, total: u64, rows: &[(u64, &str, &str)]| {
            let mut display = format!(
                "{}\n",
                json!({
                    "type": "kite_history_page",
                    "start": format!("1:2:{start}:{total}"),
                    "end": format!("1:2:{end}:{total}"),
                    "has_older": start > 0,
                    "has_newer": end < total,
                    "controls_stamp": "0".repeat(64),
                    "controls_unchanged": false,
                    "anchor": "a".repeat(64),
                    "reset": false
                })
            );
            for (offset, id, text) in rows {
                display.push_str(&format!(
                    "{}\n",
                    json!({
                        "type": "response_item",
                        "_kite_offset": offset,
                        "payload": {
                            "type": "message",
                            "role": "assistant",
                            "id": id,
                            "content": [{"type": "text", "text": text}]
                        }
                    })
                ));
            }
            let body = format!("kite-codex-history-v2\n0\n{display}");
            let mut frame = format!("kite-history-v1\n{stamp}\n").into_bytes();
            frame.extend(gzip_bytes(body.as_bytes()));
            frame
        };

    type HistoryFrameBuilder =
        Arc<dyn Fn(&str, u64, u64, u64, &[(u64, &str, &str)]) -> Vec<u8> + Send + Sync>;

    struct IntegrityPeer {
        catalog: Arc<Mutex<Value>>,
        history_calls: Arc<AtomicU64>,
        after_calls: Arc<AtomicU64>,
        pending: BTreeMap<ChannelId, (String, Vec<u8>)>,
        notice_id_raw: String,
        session_id: String,
        make_frame: HistoryFrameBuilder,
    }

    impl server::Handler for IntegrityPeer {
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
            let command = String::from_utf8_lossy(data).to_string();
            session.channel_success(channel)?;
            if command.contains("catalog-watch") {
                use std::io::Write;
                let frame = json!({
                    "stamp": "b".repeat(64),
                    "revision": 1,
                    "now_ms": 100,
                    "changed": lock(&self.catalog)["sessions"],
                });
                let mut gzip =
                    flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
                gzip.write_all(frame.to_string().as_bytes()).unwrap();
                let bytes = gzip.finish().unwrap();
                let mut wire = (bytes.len() as u32).to_be_bytes().to_vec();
                wire.extend_from_slice(&bytes);
                session.data(channel, wire)?;
                return Ok(());
            }
            if command.contains("catalog-note") || command.contains("catalog-rename") {
                self.pending.insert(channel, (command, Vec::new()));
                return Ok(());
            }
            if command.ends_with("api-version") {
                return finish(
                    session,
                    channel,
                    json!({
                        "api": 1,
                        "backendProtocol": kite_agent::composer::BACKEND_PROTOCOL,
                        "harnessApi": 2,
                        "worktreeApi": 1,
                        "terminalBackend": "none",
                        "terminalBridgeApi": 2,
                        "configurationApi": 2,
                        "configuration": {
                            "terminal": { "executable": null },
                            "sunshine": null
                        }
                    })
                    .to_string()
                    .into_bytes(),
                );
            }
            if command.contains("catalog-read") {
                let bytes = encode_catalog_read(&command, &lock(&self.catalog));
                return finish(session, channel, bytes);
            }
            if command.contains("harness-scan") {
                return finish(
                    session,
                    channel,
                    json!({"providers": [], "agents": []})
                        .to_string()
                        .into_bytes(),
                );
            }
            if command.contains("notifications") && !command.contains("notification-get") {
                return finish(
                    session,
                    channel,
                    json!({"node_id":"node","cursor":"node:0","reset":false,"more":false,"events":[]})
                        .to_string()
                        .into_bytes(),
                );
            }
            if command.contains("notification-get") {
                return finish(
                    session,
                    channel,
                    json!({
                        "id": self.notice_id_raw,
                        "sequence": 1,
                        "created_ms": 1000,
                        "session_id": self.session_id,
                        "title": "Verified notice",
                        "kind": "completed",
                        "source": "source"
                    })
                    .to_string()
                    .into_bytes(),
                );
            }
            if command.contains("backend history") {
                if command.contains("--after") {
                    self.after_calls.fetch_add(1, Ordering::SeqCst);
                    // Fill interior gap [10..20)
                    let bytes = (self.make_frame)(
                        "stamp-gap-fill",
                        10,
                        20,
                        30,
                        &[(12, "m-gap", "recovered interior message")],
                    );
                    return finish(session, channel, bytes);
                }
                let attempt = self.history_calls.fetch_add(1, Ordering::SeqCst);
                if attempt == 0 {
                    // Inject transient history::follow failure on first attempt (B-C3)!
                    return finish_status(session, channel, 1, b"transient ssh error".to_vec());
                }
                if attempt == 1 {
                    // Second attempt (auto-retry within 5s) succeeds with initial page [0..10).
                    let bytes =
                        (self.make_frame)("stamp-1", 0, 10, 10, &[(1, "m-0", "first message")]);
                    return finish(session, channel, bytes);
                }
                // Third attempt returns gapped follow page [20..30) -> triggers auto-drain of After(10)!
                let bytes = (self.make_frame)(
                    "stamp-3",
                    20,
                    30,
                    30,
                    &[(25, "m-tail", "final tail message")],
                );
                return finish(session, channel, bytes);
            }
            finish(session, channel, b"{}".to_vec())
        }
        async fn data(
            &mut self,
            channel: ChannelId,
            bytes: &[u8],
            session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            let Some((cmd, buf)) = self.pending.get_mut(&channel) else {
                return Ok(());
            };
            buf.extend_from_slice(bytes);
            let Ok(req) = serde_json::from_slice::<Value>(buf) else {
                return Ok(());
            };
            let is_rename = cmd.contains("catalog-rename");
            let cmd = cmd.clone();
            self.pending.remove(&channel);
            let mut cat = lock(&self.catalog);
            let next_rev = cat["revision"].as_u64().unwrap_or(1) + 1;
            cat["revision"] = next_rev.into();
            let target = cat["sessions"]
                .as_array_mut()
                .unwrap()
                .iter_mut()
                .find(|r| r["id"].as_str().is_some_and(|id| cmd.contains(id)))
                .cloned();
            let Some(mut rec) = target else {
                return finish(session, channel, b"null".to_vec());
            };
            if is_rename {
                rec["title"] = req["title"].clone();
                rec["automatic_title"] = json!(false);
            } else {
                assert!(
                    req["activity"].is_boolean(),
                    "catalog-note must include explicit boolean activity flag: {req}"
                );
                if let Some(p) = req["preview"].as_str() {
                    rec["preview"] = json!(p);
                }
                if let Some(t) = req["title"].as_str() {
                    rec["title"] = json!(t);
                }
                if req["activity"].as_bool() == Some(true) {
                    let prev = rec["updated_ms"].as_i64().unwrap_or(0);
                    let now_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap()
                        .as_millis() as i64;
                    rec["updated_ms"] = json!(prev.max(now_ms));
                }
            }
            if let Some(slot) = cat["sessions"]
                .as_array_mut()
                .unwrap()
                .iter_mut()
                .find(|r| r["id"] == rec["id"])
            {
                *slot = rec.clone();
            }
            let reply = json!({ "record": rec, "revision": next_rev });
            finish(session, channel, reply.to_string().into_bytes())
        }
    }

    let session_id = "a".repeat(32);
    let archived_id = "b".repeat(32);
    let notice_id_raw = "e".repeat(64);
    let mut active_rec = kite_agent::sessions::Record::draft(
        session_id.clone(),
        "codex".into(),
        String::new(),
        None,
        10,
    );
    active_rec.reference = Some(kite_terminal::api::AgentSession {
        source: "kite:codex".into(),
        agent: "codex".into(),
        kind: "id".into(),
        value: "thread-1".into(),
    });
    let mut archived_rec = kite_agent::sessions::Record::draft(
        archived_id.clone(),
        "codex".into(),
        "Old archived".into(),
        None,
        5,
    );
    archived_rec.archived = true;

    let catalog = Arc::new(Mutex::new(json!({
        "revision": 1,
        "now_ms": 100,
        "sessions": [active_rec, archived_rec]
    })));
    let history_calls = Arc::new(AtomicU64::new(0));
    let after_calls = Arc::new(AtomicU64::new(0));

    let host_keypair = kite_ssh::generate_ed25519("integrity-host").unwrap();
    let host_key = PrivateKey::from_openssh(&host_keypair.private_key_openssh).unwrap();
    let config = Arc::new(server::Config {
        keys: vec![host_key.clone()],
        auth_rejection_time: Duration::ZERO,
        auth_rejection_time_initial: Some(Duration::ZERO),
        ..Default::default()
    });
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let make_frame = Arc::new(make_history_frame);
    let server_cat = catalog.clone();
    let server_hc = history_calls.clone();
    let server_ac = after_calls.clone();
    let server_notice = notice_id_raw.clone();
    let server_sess = session_id.clone();
    let accept = tokio::spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            let peer = IntegrityPeer {
                catalog: server_cat.clone(),
                history_calls: server_hc.clone(),
                after_calls: server_ac.clone(),
                pending: BTreeMap::new(),
                notice_id_raw: server_notice.clone(),
                session_id: server_sess.clone(),
                make_frame: make_frame.clone(),
            };
            let cfg = config.clone();
            tokio::spawn(async move {
                let _ = server::run_stream(cfg, socket, peer).await;
            });
        }
    });

    let dir = tempfile::tempdir().unwrap();
    let client_key = kite_ssh::generate_ed25519("fixture").unwrap();
    let core = AppCore::with_auth(
        Arc::new(Secrets {
            key: client_key.private_key_openssh,
        }),
        Arc::new(Silent),
        AuthRegistry::loopback_for_test(),
    );
    let host_pub = host_keypair.public_key_openssh;
    core.initialize(
        dir.path().to_path_buf(),
        "fixture".into(),
        LegacyImport {
            source: "integrity".into(),
            host: Some(Host {
                id: "host".into(),
                host: "127.0.0.1".into(),
                port,
                username: "fixture".into(),
                terminal_path: None,
                stream_host: None,
                sunshine_port: 47989,
            }),
            trusted_keys: vec![(format!("127.0.0.1:{port}"), host_pub)],
        },
    )
    .await
    .unwrap();

    core.connect("host".into()).await.unwrap();
    until(|| {
        matches!(
            core.snapshot().connection,
            ConnectionPhase::Connected | ConnectionPhase::Failed
        )
    })
    .await;
    assert_eq!(
        core.snapshot().connection,
        ConnectionPhase::Connected,
        "connect failed: {:?}",
        core.snapshot().failure
    );
    until(|| core.snapshot().sessions.iter().any(|s| s.id == session_id)).await;
    core.open_session(session_id.clone()).await.unwrap();
    // 1. B-C3: First history::follow failed transiently; source_job must auto-retry within 5s and load m-0!
    until(|| core.snapshot().conversation.iter().any(|m| m.id == "m-0")).await;
    assert!(history_calls.load(Ordering::SeqCst) >= 2);

    // 2. M2 Auto-Drain: Wake history_wake -> 3rd history call returns gapped [20..30),
    // which must automatically drain After(10) ([10..20)) until contiguous [m-0, m-gap, m-tail]!
    let key = ConversationKey::new("host", &session_id);
    core.update_live(&key, |live| live.history_wake.notify_one());
    until(|| {
        let ids: Vec<String> = core
            .snapshot()
            .conversation
            .iter()
            .map(|m| m.id.clone())
            .collect();
        ids == vec!["m-0", "m-gap", "m-tail"]
    })
    .await;
    assert!(after_calls.load(Ordering::SeqCst) >= 1);
    assert!(core.snapshot().history_status.complete);
    assert!(!core.snapshot().history_status.has_interior_gap);

    // 3. U5 load_notification monotonic read: mark an unverified push read, then verify with host -> stays read!
    let full_notice_id = format!("host/{notice_id_raw}");
    core.receive_push(
        full_notice_id.clone(),
        crate::AgentNoticeKind::Completed,
        session_id.clone(),
        1000,
    )
    .await
    .unwrap();
    assert_eq!(core.snapshot().unread_total, 1);
    core.acknowledge_notification(full_notice_id.clone(), true, true)
        .await
        .unwrap();
    assert_eq!(core.snapshot().unread_total, 0);
    let verified = core.load_notification(full_notice_id).await.unwrap();
    assert!(
        verified.read,
        "U5: load_notification must never revert a read notice back to unread"
    );
    assert_eq!(core.snapshot().unread_total, 0);

    // 4. Issue 4 save_preview updates provisional title immediately without catalog-watch,
    // and rename_session renames both active and archived sessions while rejecting empty titles.
    let c = core.connection().unwrap();
    core.save_preview(&c, &session_id, "/kite **修复未读计数**\n详情", true, true)
        .await
        .unwrap();
    assert_eq!(
        core.snapshot()
            .sessions
            .iter()
            .find(|s| s.id == session_id)
            .unwrap()
            .title,
        "修复未读计数"
    );

    assert!(
        core.rename_session(session_id.clone(), "   ".into())
            .await
            .is_err()
    );
    core.rename_session(session_id.clone(), "手动重命名标题".into())
        .await
        .unwrap();
    assert_eq!(
        core.snapshot()
            .sessions
            .iter()
            .find(|s| s.id == session_id)
            .unwrap()
            .title,
        "手动重命名标题"
    );
    core.rename_session(archived_id.clone(), "归档会话新标题".into())
        .await
        .unwrap();
    assert_eq!(
        core.snapshot()
            .sessions
            .iter()
            .find(|s| s.id == archived_id)
            .unwrap()
            .title,
        "归档会话新标题"
    );

    // B-12: Manual rename preserves valid chars (filenames, @mentions, markdown symbols).
    core.rename_session(session_id.clone(), "@team 检查 report.pdf".into())
        .await
        .unwrap();
    assert_eq!(
        core.snapshot()
            .sessions
            .iter()
            .find(|s| s.id == session_id)
            .unwrap()
            .title,
        "@team 检查 report.pdf"
    );

    // B-12: Late rename receipt with older revision must NOT clobber newer catalog state (archived).
    let mut newer_cat: kite_agent::sessions::Catalog =
        serde_json::from_value(lock(&catalog).clone()).unwrap();
    newer_cat.revision += 5;
    if let Some(rec) = newer_cat.sessions.iter_mut().find(|r| r.id == session_id) {
        rec.archived = true;
        rec.title = "Newer archived title".into();
    }
    core.install_catalog("host", &newer_cat).unwrap();
    // Server still returns an older revision (< cached revision).
    core.rename_session(session_id.clone(), "Stale overwrite".into())
        .await
        .unwrap();
    let cached_after_stale = core.session_record("host", &session_id).unwrap();
    assert!(
        cached_after_stale.archived,
        "stale rename receipt must never un-archive newer catalog state"
    );
    assert_eq!(cached_after_stale.title, "Newer archived title");

    core.disconnect().await.unwrap();
    accept.abort();
}
