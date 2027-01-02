//! Client reads cross authenticated SSH, the Node allowlist, binary bridge
//! frames and the bundled TypeScript adapter. No model turn.
#![cfg(target_os = "linux")]
use super::*;
use kite_agent::sessions::{CatalogCache, Repository};
use kite_agent::{Role, composer, history};
use kite_ssh::{AuthRegistry, Session as Ssh, Target};
use kite_terminal::api::AgentSession;
use russh::{
    Channel, ChannelId,
    keys::{PrivateKey, ssh_key::private::Ed25519Keypair},
    server::{self, Auth, Msg, Session as ServerSession},
};
use std::collections::HashMap;
use std::sync::atomic::AtomicUsize;
use tokio::{io::AsyncWriteExt, net::TcpListener, process::Command};

struct Remote {
    root: PathBuf,
    commands: HashMap<ChannelId, (String, Vec<u8>)>,
    stream_inputs: HashMap<ChannelId, tokio::process::ChildStdin>,
    streams: tokio::task::JoinSet<()>,
    catalog_size: Arc<AtomicUsize>,
}
impl server::Handler for Remote {
    type Error = russh::Error;
    async fn auth_none(&mut self, _: &str) -> std::result::Result<Auth, Self::Error> {
        Ok(Auth::Accept)
    }
    async fn channel_open_session(
        &mut self,
        _: Channel<Msg>,
        reply: server::ChannelOpenHandle,
        _: &mut ServerSession,
    ) -> std::result::Result<(), Self::Error> {
        reply.accept().await;
        Ok(())
    }
    async fn exec_request(
        &mut self,
        channel: ChannelId,
        command: &[u8],
        session: &mut ServerSession,
    ) -> std::result::Result<(), Self::Error> {
        if String::from_utf8_lossy(command).contains("backend catalog-watch ") {
            use tokio::io::AsyncReadExt;
            let handle = session.handle();
            let mut child = Command::new("/bin/sh")
                .args(["-c", &format!("exec {}", String::from_utf8_lossy(command))])
                .env("HOME", &self.root)
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .kill_on_drop(true)
                .spawn()
                .unwrap();
            self.stream_inputs
                .insert(channel, child.stdin.take().unwrap());
            self.streams.spawn(async move {
                let mut out = child.stdout.take().unwrap();
                let mut buf = [0; 4096];
                while let Ok(n) = out.read(&mut buf).await {
                    if n == 0 || handle.data(channel, buf[..n].to_vec()).await.is_err() {
                        break;
                    }
                }
                let _ = child.kill().await;
                let _ = handle.eof(channel).await;
                let _ = handle.close(channel).await;
            });
            return session.channel_success(channel);
        }
        self.commands.insert(
            channel,
            (String::from_utf8(command.to_vec()).unwrap(), vec![]),
        );
        session.channel_success(channel)
    }
    async fn data(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        _: &mut ServerSession,
    ) -> std::result::Result<(), Self::Error> {
        if let Some(input) = self.stream_inputs.get_mut(&channel) {
            let _ = input.write_all(data).await;
        } else if let Some((_, input)) = self.commands.get_mut(&channel) {
            input.extend_from_slice(data);
        }
        Ok(())
    }
    async fn channel_close(
        &mut self,
        channel: ChannelId,
        _: &mut ServerSession,
    ) -> std::result::Result<(), Self::Error> {
        self.stream_inputs.remove(&channel);
        self.commands.remove(&channel);
        Ok(())
    }
    async fn channel_eof(
        &mut self,
        channel: ChannelId,
        session: &mut ServerSession,
    ) -> std::result::Result<(), Self::Error> {
        let Some((command, input)) = self.commands.remove(&channel) else {
            self.stream_inputs.remove(&channel);
            return Ok(());
        };
        let mut child = Command::new("/bin/sh")
            .args(if command == "/bin/sh -s" {
                vec!["-s"]
            } else {
                vec!["-c", &command]
            })
            .env("HOME", &self.root)
            .env_remove("CODEX_HOME")
            .env_remove("CLAUDE_CONFIG_DIR")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let mut stdin = child.stdin.take().unwrap();
        stdin.write_all(&input).await.unwrap();
        stdin.shutdown().await.unwrap();
        drop(stdin);
        let output = child.wait_with_output().await.unwrap();
        if command.contains("catalog-read") {
            self.catalog_size
                .store(output.stdout.len(), Ordering::Relaxed);
        }
        if !output.stdout.is_empty() {
            session.data(channel, output.stdout)?;
        }
        if !output.stderr.is_empty() {
            session.extended_data(channel, 1, output.stderr)?;
        }
        session.exit_status_request(channel, output.status.code().unwrap_or(1) as u32)?;
        session.eof(channel)?;
        session.close(channel)
    }
}
struct Fixture {
    root: tempfile::TempDir,
    ssh: Arc<Ssh>,
    node: tokio::task::JoinHandle<Result<()>>,
    remote: tokio::task::JoinHandle<()>,
    catalog_size: Arc<AtomicUsize>,
}
impl Drop for Fixture {
    fn drop(&mut self) {
        self.node.abort();
        self.remote.abort();
    }
}
impl Fixture {
    async fn seed_native(&self, text: &str, id: &str, ordinal: u32) {
        let directory = self.root.path().join(".codex");
        fs::create_dir_all(&directory).unwrap();
        let script = r#"import {Database} from 'bun:sqlite';
const db=new Database(process.argv[1]);
db.exec('CREATE TABLE IF NOT EXISTS thread_items(thread_id TEXT,item_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER,updated_at_ordinal INTEGER,created_at_ms INTEGER); CREATE TABLE IF NOT EXISTS thread_turns(thread_id TEXT,turn_id TEXT,status TEXT,error_json TEXT,rollout_ordinal INTEGER,rollout_end_ordinal INTEGER)');
const item=JSON.parse(process.argv[2]);const ordinal=Number(process.argv[3]);
db.query('INSERT INTO thread_items VALUES(?,?,?,?,?,?,?)').run('12345678-1234-1234-1234-123456789abc',item.id,item.type,JSON.stringify(item),ordinal,ordinal,ordinal);db.close();"#;
        let output = Command::new(std::env::var("KITE_BUN").unwrap_or_else(|_| "bun".into()))
            .args(["-e", script])
            .arg(directory.join("thread_history_1.sqlite"))
            .arg(
                json!({"id": id, "type": "agentMessage", "text": text, "phase": "final_answer"})
                    .to_string(),
            )
            .arg(ordinal.to_string())
            .output()
            .await
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    async fn new() -> Self {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::Builder::new()
            .prefix("kite-history SSH ")
            .tempdir()
            .unwrap();
        let mut config = super::tests::config(root.path());
        config.bun = root.path().join("owned-bun");
        config.backend = root.path().join("host.js");
        let bun = std::env::var("KITE_BUN").unwrap_or_else(|_| "bun".into());
        fs::write(
            &config.bun,
            format!(
                "#!/bin/sh\nexport HOME={}\nunset CODEX_HOME CLAUDE_CONFIG_DIR\nexec {} \"$@\"\n",
                composer::quote(root.path().to_str().unwrap()),
                composer::quote(&bun)
            ),
        )
        .unwrap();
        fs::set_permissions(&config.bun, fs::Permissions::from_mode(0o700)).unwrap();
        let bin = root.path().join(".local/bin");
        fs::create_dir_all(&bin).unwrap();
        // A transport-only CLI peer: the Rust Node still validates and executes
        // every backend action against the real bundled host adapter.
        let helper = bin.join("kite-node");
        fs::write(&helper, format!(r#"#!/usr/bin/python3
import json,os,socket,struct,sys
args=sys.argv[1:]
method='status' if args==['api-version'] else 'backend'
s=socket.socket(socket.AF_UNIX);s.connect({socket})
s.sendall((json.dumps({{'method':method,'args':[] if method=='status' else args[1:],'params':{{}}}})+'\n').encode())
f=s.makefile('rb',buffering=0)
reply=json.loads(f.readline())
if not reply.get('ok'):
    sys.stderr.write(reply.get('error','bridge rejected'));sys.exit(1)
if method=='status':
    print(json.dumps(reply['result']));sys.exit(0)
if args[1]!='catalog-watch':
    while block:=sys.stdin.buffer.read(65536):
        s.sendall(struct.pack('>BI',0,len(block))+block)
    s.sendall(b'\x04\0\0\0\0')
elif '--terminal-path' in args:
    import threading
    def forward_interest():
        try:
            while block:=os.read(0,4096):
                s.sendall(struct.pack('>BI',0,len(block))+block)
            s.sendall(b'\x04\0\0\0\0')
        except OSError:
            pass
    threading.Thread(target=forward_interest,daemon=True).start()
def read(n):
    data=b''
    while len(data)<n:
        block=f.read(n-len(data))
        if not block: raise EOFError('incomplete bridge frame')
        data+=block
    return data
while True:
    kind,length=struct.unpack('>BI',read(5));data=read(length)
    if kind==1: sys.stdout.buffer.write(data);sys.stdout.buffer.flush()
    elif kind==2: sys.stderr.buffer.write(data);sys.stderr.buffer.flush()
    elif kind==3: sys.exit(struct.unpack('>i',data)[0])
"#, socket=serde_json::to_string(&config.socket).unwrap())).unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        let socket = config.socket.clone();
        let node = tokio::spawn(serve(config));
        for _ in 0..200 {
            if socket.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(socket.exists());
        let server_config = Arc::new(server::Config {
            keys: vec![PrivateKey::from(Ed25519Keypair::from_seed(&[3u8; 32]))],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let target = Target {
            host: "127.0.0.1".into(),
            port: listener.local_addr().unwrap().port(),
            username: "owned".into(),
        };
        let home = root.path().to_path_buf();
        let catalog_size = Arc::new(AtomicUsize::new(0));
        let server_size = catalog_size.clone();
        let remote = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let handler = Remote {
                root: home,
                commands: HashMap::new(),
                stream_inputs: HashMap::new(),
                streams: tokio::task::JoinSet::new(),
                catalog_size: server_size,
            };
            let session = server::run_stream(server_config, socket, handler)
                .await
                .unwrap();
            let _ = session.await;
        });
        let ssh = Ssh::connect_keyless(&target, &AuthRegistry::loopback_for_test())
            .await
            .unwrap();
        Self {
            root,
            ssh: Arc::new(ssh),
            node,
            remote,
            catalog_size,
        }
    }
    fn history(&self, provider: &str, records: &[Value]) -> (AgentSession, PathBuf) {
        let path = if provider == "codex" {
            self.root
                .path()
                .join(".codex/sessions/2026/11/11/rollout-owned-owned-thread.jsonl")
        } else {
            self.root
                .path()
                .join(".claude/projects/owned/owned-thread.jsonl")
        };
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(
            &path,
            records
                .iter()
                .map(|row| format!("{row}\n"))
                .collect::<String>(),
        )
        .unwrap();
        (
            AgentSession {
                source: format!("kite:{provider}"),
                agent: provider.into(),
                kind: "id".into(),
                value: "owned-thread".into(),
            },
            path,
        )
    }
}

#[tokio::test]
async fn catalog_poll_crosses_ssh_and_observes_concurrent_session_changes() {
    let fixture = Fixture::new().await;
    let repository = Repository::new(&fixture.ssh);
    let first_id = "a".repeat(32);
    let second_id = "b".repeat(32);
    repository
        .create(first_id.clone(), "claude".into(), "First".into(), None)
        .await
        .unwrap();
    let mut cache = CatalogCache::default();
    let first = repository.observe_cached(&[], &mut cache).await.unwrap();
    let unchanged = repository.observe_cached(&[], &mut cache).await.unwrap();
    assert_eq!(unchanged.sessions, first.sessions);
    assert!((1..100).contains(&fixture.catalog_size.load(Ordering::Relaxed)));

    assert_eq!(kite_agent::composer::BACKEND_PROTOCOL, 11);
    let (created, archived) = tokio::join!(
        repository.create(second_id.clone(), "codex".into(), "Second".into(), None),
        repository.archive(&first_id, true),
    );
    created.unwrap();
    let (archived_record, archived_rev) = archived.unwrap();
    assert_eq!(archived_record.id, first_id);
    assert!(archived_record.archived);
    assert!(archived_rev > first.revision);
    let current = repository.observe_cached(&[], &mut cache).await.unwrap();
    assert!(fixture.catalog_size.load(Ordering::Relaxed) > 100);
    assert_eq!(current.revision, first.revision + 2);
    assert_eq!(current.sessions.len(), 2);
    assert!(
        current
            .sessions
            .iter()
            .any(|r| r.id == first_id && r.archived)
    );
    assert!(
        current
            .sessions
            .iter()
            .any(|r| r.id == second_id && !r.archived)
    );

    // Atomic unarchive over protocol v9 + missing session error validation.
    let (unarchived_record, unarchived_rev) = repository.archive(&first_id, false).await.unwrap();
    assert_eq!(unarchived_record.id, first_id);
    assert!(!unarchived_record.archived);
    assert_eq!(unarchived_rev, current.revision + 1);
    let missing_err = repository.archive(&"f".repeat(32), true).await.unwrap_err();
    assert!(
        matches!(
            missing_err,
            kite_agent::composer::Error::Invalid("session unavailable")
        ),
        "expected session unavailable for missing ID, got {missing_err:?}"
    );
}

#[tokio::test]
async fn native_paginated_history_with_no_rollout_reaches_the_real_client_and_updates_after_append()
{
    let fixture = Fixture::new().await;
    fixture
        .seed_native("Existing paginated substantive answer", "native-first", 1)
        .await;
    assert!(!fixture.root.path().join(".codex/sessions").exists());
    let reference = AgentSession {
        source: "kite:codex".into(),
        agent: "codex".into(),
        kind: "id".into(),
        value: "12345678-1234-1234-1234-123456789abc".into(),
    };
    let first = history::read(&fixture.ssh, &reference, None).await;
    assert!(first.available, "{}", first.problem);
    assert_eq!(
        first.items.last().unwrap().text(),
        "Existing paginated substantive answer"
    );
    let unchanged = history::read(&fixture.ssh, &reference, Some(first.clone())).await;
    assert!(Arc::ptr_eq(&first, &unchanged));
    fixture
        .seed_native("New paginated substantive answer", "native-second", 2)
        .await;
    let second = history::read(&fixture.ssh, &reference, Some(first)).await;
    assert!(second.available, "{}", second.problem);
    assert_eq!(second.items.len(), 2);
    assert_eq!(
        second.items.last().unwrap().text(),
        "New paginated substantive answer"
    );
    let reinstalled = history::read(&fixture.ssh, &reference, None).await;
    assert_eq!(second.items, reinstalled.items);
    fixture.ssh.close().await.unwrap();
}
fn codex_message(id: &str, text: &str) -> Value {
    json!({"type":"response_item","payload":{"id":id,"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":text}]}})
}

#[tokio::test]
async fn no_cache_history_and_new_substantive_replies_cross_ssh_and_the_real_node_bridge() {
    let fixture = Fixture::new().await;
    let records = vec![
        json!({"type":"response_item","payload":{"id":"progress","type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"Thinking and using tools"}]}}),
        json!({"type":"response_item","payload":{"type":"function_call","call_id":"owned-call","name":"read_file","arguments":"{}"}}),
        json!({"type":"response_item","payload":{"type":"function_call_output","call_id":"owned-call","output":"owned tool result"}}),
        codex_message("final", "Substantive existing answer"),
    ];
    let (reference, path) = fixture.history("codex", &records);
    let fresh = history::read(&fixture.ssh, &reference, None).await;
    assert!(fresh.available, "{}", fresh.problem);
    assert_eq!(
        fresh.items.last().unwrap().text(),
        "Substantive existing answer"
    );
    assert_eq!(fresh.items.last().unwrap().role, Role::Assistant);
    assert!(!fresh.items.last().unwrap().intermediate);
    assert!(
        fresh
            .items
            .iter()
            .find(|item| item.id == "owned-call")
            .unwrap()
            .tool()
            .unwrap()
            .complete
    );
    let unchanged = history::read(&fixture.ssh, &reference, Some(fresh.clone())).await;
    assert!(Arc::ptr_eq(&fresh, &unchanged));
    let mut records = records;
    records.push(codex_message("next-final", "Substantive new answer"));
    fs::write(
        &path,
        records
            .iter()
            .map(|row| format!("{row}\n"))
            .collect::<String>(),
    )
    .unwrap();
    let next = history::read(&fixture.ssh, &reference, Some(fresh)).await;
    assert!(next.available, "{}", next.problem);
    assert_eq!(next.items.last().unwrap().text(), "Substantive new answer");
    let reinstalled = history::read(&fixture.ssh, &reference, None).await;
    assert_eq!(reinstalled.items, next.items);
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn unified_history_reads_claude_and_managed_harnesses_through_the_same_host_command() {
    let fixture = Fixture::new().await;
    let (claude_ref, _) = fixture.history(
        "claude",
        &[
            json!({"uuid":"user","type":"user","message":{"content":[{"type":"text","text":"owned question"}]}}),
            json!({"uuid":"answer","type":"assistant","message":{"content":[{"type":"text","text":"Substantive Claude answer"}]}}),
        ],
    );
    let claude = history::follow(&fixture.ssh, &claude_ref, None).await;
    assert!(claude.available, "{}", claude.problem);
    assert_eq!(claude.items.len(), 2);
    assert_eq!(
        claude.items.last().unwrap().text(),
        "Substantive Claude answer"
    );
    assert!(claude.page.is_some());

    let thread = "12345678-1234-1234-1234-123456789abc";
    let harness_dir = fixture
        .root
        .path()
        .join(".local/state/kite/harnesses")
        .join(thread);
    fs::create_dir_all(&harness_dir).unwrap();
    fs::write(
        harness_dir.join("history.jsonl"),
        format!(
            "{}\n",
            codex_message("agy-1", "Substantive Antigravity answer")
        ),
    )
    .unwrap();
    let agy_ref = AgentSession {
        source: "kite:harness".into(),
        agent: "antigravity".into(),
        kind: "id".into(),
        value: thread.into(),
    };
    let agy = history::follow(&fixture.ssh, &agy_ref, None).await;
    assert!(agy.available, "{}", agy.problem);
    assert_eq!(
        agy.items.last().unwrap().text(),
        "Substantive Antigravity answer"
    );
    assert!(agy.page.is_some());
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn same_inode_rewrite_invalidates_the_cursor_on_follow_and_reconnect() {
    let fixture = Fixture::new().await;
    let (reference, path) = fixture.history("codex", &[codex_message("A", "A")]);
    let old = history::follow(&fixture.ssh, &reference, None).await;
    assert!(old.receipt_cursor().is_some());
    let appended = codex_message("D", "D");
    fs::write(&path, format!("{}\n{appended}\n", codex_message("A", "A"))).unwrap();
    let grown = history::resume(&fixture.ssh, &reference, old.clone()).await;
    assert!(grown.available, "{}", grown.problem);
    assert!(!grown.page.as_ref().unwrap().reset);
    assert_eq!(grown.items.len(), 1);
    assert_eq!(grown.items[0].id, "D");
    fs::write(
        &path,
        format!("{}\n{}\n", codex_message("B", "B"), codex_message("C", "C")),
    )
    .unwrap();
    let live = history::follow(&fixture.ssh, &reference, Some(old.clone())).await;
    let resumed = history::resume(&fixture.ssh, &reference, old).await;
    for read in [live, resumed] {
        assert!(read.available, "{}", read.problem);
        assert!(read.page.as_ref().unwrap().reset);
        assert_eq!(
            read.items
                .iter()
                .map(|item| item.id.as_str())
                .collect::<Vec<_>>(),
            ["B", "C"]
        );
    }
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn subscription_sends_no_idle_rows_and_delivers_changes_over_ssh() {
    use kite_agent::sessions::{CatalogWatch, WorkspaceInterest};
    let fixture = Fixture::new().await;
    let repository = Repository::new(&fixture.ssh);
    let mut cache = CatalogCache::default();
    let original = repository.observe_cached(&[], &mut cache).await.unwrap();
    let (_tx, rx) = tokio::sync::watch::channel(WorkspaceInterest::default());
    let mut stream = CatalogWatch::start_workspace(fixture.ssh.clone(), &cache, "none", rx);
    let wait = Duration::from_secs(8);
    tokio::time::timeout(wait, async {
        loop {
            stream.notified().await;
            if let Some(catalog) = stream.latest() {
                assert_eq!(catalog.sessions, original.sessions);
                break;
            }
        }
    })
    .await
    .unwrap();
    let id = "c".repeat(32);
    repository
        .create(id.clone(), "codex".into(), "First".into(), None)
        .await
        .unwrap();
    let created = tokio::time::timeout(wait, async {
        loop {
            stream.notified().await;
            if let Some(catalog) = stream.latest()
                && catalog.sessions.iter().any(|r| r.id == id)
            {
                break catalog;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(created.sessions[0].title, "First");
    repository.archive(&id, true).await.unwrap();
    let archived = tokio::time::timeout(wait, async {
        loop {
            stream.notified().await;
            if let Some(catalog) = stream.latest()
                && catalog.sessions[0].archived
            {
                break catalog;
            }
        }
    })
    .await
    .unwrap();
    assert!(archived.sessions[0].archived);
    assert_eq!(archived.revision, created.revision + 1);
    let receipt = repository
        .note_record(&id, " latest message ", false, false)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(receipt.0.preview, "latest message");
    assert_eq!(receipt.0.updated_ms, archived.sessions[0].updated_ms);
    let updated = tokio::time::timeout(wait, async {
        loop {
            stream.notified().await;
            if let Some(catalog) = stream.latest()
                && catalog.revision == receipt.1
            {
                break catalog;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(updated.revision, receipt.1);
    assert_eq!(updated.sessions[0].preview, "latest message");
    assert_eq!(
        updated.sessions[0].updated_ms,
        archived.sessions[0].updated_ms
    );
    let skipped = repository
        .note_record(&id, "latest message", false, false)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(skipped.1, updated.revision);
    assert_eq!(skipped.0.updated_ms, archived.sessions[0].updated_ms);
    tokio::time::sleep(Duration::from_millis(5)).await;
    let active_receipt = repository
        .note_record(&id, "latest message", false, true)
        .await
        .unwrap()
        .unwrap();
    assert!(
        active_receipt.0.updated_ms > archived.sessions[0].updated_ms,
        "genuine new turn activity must advance updated_ms even with identical preview text"
    );
    drop(stream);
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn workspace_subscription_stays_quiet_and_notifies_idle_history_appends() {
    use kite_agent::{
        interaction::StreamedMessage,
        sessions::{CatalogWatch, HistoryInterest, Record, WorkspaceInterest},
    };
    let fixture = Fixture::new().await;
    let repository = Repository::new(&fixture.ssh);
    let (mut reference, file) = fixture.history(
        "codex",
        &[json!({"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"fixture"}]}})],
    );
    reference.kind = "path".into();
    reference.value = file.to_str().unwrap().into();
    let id = "e".repeat(32);
    let mut record = Record::draft(id.clone(), "codex".into(), "Saved".into(), None, 0);
    record.reference = Some(reference.clone());
    let write = fixture
        .ssh
        .exec(
            &composer::helper_command("catalog-write"),
            json!({"revision":0,"sessions":[record]})
                .to_string()
                .as_bytes(),
        )
        .await
        .unwrap();
    assert_eq!(write.exit_status, Some(0));

    let mut cache = CatalogCache::default();
    repository.observe_cached(&[], &mut cache).await.unwrap();
    let previous = history::follow(&fixture.ssh, &reference, None).await;
    let cursor = previous
        .receipt_cursor()
        .unwrap_or_else(|| panic!("{}", previous.problem));
    let (_interest, view) = tokio::sync::watch::channel(WorkspaceInterest {
        history: Some(id.clone()),
        history_receipts: Some(HistoryInterest {
            cursor: Some(cursor),
        }),
        ..WorkspaceInterest::default()
    });
    let mut stream = CatalogWatch::start_workspace(fixture.ssh.clone(), &cache, "none", view);
    let baseline = tokio::time::timeout(Duration::from_secs(12), async {
        loop {
            stream.notified().await;
            stream.latest();
            let state = stream.workspace();
            if let Some(stamp) = state.history.as_ref().and_then(|h| h.get(&id)) {
                assert!(state.inventory.is_some() && state.facts.is_some());
                if state.admission.is_some() && state.notifications.is_some() {
                    break stamp.clone();
                }
            }
        }
    })
    .await
    .unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(4600), stream.notified())
            .await
            .is_err()
    );
    let streamed = StreamedMessage {
        id: "persisted-id".into(),
        text: "Streamed before the history write. ".repeat(512),
        intermediate: false,
        turn: 1,
        active: false,
        ..StreamedMessage::default()
    };
    let mut contents = fs::read(&file).unwrap();
    contents
        .extend_from_slice(format!("{}\n", codex_message(&streamed.id, &streamed.text)).as_bytes());
    let completed =
        json!({"type":"event_msg","payload":{"type":"task_complete","turn_id":"persisted-turn"}});
    contents.extend_from_slice(format!("{completed}\n").as_bytes());
    fs::write(&file, contents).unwrap();
    let notice = tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            stream.notified().await;
            stream.latest();
            if let Some(value) = stream.workspace().history.as_ref().and_then(|h| h.get(&id))
                && value != &baseline
            {
                break value.clone();
            }
        }
    })
    .await
    .unwrap();
    // The provider's text has already crossed the realtime channel.
    assert!(notice.to_string().len() < 2048);
    assert!(!notice.to_string().contains("Streamed before"));
    let notice: history::HistoryNotice = serde_json::from_value(notice).unwrap();
    assert!(notice.confirm(&reference, &previous, &[]).is_none());
    let mut mismatched = streamed.clone();
    mismatched.text.push('!');
    assert!(
        notice
            .confirm(&reference, &previous, &[mismatched])
            .is_none()
    );
    let confirmed = notice.confirm(&reference, &previous, &[streamed]).unwrap();
    let fallback = history::follow(&fixture.ssh, &reference, Some(previous)).await;
    assert_eq!(confirmed.items, fallback.items);
    assert_eq!(confirmed.positions, fallback.positions);
    assert_eq!(
        confirmed.page.as_ref().unwrap().controls_stamp,
        fallback.page.as_ref().unwrap().controls_stamp
    );
    assert!(!confirmed.page.as_ref().unwrap().controls_unchanged);
    assert_eq!(
        confirmed.page.as_ref().unwrap().end,
        fallback.page.as_ref().unwrap().end
    );
    let revalidated = history::resume(&fixture.ssh, &reference, confirmed.clone()).await;
    assert!(
        Arc::ptr_eq(&revalidated, &confirmed),
        "unchanged reconnect resent a page"
    );
    fs::write(
        fixture.root.path().join("node/notifications.json"),
        b"{\"sequence\":1}",
    )
    .unwrap();
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            stream.notified().await;
            stream.latest();
            if stream
                .workspace()
                .notifications
                .as_deref()
                .and_then(Value::as_str)
                == Some("1")
            {
                break;
            }
        }
    })
    .await
    .unwrap();
    drop(stream);
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn first_view_is_bounded_scroll_is_separate_and_append_crosses_ssh_once() {
    let fixture = Fixture::new().await;
    let records: Vec<_> = (0..800)
        .map(|i| codex_message(&format!("id-{i}"), &format!("line {i}")))
        .collect();
    let (reference, path) = fixture.history("codex", &records);
    let recent = history::follow(&fixture.ssh, &reference, None).await;
    assert!(recent.available, "{}", recent.problem);
    assert_eq!(recent.items.len(), 64);
    assert_eq!(recent.items.last().unwrap().text(), "line 799");
    let older = history::older_page(
        &fixture.ssh,
        &reference,
        &recent.page.as_ref().unwrap().start,
        false,
    )
    .await;
    assert_eq!(older.items.len(), 256);
    assert_eq!(older.items.last().unwrap().text(), "line 735");
    let stable = history::follow(&fixture.ssh, &reference, Some(recent.clone())).await;
    assert!(Arc::ptr_eq(&stable, &recent));
    let mut file = tokio::fs::OpenOptions::new()
        .append(true)
        .open(path)
        .await
        .unwrap();
    file.write_all(format!("{}\n", codex_message("last", "new tail")).as_bytes())
        .await
        .unwrap();
    file.flush().await.unwrap();
    let next = history::follow(&fixture.ssh, &reference, Some(recent)).await;
    assert_eq!(next.items.len(), 1);
    assert_eq!(next.items[0].text(), "new tail");
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn incremental_history_reuses_unchanged_question_controls() {
    let fixture = Fixture::new().await;
    let question = |id: &str| {
        json!({"type":"response_item","payload":{"type":"function_call",
            "name":"ask_question","call_id":id,
            "arguments":json!({"questions":[{"title":"Choose a colour","options":["Blue","Green"]}]}).to_string()}})
    };
    let (reference, path) = fixture.history(
        "codex",
        &[question("first"), codex_message("existing", "hello")],
    );
    let first = history::follow(&fixture.ssh, &reference, None).await;
    let stamp = first
        .page
        .as_ref()
        .unwrap_or_else(|| panic!("{}", first.problem))
        .controls_stamp
        .clone()
        .unwrap();
    assert_eq!(first.async_input.pending.len(), 1);

    let mut file = tokio::fs::OpenOptions::new()
        .append(true)
        .open(path)
        .await
        .unwrap();
    file.write_all(format!("{}\n", codex_message("next", "a new reply")).as_bytes())
        .await
        .unwrap();
    let next = history::follow(&fixture.ssh, &reference, Some(first)).await;
    assert!(next.available, "{}", next.problem);
    let page = next.page.as_ref().unwrap();
    assert!(page.controls_unchanged);
    assert_eq!(page.controls_stamp.as_deref(), Some(stamp.as_str()));
    assert_eq!(next.async_input.pending.len(), 1);
    assert_eq!(next.items.len(), 1);
    assert_eq!(next.items[0].text(), "a new reply");

    file.write_all(format!("{}\n", question("second")).as_bytes())
        .await
        .unwrap();
    let updated = history::follow(&fixture.ssh, &reference, Some(next)).await;
    assert!(updated.available, "{}", updated.problem);
    assert!(!updated.page.as_ref().unwrap().controls_unchanged);
    assert_ne!(
        updated.page.as_ref().unwrap().controls_stamp.as_deref(),
        Some(stamp.as_str())
    );
    assert_eq!(updated.async_input.pending.len(), 2);
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn thumbnail_and_original_cross_separate_ssh_commands() {
    let fixture = Fixture::new().await;
    composer::require_node(&fixture.ssh).await.unwrap();
    let png = include_bytes!("../../../../docs/spec/assets/android-workspace.png");
    let id = hex::encode(openssl::sha::sha256(png));
    let images = fixture
        .root
        .path()
        .join(".local/state/kite/codex/generated-images");
    fs::create_dir_all(&images).unwrap();
    fs::write(images.join(&id), png).unwrap();
    let generated = composer::Attachment {
        path: format!("kite-image:{id}"),
        id,
        name: "generated.png".into(),
        mime: "image/png".into(),
        size: png.len() as u64,
    };
    let thumb = composer::download_thumbnail(&fixture.ssh, &generated)
        .await
        .unwrap();
    assert!(thumb.len() < png.len() / 4);
    assert_eq!(
        composer::download_image(&fixture.ssh, &generated.id)
            .await
            .unwrap(),
        png
    );

    let mut files = vec![("screen.png", "image/png", png.as_slice())];
    if Command::new("ffmpeg")
        .arg("-version")
        .output()
        .await
        .is_ok()
    {
        let mp4 =
            include_bytes!("../../../../android/app/src/androidTest/assets/multimodal-owned.mp4");
        files.push(("clip.mp4", "video/mp4", mp4.as_slice()));
    }
    for (name, mime, source) in files {
        let id = hex::encode(&openssl::sha::sha256(source)[..16]);
        let directory = fixture
            .root
            .path()
            .join(".local/share/kite/uploads")
            .join(&id);
        fs::create_dir_all(&directory).unwrap();
        let path = directory.join(name);
        fs::write(&path, source).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let file = composer::Attachment {
            path: path.to_string_lossy().into_owned(),
            id,
            name: name.into(),
            mime: mime.into(),
            size: source.len() as u64,
        };
        let thumb = composer::download_thumbnail(&fixture.ssh, &file)
            .await
            .unwrap();
        eprintln!(
            "{name}: {} original bytes, {} thumbnail bytes",
            source.len(),
            thumb.len()
        );
        assert!(thumb.len() < source.len() / 4);
        assert_eq!(
            composer::download_attachment(&fixture.ssh, &file)
                .await
                .unwrap(),
            source
        );
    }
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn large_tool_details_are_downloadable_after_a_compact_history_delta() {
    let fixture = Fixture::new().await;
    let command = format!("echo {}", "input ".repeat(250));
    let output = "tool output line\n".repeat(200);
    let arguments = json!({"cmd":command,"description":"Verify the installer"});
    let call = json!({"type":"response_item","payload":{
        "type":"function_call","call_id":"tool-1","name":"exec_command",
        "arguments":arguments.to_string()
    }});
    let (reference, path) = fixture.history("codex", std::slice::from_ref(&call));
    let standalone = history::read(&fixture.ssh, &reference, None).await;
    assert!(
        standalone.items[0]
            .tool()
            .unwrap()
            .arguments
            .contains(&command)
    );

    let initial = history::follow(&fixture.ssh, &reference, None).await;
    assert!(initial.available, "{}", initial.problem);
    let tool = initial.items[0].tool().unwrap();
    assert!(!tool.complete);
    assert!(tool.arguments.len() <= 1024 && tool.arguments.len() < arguments.to_string().len());
    assert_eq!(
        tool.activity().intent.as_deref(),
        Some("Verify the installer")
    );

    let mut file = tokio::fs::OpenOptions::new()
        .append(true)
        .open(path)
        .await
        .unwrap();
    let result = json!({"type":"response_item","payload":{
        "type":"function_call_output","call_id":"tool-1","output":output,"failed":true
    }});
    file.write_all(format!("{result}\n").as_bytes())
        .await
        .unwrap();
    let delta = history::follow(&fixture.ssh, &reference, Some(initial.clone())).await;
    assert!(delta.available, "{}", delta.problem);
    let combined = history::merge(&initial.items, &delta.items);
    let tool = combined[0].tool().unwrap();
    assert!(tool.complete && tool.failed);
    assert_eq!(tool.name, "exec_command");
    assert!(tool.output.is_empty());

    assert_eq!(
        tool.activity().intent.as_deref(),
        Some("Verify the installer")
    );
    let input_file = tool.arguments_file.as_ref().unwrap();
    let bytes = composer::download_attachment(&fixture.ssh, input_file)
        .await
        .unwrap();
    assert_eq!(bytes, serde_json::to_vec(&arguments).unwrap());
    let bytes = composer::download_attachment(&fixture.ssh, tool.output_file.as_ref().unwrap())
        .await
        .unwrap();
    assert_eq!(bytes, output.as_bytes());
    fixture.ssh.close().await.unwrap();
}

#[tokio::test]
async fn history_with_cwd_crosses_ssh_node_allowlist_and_host_adapter() {
    let fixture = Fixture::new().await;
    let project_a = fixture.root.path().join("My Workspace/Alpha 工作区");
    let project_b = fixture.root.path().join("My Workspace/Beta");
    fs::create_dir_all(&project_a).unwrap();
    fs::create_dir_all(&project_b).unwrap();

    let slug_for = |dir: &Path| -> String {
        dir.to_str()
            .unwrap()
            .trim_end_matches('/')
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' {
                    c
                } else {
                    '-'
                }
            })
            .collect()
    };
    let claude_msg = |id: &str, text: &str| json!({"uuid":id,"type":"assistant","message":{"content":[{"type":"text","text":text}]}});

    let alpha_path = fixture
        .root
        .path()
        .join(".claude/projects")
        .join(slug_for(&project_a))
        .join("shared-thread.jsonl");
    let beta_path = fixture
        .root
        .path()
        .join(".claude/projects")
        .join(slug_for(&project_b))
        .join("shared-thread.jsonl");
    fs::create_dir_all(alpha_path.parent().unwrap()).unwrap();
    fs::create_dir_all(beta_path.parent().unwrap()).unwrap();

    let alpha_records: String = (0..70)
        .map(|i| {
            format!(
                "{}\n",
                claude_msg(&format!("alpha-{i}"), &format!("Alpha reply {i}"))
            )
        })
        .collect();
    fs::write(&alpha_path, alpha_records).unwrap();
    fs::write(
        &beta_path,
        format!(
            "{}\n{}\n",
            claude_msg("beta-0", "Beta reply 0"),
            claude_msg("beta-1", "Beta reply 1")
        ),
    )
    .unwrap();

    let claude_ref = AgentSession {
        source: "kite:claude".into(),
        agent: "claude".into(),
        kind: "id".into(),
        value: "shared-thread".into(),
    };
    let project_a_str = project_a.to_str().unwrap();
    let project_b_str = project_b.to_str().unwrap();

    // Without --cwd, duplicate Claude thread IDs across projects fail closed as ambiguous.
    let ambiguous = history::read(&fixture.ssh, &claude_ref, None).await;
    assert!(!ambiguous.available);

    // read_with_cwd crosses SSH -> kite-node validate_args -> host.js and disambiguates projects.
    let read_a = history::read_with_cwd(&fixture.ssh, &claude_ref, None, Some(project_a_str)).await;
    assert!(read_a.available, "{}", read_a.problem);
    assert_eq!(read_a.items.last().unwrap().text(), "Alpha reply 69");

    let read_b = history::read_with_cwd(&fixture.ssh, &claude_ref, None, Some(project_b_str)).await;
    assert!(read_b.available, "{}", read_b.problem);
    assert_eq!(read_b.items.last().unwrap().text(), "Beta reply 1");

    // follow_with_cwd and older_page_with_cwd pass --cwd through the real node bridge.
    let followed =
        history::follow_with_cwd(&fixture.ssh, &claude_ref, None, Some(project_a_str)).await;
    assert!(followed.available, "{}", followed.problem);
    assert_eq!(followed.items.len(), 64);
    assert_eq!(followed.items.last().unwrap().text(), "Alpha reply 69");
    let page = followed.page.as_ref().unwrap();
    assert!(page.has_older);
    assert!(followed.receipt_cursor().is_some());

    let older = history::older_page_with_cwd(
        &fixture.ssh,
        &claude_ref,
        &page.start,
        false,
        Some(project_a_str),
    )
    .await;
    assert!(older.available, "{}", older.problem);
    assert_eq!(older.items.len(), 6);
    assert_eq!(older.items.first().unwrap().text(), "Alpha reply 0");

    // Appending and calling resume_with_cwd delivers an incremental delta with --cwd + --history-anchor.
    let mut alpha_file = tokio::fs::OpenOptions::new()
        .append(true)
        .open(&alpha_path)
        .await
        .unwrap();
    alpha_file
        .write_all(format!("{}\n", claude_msg("alpha-70", "Alpha reply 70")).as_bytes())
        .await
        .unwrap();
    alpha_file.flush().await.unwrap();

    let resumed =
        history::resume_with_cwd(&fixture.ssh, &claude_ref, followed, Some(project_a_str)).await;
    assert!(resumed.available, "{}", resumed.problem);
    assert!(!resumed.page.as_ref().unwrap().reset);
    assert_eq!(resumed.items.len(), 1);
    assert_eq!(resumed.items[0].text(), "Alpha reply 70");

    // Codex sessions with a non-empty cwd also pass through validate_args cleanly.
    let (codex_ref, codex_path) =
        fixture.history("codex", &[codex_message("codex-1", "Codex reply 1")]);
    let codex_read =
        history::read_with_cwd(&fixture.ssh, &codex_ref, None, Some(project_a_str)).await;
    assert!(codex_read.available, "{}", codex_read.problem);
    assert_eq!(codex_read.items.last().unwrap().text(), "Codex reply 1");

    let codex_followed =
        history::follow_with_cwd(&fixture.ssh, &codex_ref, None, Some(project_a_str)).await;
    assert!(codex_followed.available, "{}", codex_followed.problem);
    let mut codex_file = tokio::fs::OpenOptions::new()
        .append(true)
        .open(&codex_path)
        .await
        .unwrap();
    codex_file
        .write_all(format!("{}\n", codex_message("codex-2", "Codex reply 2")).as_bytes())
        .await
        .unwrap();
    codex_file.flush().await.unwrap();
    let codex_resumed = history::resume_with_cwd(
        &fixture.ssh,
        &codex_ref,
        codex_followed,
        Some(project_a_str),
    )
    .await;
    assert!(codex_resumed.available, "{}", codex_resumed.problem);
    assert!(!codex_resumed.page.as_ref().unwrap().reset);
    assert_eq!(codex_resumed.items.len(), 1);
    assert_eq!(codex_resumed.items[0].text(), "Codex reply 2");

    // B-1 regression 1: an invalid cwd must fail closed rather than dropping --cwd and
    // returning a unique matching thread from another Claude project.
    let foreign_only_path = fixture
        .root
        .path()
        .join(".claude/projects/-work-foreign-only/other-project-thread.jsonl");
    fs::create_dir_all(foreign_only_path.parent().unwrap()).unwrap();
    fs::write(
        &foreign_only_path,
        format!("{}\n", claude_msg("foreign-1", "Foreign project content")),
    )
    .unwrap();
    let foreign_ref = AgentSession {
        source: "kite:claude".into(),
        agent: "claude".into(),
        kind: "id".into(),
        value: "other-project-thread".into(),
    };
    for bad_cwd in ["/work/A\tB", "relative/path", "   "] {
        let rejected_read =
            history::read_with_cwd(&fixture.ssh, &foreign_ref, None, Some(bad_cwd)).await;
        assert!(!rejected_read.available);
        assert!(rejected_read.items.is_empty());
        assert_eq!(rejected_read.problem, "invalid history cwd");

        let rejected_follow =
            history::follow_with_cwd(&fixture.ssh, &foreign_ref, None, Some(bad_cwd)).await;
        assert!(!rejected_follow.available);
        assert!(rejected_follow.items.is_empty());
        assert_eq!(rejected_follow.problem, "invalid history cwd");

        let rejected_older = history::older_page_with_cwd(
            &fixture.ssh,
            &foreign_ref,
            "0:0:0:0",
            false,
            Some(bad_cwd),
        )
        .await;
        assert!(!rejected_older.available);
        assert!(rejected_older.items.is_empty());
        assert_eq!(rejected_older.problem, "invalid history cwd");

        let rejected_resume = history::resume_with_cwd(
            &fixture.ssh,
            &foreign_ref,
            Arc::new(history::History::default()),
            Some(bad_cwd),
        )
        .await;
        assert!(!rejected_resume.available);
        assert!(rejected_resume.items.is_empty());
        assert_eq!(rejected_resume.problem, "invalid history cwd");
    }

    // B-1 regression 2: trailing spaces in valid absolute cwds must not be trimmed, so
    // `/.../Trim ` and `/.../Trim` resolve to distinct Claude project slugs.
    let plain_dir = fixture.root.path().join("My Workspace/Trim");
    let trailing_dir = fixture.root.path().join("My Workspace/Trim ");
    fs::create_dir_all(&plain_dir).unwrap();
    fs::create_dir_all(&trailing_dir).unwrap();
    let plain_path = fixture
        .root
        .path()
        .join(".claude/projects")
        .join(slug_for(&plain_dir))
        .join("trailing-space-thread.jsonl");
    let trailing_path = fixture
        .root
        .path()
        .join(".claude/projects")
        .join(slug_for(&trailing_dir))
        .join("trailing-space-thread.jsonl");
    fs::create_dir_all(plain_path.parent().unwrap()).unwrap();
    fs::create_dir_all(trailing_path.parent().unwrap()).unwrap();
    fs::write(
        &plain_path,
        format!("{}\n", claude_msg("plain-1", "Plain directory reply")),
    )
    .unwrap();
    fs::write(
        &trailing_path,
        format!(
            "{}\n",
            claude_msg("trailing-1", "Trailing-space directory reply")
        ),
    )
    .unwrap();
    let trailing_ref = AgentSession {
        source: "kite:claude".into(),
        agent: "claude".into(),
        kind: "id".into(),
        value: "trailing-space-thread".into(),
    };
    let read_trailing = history::read_with_cwd(
        &fixture.ssh,
        &trailing_ref,
        None,
        Some(trailing_dir.to_str().unwrap()),
    )
    .await;
    assert!(read_trailing.available, "{}", read_trailing.problem);
    assert_eq!(
        read_trailing.items.last().unwrap().text(),
        "Trailing-space directory reply"
    );
    let follow_trailing = history::follow_with_cwd(
        &fixture.ssh,
        &trailing_ref,
        None,
        Some(trailing_dir.to_str().unwrap()),
    )
    .await;
    assert!(follow_trailing.available, "{}", follow_trailing.problem);
    assert_eq!(
        follow_trailing.items.last().unwrap().text(),
        "Trailing-space directory reply"
    );
    let read_plain = history::read_with_cwd(
        &fixture.ssh,
        &trailing_ref,
        None,
        Some(plain_dir.to_str().unwrap()),
    )
    .await;
    assert!(read_plain.available, "{}", read_plain.problem);
    assert_eq!(
        read_plain.items.last().unwrap().text(),
        "Plain directory reply"
    );

    fixture.ssh.close().await.unwrap();
}
